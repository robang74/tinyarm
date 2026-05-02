const std = @import("std");

const ProbeError = error{
    UnexpectedSuccess,
    UnexpectedError,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    try expectMissingStat(io, cwd);
    try expectDirectoryOpenRejected(io, cwd);
    try expectDeleteMissingRejected(io, cwd);
    try expectRenameMissingRejected(io, cwd);

    try std.Io.File.stdout().writeStreamingAll(io, "TINYARM_PROBE_9P_ERRORS_OK\n");
}

fn expectMissingStat(io: std.Io, cwd: std.Io.Dir) !void {
    if (cwd.statFile(io, "tinyarm-probe-definitely-missing", .{})) |_| {
        return fail(io, "tinyarm-probe-9p-errors: missing stat unexpectedly succeeded\n", ProbeError.UnexpectedSuccess);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |actual| return failErr(io, "tinyarm-probe-9p-errors: missing stat returned ", actual),
    }
}

fn expectDirectoryOpenRejected(io: std.Io, cwd: std.Io.Dir) !void {
    if (cwd.openFile(io, ".", .{
        .mode = .read_only,
        .allow_directory = false,
    })) |file| {
        var opened = file;
        opened.close(io);
        return fail(io, "tinyarm-probe-9p-errors: directory open unexpectedly succeeded\n", ProbeError.UnexpectedSuccess);
    } else |err| switch (err) {
        error.IsDir => {},
        else => |actual| return failErr(io, "tinyarm-probe-9p-errors: directory open returned ", actual),
    }
}

fn expectDeleteMissingRejected(io: std.Io, cwd: std.Io.Dir) !void {
    if (cwd.deleteFile(io, "tinyarm-probe-delete-definitely-missing")) {
        return fail(io, "tinyarm-probe-9p-errors: missing delete unexpectedly succeeded\n", ProbeError.UnexpectedSuccess);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |actual| return failErr(io, "tinyarm-probe-9p-errors: missing delete returned ", actual),
    }
}

fn expectRenameMissingRejected(io: std.Io, cwd: std.Io.Dir) !void {
    if (cwd.rename("tinyarm-probe-rename-definitely-missing", cwd, "tinyarm-probe-rename-target.tmp", io)) {
        cwd.deleteFile(io, "tinyarm-probe-rename-target.tmp") catch {};
        return fail(io, "tinyarm-probe-9p-errors: missing rename unexpectedly succeeded\n", ProbeError.UnexpectedSuccess);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |actual| return failErr(io, "tinyarm-probe-9p-errors: missing rename returned ", actual),
    }
}

fn fail(io: std.Io, message: []const u8, err: ProbeError) ProbeError!void {
    std.Io.File.stdout().writeStreamingAll(io, message) catch {};
    return err;
}

fn failErr(io: std.Io, prefix: []const u8, actual: anyerror) ProbeError!void {
    std.Io.File.stdout().writeStreamingAll(io, prefix) catch {};
    std.Io.File.stdout().writeStreamingAll(io, @errorName(actual)) catch {};
    std.Io.File.stdout().writeStreamingAll(io, "\n") catch {};
    return ProbeError.UnexpectedError;
}
