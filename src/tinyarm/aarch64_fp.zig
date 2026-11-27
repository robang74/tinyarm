//! AArch64 floating-point arithmetic under a non-default FPCR: rounding
//! mode (RMode), flush-to-zero (FZ), default NaN (DN) and the alternative
//! half-precision format (AHP).
//!
//! The CPU computes with host floats while FPCR's mode bits are clear (the
//! common case, and what Linux starts every process with). When any is set
//! it calls these instead: exact integer arithmetic on the significands,
//! rounded once in the requested mode, following the Arm pseudocode
//! (FPUnpack, FPRound, FPProcessNaNs, FPAdd, FPMul, FPMulAdd, FPDiv,
//! FPSqrt, FPConvert). Values are passed as raw bits of the format F (f16,
//! f32 or f64) in a u64. The cumulative exception flags (FPSR) are not
//! modelled, as elsewhere in tinyarm.
const std = @import("std");

/// FPCR.AHP, DN, FZ and RMode.
pub const fpcr_mode_mask: u64 = 0x07c0_0000;

pub const Rounding = enum(u2) { nearest, plus, minus, zero };

pub const Env = struct {
    rmode: Rounding,
    fz: bool,
    dn: bool,
    ahp: bool,

    pub fn fromFpcr(fpcr: u64) Env {
        return .{
            .rmode = @enumFromInt((fpcr >> 22) & 3),
            .fz = (fpcr >> 24) & 1 != 0,
            .dn = (fpcr >> 25) & 1 != 0,
            .ahp = (fpcr >> 26) & 1 != 0,
        };
    }

    /// The same environment with another rounding mode (instructions with an
    /// explicit rounding, such as FCVTXN or the FCVT*/FRINT* variants).
    pub fn withRounding(env: Env, rmode: Rounding) Env {
        var copy = env;
        copy.rmode = rmode;
        return copy;
    }
};

/// Whether `fpcr` asks for anything the host arithmetic does not do.
pub inline fn special(fpcr: u64) bool {
    return (fpcr & fpcr_mode_mask) != 0;
}

fn Format(comptime F: type) type {
    return struct {
        const bits = @bitSizeOf(F);
        const mant = std.math.floatMantissaBits(F);
        const exp_bits = std.math.floatExponentBits(F);
        const bias: i32 = (1 << (exp_bits - 1)) - 1;
        const exp_max: u64 = (1 << exp_bits) - 1;
        const mask: u64 = if (bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << bits) - 1;
        const sign: u64 = @as(u64, 1) << (bits - 1);
        const quiet: u64 = @as(u64, 1) << (mant - 1);
        const frac_mask: u64 = (@as(u64, 1) << mant) - 1;
        /// FZ flushes single and double precision only (half precision has
        /// FZ16, which ARMv8.0 does not have).
        const flushable = bits != 16;
    };
}

pub fn isNaN(comptime F: type, bits: u64) bool {
    const f = Format(F);
    return ((bits >> f.mant) & f.exp_max) == f.exp_max and (bits & f.frac_mask) != 0;
}

fn isInf(comptime F: type, bits: u64) bool {
    const f = Format(F);
    return (bits & ~f.sign & f.mask) == (f.exp_max << f.mant);
}

fn isZero(comptime F: type, bits: u64) bool {
    const f = Format(F);
    return (bits & ~f.sign & f.mask) == 0;
}

fn negative(comptime F: type, bits: u64) bool {
    return (bits & Format(F).sign) != 0;
}

pub fn defaultNaN(comptime F: type) u64 {
    const f = Format(F);
    return (f.exp_max << f.mant) | f.quiet;
}

fn zero(comptime F: type, neg: bool) u64 {
    return if (neg) Format(F).sign else 0;
}

fn infinity(comptime F: type, neg: bool) u64 {
    const f = Format(F);
    return zero(F, neg) | (f.exp_max << f.mant);
}

fn maxNormal(comptime F: type, neg: bool) u64 {
    const f = Format(F);
    return zero(F, neg) | ((f.exp_max - 1) << f.mant) | f.frac_mask;
}

/// FPUnpack's flush: with FZ a denormal operand is a zero of the same sign.
pub fn flushInput(comptime F: type, env: Env, bits: u64) u64 {
    const f = Format(F);
    if (!f.flushable or !env.fz) return bits & f.mask;
    if (((bits >> f.mant) & f.exp_max) == 0) return bits & f.sign;
    return bits & f.mask;
}

/// FPProcessNaNs: the first signalling NaN, else the first quiet NaN,
/// quietened, or the default NaN with DN; null when no operand is a NaN.
pub fn processNaNs(comptime F: type, env: Env, operands: []const u64) ?u64 {
    const f = Format(F);
    for (operands) |operand| {
        const value = operand & f.mask;
        if (isNaN(F, value) and (value & f.quiet) == 0) return if (env.dn) defaultNaN(F) else value | f.quiet;
    }
    for (operands) |operand| {
        const value = operand & f.mask;
        if (isNaN(F, value)) return if (env.dn) defaultNaN(F) else value;
    }
    return null;
}

/// A NaN result of an operation that resolved its operands' NaNs itself
/// (min/max, pairwise and the like): the default NaN with DN.
pub fn nanResult(comptime F: type, env: Env, bits: u64) u64 {
    return if (env.dn and isNaN(F, bits)) defaultNaN(F) else bits;
}

/// A finite non-zero value: (-1)^neg * sig * 2^exp.
const Finite = struct { neg: bool, sig: u64, exp: i32 };

fn unpackFinite(comptime F: type, bits: u64) Finite {
    const f = Format(F);
    const biased: i32 = @intCast((bits >> f.mant) & f.exp_max);
    const frac = bits & f.frac_mask;
    const sig = if (biased == 0) frac else frac | (@as(u64, 1) << f.mant);
    return .{ .neg = negative(F, bits), .sig = sig, .exp = @as(i32, @max(biased, 1)) - f.bias - f.mant };
}

fn bitLen(value: u256) i32 {
    return 256 - @as(i32, @clz(value));
}

/// value * 2^shift, folding bits shifted out into bit 0 (sticky).
fn alignSticky(value: u256, shift: i32) u256 {
    if (shift >= 0) return value << @intCast(shift);
    if (shift <= -256) return @intFromBool(value != 0);
    const right: u8 = @intCast(-shift);
    const lost = value & ((@as(u256, 1) << right) - 1);
    return (value >> right) | @intFromBool(lost != 0);
}

fn roundsUp(mode: Rounding, neg: bool, q: u256, rem_cmp_half: std.math.Order, inexact: bool) bool {
    return switch (mode) {
        .nearest => rem_cmp_half == .gt or (rem_cmp_half == .eq and q & 1 == 1),
        .plus => inexact and !neg,
        .minus => inexact and neg,
        .zero => false,
    };
}

fn overflowsToInfinity(mode: Rounding, neg: bool) bool {
    return switch (mode) {
        .nearest => true,
        .plus => !neg,
        .minus => neg,
        .zero => false,
    };
}

/// FPRound: (-1)^neg * mag * 2^exp (mag != 0) rounded to F with env.
pub fn round(comptime F: type, env: Env, neg: bool, mag: u256, exp: i32) u64 {
    return roundTo(F, env, neg, mag, exp, false);
}

/// FPRound into half precision with FPCR.AHP: no infinities or NaNs, so
/// exponent 31 holds normal numbers and overflow saturates.
fn roundTo(comptime F: type, env: Env, neg: bool, mag: u256, exp: i32, alternative_half: bool) u64 {
    const f = Format(F);
    const len = bitLen(mag);
    var lead = exp + len - 1;
    const emin = 1 - f.bias;
    if (f.flushable and env.fz and lead < emin) return zero(F, neg);
    const normal = lead >= emin;
    // Bits of `mag` below the result's last significand bit.
    const shift: i32 = if (normal) len - (f.mant + 1) else (emin - f.mant) - exp;
    var q: u256 = 0;
    if (shift <= 0) {
        q = mag << @intCast(-shift);
    } else if (shift > len) {
        // Below half the smallest denormal: only a directed rounding away
        // from zero gives a non-zero result.
        q = if (roundsUp(env.rmode, neg, 0, .lt, true)) 1 else 0;
    } else {
        const s: u9 = @intCast(shift);
        q = if (s >= 256) 0 else mag >> @intCast(s);
        const rem = if (s >= 256) mag else mag & ((@as(u256, 1) << @intCast(s)) - 1);
        const half = @as(u256, 1) << @intCast(s - 1);
        if (roundsUp(env.rmode, neg, q, std.math.order(rem, half), rem != 0)) q += 1;
    }
    var result: u64 = undefined;
    if (normal) {
        if (q == @as(u256, 1) << (f.mant + 1)) {
            q >>= 1;
            lead += 1;
        }
        const biased = lead + f.bias;
        const max_biased: i32 = if (alternative_half) @intCast(f.exp_max) else @intCast(f.exp_max - 1);
        if (biased > max_biased) {
            if (alternative_half) return zero(F, neg) | f.mask >> 1;
            return if (overflowsToInfinity(env.rmode, neg)) infinity(F, neg) else maxNormal(F, neg);
        }
        result = (@as(u64, @intCast(biased)) << f.mant) | @as(u64, @intCast(q & f.frac_mask));
    } else {
        if (q == 0) return zero(F, neg);
        // Up to 2^mant, which is the smallest normal's encoding.
        result = @intCast(q);
    }
    return zero(F, neg) | result;
}

/// Exact sum of two signed terms, rounded; `exp_adjust` scales the exact
/// result by 2^exp_adjust before rounding (FRSQRTS halves it).
fn roundSum(comptime F: type, env: Env, a_neg: bool, a_sig: u256, a_exp: i32, b_neg: bool, b_sig: u256, b_exp: i32, exp_adjust: i32) u64 {
    const window = 200;
    const top = @max(a_exp + bitLen(a_sig), b_exp + bitLen(b_sig));
    const base = top - window;
    const a = alignSticky(a_sig, a_exp - base);
    const b = alignSticky(b_sig, b_exp - base);
    if (a_neg == b_neg) return round(F, env, a_neg, a + b, base + exp_adjust);
    if (a == b) return zero(F, env.rmode == .minus);
    if (a > b) return round(F, env, a_neg, a - b, base + exp_adjust);
    return round(F, env, b_neg, b - a, base + exp_adjust);
}

pub fn add(comptime F: type, env: Env, lhs_bits: u64, rhs_bits: u64) u64 {
    const a = flushInput(F, env, lhs_bits);
    const b = flushInput(F, env, rhs_bits);
    if (processNaNs(F, env, &.{ a, b })) |nan| return nan;
    const a_inf = isInf(F, a);
    const b_inf = isInf(F, b);
    if (a_inf and b_inf and negative(F, a) != negative(F, b)) return defaultNaN(F);
    if (a_inf) return a;
    if (b_inf) return b;
    const a_zero = isZero(F, a);
    const b_zero = isZero(F, b);
    if (a_zero and b_zero) {
        const neg = if (negative(F, a) == negative(F, b)) negative(F, a) else env.rmode == .minus;
        return zero(F, neg);
    }
    if (a_zero) return b;
    if (b_zero) return a;
    const x = unpackFinite(F, a);
    const y = unpackFinite(F, b);
    return roundSum(F, env, x.neg, x.sig, x.exp, y.neg, y.sig, y.exp, 0);
}

pub fn sub(comptime F: type, env: Env, lhs_bits: u64, rhs_bits: u64) u64 {
    // FPSub(a, b) is FPAdd(a, -b) except for which NaN is returned, and NaN
    // operands are resolved before the negation here.
    const a = flushInput(F, env, lhs_bits);
    const b = flushInput(F, env, rhs_bits);
    if (processNaNs(F, env, &.{ a, b })) |nan| return nan;
    return add(F, env, a, b ^ Format(F).sign);
}

/// FPMul; `mulx` gives +-2 for infinity times zero (FMULX).
pub fn mul(comptime F: type, env: Env, lhs_bits: u64, rhs_bits: u64, mulx: bool) u64 {
    const a = flushInput(F, env, lhs_bits);
    const b = flushInput(F, env, rhs_bits);
    if (processNaNs(F, env, &.{ a, b })) |nan| return nan;
    const neg = negative(F, a) != negative(F, b);
    const a_inf = isInf(F, a);
    const b_inf = isInf(F, b);
    const a_zero = isZero(F, a);
    const b_zero = isZero(F, b);
    if ((a_inf and b_zero) or (a_zero and b_inf)) {
        return if (mulx) zero(F, neg) | (@as(u64, @intCast(Format(F).bias + 1)) << Format(F).mant) else defaultNaN(F);
    }
    if (a_inf or b_inf) return infinity(F, neg);
    if (a_zero or b_zero) return zero(F, neg);
    const x = unpackFinite(F, a);
    const y = unpackFinite(F, b);
    return round(F, env, neg, @as(u256, x.sig) * y.sig, x.exp + y.exp);
}

pub fn div(comptime F: type, env: Env, lhs_bits: u64, rhs_bits: u64) u64 {
    const a = flushInput(F, env, lhs_bits);
    const b = flushInput(F, env, rhs_bits);
    if (processNaNs(F, env, &.{ a, b })) |nan| return nan;
    const neg = negative(F, a) != negative(F, b);
    const a_inf = isInf(F, a);
    const b_inf = isInf(F, b);
    const a_zero = isZero(F, a);
    const b_zero = isZero(F, b);
    if ((a_inf and b_inf) or (a_zero and b_zero)) return defaultNaN(F);
    if (a_inf or b_zero) return infinity(F, neg);
    if (a_zero or b_inf) return zero(F, neg);
    const x = unpackFinite(F, a);
    const y = unpackFinite(F, b);
    // A quotient of at least mant + 4 bits, then the remainder as sticky.
    const k: i32 = Format(F).mant + 6 + bitLen(y.sig) - bitLen(x.sig) + 1;
    const num = @as(u256, x.sig) << @intCast(k);
    const quotient = num / y.sig;
    const sticky = @intFromBool(num % y.sig != 0);
    return round(F, env, neg, (quotient << 1) | sticky, x.exp - y.exp - k - 1);
}

fn isqrt(value: u256) u256 {
    if (value == 0) return 0;
    var x: u256 = @as(u256, 1) << @intCast(@divFloor(bitLen(value) + 1, 2));
    while (true) {
        const y = (x + value / x) >> 1;
        if (y >= x) return x;
        x = y;
    }
}

pub fn sqrt(comptime F: type, env: Env, bits: u64) u64 {
    const a = flushInput(F, env, bits);
    if (processNaNs(F, env, &.{a})) |nan| return nan;
    if (isZero(F, a)) return a;
    if (negative(F, a)) return defaultNaN(F);
    if (isInf(F, a)) return a;
    const x = unpackFinite(F, a);
    // An even exponent and a radicand of 2 * (mant + 4) bits or more.
    var shift: i32 = 2 * (Format(F).mant + 4) - bitLen(x.sig);
    if (shift < 0) shift = 0;
    if (@mod(x.exp - shift, 2) != 0) shift += 1;
    const radicand = @as(u256, x.sig) << @intCast(shift);
    const root = isqrt(radicand);
    const sticky = @intFromBool(root * root != radicand);
    return round(F, env, false, (root << 1) | sticky, @divExact(x.exp - shift, 2) - 1);
}

/// FPMulAdd: addend + op1 * op2 rounded once, scaled by 2^exp_adjust.
/// A quiet NaN addend with infinity times zero gives the default NaN.
pub fn mulAdd(comptime F: type, env: Env, addend_bits: u64, op1_bits: u64, op2_bits: u64, exp_adjust: i32) u64 {
    const c = flushInput(F, env, addend_bits);
    const a = flushInput(F, env, op1_bits);
    const b = flushInput(F, env, op2_bits);
    const inf_times_zero = (isInf(F, a) and isZero(F, b)) or (isZero(F, a) and isInf(F, b));
    if (processNaNs(F, env, &.{ c, a, b })) |nan| {
        if (isNaN(F, c) and (c & Format(F).quiet) != 0 and inf_times_zero) return defaultNaN(F);
        return nan;
    }
    if (inf_times_zero) return defaultNaN(F);
    const product_neg = negative(F, a) != negative(F, b);
    const product_inf = isInf(F, a) or isInf(F, b);
    const addend_inf = isInf(F, c);
    if (product_inf and addend_inf and product_neg != negative(F, c)) return defaultNaN(F);
    if (addend_inf) return c;
    if (product_inf) return infinity(F, product_neg);
    const product_zero = isZero(F, a) or isZero(F, b);
    const addend_zero = isZero(F, c);
    if (product_zero and addend_zero) {
        const neg = if (product_neg == negative(F, c)) product_neg else env.rmode == .minus;
        return zero(F, neg);
    }
    if (product_zero) {
        const z = unpackFinite(F, c);
        return round(F, env, z.neg, z.sig, z.exp + exp_adjust);
    }
    const x = unpackFinite(F, a);
    const y = unpackFinite(F, b);
    const product = @as(u256, x.sig) * y.sig;
    if (addend_zero) return round(F, env, product_neg, product, x.exp + y.exp + exp_adjust);
    const z = unpackFinite(F, c);
    return roundSum(F, env, product_neg, product, x.exp + y.exp, z.neg, z.sig, z.exp, exp_adjust);
}

/// FPRecipStepFused (FRECPS): 2 - op1 * op2.
pub fn recipStep(comptime F: type, env: Env, op1_bits: u64, op2_bits: u64) u64 {
    const a = flushInput(F, env, op1_bits ^ Format(F).sign);
    const b = flushInput(F, env, op2_bits);
    if (processNaNs(F, env, &.{ a, b })) |nan| return nan;
    if ((isInf(F, a) and isZero(F, b)) or (isZero(F, a) and isInf(F, b))) return two(F);
    return mulAdd(F, env, two(F), a, b, 0);
}

/// FPRSqrtStepFused (FRSQRTS): (3 - op1 * op2) / 2.
pub fn rsqrtStep(comptime F: type, env: Env, op1_bits: u64, op2_bits: u64) u64 {
    const a = flushInput(F, env, op1_bits ^ Format(F).sign);
    const b = flushInput(F, env, op2_bits);
    if (processNaNs(F, env, &.{ a, b })) |nan| return nan;
    if ((isInf(F, a) and isZero(F, b)) or (isZero(F, a) and isInf(F, b))) {
        return (@as(u64, @intCast(Format(F).bias)) << Format(F).mant) | (@as(u64, 1) << (Format(F).mant - 1)); // 1.5
    }
    const three = (@as(u64, @intCast(Format(F).bias + 1)) << Format(F).mant) | (@as(u64, 1) << (Format(F).mant - 1));
    return mulAdd(F, env, three, a, b, -1);
}

fn two(comptime F: type) u64 {
    return @as(u64, @intCast(Format(F).bias + 1)) << Format(F).mant;
}

/// FPConvert between formats with env's rounding; AHP applies to half
/// precision on either side.
pub fn convert(comptime Src: type, comptime Dst: type, env: Env, bits: u64) u64 {
    const s = Format(Src);
    const d = Format(Dst);
    const half_alt_src = Src == f16 and env.ahp;
    const half_alt_dst = Dst == f16 and env.ahp;
    const a = flushInput(Src, env, bits);
    const neg = negative(Src, a);
    if (!half_alt_src and isNaN(Src, a)) {
        if (half_alt_dst) return zero(Dst, neg);
        if (env.dn) return defaultNaN(Dst);
        const frac = a & s.frac_mask;
        const dst_frac = if (d.mant >= s.mant) frac << (d.mant - s.mant) else frac >> (s.mant - d.mant);
        return zero(Dst, neg) | (d.exp_max << d.mant) | dst_frac | d.quiet;
    }
    if (!half_alt_src and isInf(Src, a)) return if (half_alt_dst) zero(Dst, neg) | (d.mask >> 1) else infinity(Dst, neg);
    if (isZero(Src, a)) return zero(Dst, neg);
    const x = if (half_alt_src) blk: {
        // Exponent 31 is a normal exponent in the alternative format.
        const biased: i32 = @intCast((a >> s.mant) & s.exp_max);
        const frac = a & s.frac_mask;
        const sig = if (biased == 0) frac else frac | (@as(u64, 1) << s.mant);
        break :blk Finite{ .neg = neg, .sig = sig, .exp = @as(i32, @max(biased, 1)) - s.bias - s.mant };
    } else unpackFinite(Src, a);
    return roundTo(Dst, env, x.neg, x.sig, x.exp, half_alt_dst);
}

/// FCVTXN: double to single rounded to odd (inexact results get the lowest
/// bit set), after FZ and with DN.
pub fn convertRoundOdd(env: Env, bits: u64) u32 {
    const a = flushInput(f64, env, bits);
    if (isNaN(f64, a) or isInf(f64, a) or isZero(f64, a)) return @intCast(convert(f64, f32, env, a));
    const x = unpackFinite(f64, a);
    const truncated = round(f32, env.withRounding(.zero), x.neg, x.sig, x.exp);
    // Inexact when converting back gives another value; then the lowest bit
    // is set, which turns a zero into the smallest denormal.
    // A result flushed to zero by FZ stays zero.
    if (env.fz and isZero(f32, truncated)) return @intCast(truncated);
    const back = convert(f32, f64, Env.fromFpcr(0), truncated);
    return @intCast(truncated | @intFromBool(back != a));
}

/// value / 2^fbits rounded to F (SCVTF/UCVTF).
pub fn fromInt(comptime F: type, env: Env, value: i128, fbits: u7) u64 {
    if (value == 0) return 0;
    const neg = value < 0;
    const mag: u256 = @intCast(@abs(value));
    return round(F, env, neg, mag, -@as(i32, fbits));
}

pub fn fromUnsigned(comptime F: type, env: Env, value: u128, fbits: u7) u64 {
    if (value == 0) return 0;
    return round(F, env, false, value, -@as(i32, fbits));
}

/// FPRoundIntN (FEAT_FRINTTS: FRINT32Z/X, FRINT64Z/X): round `bits` to an
/// integral floating-point value that fits in a signed `intsize`-bit integer
/// (32 or 64), using FPCR.RMode when `exact_rmode` is true or round-toward-zero
/// otherwise. NaN, infinity, and out-of-range results return -2^(intsize-1).
pub fn roundIntN(comptime F: type, env: Env, bits: u64, comptime intsize: u7, exact_rmode: bool) u64 {
    const f = Format(F);
    const overflow_exp: u64 = @intCast((f.bias - 1) + intsize);
    const overflow_result: u64 = f.sign | (overflow_exp << f.mant);
    const a = flushInput(F, env, bits);
    if (isNaN(F, a) or isInf(F, a)) return overflow_result;
    if (isZero(F, a)) return zero(F, negative(F, a));

    const x = unpackFinite(F, a);
    const msb_exp = x.exp + bitLen(x.sig) - 1;
    if (msb_exp >= intsize) return overflow_result;

    const int_val: i128 = if (x.exp >= 0) blk: {
        const mag = @as(i128, x.sig) << @intCast(x.exp);
        break :blk if (x.neg) -mag else mag;
    } else blk: {
        const shift: i32 = -x.exp;
        const mag_int: u128 = if (shift >= 128) 0 else @as(u128, x.sig) >> @intCast(shift);
        const rem_info: struct { inexact: bool, order: std.math.Order } = if (shift >= 128)
            .{ .inexact = true, .order = .lt }
        else r: {
            const s: u7 = @intCast(shift);
            const rem = @as(u128, x.sig) & ((@as(u128, 1) << s) - 1);
            const half = @as(u128, 1) << (s - 1);
            break :r .{ .inexact = rem != 0, .order = std.math.order(rem, half) };
        };
        const mode: Rounding = if (exact_rmode) env.rmode else .zero;
        const rounded_mag = mag_int + @intFromBool(roundsUp(mode, x.neg, mag_int, rem_info.order, rem_info.inexact));
        break :blk if (x.neg) -@as(i128, @intCast(rounded_mag)) else @as(i128, @intCast(rounded_mag));
    };

    const min_val = -(@as(i128, 1) << (intsize - 1));
    const max_val = (@as(i128, 1) << (intsize - 1)) - 1;
    if (int_val < min_val or int_val > max_val) return overflow_result;
    if (int_val == 0) return zero(F, x.neg);
    return round(F, env.withRounding(.zero), x.neg, @intCast(@abs(int_val)), 0);
}

test "directed rounding of products and sums" {
    const rz = Env.fromFpcr(3 << 22);
    const rp = Env.fromFpcr(1 << 22);
    const rm = Env.fromFpcr(2 << 22);
    const third: u64 = @bitCast(@as(f64, 1.0 / 3.0));
    const three: u64 = @bitCast(@as(f64, 3.0));
    // 1/3 * 3 is just below 1 exactly: RZ and RM keep it, RP rounds to 1.
    try std.testing.expectEqual(@as(u64, 0x3fef_ffff_ffff_ffff), mul(f64, rz, third, three, false));
    try std.testing.expectEqual(@as(u64, 0x3ff0_0000_0000_0000), mul(f64, rp, third, three, false));
    // Overflow: RZ gives the largest normal, RM gives -inf for negatives.
    const max: u64 = 0x7fef_ffff_ffff_ffff;
    try std.testing.expectEqual(max, add(f64, rz, max, max));
    try std.testing.expectEqual(@as(u64, 0xfff0_0000_0000_0000), add(f64, rm, max | (1 << 63), max | (1 << 63)));
    // x - x is -0 under RM.
    try std.testing.expectEqual(@as(u64, 1 << 63), sub(f64, rm, three, three));
}

test "flush to zero and default NaN" {
    const fz_dn = Env.fromFpcr((1 << 24) | (1 << 25));
    const denormal: u64 = 0x0000_0001; // f32
    try std.testing.expectEqual(@as(u64, 0), add(f32, fz_dn, denormal, denormal));
    try std.testing.expectEqual(@as(u64, 0x7fc0_0000), add(f32, fz_dn, 0x7f80_0001, 0x3f80_0000));
    // Results below the smallest normal flush too.
    try std.testing.expectEqual(@as(u64, 0), mul(f32, fz_dn, 0x0080_0000, 0x3f00_0000, false));
}

test "alternative half precision" {
    const ahp = Env.fromFpcr(1 << 26);
    // 65536.0 fits (exponent 31 is normal); infinity saturates.
    try std.testing.expectEqual(@as(u64, 0x7c00), convert(f32, f16, ahp, @as(u32, @bitCast(@as(f32, 65536.0)))));
    try std.testing.expectEqual(@as(u64, 0x7fff), convert(f32, f16, ahp, 0x7f80_0000));
    try std.testing.expectEqual(@as(u64, 0x4780_0000), convert(f16, f32, ahp, 0x7c00));
}

test "round to odd" {
    const rz = Env.fromFpcr(3 << 22);
    // A double far below the single denormals: inexact zero becomes 0x1.
    try std.testing.expectEqual(@as(u32, 1), convertRoundOdd(rz, 0x0000_0000_0000_0001));
    try std.testing.expectEqual(@as(u32, 0x3f80_0000), convertRoundOdd(rz, @bitCast(@as(f64, 1.0))));
}

test "exact division and square root" {
    const rz = Env.fromFpcr(3 << 22);
    const one: u64 = @bitCast(@as(f64, 1.0));
    const three: u64 = @bitCast(@as(f64, 3.0));
    try std.testing.expectEqual(@as(u64, 0x3fd5_5555_5555_5555), div(f64, rz, one, three));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.4142135623730949))), sqrt(f64, rz, @bitCast(@as(f64, 2.0))));
}

test "roundIntN (FRINT32/FRINT64) boundaries, NaN, Inf, and signed zero" {
    const rn = Env.fromFpcr(0);
    const rp = Env.fromFpcr(1 << 22);
    // NaN / Inf -> -2^(intsize-1)
    try std.testing.expectEqual(@as(u64, 0xcf00_0000), roundIntN(f32, rn, 0x7fc0_0001, 32, false));
    try std.testing.expectEqual(@as(u64, 0xdf00_0000), roundIntN(f32, rn, 0x7f80_0000, 64, true));
    try std.testing.expectEqual(@as(u64, 0xc1e0_0000_0000_0000), roundIntN(f64, rn, 0xfff0_0000_0000_0000, 32, false));
    try std.testing.expectEqual(@as(u64, 0xc3e0_0000_0000_0000), roundIntN(f64, rn, 0x7ff8_0000_0000_0000, 64, true));
    // -0.0 and -0.4 -> -0.0
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), roundIntN(f64, rn, @bitCast(@as(f64, -0.0)), 32, true));
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), roundIntN(f64, rn, @bitCast(@as(f64, -0.4)), 32, true));
    // 2^31 - 0.5 overflows under FRINT32X(RN) -> -2^31, fits under FRINT32Z -> 2^31 - 1
    const edge_hi: u64 = @bitCast(@as(f64, 2147483647.5));
    try std.testing.expectEqual(@as(u64, 0xc1e0_0000_0000_0000), roundIntN(f64, rn, edge_hi, 32, true));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 2147483647.0))), roundIntN(f64, rn, edge_hi, 32, false));
    // -2^31 - 0.5 fits under FRINT32X(RN) (ties to even -> -2^31) and FRINT32Z (-2^31)
    const edge_lo: u64 = @bitCast(@as(f64, -2147483648.5));
    try std.testing.expectEqual(@as(u64, 0xc1e0_0000_0000_0000), roundIntN(f64, rn, edge_lo, 32, true));
    // +1.2 under RP -> +2.0 (X), +1.0 (Z)
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 2.0))), roundIntN(f64, rp, @bitCast(@as(f64, 1.2)), 64, true));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.0))), roundIntN(f64, rp, @bitCast(@as(f64, 1.2)), 64, false));
}
