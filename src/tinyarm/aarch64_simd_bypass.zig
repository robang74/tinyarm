const std = @import("std");
const builtin = @import("builtin");

const use_oma = switch (builtin.target.cpu.arch) {
    .x86_64, .aarch64 => true,
    else => false,
};
const oma = if (use_oma) @import("oma") else struct {};
const use_wasm_simd = switch (builtin.target.cpu.arch) {
    .wasm32, .wasm64 => std.Target.wasm.featureSetHas(builtin.target.cpu.features, .simd128),
    else => false,
};
const wasm_kernels = if (use_wasm_simd) @import("aarch64_simd_bypass_kernels.zig") else struct {};

// ARMv8 AdvSIMD coverage map for this fast path:
// - bypassed: register logical ops, bit selects, integer add/sub/mul,
//   integer compares, zero compares, ABS/NEG, MLA/MLS.
// - fallback: table lookup, permutations, reductions,
//   widening/narrowing/saturating ops, and FP/crypto.
// The fallback is the existing per-lane interpreter in aarch64_cpu.zig.

pub const BinaryOp = enum(u32) {
    bit_and = 0,
    bic = 1,
    orr = 2,
    orn = 3,
    eor = 4,
    add = 5,
    sub = 6,
    mul = 7,
    cmeq = 8,
    cmtst = 9,
    cmhi = 10,
    cmhs = 11,
    cmgt = 12,
    cmge = 13,
};

pub const UnaryOp = enum(u32) {
    bit_not = 0,
    neg = 1,
    abs = 2,
    cmeq0 = 3,
    cmlt0 = 4,
    cmgt0 = 5,
    cmge0 = 6,
};

pub const TernaryOp = enum(u32) {
    bit = 0,
    bsl = 1,
    bif = 2,
    mla = 3,
    mls = 4,
};

const BinaryFn = *const fn (*u128, u32, u32, *const u128, *const u128, *const u128) callconv(.c) void;
const UnaryFn = *const fn (*u128, u32, u32, *const u128, *const u128) callconv(.c) void;
const TernaryFn = *const fn (*u128, u32, u32, *const u128, *const u128, *const u128, *const u128) callconv(.c) void;

const Dispatch = struct {
    binary: BinaryFn,
    unary: UnaryFn,
    ternary: TernaryFn,
};

var cached_dispatch: ?Dispatch = null;

pub inline fn binary(op: BinaryOp, elem_bits: u7, lhs: u128, rhs: u128, q: bool) ?u128 {
    if (!validElementBits(elem_bits)) return null;
    if (comptime use_wasm_simd) {
        var out: u128 = 0;
        const active = activeMask(q);
        wasm_kernels.a64_simd_binary(&out, @intFromEnum(op), elem_bits, &lhs, &rhs, &active);
        return out;
    }
    const dispatch = resolveDispatch() orelse return null;
    const active = activeMask(q);
    var out: u128 = 0;
    dispatch.binary(&out, @intFromEnum(op), elem_bits, &lhs, &rhs, &active);
    return out;
}

pub inline fn unary(op: UnaryOp, elem_bits: u7, value: u128, q: bool) ?u128 {
    if (!validElementBits(elem_bits)) return null;
    if (comptime use_wasm_simd) {
        var out: u128 = 0;
        const active = activeMask(q);
        wasm_kernels.a64_simd_unary(&out, @intFromEnum(op), elem_bits, &value, &active);
        return out;
    }
    const dispatch = resolveDispatch() orelse return null;
    const active = activeMask(q);
    var out: u128 = 0;
    dispatch.unary(&out, @intFromEnum(op), elem_bits, &value, &active);
    return out;
}

pub inline fn ternary(op: TernaryOp, elem_bits: u7, a: u128, b: u128, c: u128, q: bool) ?u128 {
    if (!validElementBits(elem_bits)) return null;
    if (comptime use_wasm_simd) {
        var out: u128 = 0;
        const active = activeMask(q);
        wasm_kernels.a64_simd_ternary(&out, @intFromEnum(op), elem_bits, &a, &b, &c, &active);
        return out;
    }
    const dispatch = resolveDispatch() orelse return null;
    const active = activeMask(q);
    var out: u128 = 0;
    dispatch.ternary(&out, @intFromEnum(op), elem_bits, &a, &b, &c, &active);
    return out;
}

inline fn resolveDispatch() ?Dispatch {
    if (comptime !use_oma) return null;
    if (cached_dispatch) |dispatch| return dispatch;
    const dispatch: Dispatch = .{
        .binary = resolveKernel(BinaryFn, "a64_simd_binary"),
        .unary = resolveKernel(UnaryFn, "a64_simd_unary"),
        .ternary = resolveKernel(TernaryFn, "a64_simd_ternary"),
    };
    cached_dispatch = dispatch;
    return dispatch;
}

inline fn resolveKernel(comptime F: type, comptime name: []const u8) F {
    if (comptime builtin.target.cpu.arch == .aarch64) {
        return oma.resolveForLevel(F, name, &.{.aarch64}, oma.detectCpuLevelNoIo());
    }
    return oma.resolveNoIo(F, name);
}

inline fn validElementBits(elem_bits: u7) bool {
    return switch (elem_bits) {
        8, 16, 32, 64 => true,
        else => false,
    };
}

inline fn activeMask(q: bool) u128 {
    return if (q) ~@as(u128, 0) else ~@as(u64, 0);
}
