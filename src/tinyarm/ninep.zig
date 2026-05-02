const std = @import("std");
const builtin = @import("builtin");
const devices = @import("devices.zig");
const memory = @import("memory.zig");
const virtq = @import("virtio_queue.zig");

const p9_qtdir: u8 = 0x80;
const p9_qtsymlink: u8 = 0x02;
const p9_s_ififo: u32 = 0x1000;
const p9_s_ifchr: u32 = 0x2000;
const p9_s_ifdir: u32 = 0x4000;
const p9_s_ifblk: u32 = 0x6000;
const p9_s_ifreg: u32 = 0x8000;
const p9_s_iflnk: u32 = 0xa000;
const p9_s_ifsock: u32 = 0xc000;

const p9_o_noaccess: u32 = 0x0000_0003;
const p9_o_rdonly: u32 = 0x0000_0000;
const p9_o_wronly: u32 = 0x0000_0001;
const p9_o_rdwr: u32 = 0x0000_0002;
const p9_o_excl: u32 = 0x0000_0080;
const p9_o_trunc: u32 = 0x0000_0200;
const p9_o_append: u32 = 0x0000_0400;
const p9_o_directory: u32 = 0x0001_0000;
const p9_o_nofollow: u32 = 0x0002_0000;

const p9_setattr_mode: u32 = 0x0000_0001;
const p9_setattr_size: u32 = 0x0000_0008;
const p9_at_removedir: u32 = 0x200;

const p9_eperm: u32 = 1;
const p9_enoent: u32 = 2;
const p9_eio: u32 = 5;
const p9_eexist: u32 = 17;
const p9_enotdir: u32 = 20;
const p9_eisdir: u32 = 21;
const p9_einval: u32 = 22;
const p9_enotempty: u32 = 39;
const p9_eproto: u32 = 71;
const p9_eopnotsupp: u32 = 95;

const dt_unknown: u8 = 0;
const dt_fifo: u8 = 1;
const dt_chr: u8 = 2;
const dt_dir: u8 = 4;
const dt_blk: u8 = 6;
const dt_reg: u8 = 8;
const dt_lnk: u8 = 10;
const dt_sock: u8 = 12;

pub const Backend = struct {
    root_path: []const u8,
    info_path: ?[]const u8 = null,
    info_text: []const u8 = &.{},
    fids: std.ArrayList(Fid) = .empty,
    msize: u32 = 8192,

    pub fn init(root_path: []const u8, info_path: ?[]const u8, info_text: []const u8) Backend {
        return .{
            .root_path = root_path,
            .info_path = info_path,
            .info_text = info_text,
        };
    }

    pub fn deinit(self: *Backend, allocator: std.mem.Allocator) void {
        for (self.fids.items) |fid| allocator.free(fid.path);
        self.fids.deinit(allocator);
    }

    fn findIndex(self: Backend, fid: u32) ?usize {
        for (self.fids.items, 0..) |entry, index| {
            if (entry.fid == fid) return index;
        }
        return null;
    }

    fn find(self: *Backend, fid: u32) ?*Fid {
        const index = self.findIndex(fid) orelse return null;
        return &self.fids.items[index];
    }

    fn setFid(self: *Backend, allocator: std.mem.Allocator, fid: u32, path: []const u8, uid: u32) !void {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);

        if (self.findIndex(fid)) |index| {
            allocator.free(self.fids.items[index].path);
            self.fids.items[index] = .{
                .fid = fid,
                .path = owned_path,
                .uid = uid,
            };
            return;
        }
        try self.fids.append(allocator, .{
            .fid = fid,
            .path = owned_path,
            .uid = uid,
        });
    }

    fn deleteFid(self: *Backend, allocator: std.mem.Allocator, fid: u32) void {
        const index = self.findIndex(fid) orelse return;
        allocator.free(self.fids.items[index].path);
        _ = self.fids.swapRemove(index);
    }

    fn isInfoPath(self: Backend, path: []const u8) bool {
        return if (self.info_path) |info_path| std.mem.eql(u8, path, info_path) else false;
    }

    fn isInfoRoot(self: Backend, path: []const u8) bool {
        return self.info_path != null and std.mem.eql(u8, path, self.root_path);
    }

    fn rootQid(self: Backend, io: std.Io) Qid {
        if (self.isInfoRoot(self.root_path)) return .{ .type = p9_qtdir, .path = 2 };
        const stat = statHost(io, self.root_path) catch return .{ .type = p9_qtdir, .path = 0 };
        return qidFromStat(stat);
    }
};

const Fid = struct {
    fid: u32,
    path: []u8,
    uid: u32,
    opened: bool = false,
    is_dir: bool = false,
    readable: bool = false,
    writable: bool = false,
    append: bool = false,
};

const Qid = struct {
    type: u8,
    version: u32 = 0,
    path: u64,
};

const P9Stat = struct {
    qid: Qid,
    mode: u32,
    uid: u32 = 0,
    gid: u32 = 0,
    nlink: u64 = 1,
    rdev: u64 = 0,
    size: u64 = 0,
    blksize: u64 = 4096,
    blocks: u64 = 1,
    atime_sec: u64 = 0,
    atime_nsec: u64 = 0,
    mtime_sec: u64 = 0,
    mtime_nsec: u64 = 0,
    ctime_sec: u64 = 0,
    ctime_nsec: u64 = 0,
};

const P9Error = error{
    NoEnt,
    Io,
    Proto,
    NotDir,
    IsDir,
    Perm,
    Exist,
    Invalid,
    NotEmpty,
    Unsupported,
};

pub fn service(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: *Backend,
    mem: *memory.MachineMemory,
    bus: *devices.DeviceBus,
    dev: *devices.VirtioDevice,
    queue: *devices.VirtioDevice.Queue,
    desc_index: u16,
    stats: virtq.ChainStats,
) !void {
    if (stats.read_size < 7) {
        try sendError(mem, bus, dev, queue, desc_index, 0, p9_eproto);
        return;
    }

    const request = try allocator.alloc(u8, stats.read_size);
    defer allocator.free(request);
    try virtq.copyFromChain(mem, queue, desc_index, 0, request);

    const declared_size = std.mem.readInt(u32, request[0..4], .little);
    if (declared_size < 7 or declared_size > request.len) {
        try sendError(mem, bus, dev, queue, desc_index, 0, p9_eproto);
        return;
    }

    const id = request[4];
    const tag = std.mem.readInt(u16, request[5..7], .little);
    var reader = P9Reader{ .data = request[7..declared_size] };
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);

    const result = handleRequest(allocator, io, backend, &reader, &payload, id);
    if (result) |_| {
        try sendReply(allocator, mem, bus, dev, queue, desc_index, id +% 1, tag, payload.items);
    } else |err| {
        try sendError(mem, bus, dev, queue, desc_index, tag, p9Errno(err));
    }
}

fn handleRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: *Backend,
    reader: *P9Reader,
    out: *std.ArrayList(u8),
    id: u8,
) !void {
    switch (id) {
        8 => {
            _ = try reader.readU32();
            try appendU32(allocator, out, 0);
            try appendU32(allocator, out, 4096);
            try appendU64(allocator, out, 1024 * 1024);
            try appendU64(allocator, out, 1024 * 1024);
            try appendU64(allocator, out, 1024 * 1024);
            try appendU64(allocator, out, 1024 * 1024);
            try appendU64(allocator, out, 1024 * 1024);
            try appendU64(allocator, out, 0);
            try appendU32(allocator, out, 255);
        },
        12 => {
            const fid = try reader.readU32();
            const flags = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const st = try statPath(io, backend.*, file.path, file.uid);
            if ((flags & p9_o_directory) != 0 and (st.qid.type & p9_qtdir) == 0) return P9Error.NotDir;
            if (backend.isInfoPath(file.path) and accessMode(flags) != p9_o_rdonly) return P9Error.Perm;
            if ((st.qid.type & p9_qtdir) == 0 and !backend.isInfoPath(file.path)) {
                var host_file = std.Io.Dir.cwd().openFile(io, hostPath(file.path), openOptionsFromP9(flags)) catch |err| return mapFileError(err);
                if ((flags & p9_o_trunc) != 0 and accessMode(flags) != p9_o_rdonly) {
                    host_file.setLength(io, 0) catch |err| return mapFileError(err);
                }
                host_file.close(io);
            }
            file.opened = true;
            file.is_dir = (st.qid.type & p9_qtdir) != 0;
            file.readable = accessMode(flags) != p9_o_wronly;
            file.writable = accessMode(flags) == p9_o_wronly or accessMode(flags) == p9_o_rdwr;
            file.append = (flags & p9_o_append) != 0;
            try appendQid(allocator, out, st.qid);
            try appendU32(allocator, out, backend.msize - 24);
        },
        14 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const flags = try reader.readU32();
            const mode = try reader.readU32();
            _ = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            if (backend.isInfoPath(path)) return P9Error.Perm;
            var created = std.Io.Dir.cwd().createFile(io, hostPath(path), .{
                .read = accessMode(flags) == p9_o_rdonly or accessMode(flags) == p9_o_rdwr,
                .truncate = (flags & p9_o_trunc) != 0,
                .exclusive = (flags & p9_o_excl) != 0,
                .permissions = permissionsFromMode(mode),
            }) catch |err| return mapFileError(err);
            created.close(io);
            const st = try statPath(io, backend.*, path, file.uid);
            try backend.setFid(allocator, fid, path, file.uid);
            const updated = backend.find(fid).?;
            updated.opened = true;
            updated.is_dir = false;
            updated.readable = accessMode(flags) != p9_o_wronly;
            updated.writable = true;
            updated.append = (flags & p9_o_append) != 0;
            try appendQid(allocator, out, st.qid);
            try appendU32(allocator, out, backend.msize - 24);
        },
        16 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const target = try reader.readString();
            _ = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            std.Io.Dir.cwd().symLink(io, target, hostPath(path), .{}) catch |err| return mapFileError(err);
            const st = try statPath(io, backend.*, path, file.uid);
            try appendQid(allocator, out, st.qid);
        },
        22 => {
            const fid = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (backend.isInfoPath(file.path)) return P9Error.Invalid;
            var target_buf: [1024]u8 = undefined;
            const len = std.Io.Dir.cwd().readLink(io, hostPath(file.path), &target_buf) catch |err| return mapFileError(err);
            try appendString(allocator, out, target_buf[0..len]);
        },
        24 => {
            const fid = try reader.readU32();
            const mask = try reader.readU64();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const st = try statPath(io, backend.*, file.path, file.uid);
            try appendGetAttr(allocator, out, mask, st);
        },
        26 => {
            const fid = try reader.readU32();
            const mask = try reader.readU32();
            const mode = try reader.readU32();
            _ = try reader.readU32();
            _ = try reader.readU32();
            const size = try reader.readU64();
            _ = try reader.readU64();
            _ = try reader.readU64();
            _ = try reader.readU64();
            _ = try reader.readU64();
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (backend.isInfoPath(file.path)) return P9Error.Perm;
            if ((mask & p9_setattr_size) != 0) {
                var host_file = std.Io.Dir.cwd().openFile(io, hostPath(file.path), .{
                    .mode = .read_write,
                    .allow_directory = false,
                }) catch |err| return mapFileError(err);
                defer host_file.close(io);
                host_file.setLength(io, size) catch |err| return mapFileError(err);
            }
            if ((mask & p9_setattr_mode) != 0) {
                var host_file = std.Io.Dir.cwd().openFile(io, hostPath(file.path), .{
                    .mode = .read_only,
                    .allow_directory = true,
                    .path_only = true,
                    .follow_symlinks = false,
                }) catch |err| return mapFileError(err);
                defer host_file.close(io);
                host_file.setPermissions(io, permissionsFromMode(mode)) catch |err| return mapFileError(err);
            }
        },
        30 => return P9Error.Unsupported,
        40 => {
            const fid = try reader.readU32();
            const offset = try reader.readU64();
            const count = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (!file.opened or !file.is_dir) return P9Error.Proto;
            const count_pos = out.items.len;
            try appendU32(allocator, out, 0);
            const before = out.items.len;
            try readDirectory(allocator, io, backend.*, file.path, offset, count, out);
            const written: u32 = @intCast(out.items.len - before);
            std.mem.writeInt(u32, out.items[count_pos..][0..4], written, .little);
        },
        50 => {
            _ = try reader.readU32();
        },
        52, 54 => return P9Error.Unsupported,
        72 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const mode = try reader.readU32();
            _ = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            std.Io.Dir.cwd().createDir(io, hostPath(path), permissionsFromMode(mode)) catch |err| return mapFileError(err);
            const st = try statPath(io, backend.*, path, file.uid);
            try appendQid(allocator, out, st.qid);
        },
        74 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const new_fid = try reader.readU32();
            const new_name = try reader.readString();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const new_file = backend.find(new_fid) orelse return P9Error.Proto;
            const old_path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(old_path);
            const new_path = try childPath(allocator, backend.*, new_file.path, new_name);
            defer allocator.free(new_path);
            std.Io.Dir.cwd().rename(hostPath(old_path), std.Io.Dir.cwd(), hostPath(new_path), io) catch |err| return mapFileError(err);
        },
        76 => {
            const fid = try reader.readU32();
            const name = try reader.readString();
            const flags = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            const path = try childPath(allocator, backend.*, file.path, name);
            defer allocator.free(path);
            if ((flags & p9_at_removedir) != 0) {
                std.Io.Dir.cwd().deleteDir(io, hostPath(path)) catch |err| return mapFileError(err);
            } else {
                std.Io.Dir.cwd().deleteFile(io, hostPath(path)) catch |err| return mapFileError(err);
            }
        },
        100 => {
            const msize = try reader.readU32();
            _ = try reader.readString();
            backend.msize = @max(msize, 8192);
            try appendU32(allocator, out, backend.msize);
            try appendString(allocator, out, "9P2000.L");
        },
        104 => {
            const fid = try reader.readU32();
            _ = try reader.readU32();
            _ = try reader.readString();
            _ = try reader.readString();
            const uid = try reader.readU32();
            try backend.setFid(allocator, fid, backend.root_path, uid);
            try appendQid(allocator, out, backend.rootQid(io));
        },
        108 => {
            _ = try reader.readU16();
        },
        110 => {
            const fid = try reader.readU32();
            const newfid = try reader.readU32();
            const nwname = try reader.readU16();
            const file = backend.find(fid) orelse return P9Error.Proto;

            var current_path = try allocator.dupe(u8, file.path);
            defer allocator.free(current_path);
            var qids: std.ArrayList(Qid) = .empty;
            defer qids.deinit(allocator);

            var i: u16 = 0;
            while (i < nwname) : (i += 1) {
                const name = try reader.readString();
                const next_path = try walkPath(allocator, backend.*, current_path, name);
                const st = statPath(io, backend.*, next_path, file.uid) catch {
                    allocator.free(next_path);
                    break;
                };
                try qids.append(allocator, st.qid);
                allocator.free(current_path);
                current_path = next_path;
            }

            try backend.setFid(allocator, newfid, current_path, file.uid);
            try appendU16(allocator, out, @intCast(qids.items.len));
            for (qids.items) |qid| try appendQid(allocator, out, qid);
        },
        116 => {
            const fid = try reader.readU32();
            const offset = try reader.readU64();
            const count = try reader.readU32();
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (!file.opened) return P9Error.Proto;
            if (!file.readable) return P9Error.Perm;
            const count_pos = out.items.len;
            try appendU32(allocator, out, 0);
            const before = out.items.len;
            try readFile(allocator, io, backend.*, file.*, offset, count, out);
            const written: u32 = @intCast(out.items.len - before);
            std.mem.writeInt(u32, out.items[count_pos..][0..4], written, .little);
        },
        118 => {
            const fid = try reader.readU32();
            const offset = try reader.readU64();
            const count = try reader.readU32();
            const data = try reader.readBytes(count);
            const file = backend.find(fid) orelse return P9Error.Proto;
            if (!file.opened or !file.writable) return P9Error.Perm;
            const written = try writeFile(io, backend.*, file.*, offset, data);
            try appendU32(allocator, out, written);
        },
        120 => {
            const fid = try reader.readU32();
            backend.deleteFid(allocator, fid);
        },
        else => return P9Error.Proto,
    }
}

fn sendReply(
    allocator: std.mem.Allocator,
    mem: *memory.MachineMemory,
    bus: *devices.DeviceBus,
    dev: *devices.VirtioDevice,
    queue: *devices.VirtioDevice.Queue,
    desc_index: u16,
    id: u8,
    tag: u16,
    payload: []const u8,
) !void {
    const reply_len = payload.len + 7;
    const reply = try allocator.alloc(u8, reply_len);
    defer allocator.free(reply);
    std.mem.writeInt(u32, reply[0..4], @intCast(reply_len), .little);
    reply[4] = id;
    std.mem.writeInt(u16, reply[5..7], tag, .little);
    @memcpy(reply[7..], payload);
    try virtq.copyToChain(mem, queue, desc_index, 0, reply);
    try virtq.consume(mem, queue, desc_index, @intCast(reply_len));
    bus.raiseVirtioUsedBufferInterrupt(dev);
}

fn sendError(
    mem: *memory.MachineMemory,
    bus: *devices.DeviceBus,
    dev: *devices.VirtioDevice,
    queue: *devices.VirtioDevice.Queue,
    desc_index: u16,
    tag: u16,
    errno: u32,
) !void {
    var reply: [11]u8 = undefined;
    std.mem.writeInt(u32, reply[0..4], reply.len, .little);
    reply[4] = 7;
    std.mem.writeInt(u16, reply[5..7], tag, .little);
    std.mem.writeInt(u32, reply[7..11], errno, .little);
    try virtq.copyToChain(mem, queue, desc_index, 0, &reply);
    try virtq.consume(mem, queue, desc_index, reply.len);
    bus.raiseVirtioUsedBufferInterrupt(dev);
}

fn p9Errno(err: anyerror) u32 {
    return switch (err) {
        P9Error.NoEnt => p9_enoent,
        P9Error.NotDir => p9_enotdir,
        P9Error.IsDir => p9_eisdir,
        P9Error.Perm => p9_eperm,
        P9Error.Exist => p9_eexist,
        P9Error.Invalid => p9_einval,
        P9Error.NotEmpty => p9_enotempty,
        P9Error.Unsupported => p9_eopnotsupp,
        P9Error.Proto => p9_eproto,
        else => p9_eio,
    };
}

fn statPath(io: std.Io, backend: Backend, path: []const u8, uid: u32) !P9Stat {
    if (backend.isInfoRoot(path)) {
        return .{
            .qid = .{ .type = p9_qtdir, .path = 2 },
            .mode = p9_s_ifdir | 0o777,
            .uid = uid,
            .gid = uid,
            .nlink = 1,
            .size = 0,
            .blocks = 0,
        };
    }

    if (backend.isInfoPath(path)) {
        const size = backend.info_text.len;
        return .{
            .qid = .{ .type = 0, .path = 1 },
            .mode = p9_s_ifreg | 0o666,
            .uid = uid,
            .gid = uid,
            .size = size,
            .blocks = (size + 511) / 512,
        };
    }

    const stat = statHost(io, path) catch {
        if (std.mem.eql(u8, path, backend.root_path)) {
            return .{
                .qid = .{ .type = p9_qtdir, .path = 2 },
                .mode = p9_s_ifdir | 0o777,
                .uid = uid,
                .gid = uid,
                .nlink = 1,
                .size = 0,
                .blocks = 0,
            };
        }
        return P9Error.NoEnt;
    };
    return p9StatFromHost(stat, uid);
}

fn statHost(io: std.Io, path: []const u8) !std.Io.File.Stat {
    return std.Io.Dir.cwd().statFile(io, hostPath(path), .{ .follow_symlinks = false });
}

fn p9StatFromHost(stat: std.Io.File.Stat, uid: u32) P9Stat {
    const size = stat.size;
    const atime = stat.atime orelse std.Io.Timestamp.zero;
    const mode = modeFromKind(stat.kind) | hostPermissionBits(stat.permissions);
    return .{
        .qid = qidFromStat(stat),
        .mode = mode,
        .uid = uid,
        .gid = uid,
        .nlink = stat.nlink,
        .size = size,
        .blksize = stat.block_size,
        .blocks = (size + 511) / 512,
        .atime_sec = timestampSec(atime),
        .atime_nsec = timestampNsec(atime),
        .mtime_sec = timestampSec(stat.mtime),
        .mtime_nsec = timestampNsec(stat.mtime),
        .ctime_sec = timestampSec(stat.ctime),
        .ctime_nsec = timestampNsec(stat.ctime),
    };
}

fn qidFromStat(stat: std.Io.File.Stat) Qid {
    return .{
        .type = qidTypeFromKind(stat.kind),
        .path = stat.inode,
    };
}

fn qidTypeFromKind(kind: std.Io.File.Kind) u8 {
    return switch (kind) {
        .directory => p9_qtdir,
        .sym_link => p9_qtsymlink,
        else => 0,
    };
}

fn modeFromKind(kind: std.Io.File.Kind) u32 {
    return switch (kind) {
        .block_device => p9_s_ifblk,
        .character_device => p9_s_ifchr,
        .directory => p9_s_ifdir,
        .named_pipe => p9_s_ififo,
        .sym_link => p9_s_iflnk,
        .unix_domain_socket => p9_s_ifsock,
        else => p9_s_ifreg,
    };
}

fn dirTypeFromKind(kind: std.Io.File.Kind) u8 {
    return switch (kind) {
        .block_device => dt_blk,
        .character_device => dt_chr,
        .directory => dt_dir,
        .named_pipe => dt_fifo,
        .sym_link => dt_lnk,
        .file => dt_reg,
        .unix_domain_socket => dt_sock,
        else => dt_unknown,
    };
}

fn timestampSec(ts: std.Io.Timestamp) u64 {
    if (ts.nanoseconds <= 0) return 0;
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

fn timestampNsec(ts: std.Io.Timestamp) u64 {
    if (ts.nanoseconds <= 0) return 0;
    return @intCast(@mod(ts.nanoseconds, std.time.ns_per_s));
}

fn walkPath(allocator: std.mem.Allocator, backend: Backend, base: []const u8, name: []const u8) ![]u8 {
    if (name.len == 0 or std.mem.eql(u8, name, ".")) return allocator.dupe(u8, base);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return P9Error.Proto;
    if (std.mem.eql(u8, name, "..")) {
        if (std.mem.eql(u8, base, backend.root_path) or std.mem.eql(u8, base, "/")) {
            return allocator.dupe(u8, base);
        }
        return allocator.dupe(u8, std.fs.path.dirname(base) orelse backend.root_path);
    }
    if (std.mem.eql(u8, base, "/")) {
        return std.fs.path.join(allocator, &.{ "/", name });
    }
    return std.fs.path.join(allocator, &.{ base, name });
}

fn childPath(allocator: std.mem.Allocator, backend: Backend, base: []const u8, name: []const u8) ![]u8 {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return P9Error.Proto;
    }
    return walkPath(allocator, backend, base, name);
}

fn accessMode(flags: u32) u32 {
    return flags & p9_o_noaccess;
}

fn openOptionsFromP9(flags: u32) std.Io.Dir.OpenFileOptions {
    const mode: std.Io.Dir.OpenFileOptions.Mode = switch (accessMode(flags)) {
        p9_o_wronly => .write_only,
        p9_o_rdwr => .read_write,
        else => .read_only,
    };
    return .{
        .mode = mode,
        .allow_directory = false,
        .follow_symlinks = (flags & p9_o_nofollow) == 0,
    };
}

fn permissionsFromMode(mode: u32) std.Io.File.Permissions {
    if (builtin.os.tag == .wasi) {
        return .default_file;
    }
    return std.Io.File.Permissions.fromMode(@intCast(mode & 0o777));
}

fn hostPermissionBits(permissions: std.Io.File.Permissions) u32 {
    if (builtin.os.tag == .wasi) {
        return 0o777;
    }
    return @intCast(permissions.toMode() & 0o777);
}

fn hostPath(path: []const u8) []const u8 {
    if (builtin.os.tag != .wasi) return path;
    if (path.len == 0) return path;
    if (path[0] != '/') return path;
    const relative = path[1..];
    return if (relative.len == 0) "." else relative;
}

fn mapFileError(err: anyerror) P9Error {
    return switch (err) {
        error.FileNotFound => P9Error.NoEnt,
        error.NotDir => P9Error.NotDir,
        error.IsDir => P9Error.IsDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.ReadOnlyFileSystem,
        => P9Error.Perm,
        error.PathAlreadyExists => P9Error.Exist,
        error.DirNotEmpty => P9Error.NotEmpty,
        error.NameTooLong,
        error.BadPathName,
        => P9Error.Invalid,
        else => P9Error.Io,
    };
}

fn readFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: Backend,
    fid: Fid,
    offset: u64,
    count: u32,
    out: *std.ArrayList(u8),
) !void {
    if (fid.is_dir) return P9Error.IsDir;
    const max_count: usize = @intCast(@min(count, backend.msize));
    if (backend.isInfoPath(fid.path)) {
        const start: usize = @intCast(@min(offset, backend.info_text.len));
        const end = @min(start + max_count, backend.info_text.len);
        try out.appendSlice(allocator, backend.info_text[start..end]);
        return;
    }

    var file = std.Io.Dir.cwd().openFile(io, hostPath(fid.path), .{
        .mode = .read_only,
        .allow_directory = false,
    }) catch return P9Error.NoEnt;
    defer file.close(io);

    const start = out.items.len;
    try out.resize(allocator, start + max_count);
    const read_count = file.readPositionalAll(io, out.items[start..], offset) catch return P9Error.Io;
    try out.resize(allocator, start + read_count);
}

fn writeFile(
    io: std.Io,
    backend: Backend,
    fid: Fid,
    offset: u64,
    data: []const u8,
) !u32 {
    if (fid.is_dir) return P9Error.IsDir;
    if (backend.isInfoPath(fid.path)) return P9Error.Perm;
    var file = std.Io.Dir.cwd().openFile(io, hostPath(fid.path), .{
        .mode = .read_write,
        .allow_directory = false,
    }) catch |err| return mapFileError(err);
    defer file.close(io);
    const write_offset = if (fid.append) file.length(io) catch return P9Error.Io else offset;
    file.writePositionalAll(io, data, write_offset) catch return P9Error.Io;
    return @intCast(data.len);
}

fn readDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    backend: Backend,
    path: []const u8,
    offset: u64,
    count: u32,
    out: *std.ArrayList(u8),
) !void {
    if (backend.isInfoRoot(path)) {
        if (backend.info_path) |info_path| {
            if (offset == 0) {
                const before = out.items.len;
                try appendDirEntry(allocator, out, .{ .type = 0, .path = 1 }, 1, dt_reg, std.fs.path.basename(info_path));
                if (out.items.len - before > count or out.items.len > before + count) {
                    try out.resize(allocator, before);
                }
            }
        }
        return;
    }

    var dir = std.Io.Dir.cwd().openDir(io, hostPath(path), .{
        .access_sub_paths = false,
        .iterate = true,
        .follow_symlinks = false,
    }) catch {
        if (std.mem.eql(u8, path, backend.root_path)) return;
        return P9Error.NotDir;
    };
    defer dir.close(io);

    var iter = dir.iterate();
    var entry_index: u64 = 0;
    while (try iter.next(io)) |entry| {
        if (entry_index >= offset) {
            const before = out.items.len;
            try appendDirEntry(allocator, out, .{
                .type = qidTypeFromKind(entry.kind),
                .path = entry.inode,
            }, entry_index + 1, dirTypeFromKind(entry.kind), entry.name);
            if (out.items.len - before > count or out.items.len > before + count) {
                try out.resize(allocator, before);
                return;
            }
        }
        entry_index += 1;
    }

    if (backend.info_path) |info_path| {
        if (std.mem.eql(u8, path, backend.root_path) and entry_index >= offset) {
            const name = std.fs.path.basename(info_path);
            const before = out.items.len;
            try appendDirEntry(allocator, out, .{ .type = 0, .path = 1 }, entry_index + 1, dt_reg, name);
            if (out.items.len - before > count or out.items.len > before + count) {
                try out.resize(allocator, before);
            }
        }
    }
}

const P9Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readU16(self: *P9Reader) !u16 {
        if (self.pos + 2 > self.data.len) return P9Error.Proto;
        const value = std.mem.readInt(u16, self.data[self.pos..][0..2], .little);
        self.pos += 2;
        return value;
    }

    fn readU32(self: *P9Reader) !u32 {
        if (self.pos + 4 > self.data.len) return P9Error.Proto;
        const value = std.mem.readInt(u32, self.data[self.pos..][0..4], .little);
        self.pos += 4;
        return value;
    }

    fn readU64(self: *P9Reader) !u64 {
        if (self.pos + 8 > self.data.len) return P9Error.Proto;
        const value = std.mem.readInt(u64, self.data[self.pos..][0..8], .little);
        self.pos += 8;
        return value;
    }

    fn readString(self: *P9Reader) ![]const u8 {
        const len = try self.readU16();
        if (self.pos + len > self.data.len) return P9Error.Proto;
        const value = self.data[self.pos..][0..len];
        self.pos += len;
        return value;
    }

    fn readBytes(self: *P9Reader, len: usize) ![]const u8 {
        if (self.pos + len > self.data.len) return P9Error.Proto;
        const value = self.data[self.pos..][0..len];
        self.pos += len;
        return value;
    }
};

fn appendU8(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u8) !void {
    try out.append(allocator, value);
}

fn appendU16(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendU32(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendU64(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

fn appendString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try appendU16(allocator, out, @intCast(value.len));
    try out.appendSlice(allocator, value);
}

fn appendQid(allocator: std.mem.Allocator, out: *std.ArrayList(u8), qid: Qid) !void {
    try appendU8(allocator, out, qid.type);
    try appendU32(allocator, out, qid.version);
    try appendU64(allocator, out, qid.path);
}

fn appendGetAttr(allocator: std.mem.Allocator, out: *std.ArrayList(u8), mask: u64, st: P9Stat) !void {
    try appendU64(allocator, out, mask);
    try appendQid(allocator, out, st.qid);
    try appendU32(allocator, out, st.mode);
    try appendU32(allocator, out, st.uid);
    try appendU32(allocator, out, st.gid);
    try appendU64(allocator, out, st.nlink);
    try appendU64(allocator, out, st.rdev);
    try appendU64(allocator, out, st.size);
    try appendU64(allocator, out, st.blksize);
    try appendU64(allocator, out, st.blocks);
    try appendU64(allocator, out, st.atime_sec);
    try appendU64(allocator, out, st.atime_nsec);
    try appendU64(allocator, out, st.mtime_sec);
    try appendU64(allocator, out, st.mtime_nsec);
    try appendU64(allocator, out, st.ctime_sec);
    try appendU64(allocator, out, st.ctime_nsec);
    try appendU64(allocator, out, 0);
    try appendU64(allocator, out, 0);
    try appendU64(allocator, out, 0);
    try appendU64(allocator, out, 0);
}

fn appendDirEntry(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    qid: Qid,
    offset: u64,
    dir_type: u8,
    name: []const u8,
) !void {
    try appendQid(allocator, out, qid);
    try appendU64(allocator, out, offset);
    try appendU8(allocator, out, dir_type);
    try appendString(allocator, out, name);
}

test "9p backend serves synthetic info file" {
    const allocator = std.testing.allocator;
    var backend = Backend.init(".", "./info", "e: /bin/sh\n");
    defer backend.deinit(allocator);

    try backend.setFid(allocator, 1, ".", 0);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var reader = P9Reader{ .data = &[_]u8{
        1,   0,   0,   0,
        2,   0,   0,   0,
        1,   0,   4,   0,
        'i', 'n', 'f', 'o',
    } };
    try handleRequest(allocator, std.testing.io, &backend, &reader, &out, 110);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, out.items[0..2], .little));

    out.clearRetainingCapacity();
    var open_reader = P9Reader{ .data = &[_]u8{ 2, 0, 0, 0, 0, 0, 0, 0 } };
    try handleRequest(allocator, std.testing.io, &backend, &open_reader, &out, 12);

    out.clearRetainingCapacity();
    var read_reader = P9Reader{ .data = &[_]u8{
        2,  0, 0, 0,
        0,  0, 0, 0,
        0,  0, 0, 0,
        64, 0, 0, 0,
    } };
    try handleRequest(allocator, std.testing.io, &backend, &read_reader, &out, 116);
    const count = std.mem.readInt(u32, out.items[0..4], .little);
    try std.testing.expectEqual(@as(u32, 11), count);
    try std.testing.expectEqualStrings("e: /bin/sh\n", out.items[4..]);
}
