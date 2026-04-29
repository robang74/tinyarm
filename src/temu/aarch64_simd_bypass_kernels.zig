const op_bit_and: u32 = 0;
const op_bic: u32 = 1;
const op_orr: u32 = 2;
const op_orn: u32 = 3;
const op_eor: u32 = 4;
const op_add: u32 = 5;
const op_sub: u32 = 6;
const op_mul: u32 = 7;
const op_cmeq: u32 = 8;
const op_cmtst: u32 = 9;
const op_cmhi: u32 = 10;
const op_cmhs: u32 = 11;
const op_cmgt: u32 = 12;
const op_cmge: u32 = 13;

const op_not: u32 = 0;
const op_neg: u32 = 1;
const op_abs: u32 = 2;
const op_cmeq0: u32 = 3;
const op_cmlt0: u32 = 4;
const op_cmgt0: u32 = 5;
const op_cmge0: u32 = 6;

const op_bit: u32 = 0;
const op_bsl: u32 = 1;
const op_bif: u32 = 2;
const op_mla: u32 = 3;
const op_mls: u32 = 4;

pub fn a64_simd_binary(
    out: *u128,
    op: u32,
    elem_bits: u32,
    lhs: *const u128,
    rhs: *const u128,
    active: *const u128,
) callconv(.c) void {
    switch (op) {
        op_bit_and, op_bic, op_orr, op_orn, op_eor => bitwiseBinary(out, op, lhs, rhs, active.*),
        op_add, op_sub, op_mul, op_cmeq, op_cmtst, op_cmhi, op_cmhs => switch (elem_bits) {
            8 => unsignedBinary(u8, 16, out, op, lhs, rhs, active.*),
            16 => unsignedBinary(u16, 8, out, op, lhs, rhs, active.*),
            32 => unsignedBinary(u32, 4, out, op, lhs, rhs, active.*),
            64 => unsignedBinary(u64, 2, out, op, lhs, rhs, active.*),
            else => out.* = 0,
        },
        op_cmgt, op_cmge => switch (elem_bits) {
            8 => signedCompare(i8, u8, 16, out, op, lhs, rhs, active.*),
            16 => signedCompare(i16, u16, 8, out, op, lhs, rhs, active.*),
            32 => signedCompare(i32, u32, 4, out, op, lhs, rhs, active.*),
            64 => signedCompare(i64, u64, 2, out, op, lhs, rhs, active.*),
            else => out.* = 0,
        },
        else => out.* = 0,
    }
}

pub fn a64_simd_unary(
    out: *u128,
    op: u32,
    elem_bits: u32,
    value: *const u128,
    active: *const u128,
) callconv(.c) void {
    switch (op) {
        op_not => bitwiseUnary(out, op, value, active.*),
        op_neg, op_abs, op_cmeq0, op_cmlt0, op_cmgt0, op_cmge0 => switch (elem_bits) {
            8 => signedUnary(i8, u8, 16, out, op, value, active.*),
            16 => signedUnary(i16, u16, 8, out, op, value, active.*),
            32 => signedUnary(i32, u32, 4, out, op, value, active.*),
            64 => signedUnary(i64, u64, 2, out, op, value, active.*),
            else => out.* = 0,
        },
        else => out.* = 0,
    }
}

pub fn a64_simd_ternary(
    out: *u128,
    op: u32,
    elem_bits: u32,
    a: *const u128,
    b: *const u128,
    c: *const u128,
    active: *const u128,
) callconv(.c) void {
    switch (op) {
        op_bit, op_bsl, op_bif => bitwiseTernary(out, op, a, b, c, active.*),
        op_mla, op_mls => switch (elem_bits) {
            8 => multiplyAccumulate(u8, 16, out, op, a, b, c, active.*),
            16 => multiplyAccumulate(u16, 8, out, op, a, b, c, active.*),
            32 => multiplyAccumulate(u32, 4, out, op, a, b, c, active.*),
            64 => multiplyAccumulate(u64, 2, out, op, a, b, c, active.*),
            else => out.* = 0,
        },
        else => out.* = 0,
    }
}

inline fn bitwiseBinary(out: *u128, op: u32, lhs: *const u128, rhs: *const u128, active: u128) void {
    const V = @Vector(2, u64);
    const a: V = @bitCast(lhs.*);
    const b: V = @bitCast(rhs.*);
    const result: V = switch (op) {
        op_bit_and => a & b,
        op_bic => a & ~b,
        op_orr => a | b,
        op_orn => a | ~b,
        op_eor => a ^ b,
        else => @splat(0),
    };
    store(out, result, active);
}

inline fn bitwiseUnary(out: *u128, op: u32, value: *const u128, active: u128) void {
    const V = @Vector(2, u64);
    const v: V = @bitCast(value.*);
    const result: V = switch (op) {
        op_not => ~v,
        else => @splat(0),
    };
    store(out, result, active);
}

inline fn bitwiseTernary(
    out: *u128,
    op: u32,
    a_value: *const u128,
    b_value: *const u128,
    c_value: *const u128,
    active: u128,
) void {
    const V = @Vector(2, u64);
    const a: V = @bitCast(a_value.*);
    const b: V = @bitCast(b_value.*);
    const c: V = @bitCast(c_value.*);
    const result: V = switch (op) {
        op_bit => (a & ~c) | (b & c),
        op_bsl => (b & a) | (c & ~a),
        op_bif => (a & c) | (b & ~c),
        else => @splat(0),
    };
    store(out, result, active);
}

inline fn unsignedBinary(
    comptime T: type,
    comptime lanes: comptime_int,
    out: *u128,
    op: u32,
    lhs: *const u128,
    rhs: *const u128,
    active: u128,
) void {
    const V = @Vector(lanes, T);
    const BoolV = @Vector(lanes, bool);
    const a: V = @bitCast(lhs.*);
    const b: V = @bitCast(rhs.*);
    const zero: V = @splat(0);
    const ones: V = @splat(~@as(T, 0));
    const pred: BoolV = switch (op) {
        op_cmeq => a == b,
        op_cmtst => (a & b) != zero,
        op_cmhi => a > b,
        op_cmhs => a >= b,
        else => @splat(false),
    };
    const result: V = switch (op) {
        op_add => a +% b,
        op_sub => a -% b,
        op_mul => a *% b,
        op_cmeq, op_cmtst, op_cmhi, op_cmhs => @select(T, pred, ones, zero),
        else => zero,
    };
    store(out, result, active);
}

inline fn signedCompare(
    comptime I: type,
    comptime U: type,
    comptime lanes: comptime_int,
    out: *u128,
    op: u32,
    lhs: *const u128,
    rhs: *const u128,
    active: u128,
) void {
    const SV = @Vector(lanes, I);
    const UV = @Vector(lanes, U);
    const BoolV = @Vector(lanes, bool);
    const a: SV = @bitCast(lhs.*);
    const b: SV = @bitCast(rhs.*);
    const zero: UV = @splat(0);
    const ones: UV = @splat(~@as(U, 0));
    const pred: BoolV = switch (op) {
        op_cmgt => a > b,
        op_cmge => a >= b,
        else => @splat(false),
    };
    store(out, @select(U, pred, ones, zero), active);
}

inline fn signedUnary(
    comptime I: type,
    comptime U: type,
    comptime lanes: comptime_int,
    out: *u128,
    op: u32,
    value: *const u128,
    active: u128,
) void {
    const SV = @Vector(lanes, I);
    const UV = @Vector(lanes, U);
    const x: SV = @bitCast(value.*);
    const ux: UV = @bitCast(value.*);
    const signed_zero: SV = @splat(0);
    const unsigned_zero: UV = @splat(0);
    const unsigned_ones: UV = @splat(~@as(U, 0));
    const negated = signed_zero -% x;
    const signed_result: SV = switch (op) {
        op_neg => negated,
        op_abs => @select(I, x < signed_zero, negated, x),
        else => signed_zero,
    };
    const compare_result: UV = switch (op) {
        op_cmeq0 => @select(U, ux == unsigned_zero, unsigned_ones, unsigned_zero),
        op_cmlt0 => @select(U, x < signed_zero, unsigned_ones, unsigned_zero),
        op_cmgt0 => @select(U, x > signed_zero, unsigned_ones, unsigned_zero),
        op_cmge0 => @select(U, x >= signed_zero, unsigned_ones, unsigned_zero),
        else => @bitCast(signed_result),
    };
    store(out, compare_result, active);
}

inline fn multiplyAccumulate(
    comptime T: type,
    comptime lanes: comptime_int,
    out: *u128,
    op: u32,
    acc_value: *const u128,
    lhs: *const u128,
    rhs: *const u128,
    active: u128,
) void {
    const V = @Vector(lanes, T);
    const acc: V = @bitCast(acc_value.*);
    const a: V = @bitCast(lhs.*);
    const b: V = @bitCast(rhs.*);
    const product = a *% b;
    const result: V = switch (op) {
        op_mla => acc +% product,
        op_mls => acc -% product,
        else => @splat(0),
    };
    store(out, result, active);
}

inline fn store(out: *u128, value: anytype, active: u128) void {
    out.* = @as(u128, @bitCast(value)) & active;
}
