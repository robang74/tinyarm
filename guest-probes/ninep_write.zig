const std = @import("std");

const ProbeError = error{
    BadStat,
    BadRead,
    BadSymlink,
    UnexpectedSuccess,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    cleanup(io, cwd);

    try createWriteReadTruncate(io, cwd);
    try renameSymlinkAndUnlink(io, cwd);
    try mkdirAndDelete(io, cwd);

    try std.Io.File.stdout().writeStreamingAll(io, "TINYARM_PROBE_9P_WRITE_OK\n");
}

fn createWriteReadTruncate(io: std.Io, cwd: std.Io.Dir) !void {
    var file = try cwd.createFile(io, "tinyarm-probe-write.tmp", .{
        .read = true,
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o644),
    });
    try file.writePositionalAll(io, "hello", 0);
    try file.writePositionalAll(io, " world", 5);
    try file.setLength(io, 5);
    file.close(io);

    const stat = try cwd.statFile(io, "tinyarm-probe-write.tmp", .{});
    if (stat.size != 5) return fail(io, "tinyarm-probe-9p-write: truncated size mismatch\n", ProbeError.BadStat);

    var read_file = try cwd.openFile(io, "tinyarm-probe-write.tmp", .{
        .mode = .read_only,
        .allow_directory = false,
    });
    defer read_file.close(io);

    var buf: [8]u8 = undefined;
    const n = try read_file.readPositionalAll(io, &buf, 0);
    if (n != 5 or !std.mem.eql(u8, buf[0..5], "hello")) {
        return fail(io, "tinyarm-probe-9p-write: readback mismatch\n", ProbeError.BadRead);
    }
}

fn renameSymlinkAndUnlink(io: std.Io, cwd: std.Io.Dir) !void {
    try cwd.rename("tinyarm-probe-write.tmp", cwd, "tinyarm-probe-write-renamed.tmp", io);

    try cwd.symLink(io, "tinyarm-probe-write-renamed.tmp", "tinyarm-probe-write.link", .{});
    var target_buf: [128]u8 = undefined;
    const target_len = try cwd.readLink(io, "tinyarm-probe-write.link", &target_buf);
    if (!std.mem.eql(u8, target_buf[0..target_len], "tinyarm-probe-write-renamed.tmp")) {
        return fail(io, "tinyarm-probe-9p-write: symlink target mismatch\n", ProbeError.BadSymlink);
    }

    try cwd.deleteFile(io, "tinyarm-probe-write.link");
    try cwd.deleteFile(io, "tinyarm-probe-write-renamed.tmp");
}

fn mkdirAndDelete(io: std.Io, cwd: std.Io.Dir) !void {
    try cwd.createDir(io, "tinyarm-probe-write-dir", std.Io.File.Permissions.fromMode(0o755));

    var nested = try cwd.createFile(io, "tinyarm-probe-write-dir/file", .{
        .read = true,
        .truncate = true,
    });
    try nested.writePositionalAll(io, "x", 0);
    nested.close(io);

    if (cwd.deleteDir(io, "tinyarm-probe-write-dir")) {
        return fail(io, "tinyarm-probe-9p-write: non-empty rmdir unexpectedly succeeded\n", ProbeError.UnexpectedSuccess);
    } else |err| switch (err) {
        error.DirNotEmpty => {},
        else => |actual| return failErr(io, "tinyarm-probe-9p-write: non-empty rmdir returned ", actual),
    }

    try cwd.deleteFile(io, "tinyarm-probe-write-dir/file");
    try cwd.deleteDir(io, "tinyarm-probe-write-dir");
}

fn cleanup(io: std.Io, cwd: std.Io.Dir) void {
    cwd.deleteFile(io, "tinyarm-probe-write.link") catch {};
    cwd.deleteFile(io, "tinyarm-probe-write-renamed.tmp") catch {};
    cwd.deleteFile(io, "tinyarm-probe-write.tmp") catch {};
    cwd.deleteFile(io, "tinyarm-probe-write-dir/file") catch {};
    cwd.deleteDir(io, "tinyarm-probe-write-dir") catch {};
}

fn fail(io: std.Io, message: []const u8, err: ProbeError) ProbeError!void {
    std.Io.File.stdout().writeStreamingAll(io, message) catch {};
    return err;
}

fn failErr(io: std.Io, prefix: []const u8, actual: anyerror) ProbeError!void {
    std.Io.File.stdout().writeStreamingAll(io, prefix) catch {};
    std.Io.File.stdout().writeStreamingAll(io, @errorName(actual)) catch {};
    std.Io.File.stdout().writeStreamingAll(io, "\n") catch {};
    return ProbeError.UnexpectedSuccess;
}
