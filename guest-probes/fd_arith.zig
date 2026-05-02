const std = @import("std");

const ProbeError = error{
    FdArithmeticMismatch,
};

var f64_inputs = [_]f64{
    1.5,
    2.25,
    7.0,
    4.0,
    144.0,
    -0.0,
    -1.0,
    2147483648.0,
};

var f32_inputs = [_]f32{
    1.25,
    2.5,
    9.0,
    -0.0,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    try expectBits64(io, "fadd.d", bits64(loadF64(0) + loadF64(1)), 0x400e_0000_0000_0000);
    try expectBits64(io, "fdiv.d", bits64(loadF64(2) / loadF64(3)), 0x3ffc_0000_0000_0000);
    try expectBits64(io, "fsqrt.d", bits64(@sqrt(loadF64(4))), 0x4028_0000_0000_0000);
    try expectBits64(io, "fmadd.d", bits64(@mulAdd(f64, loadF64(0), loadF64(3), loadF64(1))), 0x4020_8000_0000_0000);
    try expectBits64(io, "fsqrt.d -0", bits64(@sqrt(loadF64(5))), 0x8000_0000_0000_0000);
    if (!std.math.isNan(@sqrt(loadF64(6)))) {
        return fail(io, "tinyarm-probe-fd-arith: fsqrt.d negative input did not produce NaN\n");
    }

    try expectBits32(io, "fadd.s", bits32(loadF32(0) + loadF32(1)), 0x4070_0000);
    try expectBits32(io, "fsqrt.s", bits32(@sqrt(loadF32(2))), 0x4040_0000);
    try expectBits32(io, "fsqrt.s -0", bits32(@sqrt(loadF32(3))), 0x8000_0000);

    const converted: i64 = @intFromFloat(loadF64(2));
    if (converted != 7) {
        return fail(io, "tinyarm-probe-fd-arith: fcvt integer conversion mismatch\n");
    }
    const converted_u32: u32 = @intFromFloat(loadF64(7));
    if (converted_u32 != 0x8000_0000) {
        return fail(io, "tinyarm-probe-fd-arith: fcvt unsigned conversion mismatch\n");
    }

    try std.Io.File.stdout().writeStreamingAll(io, "TINYARM_PROBE_FD_ARITH_OK\n");
}

fn loadF64(index: usize) f64 {
    const ptr: *volatile f64 = &f64_inputs[index];
    return ptr.*;
}

fn loadF32(index: usize) f32 {
    const ptr: *volatile f32 = &f32_inputs[index];
    return ptr.*;
}

fn bits64(value: f64) u64 {
    return @bitCast(value);
}

fn bits32(value: f32) u32 {
    return @bitCast(value);
}

fn expectBits64(io: std.Io, name: []const u8, actual: u64, expected: u64) !void {
    if (actual == expected) return;
    try std.Io.File.stdout().writeStreamingAll(io, "tinyarm-probe-fd-arith: ");
    try std.Io.File.stdout().writeStreamingAll(io, name);
    return fail(io, " mismatch\n");
}

fn expectBits32(io: std.Io, name: []const u8, actual: u32, expected: u32) !void {
    if (actual == expected) return;
    try std.Io.File.stdout().writeStreamingAll(io, "tinyarm-probe-fd-arith: ");
    try std.Io.File.stdout().writeStreamingAll(io, name);
    return fail(io, " mismatch\n");
}

fn fail(io: std.Io, message: []const u8) ProbeError {
    std.Io.File.stdout().writeStreamingAll(io, message) catch {};
    return ProbeError.FdArithmeticMismatch;
}
