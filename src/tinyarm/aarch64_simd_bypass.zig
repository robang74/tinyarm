const std = @import("std");
const builtin = @import("builtin");

/// Hosts where the @Vector kernels lower to real SIMD instructions. Elsewhere
/// the bypass returns null and the per-lane interpreter handles the op.
const enabled = switch (builtin.target.cpu.arch) {
    .x86_64, .aarch64 => true,
    .wasm32, .wasm64 => std.Target.wasm.featureSetHas(builtin.target.cpu.features, .simd128),
    else => false,
};

// ARMv8 AdvSIMD coverage map for this fast path:
// - bypassed: register logical ops, bit selects, integer add/sub/mul,
//   integer compares, zero compares, ABS/NEG, MLA/MLS.
// - fallback: table lookup, permutations, reductions,
//   widening/narrowing/saturating ops, and FP/crypto.
// The fallback is the existing per-lane interpreter in aarch64_cpu.zig.

pub const BinaryOp = enum {
    bit_and,
    bic,
    orr,
    orn,
    eor,
    add,
    sub,
    mul,
    cmeq,
    cmtst,
    cmhi,
    cmhs,
    cmgt,
    cmge,
};

pub const UnaryOp = enum {
    bit_not,
    neg,
    abs,
    cmeq0,
    cmlt0,
    cmgt0,
    cmge0,
};

pub const TernaryOp = enum {
    bit,
    bsl,
    bif,
    mla,
    mls,
};

pub inline fn binary(op: BinaryOp, elem_bits: u7, lhs: u128, rhs: u128, q: bool) ?u128 {
    if (comptime !enabled) return null;
    const active = activeMask(q);
    return switch (op) {
        .bit_and, .bic, .orr, .orn, .eor => bitwiseBinary(op, lhs, rhs) & active,
        .add, .sub, .mul, .cmeq, .cmtst, .cmhi, .cmhs => switch (elem_bits) {
            8 => unsignedBinary(u8, op, lhs, rhs),
            16 => unsignedBinary(u16, op, lhs, rhs),
            32 => unsignedBinary(u32, op, lhs, rhs),
            64 => unsignedBinary(u64, op, lhs, rhs),
            else => return null,
        } & active,
        .cmgt, .cmge => switch (elem_bits) {
            8 => signedCompare(i8, op, lhs, rhs),
            16 => signedCompare(i16, op, lhs, rhs),
            32 => signedCompare(i32, op, lhs, rhs),
            64 => signedCompare(i64, op, lhs, rhs),
            else => return null,
        } & active,
    };
}

pub inline fn unary(op: UnaryOp, elem_bits: u7, value: u128, q: bool) ?u128 {
    if (comptime !enabled) return null;
    const active = activeMask(q);
    return switch (op) {
        .bit_not => ~value & active,
        .neg, .abs, .cmeq0, .cmlt0, .cmgt0, .cmge0 => switch (elem_bits) {
            8 => signedUnary(i8, op, value),
            16 => signedUnary(i16, op, value),
            32 => signedUnary(i32, op, value),
            64 => signedUnary(i64, op, value),
            else => return null,
        } & active,
    };
}

pub inline fn ternary(op: TernaryOp, elem_bits: u7, a: u128, b: u128, c: u128, q: bool) ?u128 {
    if (comptime !enabled) return null;
    const active = activeMask(q);
    return switch (op) {
        .bit => ((a & ~c) | (b & c)) & active,
        .bsl => ((b & a) | (c & ~a)) & active,
        .bif => ((a & c) | (b & ~c)) & active,
        .mla, .mls => switch (elem_bits) {
            8 => multiplyAccumulate(u8, op, a, b, c),
            16 => multiplyAccumulate(u16, op, a, b, c),
            32 => multiplyAccumulate(u32, op, a, b, c),
            64 => multiplyAccumulate(u64, op, a, b, c),
            else => return null,
        } & active,
    };
}

fn Lanes(comptime T: type) type {
    return @Vector(128 / @bitSizeOf(T), T);
}

inline fn bitwiseBinary(op: BinaryOp, a: u128, b: u128) u128 {
    return switch (op) {
        .bit_and => a & b,
        .bic => a & ~b,
        .orr => a | b,
        .orn => a | ~b,
        .eor => a ^ b,
        else => unreachable,
    };
}

inline fn unsignedBinary(comptime T: type, op: BinaryOp, lhs: u128, rhs: u128) u128 {
    const V = Lanes(T);
    const a: V = @bitCast(lhs);
    const b: V = @bitCast(rhs);
    const result: V = switch (op) {
        .add => a +% b,
        .sub => a -% b,
        .mul => a *% b,
        .cmeq => mask(T, a == b),
        .cmtst => mask(T, (a & b) != @as(V, @splat(0))),
        .cmhi => mask(T, a > b),
        .cmhs => mask(T, a >= b),
        else => unreachable,
    };
    return @bitCast(result);
}

inline fn signedCompare(comptime I: type, op: BinaryOp, lhs: u128, rhs: u128) u128 {
    const U = @Int(.unsigned, @bitSizeOf(I));
    const a: Lanes(I) = @bitCast(lhs);
    const b: Lanes(I) = @bitCast(rhs);
    const result: Lanes(U) = switch (op) {
        .cmgt => mask(U, a > b),
        .cmge => mask(U, a >= b),
        else => unreachable,
    };
    return @bitCast(result);
}

inline fn signedUnary(comptime I: type, op: UnaryOp, value: u128) u128 {
    const U = @Int(.unsigned, @bitSizeOf(I));
    const SV = Lanes(I);
    const x: SV = @bitCast(value);
    const zero: SV = @splat(0);
    const negated = zero -% x;
    const result: Lanes(U) = switch (op) {
        .neg => @bitCast(negated),
        .abs => @bitCast(@select(I, x < zero, negated, x)),
        .cmeq0 => mask(U, x == zero),
        .cmlt0 => mask(U, x < zero),
        .cmgt0 => mask(U, x > zero),
        .cmge0 => mask(U, x >= zero),
        .bit_not => unreachable,
    };
    return @bitCast(result);
}

inline fn multiplyAccumulate(comptime T: type, op: TernaryOp, acc_value: u128, lhs: u128, rhs: u128) u128 {
    const V = Lanes(T);
    const acc: V = @bitCast(acc_value);
    const product = @as(V, @bitCast(lhs)) *% @as(V, @bitCast(rhs));
    const result: V = switch (op) {
        .mla => acc +% product,
        .mls => acc -% product,
        else => unreachable,
    };
    return @bitCast(result);
}

/// All-ones lanes where `pred` holds, zero elsewhere (AdvSIMD compare result).
inline fn mask(comptime U: type, pred: @Vector(128 / @bitSizeOf(U), bool)) Lanes(U) {
    return @select(U, pred, @as(Lanes(U), @splat(~@as(U, 0))), @as(Lanes(U), @splat(0)));
}

inline fn activeMask(q: bool) u128 {
    return if (q) ~@as(u128, 0) else ~@as(u64, 0);
}
