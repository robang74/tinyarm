const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const stdout = std.Io.File.stdout();

    try stdout.writeStreamingAll(io, "TINYARM_PROBE_CONSOLE_FRAGMENT:");
    try stdout.writeStreamingAll(io, "alpha|");
    try stdout.writeStreamingAll(io, "beta\n");
    try stdout.writeStreamingAll(io, "TINYARM_PROBE_CONSOLE_PAYLOAD begin|");
    try stdout.writeStreamingAll(io, "\x1eMTMUX1|D|0|not-a-frame");
    try stdout.writeStreamingAll(io, "|end\n");
    try stdout.writeStreamingAll(io, "TINYARM_PROBE_CONSOLE_OK\n");
}
