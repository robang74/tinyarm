const std = @import("std");
const fsu = @import("fs_utils.zig");

const linux = std.os.linux;
const posix = std.posix;

const Options = struct {
    first_inode: u64 = 1,
    fs_max_size: u64 = 1 << 30,
    src_path: []const u8,
    dst_path: []const u8,
};

const Scan = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    files_path: []const u8,
    next_inode: u64,
    fs_size: u64,
    fs_max_size: u64,
    output: *std.Io.Writer,

    fn addFileSize(self: *Scan, size: u64) !void {
        self.fs_size += fsu.blockAlign(size, fsu.fs_block_size);
        if (self.fs_size > self.fs_max_size) return error.FilesystemQuotaExceeded;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = parseArgs(args) catch |err| {
        try usage(io);
        return err;
    };

    const cwd = std.Io.Dir.cwd();
    createDirIfMissing(cwd, io, options.dst_path) catch |err| {
        std.debug.print("build_filelist-zig: failed to create {s}: {t}\n", .{ options.dst_path, err });
        return err;
    };

    const files_path = try std.fs.path.join(allocator, &.{ options.dst_path, fsu.root_filename });
    defer allocator.free(files_path);
    createDirIfMissing(cwd, io, files_path) catch |err| {
        std.debug.print("build_filelist-zig: failed to create {s}: {t}\n", .{ files_path, err });
        return err;
    };

    var root_name_buf: [fsu.file_id_size]u8 = undefined;
    const root_id = options.first_inode;
    const root_name = fsu.fileIdToFilename(&root_name_buf, root_id);
    const root_file_path = try std.fs.path.join(allocator, &.{ files_path, root_name });
    defer allocator.free(root_file_path);

    var root_file = try cwd.createFile(io, root_file_path, .{
        .truncate = true,
        .permissions = .default_file,
    });
    defer root_file.close(io);

    var filelist_buffer: [16 * 1024]u8 = undefined;
    var filelist_writer = root_file.writerStreaming(io, &filelist_buffer);
    try filelist_writer.interface.writeAll(
        \\Version: 1
        \\Revision: 1
        \\
        \\
    );

    var scan = Scan{
        .io = io,
        .allocator = allocator,
        .files_path = files_path,
        .next_inode = root_id + 1,
        .fs_size = 0,
        .fs_max_size = options.fs_max_size,
        .output = &filelist_writer.interface,
    };

    try scanDir(&scan, options.src_path);
    try filelist_writer.end();

    const root_stat = try cwd.statFile(io, root_file_path, .{});
    try scan.addFileSize(root_stat.size);

    const head_path = try std.fs.path.join(allocator, &.{ options.dst_path, fsu.head_filename });
    defer allocator.free(head_path);
    var head = try cwd.createFile(io, head_path, .{
        .truncate = true,
        .permissions = .default_file,
    });
    defer head.close(io);

    var head_buffer: [512]u8 = undefined;
    var head_writer = head.writerStreaming(io, &head_buffer);
    try head_writer.interface.print(
        \\Version: 1
        \\Revision: 1
        \\NextFileID: {x}
        \\FSFileCount: {d}
        \\FSSize: {d}
        \\FSMaxSize: {d}
        \\Key:
        \\RootID: {x}
        \\
    , .{
        scan.next_inode,
        scan.next_inode - 1,
        scan.fs_size,
        scan.fs_max_size,
        root_id,
    });
    try head_writer.end();

    const lock_path = try std.fs.path.join(allocator, &.{ options.dst_path, fsu.lock_filename });
    defer allocator.free(lock_path);
    var lock = try cwd.createFile(io, lock_path, .{
        .truncate = true,
        .permissions = .default_file,
    });
    lock.close(io);
}

fn parseArgs(args: []const [:0]const u8) !Options {
    var first_inode: u64 = 1;
    var fs_max_size: u64 = 1 << 30;
    var positionals: [2][]const u8 = undefined;
    var positional_count: usize = 0;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h")) return error.HelpRequested;
        if (std.mem.eql(u8, arg, "-i")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            first_inode = try std.fmt.parseInt(u64, args[i], 0);
            continue;
        }
        if (std.mem.eql(u8, arg, "-m")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            const mb = try std.fmt.parseInt(u64, args[i], 0);
            fs_max_size = try std.math.mul(u64, mb, 1 << 20);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return error.UnknownOption;
        if (positional_count == positionals.len) return error.TooManyArguments;
        positionals[positional_count] = arg;
        positional_count += 1;
    }

    if (positional_count != 2) return error.InvalidArguments;
    return .{
        .first_inode = first_inode,
        .fs_max_size = fs_max_size,
        .src_path = positionals[0],
        .dst_path = positionals[1],
    };
}

fn usage(io: std.Io) !void {
    try std.Io.File.stderr().writeStreamingAll(io,
        \\usage: build_filelist-zig [options] source_path dest_path
        \\
        \\Options:
        \\-m size_mb  set the max filesystem size in MiB
        \\-i file_id  set the first file id
        \\
    );
}

fn createDirIfMissing(dir: std.Io.Dir, io: std.Io, path: []const u8) !void {
    dir.createDir(io, path, .fromMode(0o755)) catch |err| switch (err) {
        error.PathAlreadyExists => return,
        else => return err,
    };
}

fn scanDir(scan: *Scan, path: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(scan.io, path, .{
        .iterate = true,
        .follow_symlinks = true,
    });
    defer dir.close(scan.io);

    var iter = dir.iterate();
    while (try iter.next(scan.io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;

        const stx = try statxAt(dir, entry.name);
        const mode: posix.mode_t = @intCast(stx.mode & 0xffff);

        try scan.output.print("{o:0>6} {d} {d}", .{ mode, stx.uid, stx.gid });
        if (posix.S.ISCHR(mode) or posix.S.ISBLK(mode)) {
            try scan.output.print(" {d} {d}", .{ stx.rdev_major, stx.rdev_minor });
        }
        if (posix.S.ISREG(mode)) {
            try scan.output.print(" {d}", .{stx.size});
        }

        try scan.output.writeByte(' ');
        try fsu.writeTinyemuTime(scan.output, stx.mtime.sec, stx.mtime.nsec);
        try scan.output.writeByte(' ');
        try fsu.writeQuoted(scan.output, entry.name);

        const child_path = try std.fs.path.join(scan.allocator, &.{ path, entry.name });
        defer scan.allocator.free(child_path);

        if (posix.S.ISLNK(mode)) {
            var link_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const link_len = try dir.readLink(scan.io, entry.name, &link_buffer);
            try scan.output.writeByte(' ');
            try fsu.writeQuoted(scan.output, link_buffer[0..link_len]);
        } else if (posix.S.ISREG(mode) and stx.size > 0) {
            const file_id = scan.next_inode;
            scan.next_inode += 1;
            var file_name_buf: [fsu.file_id_size]u8 = undefined;
            const file_name = fsu.fileIdToFilename(&file_name_buf, file_id);
            const dst_path = try std.fs.path.join(scan.allocator, &.{ scan.files_path, file_name });
            defer scan.allocator.free(dst_path);

            try scan.output.print(" {x}", .{file_id});
            try copyFile(scan.io, child_path, dst_path);
            try scan.addFileSize(stx.size);
        }

        try scan.output.writeByte('\n');

        if (posix.S.ISDIR(mode)) {
            try scanDir(scan, child_path);
        }
    }

    try scan.output.writeAll(".\n");
}

fn statxAt(dir: std.Io.Dir, path: []const u8) !linux.Statx {
    var path_z = try posix.toPosixPath(path);
    var stx = std.mem.zeroes(linux.Statx);
    while (true) {
        switch (linux.errno(linux.statx(
            dir.handle,
            &path_z,
            linux.AT.NO_AUTOMOUNT | linux.AT.SYMLINK_NOFOLLOW,
            linux.STATX.BASIC_STATS,
            &stx,
        ))) {
            .SUCCESS => return stx,
            .INTR => continue,
            .ACCES => return error.AccessDenied,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .NOMEM => return error.SystemResources,
            .NAMETOOLONG => return error.NameTooLong,
            else => |errno| {
                std.debug.print("statx({s}) failed: {t}\n", .{ path, errno });
                return error.Unexpected;
            },
        }
    }
}

fn copyFile(io: std.Io, src_path: []const u8, dst_path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var src = try cwd.openFile(io, src_path, .{ .mode = .read_only, .allow_directory = false });
    defer src.close(io);

    var dst = try cwd.createFile(io, dst_path, .{
        .truncate = true,
        .permissions = .default_file,
    });
    defer dst.close(io);

    var buffer: [1024 * 1024]u8 = undefined;
    while (true) {
        const len = try posix.read(src.handle, &buffer);
        if (len == 0) break;
        try dst.writeStreamingAll(io, buffer[0..len]);
    }
}
