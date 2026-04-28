const std = @import("std");

const ProbeError = error{
    EmptyProbe,
    MissingDirectoryEntry,
    BadElfMagic,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    const smoke_stat = try cwd.statFile(io, "temu-probe-smoke", .{});
    if (smoke_stat.size < 4) return fail(io, "temu-probe-9p: empty smoke probe\n", ProbeError.EmptyProbe);

    var smoke = try cwd.openFile(io, "temu-probe-smoke", .{
        .mode = .read_only,
        .allow_directory = false,
    });
    defer smoke.close(io);

    var magic: [4]u8 = undefined;
    if (try smoke.readPositionalAll(io, &magic, 0) != magic.len or
        !std.mem.eql(u8, &magic, "\x7fELF"))
    {
        return fail(io, "temu-probe-9p: bad smoke probe ELF magic\n", ProbeError.BadElfMagic);
    }

    var dir = try cwd.openDir(io, ".", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer dir.close(io);

    var found_smoke = false;
    var found_self = false;
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "temu-probe-smoke")) found_smoke = true;
        if (std.mem.eql(u8, entry.name, "temu-probe-9p")) found_self = true;
    }
    if (!found_smoke or !found_self) {
        return fail(io, "temu-probe-9p: missing expected directory entry\n", ProbeError.MissingDirectoryEntry);
    }

    try std.Io.File.stdout().writeStreamingAll(io, "TEMU_PROBE_9P_OK\n");
}

fn fail(io: std.Io, message: []const u8, err: ProbeError) ProbeError!void {
    std.Io.File.stdout().writeStreamingAll(io, message) catch {};
    return err;
}
