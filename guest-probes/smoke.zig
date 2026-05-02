const std = @import("std");

pub fn main(init: std.process.Init) !void {
    try std.Io.File.stdout().writeStreamingAll(init.io, "TINYARM_PROBE_SMOKE_OK\n");
}
