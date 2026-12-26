//! AArch64 Scalar FP & AdvSIMD (`v128` + `relaxed_fma`) emitter for Wasm32.
//!
//! Covers the hottest floating-point and vector instructions found in Linux
//! glibc/musl, V8/Node.js, Python, compilers, and Geekbench 6:
//! - Scalar FP (zero GPR cross-domain transfers, compile-time FPCR specialization,
//!   single output NaN check): FMOV (GPR<->FP, reg, imm), FABS, FNEG, FADD, FSUB,
//!   FMUL, FDIV, FSQRT, FMADD/FMSUB/FNMADD/FNMSUB (relaxed FMA), FCMP/FCMPE,
//!   FCSEL, SCVTF/UCVTF, FCVTZS/FCVTZU, FCVT, FRINT*.
//! - AdvSIMD Vector FP (`v128` + `relaxed_fma`): FADD, FSUB, FMUL, FDIV, FSQRT,
//!   FABS, FNEG, FMLA/FMLS (vector & by-element), FMUL (by-element), FMIN/FMAX,
//!   FMINNM/FMAXNM, FCMEQ/FCMGT/FCMGE (reg & #0), FCMLT/FCMLE (#0), FADDP,
//!   SCVTF/UCVTF, FCVTZS/FCVTZU, FMOV (vector imm).
//! - AdvSIMD Vector Integer (`v128`): MOVI/MVNI/ORR/BIC (imm), AND/BIC/ORR/ORN/
//!   EOR/BSL/BIT/BIF, ADD/SUB/MUL/MLA/MLS (vector & by-element), SHL/USHR/SSHR/
//!   USHLL/SSHLL/SHRN/XTN, CMEQ/CMGT/CMGE/CMHI/CMHS/CMTST (+ #0 compares),
//!   SMAX/SMIN/UMAX/UMIN, ABS/NEG/NOT/CNT/REV64/REV32/REV16, EXT, ZIP1/2, UZP1/2,
//!   TRN1/2, DUP/INS/UMOV/SMOV (B/H/S/D), TBL (1-reg), SMULL/UMULL/SMLAL/UMLAL/
//!   SMLSL/UMLSL/SADDL/UADDL/SSUBL/USUBL/SADDW/UADDW/SSUBW/USUBW, ADDP (vec &
//!   scalar 2D), SADDLP/UADDLP/SADALP/UADALP, ADDV/SMAXV/UMAXV/SMINV/UMINV.
//!
//! Bit-exactness guarantee: arithmetic FP instructions require compile-time
//! `ctx.fpcr_zero` (`FPCR == 0`) and fall back to exact `helperStepOne` on any
//! NaN output so ARM64 NaN payload propagation and FPSR flags stay 100% exact.
const std = @import("std");
const W = @import("wasm_emit.zig");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const compiler = @import("compiler.zig");
const EmitCtx = compiler.EmitCtx;

const off_cpu_vregs: u32 = @offsetOf(aarch64_cpu.Cpu, "vregs");

/// Decode AArch64 8-bit FP immediate (`FMOV Sd/Dd, #imm8`) to IEEE754 f64/f32 bits.
fn decodeFpImm8(imm8: u8, is_double: bool) u64 {
    const sign: u64 = (@as(u64, imm8) >> 7) & 1;
    const exp_b: u64 = (@as(u64, imm8) >> 6) & 1;
    const exp_low: u64 = (@as(u64, imm8) >> 4) & 3;
    const frac: u64 = @as(u64, imm8) & 0xf;
    if (is_double) {
        const rep: u64 = if (exp_b != 0) 0xff else 0x00;
        const exp: u64 = ((exp_b ^ 1) << 10) | (rep << 2) | exp_low;
        return (sign << 63) | (exp << 52) | (frac << 48);
    } else {
        const rep: u64 = if (exp_b != 0) 0x1f else 0x00;
        const exp: u64 = ((exp_b ^ 1) << 7) | (rep << 2) | exp_low;
        return (sign << 31) | (exp << 23) | (frac << 19);
    }
}

/// Extract scalar f32 from V[vn] lane 0 (stays in FP/SIMD domain!).
inline fn getS(ctx: *EmitCtx, vn: u5) void {
    ctx.getS(vn);
}

/// Extract scalar f64 from V[vn] lane 0 (stays in FP/SIMD domain!).
inline fn getD(ctx: *EmitCtx, vn: u5) void {
    ctx.getD(vn);
}

/// Store scalar f32 from `f32_local` into V[vd] lane 0, zeroing bits 32..127 (zero GPR transfer!).
inline fn setSFromLocal(ctx: *EmitCtx, vd: u5, f32_local: u32) void {
    ctx.buf.localGet(f32_local);
    ctx.setS(vd);
}

/// Store scalar f64 from `f64_local` into V[vd] lane 0, zeroing bits 64..127 (zero GPR transfer!).
inline fn setDFromLocal(ctx: *EmitCtx, vd: u5, f64_local: u32) void {
    ctx.buf.localGet(f64_local);
    ctx.setD(vd);
}

/// Zero upper 64 bits of v128 on stack when `!q`.
inline fn clearUpperIfNotQ(b: *W.Buf, q: bool) void {
    if (!q) {
        b.i64Const(0);
        b.i64x2ReplaceLane(1);
    }
}

/// Branchless flush-to-zero of subnormal f32x4 / f64x2 lanes on top of Wasm stack.
/// Preserves ±0.0, all normals, ±Inf, and NaNs; flushes subnormals to ±0.0 (same sign).
inline fn emitFlushSubnormalVec(b: *W.Buf, tmp_loc: u32, is_f64: bool) void {
    b.localTee(tmp_loc);
    b.localGet(tmp_loc);
    if (is_f64) {
        b.v128Const(0x7ff0_0000_0000_0000, 0x7ff0_0000_0000_0000);
        b.simdOp(0x4e); // v128.and (exp bits)
        b.v128Const(0, 0);
        b.simdOp(0xd7); // i64x2.ne (all-1s if exp != 0, 0 if subnormal/zero)
        b.v128Const(0x8000_0000_0000_0000, 0x8000_0000_0000_0000);
    } else {
        b.v128Const(0x7f80_0000_7f80_0000, 0x7f80_0000_7f80_0000);
        b.simdOp(0x4e); // v128.and (exp bits)
        b.v128Const(0, 0);
        b.simdOp(0x38); // i32x4.ne (all-1s if exp != 0, 0 if subnormal/zero)
        b.v128Const(0x8000_0000_8000_0000, 0x8000_0000_8000_0000);
    }
    b.simdOp(0x50); // v128.or (all-1s if normal/inf/nan, sign_bit if subnormal/zero)
    b.simdOp(0x4e); // v128.and
}

/// Push V[vn] with input subnormal flushing when `ctx.fpcr_fz` is active.
inline fn getVFp(ctx: *EmitCtx, vn: u5, is_f64: bool) void {
    ctx.getV(vn);
    if (ctx.fpcr_fz) emitFlushSubnormalVec(&ctx.buf, ctx.v_tmp1, is_f64);
}

/// Push a vector whose lane 0 is that of V[vn], flushing it when `ctx.fpcr_fz` is active.
inline fn getLane0Fp(ctx: *EmitCtx, vn: u5, is_f64: bool) void {
    ctx.getLane0(vn, is_f64);
    if (ctx.fpcr_fz) emitFlushSubnormalVec(&ctx.buf, ctx.v_tmp1, is_f64);
}

/// Extract scalar f32 from V[vn] lane 0, flushing subnormals when `ctx.fpcr_fz` is active.
inline fn getSFp(ctx: *EmitCtx, vn: u5) void {
    getSFpIn(ctx, vn, EmitCtx.l_t32_0);
}

fn getSFpIn(ctx: *EmitCtx, vn: u5, tmp: u32) void {
    const b = &ctx.buf;
    getS(ctx, vn);
    if (!ctx.fpcr_fz) return;
    b.i32ReinterpretF32();
    b.localTee(tmp);
    b.i32Const(0);
    b.localGet(tmp);
    b.u32Const(0x7f80_0000);
    b.i32And();
    b.i32Const(0);
    b.i32Ne();
    b.i32Sub();
    b.u32Const(0x8000_0000);
    b.i32Or();
    b.i32And();
    b.f32ReinterpretI32();
}

/// Extract scalar f64 from V[vn] lane 0, flushing subnormals when `ctx.fpcr_fz` is active.
inline fn getDFp(ctx: *EmitCtx, vn: u5) void {
    getDFpIn(ctx, vn, EmitCtx.l_t64_0);
}

fn getDFpIn(ctx: *EmitCtx, vn: u5, tmp: u32) void {
    const b = &ctx.buf;
    getD(ctx, vn);
    if (!ctx.fpcr_fz) return;
    b.i64ReinterpretF64();
    b.localTee(tmp);
    b.i64Const(0);
    b.localGet(tmp);
    b.u64Const(0x7ff0_0000_0000_0000);
    b.i64And();
    b.i64Const(0);
    b.i64Ne();
    b.i64ExtendI32U();
    b.i64Sub();
    b.u64Const(0x8000_0000_0000_0000);
    b.i64Or();
    b.i64And();
    b.f64ReinterpretI64();
}

/// Commit computed scalar f32 on top of stack to V[vd], handling NaN & FPCR.FZ output flushing!
fn commitScalarF32(ctx: *EmitCtx, pc: u64, insn: u32, vd: u5) void {
    const b = &ctx.buf;
    const saved_fl = ctx.saveFlags();
    if (!ctx.fpcr_fz) {
        b.localTee(ctx.f32_loc0);
        b.localGet(ctx.f32_loc0);
        b.f32Eq();
    } else {
        b.i32ReinterpretF32();
        b.localTee(EmitCtx.l_t32_0);
        b.i32Const(0);
        b.localGet(EmitCtx.l_t32_0);
        b.u32Const(0x7f80_0000);
        b.i32And();
        b.i32Const(0);
        b.i32Ne();
        b.i32Sub();
        b.u32Const(0x8000_0000);
        b.i32Or();
        b.i32And();
        b.localTee(EmitCtx.l_t32_0);
        b.f32ReinterpretI32();
        b.localTee(ctx.f32_loc0);
        b.localGet(ctx.f32_loc0);
        b.f32Eq();
        b.localGet(EmitCtx.l_t32_0);
        b.u32Const(0x7fff_ffff);
        b.i32And();
        b.u32Const(0x0080_0000);
        b.i32Ne();
        b.i32And();
    }
    _ = insn;
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitStepOneExit(pc);
    b.end();
    ctx.restoreFlags(saved_fl);
    setSFromLocal(ctx, vd, ctx.f32_loc0);
}

/// Commit computed scalar f64 on top of stack to V[vd], handling NaN & FPCR.FZ output flushing!
fn commitScalarF64(ctx: *EmitCtx, pc: u64, insn: u32, vd: u5) void {
    const b = &ctx.buf;
    const saved_fl = ctx.saveFlags();
    if (!ctx.fpcr_fz) {
        b.localTee(ctx.f64_loc0);
        b.localGet(ctx.f64_loc0);
        b.f64Eq();
    } else {
        b.i64ReinterpretF64();
        b.localTee(EmitCtx.l_t64_0);
        b.i64Const(0);
        b.localGet(EmitCtx.l_t64_0);
        b.u64Const(0x7ff0_0000_0000_0000);
        b.i64And();
        b.i64Const(0);
        b.i64Ne();
        b.i64ExtendI32U();
        b.i64Sub();
        b.u64Const(0x8000_0000_0000_0000);
        b.i64Or();
        b.i64And();
        b.localTee(EmitCtx.l_t64_0);
        b.f64ReinterpretI64();
        b.localTee(ctx.f64_loc0);
        b.localGet(ctx.f64_loc0);
        b.f64Eq();
        b.localGet(EmitCtx.l_t64_0);
        b.u64Const(0x7fff_ffff_ffff_ffff);
        b.i64And();
        b.u64Const(0x0010_0000_0000_0000);
        b.i64Ne();
        b.i32And();
    }
    _ = insn;
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitStepOneExit(pc);
    b.end();
    ctx.restoreFlags(saved_fl);
    setDFromLocal(ctx, vd, ctx.f64_loc0);
}

/// Commit vector FP result in `ctx.v_tmp0` if no active lane is NaN (and under FPCR.FZ,
/// flushes subnormals and guards ±min_normal tininess-before-rounding), else fallback!
/// Note: clears upper 64 bits first when `!q` so upper lanes are 0.0 (non-NaN).
fn commitVecFpResult(ctx: *EmitCtx, pc: u64, insn: u32, vd: u5, is_f64: bool, q: bool) void {
    const b = &ctx.buf;
    if (!q) {
        b.localGet(ctx.v_tmp0);
        b.i64Const(0);
        b.i64x2ReplaceLane(1);
        b.localSet(ctx.v_tmp0);
    }
    if (ctx.fpcr_fz) {
        b.localGet(ctx.v_tmp0);
        emitFlushSubnormalVec(b, ctx.v_tmp1, is_f64);
        b.localSet(ctx.v_tmp0);
    }
    const saved_fl = ctx.saveFlags();
    b.localGet(ctx.v_tmp0);
    b.localGet(ctx.v_tmp0);
    if (is_f64) {
        b.simdOp(0x47); // f64x2.eq
        if (ctx.fpcr_fz) {
            b.localGet(ctx.v_tmp0);
            b.v128Const(0x7fff_ffff_ffff_ffff, 0x7fff_ffff_ffff_ffff);
            b.simdOp(0x4e);
            b.v128Const(0x0010_0000_0000_0000, 0x0010_0000_0000_0000);
            b.simdOp(0xd7); // i64x2.ne (not ±min_normal)
            b.simdOp(0x4e);
        }
        b.simdOp(0xc3); // i64x2.all_true
    } else {
        b.simdOp(0x41); // f32x4.eq
        if (ctx.fpcr_fz) {
            b.localGet(ctx.v_tmp0);
            b.v128Const(0x7fff_ffff_7fff_ffff, 0x7fff_ffff_7fff_ffff);
            b.simdOp(0x4e);
            b.v128Const(0x0080_0000_0080_0000, 0x0080_0000_0080_0000);
            b.simdOp(0x38); // i32x4.ne (not ±min_normal)
            b.simdOp(0x4e);
        }
        b.simdOp(0xa3); // i32x4.all_true
    }
    _ = insn;
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitStepOneExit(pc);
    b.end();
    ctx.restoreFlags(saved_fl);
    b.localGet(ctx.v_tmp0);
    ctx.setV(vd);
}

/// How many lanes of a fused operation on floats count; the others hold anything.
const FmaLanes = enum { one, two, four };

/// v128 locals that `emitFma` needs from `ctx.fma_loc` where the browser has no relaxed SIMD.
pub const fma_locals: u32 = 11;
/// f64 locals that `emitScalarFma32` needs from `ctx.fma64_loc`.
pub const fma_f64_locals: u32 = 4;

/// Does the emitter of `insn` call `emitFma`?
pub fn isFused(insn: u32) bool {
    return (insn & 0xff00_0000) == 0x1f00_0000 or // FMADD, FMSUB, FNMADD, FNMSUB
        (insn & 0xbf20_fc00) == 0x0e20_cc00 or // FMLA, FMLS
        (insn & 0xbf20_fc00) == 0x0e20_fc00 or // FRECPS, FRSQRTS
        (insn & 0xff20_fc00) == 0x5e20_fc00 or // the same of one lane
        (insn & 0xbf80_b400) == 0x0f80_1000 or // FMLA, FMLS by element
        (insn & 0xff80_b400) == 0x5f80_1000; // the same of one lane
}

/// Of the vectors a, b, c on the stack: a*b + c (`op` is that of relaxed_madd: 0x105 for f32x4,
/// 0x107 for f64x2) or c - a*b (relaxed_nmadd: 0x106, 0x108), rounded once.
///
/// Safari has relaxed SIMD only since 27.3. Without it this is put together from ordinary
/// operations, exactly. A lane that they cannot do becomes NaN, and what is NaN goes to
/// the interpreter.
fn emitFma(ctx: *EmitCtx, op: u32, lanes: FmaLanes) void {
    const b = &ctx.buf;
    if (ctx.has_relaxed_fma) return b.simdOp(op);
    const is_f64 = op >= 0x107;
    const negate = (op & 1) == 0;
    const t = ctx.fma_loc;
    b.localSet(t + 2);
    b.localSet(t + 1);
    if (negate) b.simdOp(if (is_f64) 0xed else 0xe1);
    b.localSet(t);
    if (is_f64) emitFma64(b, t) else emitFma32(b, t, lanes);
}

/// In doubles a product of two floats is exact, and so nearly always is what a float keeps of the
/// sum: only a sum that lies in the middle between two floats, as far as a double can tell, needs
/// the double's own rounding error. That is the way out of line.
fn emitFma32(b: *W.Buf, t: u32, lanes: FmaLanes) void {
    // Each half: the product, c, their sum.
    const low = t + 3;
    const high = t + 6;
    const tmp = t + 9;
    const upper = [_]u8{ 8, 9, 10, 11, 12, 13, 14, 15, 8, 9, 10, 11, 12, 13, 14, 15 };
    for ([_]u32{ low, high }) |half| {
        if (half == high and lanes != .four) break;
        for (0..3) |i| {
            const from = t + @as(u32, @intCast(i));
            b.localGet(from);
            if (half == high) {
                b.localGet(from);
                b.i8x16Shuffle(upper);
            }
            b.simdOp(0x5f); // f64x2.promote_low_f32x4
            if (i == 1) {
                b.simdOp(0xf2); // f64x2.mul
                b.localTee(half);
            }
        }
        b.localTee(half + 1);
        b.simdOp(0xf0); // f64x2.add
        b.localSet(half + 2);
    }

    // A float has 29 bits less than a double: in the middle are those with 1 and 28 zeros there.
    // Below 2^-126 it has fewer still; zero itself is exact.
    if (lanes == .one) {
        b.localGet(low + 2);
        b.i64x2ExtractLane(0);
        b.localTee(EmitCtx.l_t64_0);
        b.u64Const(0x1fff_ffff);
        b.i64And();
        b.u64Const(0x1000_0000);
        b.i64Eq();
        b.localGet(EmitCtx.l_t64_0);
        b.i64Const(1);
        b.i64Shl();
        b.i64Const(1);
        b.i64Sub();
        b.u64Const((@as(u64, @bitCast(@as(f64, 0x1p-126))) << 1) - 1);
        b.i64LtU();
        b.i32Or();
    } else {
        const other = if (lanes == .four) high + 2 else low + 2;
        const splat = struct {
            fn splat(word: u32) u64 {
                return (@as(u64, word) << 32) | word;
            }
        }.splat;
        b.localGet(low + 2);
        b.localGet(other);
        b.i8x16Shuffle(makePairwiseLanes(4, false));
        b.v128Const(splat(0x1fff_ffff), splat(0x1fff_ffff));
        b.simdOp(0x4e); // v128.and
        b.v128Const(splat(0x1000_0000), splat(0x1000_0000));
        b.simdOp(0x37); // i32x4.eq
        b.localGet(low + 2);
        b.localGet(other);
        b.i8x16Shuffle(makePairwiseLanes(4, true));
        b.i32Const(1);
        b.simdOp(0xab); // i32x4.shl
        b.v128Const(splat(1), splat(1));
        b.simdOp(0xb1); // i32x4.sub
        // The upper word of 2^-126. That of a sum is zero only when all of it is.
        b.v128Const(splat((0x3810_0000 << 1) - 1), splat((0x3810_0000 << 1) - 1));
        b.simdOp(0x3a); // i32x4.lt_u
        b.simdOp(0x50); // v128.or
        b.simdOp(0x53); // v128.any_true
    }
    b.ifCold(.void);
    emitOddSum(b, low, low + 1, low + 2, tmp);
    if (lanes == .four) emitOddSum(b, high, high + 1, high + 2, tmp);
    b.end();

    b.localGet(low + 2);
    b.simdOp(0x5e); // f32x4.demote_f64x2_zero
    if (lanes == .four) {
        b.localGet(high + 2);
        b.simdOp(0x5e);
        b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
    }
}

/// `emitFma32` for one lane, which nearly all fused operations of compilers are. Pushes
/// n*m + a as a float, the product or `a` negated as asked.
fn emitScalarFma32(ctx: *EmitCtx, rn: u5, rm: u5, ra: u5, negate_product: bool, negate_a: bool) void {
    const b = &ctx.buf;
    const product = ctx.fma64_loc;
    const a = product + 1;
    const sum = product + 2;
    const tmp = product + 3;
    const bits = EmitCtx.l_t64_0;
    getSFp(ctx, rn);
    if (negate_product) b.f32Neg();
    b.f64PromoteF32();
    getSFp(ctx, rm);
    b.f64PromoteF32();
    b.f64Mul();
    b.localTee(product);
    getSFp(ctx, ra);
    if (negate_a) b.f32Neg();
    b.f64PromoteF32();
    b.localTee(a);
    b.f64Add();
    b.localTee(sum);
    b.i64ReinterpretF64();
    b.localTee(bits);
    b.u64Const(0x1fff_ffff);
    b.i64And();
    b.u64Const(0x1000_0000);
    b.i64Eq();
    b.localGet(bits);
    b.i64Const(1);
    b.i64Shl();
    b.i64Const(1);
    b.i64Sub();
    b.u64Const((@as(u64, @bitCast(@as(f64, 0x1p-126))) << 1) - 1);
    b.i64LtU();
    b.i32Or();
    b.ifCold(.void);
    // The error of the sum, then the sum rounded to odd, as in `emitOddSum`.
    b.localGet(sum);
    b.localGet(product);
    b.f64Sub();
    b.localSet(tmp);
    b.localGet(product);
    b.localGet(sum);
    b.localGet(tmp);
    b.f64Sub();
    b.f64Sub();
    b.localGet(a);
    b.localGet(tmp);
    b.f64Sub();
    b.f64Add();
    b.localSet(tmp);
    b.localGet(bits);
    b.localGet(tmp);
    b.i64ReinterpretF64();
    b.localGet(bits);
    b.i64Xor();
    b.i64Const(63);
    b.i64ShrS();
    b.i64Const(1);
    b.i64Or();
    b.i64Const(0);
    b.localGet(tmp);
    b.f64Abs();
    b.f64Const(0);
    b.fcmp(.gt, true);
    b.i64ExtendI32U();
    b.i64Sub();
    b.i64And();
    b.localGet(bits);
    b.i64Const(1);
    b.i64And();
    b.i64Const(1);
    b.i64Sub();
    b.i64And();
    b.i64Add();
    b.f64ReinterpretI64();
    b.localSet(sum);
    b.end();
    b.localGet(sum);
    b.f32DemoteF64();
}

/// S. Boldo and G. Melquiond, "Emulation of a FMA and Correctly Rounded Sums: Proved Algorithms
/// Using Rounding to Odd": the product is the sum of two doubles (Dekker), and all that lies below
/// the leading part of the whole sum is rounded to odd, so that the last addition rounds correctly.
fn emitFma64(b: *W.Buf, t: u32) void {
    const mul = 0xf2;
    const add = 0xf0;
    const sub = 0xf1;
    const a = t;
    const f = t + 1;
    const c = t + 2;
    const uh = t + 3;
    const ul = t + 4;
    const tmp = t + 9;
    const splat = struct {
        fn splat(buf: *W.Buf, value: f64) void {
            const bits: u64 = @bitCast(value);
            buf.v128Const(bits, bits);
        }
    }.splat;

    // Each factor as the sum of two halves with 26 bits.
    for ([_]u32{ a, f }, [_]u32{ t + 5, t + 7 }) |x, half| {
        b.localGet(x);
        splat(b, 0x1p27 + 1);
        b.simdOp(mul);
        b.localTee(tmp);
        b.localGet(tmp);
        b.localGet(x);
        b.simdOp(sub);
        b.simdOp(sub);
        b.localSet(half);
        b.localGet(x);
        b.localGet(half);
        b.simdOp(sub);
        b.localSet(half + 1);
    }
    b.localGet(t + 5);
    b.localGet(t + 7);
    b.simdOp(mul);
    b.localGet(a);
    b.localGet(f);
    b.simdOp(mul);
    b.localTee(uh);
    b.simdOp(sub);
    for ([_][2]u32{ .{ 5, 8 }, .{ 6, 7 }, .{ 6, 8 } }) |pair| {
        b.localGet(t + pair[0]);
        b.localGet(t + pair[1]);
        b.simdOp(mul);
        b.simdOp(add);
    }
    b.localSet(ul);

    // c + ul, then uh + that: each a sum and its error.
    for ([_][3]u32{ .{ c, ul, t + 5 }, .{ uh, t + 5, t + 7 } }) |two| {
        b.localGet(two[0]);
        b.localGet(two[1]);
        b.simdOp(add);
        b.localSet(two[2]);
        emitSumError(b, two[0], two[1], two[2], tmp);
        b.localSet(two[2] + 1);
    }
    const rest = t + 10;
    b.localGet(t + 6);
    b.localGet(t + 8);
    b.simdOp(add);
    b.localSet(rest);
    emitOddSum(b, t + 6, t + 8, rest, tmp);

    // A zero product is exact.
    b.localGet(uh);
    b.localGet(c);
    b.simdOp(add);
    // Of numbers so large or so small that a step could overflow or lose bits: NaN.
    b.localGet(t + 7);
    b.localGet(rest);
    b.simdOp(add);
    for ([_]u32{ a, f, c, uh }, [_]f64{ 0x1p480, 0x1p480, 0x1p960, 0x1p-900 }, 0..) |x, limit, i| {
        b.localGet(x);
        b.simdOp(0xec); // f64x2.abs
        splat(b, limit);
        b.simdOp(if (x == uh) 0x4c else 0x49); // f64x2.ge, f64x2.lt
        if (i != 0) b.simdOp(0x4e); // v128.and
    }
    b.simdOp(0x4d); // v128.not
    b.simdOp(0x50); // v128.or
    for ([_]u32{ a, f }) |x| {
        b.localGet(x);
        b.v128Const(0, 0);
        b.simdOp(0x47); // f64x2.eq
    }
    b.simdOp(0x50); // v128.or
    b.simdOp(0x52); // v128.bitselect
}

/// Push the error of `sum` = x + y in doubles, itself a double: sum + error is x + y exactly.
fn emitSumError(b: *W.Buf, x: u32, y: u32, sum: u32, tmp: u32) void {
    const sub = 0xf1; // f64x2.sub
    b.localGet(sum);
    b.localGet(x);
    b.simdOp(sub);
    b.localSet(tmp);
    b.localGet(x);
    b.localGet(sum);
    b.localGet(tmp);
    b.simdOp(sub);
    b.simdOp(sub);
    b.localGet(y);
    b.localGet(tmp);
    b.simdOp(sub);
    b.simdOp(0xf0); // f64x2.add
}

/// Make `sum` = x + y in doubles, rounded to nearest, the one that is rounded to odd: of the two
/// doubles around an inexact sum the one whose last bit is 1. Rounded again, to less than a double
/// has, it gives what rounding x + y once gives.
fn emitOddSum(b: *W.Buf, x: u32, y: u32, sum: u32, tmp: u32) void {
    emitSumError(b, x, y, sum, tmp);
    b.localSet(tmp);
    b.localGet(sum);
    // One step away from zero, or towards it: 1 or -1 in the integer that a double is.
    b.localGet(tmp);
    b.localGet(sum);
    b.simdOp(0x51); // v128.xor
    b.i32Const(63);
    b.simdOp(0xcc); // i64x2.shr_s
    b.v128Const(1, 1);
    b.simdOp(0x50); // v128.or
    // Only an inexact sum. The error of an infinity is NaN.
    b.localGet(tmp);
    b.simdOp(0xec); // f64x2.abs
    b.v128Const(0, 0);
    b.simdOp(0x4a); // f64x2.gt
    b.simdOp(0x4e); // v128.and
    // Only an even one.
    b.localGet(sum);
    b.v128Const(1, 1);
    b.simdOp(0x4e);
    b.v128Const(1, 1);
    b.simdOp(0xd1); // i64x2.sub
    b.simdOp(0x4e);
    b.simdOp(0xce); // i64x2.add
    b.localSet(sum);
}

/// Halve FRSQRTS's 3 - a*b on top of the stack. Arm rounds once, after halving, so where
/// 3 - a*b overflowed, its half may not have. x - x/2 is x/2, but NaN for an infinity,
/// and what is NaN goes to the interpreter.
fn emitHalveStep(ctx: *EmitCtx, is_f64: bool) void {
    const b = &ctx.buf;
    const half: u64 = if (is_f64) @bitCast(@as(f64, 0.5)) else @bitCast([2]f32{ 0.5, 0.5 });
    b.localTee(ctx.v_tmp0);
    b.localGet(ctx.v_tmp0);
    b.v128Const(half, half);
    b.simdOp(if (is_f64) 0xf2 else 0xe6); // mul
    b.simdOp(if (is_f64) 0xf1 else 0xe5); // sub
}

/// Broadcast element `idx` of `vm` (with element byte size `esz`) onto Wasm stack via `i8x16.shuffle`.
fn pushBroadcastElem(ctx: *EmitCtx, vm: u5, idx: u8, esz: u8) void {
    const b = &ctx.buf;
    var lanes: [16]u8 = undefined;
    for (0..16) |i| {
        lanes[i] = idx * esz + @as(u8, @intCast(i)) % esz;
    }
    ctx.getV(vm);
    ctx.getV(vm);
    b.i8x16Shuffle(lanes);
}

/// Shuffle lanes for pairwise even/odd selection of `esz` bytes from (vn, vm).
fn makePairwiseLanes(esz: u8, odd: bool) [16]u8 {
    var lanes: [16]u8 = undefined;
    const base_off: u8 = if (odd) esz else 0;
    const num_elems: usize = 16 / esz;
    for (0..num_elems) |e| {
        const src_byte: u8 = @intCast(e * 2 * esz + base_off);
        for (0..esz) |bi| {
            lanes[e * esz + bi] = src_byte + @as(u8, @intCast(bi));
        }
    }
    return lanes;
}

pub fn tryEmit(ctx: *EmitCtx, pc: u64, insn: u32) bool {
    @setEvalBranchQuota(20000);
    if (!ctx.has_simd) return false;
    const b = &ctx.buf;

    // =========================================================================
    // 1. SCALAR FLOATING-POINT (zero GPR transfers, compile-time FPCR == 0!)
    // =========================================================================

    // ---- FMOV between GPR and FP (Sd<->Wn, Dd<->Xn, Vd.D[1]<->Xn) -----------
    if ((insn & 0x7f3f_fc00) == 0x1e26_0000 or
        (insn & 0x7f3f_fc00) == 0x1e27_0000 or
        (insn & 0x7f3f_fc00) == 0x1e66_0000 or
        (insn & 0x7f3f_fc00) == 0x1e67_0000 or
        (insn & 0x7fff_fc00) == 0x1eae_0000 or
        (insn & 0x7fff_fc00) == 0x1eaf_0000)
    {
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        const rmode: u2 = @truncate((insn >> 19) & 3);
        const opcode: u3 = @truncate((insn >> 16) & 7);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        // FMOV Wd, Sn / Xd, Dn
        if (rmode == 0 and opcode == 6 and ((sf and ftype == 1) or (!sf and ftype == 0))) {
            if (rd != 31) {
                if (!sf) {
                    if (ctx.findSha1Slot(rn)) |sn| {
                        ctx.touchSha1Slot(sn);
                        b.localGet(ctx.sha1SlotLocal(sn, 0));
                        b.i64ExtendI32U();
                        ctx.setX(rd);
                        return true;
                    }
                }
                const only_scalar = ctx.v_scalars and ((ctx.vs.vec >> rn) & 1) == 0;
                if (sf) {
                    if (only_scalar) {
                        ctx.getD(rn);
                        b.i64ReinterpretF64();
                    } else {
                        ctx.getV(rn);
                        b.i64x2ExtractLane(0);
                    }
                } else {
                    if (only_scalar) {
                        ctx.getS(rn);
                        b.i32ReinterpretF32();
                    } else {
                        ctx.getV(rn);
                        b.i32x4ExtractLane(0);
                    }
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
            }
            return true;
        }
        // FMOV Sd, Wn / Dd, Xn
        if (rmode == 0 and opcode == 7 and ((sf and ftype == 1) or (!sf and ftype == 0))) {
            if (sf) {
                ctx.getX(rn);
                b.f64ReinterpretI64();
                ctx.setD(rd);
            } else {
                ctx.getW(rn);
                b.f32ReinterpretI32();
                ctx.setS(rd);
            }
            return true;
        }
        // FMOV Xd, Vn.D[1]
        if (sf and ftype == 2 and rmode == 1 and opcode == 6) {
            if (rd != 31) {
                ctx.getV(rn);
                b.i64x2ExtractLane(1);
                ctx.setX(rd);
            }
            return true;
        }
        // FMOV Vd.D[1], Xn
        if (sf and ftype == 2 and rmode == 1 and opcode == 7) {
            ctx.getV(rd);
            ctx.getX(rn);
            b.i64x2ReplaceLane(1);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- Fixed-point SCVTF / UCVTF (integer -> scalar FP * 2^-fbits) --------
    if ((insn & 0x7f3e_0000) == 0x1e02_0000) {
        if (!ctx.fpcr_rn) return false;
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        const scale: u6 = @truncate((insn >> 10) & 0x3f);
        if (ftype > 1 or (!sf and scale < 32)) return false;
        const fbits: u32 = 64 - @as(u32, scale); // 1..64 (or 1..32 for !sf)
        const is_unsigned = ((insn >> 16) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (ftype == 0) {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f32ConvertI64U() else b.f32ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f32ConvertI32U() else b.f32ConvertI32S();
            }
            b.f32Const(@bitCast(@as(u32, (127 - fbits) << 23)));
            b.f32Mul();
            ctx.setS(rd);
        } else {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f64ConvertI64U() else b.f64ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f64ConvertI32U() else b.f64ConvertI32S();
            }
            b.f64Const(@bitCast(@as(u64, 1023 - fbits) << 52));
            b.f64Mul();
            ctx.setD(rd);
        }
        return true;
    }

    // ---- Fixed-point FCVTZS / FCVTZU (scalar FP * 2^fbits -> integer) -------
    if ((insn & 0x7f3e_0000) == 0x1e18_0000) {
        if (!ctx.fpcr_rn) return false;
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        const scale: u6 = @truncate((insn >> 10) & 0x3f);
        if (ftype > 1 or (!sf and scale < 32)) return false;
        const fbits: u32 = 64 - @as(u32, scale); // 1..64
        const is_unsigned = ((insn >> 16) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;

        if (ftype == 0) {
            getSFp(ctx, rn);
            b.f32Const(@bitCast(@as(u32, (127 + fbits) << 23)));
            b.f32Mul();
            if (sf) {
                if (is_unsigned) b.i64TruncSatF32U() else b.i64TruncSatF32S();
            } else {
                if (is_unsigned) b.i32TruncSatF32U() else b.i32TruncSatF32S();
                b.i64ExtendI32U();
            }
        } else {
            getDFp(ctx, rn);
            b.f64Const(@bitCast(@as(u64, 1023 + fbits) << 52));
            b.f64Mul();
            if (sf) {
                if (is_unsigned) b.i64TruncSatF64U() else b.i64TruncSatF64S();
            } else {
                if (is_unsigned) b.i32TruncSatF64U() else b.i32TruncSatF64S();
                b.i64ExtendI32U();
            }
        }
        ctx.setX(rd);
        return true;
    }

    // ---- FJCVTZS Wd, Dn (FEAT_JSCVT, 0x1e7e_0000) — 100% pure-leaf inline! --
    // Fast path handles all finite magnitudes < 2^63 natively via i64.trunc_f64_s
    // (used heavily by V8 / Node.js ToInt32!); NaN/Inf/|x|>=2^63 hand back via step_one.
    if ((insn & 0xffff_fc00) == 0x1e7e_0000) {
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.getV(rn);
        b.i64x2ExtractLane(0);
        b.localTee(EmitCtx.l_t64_0); // input bits
        b.u64Const(0x7fff_ffff_ffff_ffff);
        b.i64And();
        b.u64Const(@bitCast(@as(f64, 0x1p63)));
        b.i64LtU();
        b.i32Eqz();
        b.ifCold(.void);
        ctx.emitStepOneExit(pc);
        b.end();

        b.localGet(EmitCtx.l_t64_0);
        b.f64ReinterpretI64();
        b.localTee(ctx.f64_loc0);
        b.i64TruncF64S();
        b.localTee(EmitCtx.l_t64_1); // integer i64
        b.i32WrapI64();
        b.i64ExtendI32U();
        ctx.setX(rd);

        // exact = (f64(int) == input) && (sext32(int) == int) && (input_bits != -0.0)
        b.localGet(EmitCtx.l_t64_1);
        b.f64ConvertI64S();
        b.localGet(ctx.f64_loc0);
        b.f64Eq();
        b.localGet(EmitCtx.l_t64_1);
        b.i32WrapI64();
        b.i64ExtendI32S();
        b.localGet(EmitCtx.l_t64_1);
        b.i64Eq();
        b.i32And();
        b.localGet(EmitCtx.l_t64_0);
        b.u64Const(0x8000_0000_0000_0000);
        b.i64Ne();
        b.i32And();
        b.i32Const(30);
        b.i32Shl();
        b.localSet(EmitCtx.l_nzcv);
        ctx.flag_state = .materialized;
        ctx.flag_imm = null;
        ctx.deferred_loop_state = .materialized;
        ctx.flags_dirty = true;
        return true;
    }

    // ---- SCVTF / UCVTF (integer -> scalar FP) -------------------------------
    if ((insn & 0x7f38_fc00) == 0x1e20_0000 and ((insn >> 19) & 3) == 0 and (((insn >> 16) & 7) == 2 or ((insn >> 16) & 7) == 3)) {
        if (!ctx.fpcr_rn) return false;
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const is_unsigned = ((insn >> 16) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (ftype == 0) {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f32ConvertI64U() else b.f32ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f32ConvertI32U() else b.f32ConvertI32S();
            }
            ctx.setS(rd);
        } else {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f64ConvertI64U() else b.f64ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f64ConvertI32U() else b.f64ConvertI32S();
            }
            ctx.setD(rd);
        }
        return true;
    }

    // ---- FCVT{N,P,M,Z,A}{S,U} (scalar FP -> integer, saturating) ------------
    if ((insn & 0x7f20_fc00) == 0x1e20_0000) {
        const opc3: u3 = @truncate((insn >> 16) & 7);
        const rmode: u2 = @truncate((insn >> 19) & 3); // 0=N, 1=P, 2=M, 3=Z (or 0 with opc3=4/5 -> A!)
        const is_ties_away = (rmode == 0 and (opc3 == 4 or opc3 == 5));
        if (opc3 <= 1 or is_ties_away) {
            if (!ctx.fpcr_rn) return false;
            const sf = ((insn >> 31) & 1) != 0;
            const ftype: u2 = @truncate((insn >> 22) & 3);
            if (ftype > 1) return false;
            const is_unsigned = (opc3 & 1) != 0;
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd == 31) return true;

            if (ftype == 0) {
                getSFp(ctx, rn);
                if (is_ties_away) {
                    b.localTee(ctx.f32_loc0);
                    b.f32Const(@bitCast(@as(u32, 0x3eff_ffff)));
                    b.localGet(ctx.f32_loc0);
                    b.f32Copysign();
                    b.f32Add();
                    b.f32Trunc();
                } else switch (rmode) {
                    0 => b.f32Nearest(),
                    1 => b.f32Ceil(),
                    2 => b.f32Floor(),
                    3 => {},
                }
                if (sf) {
                    if (is_unsigned) b.i64TruncSatF32U() else b.i64TruncSatF32S();
                } else {
                    if (is_unsigned) b.i32TruncSatF32U() else b.i32TruncSatF32S();
                    b.i64ExtendI32U();
                }
            } else {
                getDFp(ctx, rn);
                if (is_ties_away) {
                    b.localTee(ctx.f64_loc0);
                    b.f64Const(@bitCast(@as(u64, 0x3fdf_ffff_ffff_ffff)));
                    b.localGet(ctx.f64_loc0);
                    b.f64Copysign();
                    b.f64Add();
                    b.f64Trunc();
                } else switch (rmode) {
                    0 => b.f64Nearest(),
                    1 => b.f64Ceil(),
                    2 => b.f64Floor(),
                    3 => {},
                }
                if (sf) {
                    if (is_unsigned) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                } else {
                    if (is_unsigned) b.i32TruncSatF64U() else b.i32TruncSatF64S();
                    b.i64ExtendI32U();
                }
            }
            ctx.setX(rd);
            return true;
        }
    }

    // ---- FMOV (scalar immediate) --------------------------------------------
    if ((insn & 0xff20_1fe0) == 0x1e20_1000) {
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const imm8: u8 = @truncate((insn >> 13) & 0xff);
        const rd: u5 = @truncate(insn & 0x1f);
        const bits = decodeFpImm8(imm8, ftype == 1);
        if (ftype == 1) {
            b.f64Const(@bitCast(bits));
            ctx.setD(rd);
        } else {
            b.f32Const(@bitCast(@as(u32, @truncate(bits))));
            ctx.setS(rd);
        }
        return true;
    }

    // ---- Scalar FP 1-source: FMOV / FABS / FNEG / FSQRT / FCVT / FRINT* -----
    if ((insn & 0xff20_7c00) == 0x1e20_4000) {
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const opc: u6 = @truncate((insn >> 15) & 0x3f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        switch (opc) {
            0 => { // FMOV (register)
                if (ftype == 1) {
                    getD(ctx, rn);
                    ctx.setD(rd);
                } else {
                    getS(ctx, rn);
                    ctx.setS(rd);
                }
                return true;
            },
            1 => { // FABS (pure sign-bit clear — exact even for NaNs!)
                if (ftype == 1) {
                    getD(ctx, rn);
                    b.f64Abs();
                    ctx.setD(rd);
                } else {
                    getS(ctx, rn);
                    b.f32Abs();
                    ctx.setS(rd);
                }
                return true;
            },
            2 => { // FNEG (pure sign-bit flip — exact even for NaNs!)
                if (ftype == 1) {
                    getD(ctx, rn);
                    b.f64Neg();
                    ctx.setD(rd);
                } else {
                    getS(ctx, rn);
                    b.f32Neg();
                    ctx.setS(rd);
                }
                return true;
            },
            3 => { // FSQRT
                if (!ctx.fpcr_rn) return false;
                if (ftype == 1) {
                    getDFp(ctx, rn);
                    b.f64Sqrt();
                    commitScalarF64(ctx, pc, insn, rd);
                } else {
                    getSFp(ctx, rn);
                    b.f32Sqrt();
                    commitScalarF32(ctx, pc, insn, rd);
                }
                return true;
            },
            4, 5 => { // FCVT Sd<-Dn (ftype=1, opc=4) or Dd<-Sn (ftype=0, opc=5)
                if ((ftype == 1 and opc != 4) or (ftype == 0 and opc != 5)) return false;
                if (!ctx.fpcr_rn) return false;
                if (ftype == 0) {
                    getSFp(ctx, rn);
                    b.f64PromoteF32();
                    commitScalarF64(ctx, pc, insn, rd);
                } else {
                    getDFp(ctx, rn);
                    b.f32DemoteF64();
                    commitScalarF32(ctx, pc, insn, rd);
                }
                return true;
            },
            8, 9, 10, 11, 12, 14, 15 => { // FRINTN(8), FRINTP(9), FRINTM(10), FRINTZ(11), FRINTA(12), FRINTX(14), FRINTI(15)
                if (!ctx.fpcr_rn) return false;
                if (ftype == 1) {
                    getDFp(ctx, rn);
                    switch (opc) {
                        8, 14, 15 => b.f64Nearest(),
                        9 => b.f64Ceil(),
                        10 => b.f64Floor(),
                        11 => b.f64Trunc(),
                        12 => {
                            b.localTee(ctx.f64_loc0);
                            b.f64Const(@bitCast(@as(u64, 0x3fdf_ffff_ffff_ffff)));
                            b.localGet(ctx.f64_loc0);
                            b.f64Copysign();
                            b.f64Add();
                            b.f64Trunc();
                        },
                        else => unreachable,
                    }
                    commitScalarF64(ctx, pc, insn, rd);
                } else {
                    getSFp(ctx, rn);
                    switch (opc) {
                        8, 14, 15 => b.f32Nearest(),
                        9 => b.f32Ceil(),
                        10 => b.f32Floor(),
                        11 => b.f32Trunc(),
                        12 => {
                            b.localTee(ctx.f32_loc0);
                            b.f32Const(@bitCast(@as(u32, 0x3eff_ffff)));
                            b.localGet(ctx.f32_loc0);
                            b.f32Copysign();
                            b.f32Add();
                            b.f32Trunc();
                        },
                        else => unreachable,
                    }
                    commitScalarF32(ctx, pc, insn, rd);
                }
                return true;
            },
            else => return false,
        }
    }

    // ---- Scalar FP 2-source: FMUL / FDIV / FADD / FSUB / FNMUL / FMIN / FMAX
    if ((insn & 0xff20_0c00) == 0x1e20_0800) {
        if (!ctx.fpcr_rn) return false;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const opc: u4 = @truncate((insn >> 12) & 0xf);
        // 0=FMUL, 1=FDIV, 2=FADD, 3=FSUB, 4=FMAX, 5=FMIN, 6=FMAXNM, 7=FMINNM, 8=FNMUL
        if (opc > 8) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (ftype == 1) {
            getDFp(ctx, rn);
            getDFp(ctx, rm);
            switch (opc) {
                0 => b.f64Mul(),
                1 => b.f64Div(),
                2 => b.f64Add(),
                3 => b.f64Sub(),
                4, 6 => b.byte(0xa5), // f64.max
                5, 7 => b.byte(0xa4), // f64.min
                8 => {
                    b.f64Mul();
                    b.f64Neg();
                },
                else => unreachable,
            }
            commitScalarF64(ctx, pc, insn, rd);
        } else {
            getSFp(ctx, rn);
            getSFp(ctx, rm);
            switch (opc) {
                0 => b.f32Mul(),
                1 => b.f32Div(),
                2 => b.f32Add(),
                3 => b.f32Sub(),
                4, 6 => b.byte(0x97), // f32.max
                5, 7 => b.byte(0x96), // f32.min
                8 => {
                    b.f32Mul();
                    b.f32Neg();
                },
                else => unreachable,
            }
            commitScalarF32(ctx, pc, insn, rd);
        }
        return true;
    }

    // ---- Scalar FP 3-source: FMADD / FMSUB / FNMADD / FNMSUB (relaxed FMA!) -
    if ((insn & 0xff00_0000) == 0x1f00_0000 and ctx.canFuse()) {
        if (!ctx.fpcr_rn) return false;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const o1 = ((insn >> 21) & 1) != 0;
        const o0 = ((insn >> 15) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const ra: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (ftype == 0 and !ctx.has_relaxed_fma) {
            emitScalarFma32(ctx, rn, rm, ra, o1 != o0, o1);
            commitScalarF32(ctx, pc, insn, rd);
            return true;
        }
        getLane0Fp(ctx, rn, ftype == 1);
        getLane0Fp(ctx, rm, ftype == 1);
        getLane0Fp(ctx, ra, ftype == 1);
        if (ftype == 1) {
            if (o1) b.simdOp(0xed); // f64x2.neg(ra)
            emitFma(ctx, if (o1 == o0) 0x107 else 0x108, .one);
            b.f64x2ExtractLane(0);
            commitScalarF64(ctx, pc, insn, rd);
        } else {
            if (o1) b.simdOp(0xe1); // f32x4.neg(ra)
            emitFma(ctx, if (o1 == o0) 0x105 else 0x106, .one);
            b.f32x4ExtractLane(0);
            commitScalarF32(ctx, pc, insn, rd);
        }
        return true;
    }

    // ---- Scalar FCCMP / FCCMPE (conditional FP compare) ---------------------
    if ((insn & 0xff20_0c00) == 0x1e20_0400) {
        if (!ctx.fpcr_rn) return false;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const cond: u4 = @truncate((insn >> 12) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const nzcv_imm: u32 = (insn & 0xf) << 28;

        const a = if (ftype == 1) ctx.fc64_loc else ctx.fc32_loc;
        // The condition first: it may still need the operands of an FCMP.
        ctx.emitCondTest(cond);
        b.localSet(EmitCtx.l_t32_0);
        if (ftype == 1) getDFpIn(ctx, rn, EmitCtx.l_t64_0) else getSFpIn(ctx, rn, EmitCtx.l_t32_1);
        b.localSet(a);
        if (ftype == 1) getDFpIn(ctx, rm, EmitCtx.l_t64_0) else getSFpIn(ctx, rm, EmitCtx.l_t32_1);
        b.localSet(a + 1);
        ctx.pushFcmpNzcv(ftype == 1);
        b.u32Const(nzcv_imm);
        b.localGet(EmitCtx.l_t32_0);
        b.select();
        b.localSet(EmitCtx.l_nzcv);
        ctx.flag_state = .materialized;
        ctx.flag_imm = null;
        ctx.deferred_loop_state = .materialized;
        ctx.flags_dirty = true;
        return true;
    }

    // ---- Scalar FCMP / FCMPE (reg or #0.0) ----------------------------------
    if ((insn & 0xff20_fc07) == 0x1e20_2000) {
        if (!ctx.fpcr_rn) return false;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const opc2 = (insn >> 3) & 3;
        const cmp_zero = (opc2 & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);

        if (ftype == 1) {
            getDFp(ctx, rn);
            b.localSet(ctx.fc64_loc);
            if (cmp_zero) b.f64Const(0.0) else getDFp(ctx, rm);
            b.localSet(ctx.fc64_loc + 1);
        } else {
            getSFp(ctx, rn);
            b.localSet(ctx.fc32_loc);
            if (cmp_zero) b.f32Const(0.0) else getSFp(ctx, rm);
            b.localSet(ctx.fc32_loc + 1);
        }
        ctx.flag_state = if (ftype == 1) .fcmp64 else .fcmp32;
        ctx.flag_imm = null;
        ctx.deferred_loop_state = .materialized;
        ctx.flags_dirty = true;
        return true;
    }

    // ---- Scalar FCSEL -------------------------------------------------------
    if ((insn & 0xff20_0c00) == 0x1e20_0c00) {
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const cond: u4 = @truncate((insn >> 12) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (ftype == 1) {
            getD(ctx, rn);
            getD(ctx, rm);
            ctx.emitCondTest(cond);
            b.select();
            ctx.setD(rd);
        } else {
            getS(ctx, rn);
            getS(ctx, rm);
            ctx.emitCondTest(cond);
            b.select();
            ctx.setS(rd);
        }
        return true;
    }

    // =========================================================================
    // 2. ADVSIMD THREE-SAME (Bitwise, Int Arith/Cmp/MinMax/Mul/Addp, Vec FP!)
    // =========================================================================
    if ((insn & 0x9f20_0400) == 0x0e20_0400) {
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const opcode: u5 = @truncate((insn >> 11) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        // ---- Bitwise: AND/BIC/ORR/ORN/EOR/BSL/BIT/BIF (opcode == 3) ---------
        if (opcode == 0b00011) {
            if (!u) {
                switch (size) {
                    0 => { ctx.getV(rn); ctx.getV(rm); b.simdOp(0x4e); }, // AND
                    1 => { ctx.getV(rn); ctx.getV(rm); b.simdOp(0x4f); }, // BIC
                    2 => {
                        if (rn == rm) {
                            if (q and ctx.sha1_sc_base != 0xffff_ffff and ctx.v_loc[rd] != 0xffff_ffff) {
                                if (ctx.findSha1Slot(rn)) |sn| {
                                    ctx.touchSha1Slot(sn);
                                    if (rd == rn) return true;
                                    const src_l0_only = (ctx.sha1_sc_lane0_only & (@as(u4, 1) << sn)) != 0;
                                    const sd = ctx.allocSha1Slot(rd);
                                    if (src_l0_only) {
                                        b.localGet(ctx.sha1SlotLocal(sn, 0));
                                        b.localSet(ctx.sha1SlotLocal(sd, 0));
                                        ctx.markSha1SlotWritten(sd, true);
                                    } else {
                                        inline for (0..4) |lane| {
                                            b.localGet(ctx.sha1SlotLocal(sn, lane));
                                            b.localSet(ctx.sha1SlotLocal(sd, lane));
                                        }
                                        ctx.markSha1SlotWritten(sd, false);
                                    }
                                    return true;
                                }
                            }
                            ctx.getV(rn);
                        } else {
                            ctx.getV(rn);
                            ctx.getV(rm);
                            b.simdOp(0x50);
                        }
                    }, // ORR / MOV
                    3 => { ctx.getV(rn); ctx.getV(rm); b.simdOp(0x4d); b.simdOp(0x50); }, // ORN
                }
            } else {
                switch (size) {
                    0 => { ctx.getV(rn); ctx.getV(rm); b.simdOp(0x51); }, // EOR
                    1 => { ctx.getV(rn); ctx.getV(rm); ctx.getV(rd); b.simdOp(0x52); }, // BSL
                    2 => { ctx.getV(rn); ctx.getV(rd); ctx.getV(rm); b.simdOp(0x52); }, // BIT
                    3 => { ctx.getV(rd); ctx.getV(rn); ctx.getV(rm); b.simdOp(0x52); }, // BIF
                }
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Halving Add/Sub: SHADD/UHADD(0), SRHADD/URHADD(2), SHSUB/UHSUB(4)
        if ((opcode == 0b00000 or opcode == 0b00010 or opcode == 0b00100) and size <= 2) {
            if (opcode == 0b00010 and u and size <= 1) {
                // URHADD .8B/.16B/.4H/.8H -> single Wasm i8x16/i16x8.avgr_u!
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(if (size == 0) 0x7b else 0x9b);
            } else if (opcode == 0b00000) {
                // SHADD/UHADD = (a & b) + ((a ^ b) >> 1)
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0x4e); // and
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0x51); // xor
                b.i32Const(1);
                b.simdOp(switch (size) {
                    0 => if (u) 0x6d else 0x6c,
                    1 => if (u) 0x8d else 0x8c,
                    2 => if (u) 0xad else 0xac,
                    else => unreachable,
                });
                b.simdOp(switch (size) {
                    0 => 0x6e,
                    1 => 0x8e,
                    2 => 0xae,
                    else => unreachable,
                });
            } else if (opcode == 0b00010) {
                // SRHADD/URHADD = (a | b) - ((a ^ b) >> 1)
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0x50); // or
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0x51); // xor
                b.i32Const(1);
                b.simdOp(switch (size) {
                    0 => if (u) 0x6d else 0x6c,
                    1 => if (u) 0x8d else 0x8c,
                    2 => if (u) 0xad else 0xac,
                    else => unreachable,
                });
                b.simdOp(switch (size) {
                    0 => 0x71,
                    1 => 0x91,
                    2 => 0xb1,
                    else => unreachable,
                });
            } else if (!u) {
                // SHSUB = floor((a - b) / 2) = SRHADD(a, ~b) = (a | ~b) - ((a ^ ~b) >>s 1)
                ctx.getV(rm);
                b.simdOp(0x4d); // ~b
                b.localSet(ctx.v_tmp0);
                ctx.getV(rn);
                b.localGet(ctx.v_tmp0);
                b.simdOp(0x50); // a | ~b
                ctx.getV(rn);
                b.localGet(ctx.v_tmp0);
                b.simdOp(0x51); // a ^ ~b
                b.i32Const(1);
                b.simdOp(switch (size) {
                    0 => 0x6c,
                    1 => 0x8c,
                    2 => 0xac,
                    else => unreachable,
                });
                b.simdOp(switch (size) {
                    0 => 0x71,
                    1 => 0x91,
                    2 => 0xb1,
                    else => unreachable,
                });
            } else {
                // UHSUB = ((a - b) >>u 1) | ((a <u b) & sign_bit_mask)
                const sign_mask: u64 = switch (size) {
                    0 => 0x8080_8080_8080_8080,
                    1 => 0x8000_8000_8000_8000,
                    2 => 0x8000_0000_8000_0000,
                    else => unreachable,
                };
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(switch (size) {
                    0 => 0x71,
                    1 => 0x91,
                    2 => 0xb1,
                    else => unreachable,
                });
                b.i32Const(1);
                b.simdOp(switch (size) {
                    0 => 0x6d,
                    1 => 0x8d,
                    2 => 0xad,
                    else => unreachable,
                });
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(switch (size) {
                    0 => 0x26, // i8x16.lt_u
                    1 => 0x30, // i16x8.lt_u
                    2 => 0x3a, // i32x4.lt_u
                    else => unreachable,
                });
                b.v128Const(sign_mask, sign_mask);
                b.simdOp(0x4e); // and
                b.simdOp(0x50); // or
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Saturating Add/Sub: SQADD/UQADD(1), SQSUB/UQSUB(5) -------------
        if ((opcode == 0b00001 or opcode == 0b00101) and size <= 2) {
            const is_sub = (opcode == 0b00101);
            if (size <= 1) {
                ctx.getV(rn);
                ctx.getV(rm);
                const sat_op: u32 = if (size == 0)
                    (if (is_sub) (if (u) 0x73 else 0x72) else (if (u) 0x70 else 0x6f))
                else
                    (if (is_sub) (if (u) 0x93 else 0x92) else (if (u) 0x90 else 0x8f));
                b.simdOp(sat_op);
            } else if (u and !is_sub) {
                // UQADD.2S/.4S: res = a + b; res |= (res <u a)
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0xae); // i32x4.add
                b.localTee(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                ctx.getV(rn);
                b.simdOp(0x3a); // i32x4.lt_u
                b.simdOp(0x50); // v128.or
            } else if (u and is_sub) {
                // UQSUB.2S/.4S: (a - b) & (a >u b)
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0xb1); // i32x4.sub
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0x3c); // i32x4.gt_u
                b.simdOp(0x4e); // v128.and
            } else {
                // SQADD / SQSUB .2S/.4S: exact branchless 32-bit signed saturation!
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(if (is_sub) 0xb1 else 0xae);
                b.localSet(ctx.v_tmp0); // res = a +/- b
                // sat = (a >>s 31) ^ 0x7fffffff
                ctx.getV(rn);
                b.i32Const(31);
                b.simdOp(0xac); // i32x4.shr_s
                b.v128Const(0x7fff_ffff_7fff_ffff, 0x7fff_ffff_7fff_ffff);
                b.simdOp(0x51); // sat
                b.localGet(ctx.v_tmp0); // res
                // ovf = ((a ^ res) & ((is_sub ? a : res) ^ b)) >>s 31
                ctx.getV(rn);
                b.localGet(ctx.v_tmp0);
                b.simdOp(0x51);
                if (is_sub) ctx.getV(rn) else b.localGet(ctx.v_tmp0);
                ctx.getV(rm);
                b.simdOp(0x51);
                b.simdOp(0x4e);
                b.i32Const(31);
                b.simdOp(0xac); // i32x4.shr_s
                b.simdOp(0x52); // v128.bitselect(sat, res, ovf)
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Absolute Difference: SABD/UABD(14) & SABA/UABA(15) -------------
        if ((opcode == 0b01110 or opcode == 0b01111) and size <= 2) {
            const is_acc = (opcode == 0b01111);
            if (is_acc) ctx.getV(rd);
            ctx.getV(rn);
            ctx.getV(rm);
            b.simdOp(switch (size) {
                0 => if (u) 0x79 else 0x78,
                1 => if (u) 0x99 else 0x98,
                2 => if (u) 0xb9 else 0xb8,
                else => unreachable,
            }); // max
            ctx.getV(rn);
            ctx.getV(rm);
            b.simdOp(switch (size) {
                0 => if (u) 0x77 else 0x76,
                1 => if (u) 0x97 else 0x96,
                2 => if (u) 0xb7 else 0xb6,
                else => unreachable,
            }); // min
            b.simdOp(switch (size) {
                0 => 0x71,
                1 => 0x91,
                2 => 0xb1,
                else => unreachable,
            }); // max - min
            if (is_acc) {
                b.simdOp(switch (size) {
                    0 => 0x6e,
                    1 => 0x8e,
                    2 => 0xae,
                    else => unreachable,
                });
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Variable Shifts: SSHL/USHL(8) & SRSHL/URSHL(9) -----------------
        // ---- Integer SSHL/USHL (opcode == 8) & SRSHL/URSHL (opcode == 10) ---
        if (opcode == 0b01000 or opcode == 0b01010) {
            if (size == 3 and !q) return false;
            const is_round = (opcode == 0b01010);
            const n_lanes: usize = (@as(usize, if (q) 16 else 8)) >> size;
            b.v128Const(0, 0);
            if (size == 2) {
                // 32-bit lanes widened to i64: (x + round) >> r works cleanly for ALL r in 1..32!
                for (0..n_lanes) |lane| {
                    ctx.getV(rn);
                    b.i32x4ExtractLane(@intCast(lane));
                    if (u) b.i64ExtendI32U() else b.i64ExtendI32S();
                    b.localSet(EmitCtx.l_t64_0);

                    ctx.getV(rm);
                    b.i32x4ExtractLane(@intCast(lane));
                    b.i32Const(24);
                    b.i32Shl();
                    b.i32Const(24);
                    b.i32ShrS();
                    b.localTee(EmitCtx.l_t32_0);
                    b.i32Const(0);
                    b.i32GeS();
                    b.if_(.i32);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(32);
                    b.i32LtS();
                    b.if_(.i32);
                    b.localGet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i64ExtendI32U();
                    b.i64Shl();
                    b.i32WrapI64();
                    b.else_();
                    b.i32Const(0);
                    b.end();
                    b.else_();
                    b.i32Const(0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Sub();
                    b.localTee(EmitCtx.l_t32_0); // r = -sh (1..128)
                    b.i32Const(32);
                    b.i32LeS();
                    b.if_(.i32);
                    b.localGet(EmitCtx.l_t64_0);
                    if (is_round) {
                        b.i64Const(1);
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(1);
                        b.i32Sub();
                        b.i64ExtendI32U();
                        b.i64Shl();
                        b.i64Add();
                    }
                    b.localGet(EmitCtx.l_t32_0);
                    b.i64ExtendI32U();
                    if (u) b.i64ShrU() else b.i64ShrS();
                    b.i32WrapI64();
                    b.else_();
                    if (is_round or u) {
                        b.i32Const(0);
                    } else {
                        b.localGet(EmitCtx.l_t64_0);
                        b.i64Const(63);
                        b.i64ShrS();
                        b.i32WrapI64();
                    }
                    b.end();
                    b.end();
                    b.i32x4ReplaceLane(@intCast(lane));
                }
                ctx.setV(rd);
                return true;
            } else if (size <= 1) {
                // 8-bit / 16-bit lanes widened to i32: (x + round) >> r works cleanly for ALL r in 1..esize!
                const esz_bits: i32 = @as(i32, 8) << size;
                for (0..n_lanes) |lane| {
                    ctx.getV(rn);
                    if (size == 0) {
                        if (u) b.i8x16ExtractLaneU(@intCast(lane)) else b.i8x16ExtractLaneS(@intCast(lane));
                    } else {
                        if (u) b.i16x8ExtractLaneU(@intCast(lane)) else b.i16x8ExtractLaneS(@intCast(lane));
                    }
                    b.localSet(EmitCtx.l_t32_1);

                    ctx.getV(rm);
                    if (size == 0) {
                        b.i8x16ExtractLaneS(@intCast(lane));
                    } else {
                        b.i16x8ExtractLaneU(@intCast(lane));
                        b.i32Const(24);
                        b.i32Shl();
                        b.i32Const(24);
                        b.i32ShrS();
                    }
                    b.localTee(EmitCtx.l_t32_0);
                    b.i32Const(0);
                    b.i32GeS();
                    b.if_(.i32);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(esz_bits);
                    b.i32LtS();
                    b.if_(.i32);
                    b.localGet(EmitCtx.l_t32_1);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Shl();
                    b.else_();
                    b.i32Const(0);
                    b.end();
                    b.else_();
                    b.i32Const(0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Sub();
                    b.localTee(EmitCtx.l_t32_0); // r = -sh
                    b.i32Const(esz_bits);
                    b.i32LeS();
                    b.if_(.i32);
                    b.localGet(EmitCtx.l_t32_1);
                    if (is_round) {
                        b.i32Const(1);
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(1);
                        b.i32Sub();
                        b.i32Shl();
                        b.i32Add();
                    }
                    b.localGet(EmitCtx.l_t32_0);
                    if (u) b.i32ShrU() else b.i32ShrS();
                    b.else_();
                    if (is_round or u) {
                        b.i32Const(0);
                    } else {
                        b.localGet(EmitCtx.l_t32_1);
                        b.i32Const(31);
                        b.i32ShrS();
                    }
                    b.end();
                    b.end();
                    if (size == 0) b.i8x16ReplaceLane(@intCast(lane)) else b.i16x8ReplaceLane(@intCast(lane));
                }
                ctx.setV(rd);
                return true;
            } else {
                // 64-bit lanes (.2D, q == 1)
                for (0..2) |lane| {
                    ctx.getV(rn);
                    b.i64x2ExtractLane(@intCast(lane));
                    b.localSet(EmitCtx.l_t64_0);
                    ctx.getV(rm);
                    b.i64x2ExtractLane(@intCast(lane));
                    b.i32WrapI64();
                    b.i32Const(24);
                    b.i32Shl();
                    b.i32Const(24);
                    b.i32ShrS();
                    b.localTee(EmitCtx.l_t32_0);
                    b.i32Const(0);
                    b.i32GeS();
                    b.if_(.i64);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(64);
                    b.i32LtS();
                    b.if_(.i64);
                    b.localGet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i64ExtendI32U();
                    b.i64Shl();
                    b.else_();
                    b.i64Const(0);
                    b.end();
                    b.else_();
                    b.i32Const(0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Sub();
                    b.localTee(EmitCtx.l_t32_0); // r = -sh
                    b.i32Const(64);
                    b.i32LtS();
                    b.if_(.i64);
                    b.localGet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i64ExtendI32U();
                    if (u) b.i64ShrU() else b.i64ShrS();
                    if (is_round) {
                        b.localGet(EmitCtx.l_t64_0);
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(1);
                        b.i32Sub();
                        b.i64ExtendI32U();
                        b.i64ShrU();
                        b.i64Const(1);
                        b.i64And();
                        b.i64Add();
                    }
                    b.else_();
                    if (is_round) {
                        if (u) {
                            b.localGet(EmitCtx.l_t32_0);
                            b.i32Const(64);
                            b.i32Eq();
                            b.if_(.i64);
                            b.localGet(EmitCtx.l_t64_0);
                            b.i64Const(63);
                            b.i64ShrU();
                            b.else_();
                            b.i64Const(0);
                            b.end();
                        } else {
                            b.i64Const(0);
                        }
                    } else if (u) {
                        b.i64Const(0);
                    } else {
                        b.localGet(EmitCtx.l_t64_0);
                        b.i64Const(63);
                        b.i64ShrS();
                    }
                    b.end();
                    b.end();
                    b.i64x2ReplaceLane(@intCast(lane));
                }
                ctx.setV(rd);
                return true;
            }
        }

        // ---- Integer ADD / SUB (opcode == 16) -------------------------------
        if (opcode == 0b10000) {
            if (size == 3 and !q) return false;
            ctx.getV(rn);
            ctx.getV(rm);
            const op: u32 = switch (size) {
                0 => if (u) 0x71 else 0x6e,
                1 => if (u) 0x91 else 0x8e,
                2 => if (u) 0xb1 else 0xae,
                3 => if (u) 0xd1 else 0xce,
            };
            b.simdOp(op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Integer CMEQ / CMTST (opcode == 17) ----------------------------
        if (opcode == 0b10001) {
            if (size == 3 and !q) return false;
            if (u) {
                // CMEQ
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(switch (size) {
                    0 => 0x23,
                    1 => 0x2d,
                    2 => 0x37,
                    3 => 0xd6,
                });
            } else {
                // CMTST: (vn & vm) != 0
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(0x4e); // v128.and
                b.v128Const(0, 0);
                b.simdOp(switch (size) {
                    0 => 0x24,
                    1 => 0x2e,
                    2 => 0x38,
                    3 => 0xd7,
                });
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Integer CMGT / CMHI (opcode == 6) & CMGE / CMHS (opcode == 7) --
        if (opcode == 0b00110 or opcode == 0b00111) {
            if (size == 3 and !q) return false;
            const is_ge = (opcode == 0b00111);
            if (size == 3 and u) {
                // Unsigned 64-bit compare via sign-bit flip + signed i64x2 compare!
                ctx.getV(rn);
                b.v128Const(0x8000_0000_0000_0000, 0x8000_0000_0000_0000);
                b.simdOp(0x51); // xor
                ctx.getV(rm);
                b.v128Const(0x8000_0000_0000_0000, 0x8000_0000_0000_0000);
                b.simdOp(0x51); // xor
                b.simdOp(if (is_ge) 0xdb else 0xd9); // i64x2.ge_s / gt_s
            } else {
                ctx.getV(rn);
                ctx.getV(rm);
                const op: u32 = switch (size) {
                    0 => if (u) (if (is_ge) 0x2c else 0x28) else (if (is_ge) 0x2b else 0x27),
                    1 => if (u) (if (is_ge) 0x36 else 0x32) else (if (is_ge) 0x35 else 0x31),
                    2 => if (u) (if (is_ge) 0x40 else 0x3c) else (if (is_ge) 0x3f else 0x3b),
                    3 => if (is_ge) 0xdb else 0xd9,
                };
                b.simdOp(op);
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Integer SMAX/UMAX (opcode == 12) & SMIN/UMIN (opcode == 13) ----
        if (opcode == 0b01100 or opcode == 0b01101) {
            if (size == 3) return false;
            const is_min = (opcode == 0b01101);
            ctx.getV(rn);
            ctx.getV(rm);
            const op: u32 = switch (size) {
                0 => if (is_min) (if (u) 0x77 else 0x76) else (if (u) 0x79 else 0x78),
                1 => if (is_min) (if (u) 0x97 else 0x96) else (if (u) 0x99 else 0x98),
                2 => if (is_min) (if (u) 0xb7 else 0xb6) else (if (u) 0xb9 else 0xb8),
                else => unreachable,
            };
            b.simdOp(op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Integer MUL (u=0, op=19) & MLA (u=0, op=18) / MLS (u=1, op=18) -
        if ((opcode == 0b10011 and !u) or opcode == 0b10010) {
            if (size != 1 and size != 2) return false; // 16-bit & 32-bit lanes
            const is_mul = (opcode == 0b10011);
            if (!is_mul) ctx.getV(rd);
            ctx.getV(rn);
            ctx.getV(rm);
            b.simdOp(if (size == 1) 0x95 else 0xb5); // i16x8.mul / i32x4.mul
            if (!is_mul) {
                const acc_op: u32 = if (size == 1) (if (u) 0x91 else 0x8e) else (if (u) 0xb1 else 0xae);
                b.simdOp(acc_op);
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Integer SMAXP/UMAXP (opcode == 20) & SMINP/UMINP (opcode == 21)
        if ((opcode == 0b10100 or opcode == 0b10101) and size <= 2) {
            const is_min = (opcode == 0b10101);
            const esz: u8 = @as(u8, 1) << size;
            if (!q) {
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
                b.localSet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            } else {
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            }
            const op: u32 = switch (size) {
                0 => if (is_min) (if (u) 0x77 else 0x76) else (if (u) 0x79 else 0x78),
                1 => if (is_min) (if (u) 0x97 else 0x96) else (if (u) 0x99 else 0x98),
                2 => if (is_min) (if (u) 0xb7 else 0xb6) else (if (u) 0xb9 else 0xb8),
                else => unreachable,
            };
            b.simdOp(op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Integer ADDP (u=0, opcode == 23) -------------------------------
        if (!u and opcode == 0b10111) {
            if (size == 3 and !q) return false;
            const esz: u8 = @as(u8, 1) << size;
            if (!q) {
                // Narrow 64-bit vector: pack low 8 bytes of Vn and low 8 bytes of Vm!
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
                b.localSet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            } else {
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            }
            b.simdOp(switch (size) {
                0 => 0x6e,
                1 => 0x8e,
                2 => 0xae,
                3 => 0xce,
            });
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ---- Vector FP Three-Same (FADD/FSUB/FMUL/FDIV/FMLA/FMLS/FMIN/FMAX/FCMP/FACG/FADDP)
        const sz_hi = (size >> 1) & 1;
        const is_f64 = (size & 1) != 0;
        // Guard instead of early `return false` so integer `.4H` (`size=1, q=0`) ops
        // handled in later sections (e.g. SQDMULH / SQRDMULH .4H) are never shadowed!
        if (!is_f64 or q) {

        // FADD (u=0, sz_hi=0, op=26), FSUB (u=0, sz_hi=1, op=26), FMUL (u=1, sz_hi=0, op=27), FDIV (u=1, sz_hi=0, op=31)
        if ((!u and opcode == 0b11010) or
            (u and sz_hi == 0 and (opcode == 0b11011 or opcode == 0b11111)))
        {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            getVFp(ctx, rm, is_f64);
            const fp_op: u32 = if (!u)
                (if (sz_hi == 0) (if (is_f64) 0xf0 else 0xe4) else (if (is_f64) 0xf1 else 0xe5))
            else if (opcode == 0b11011)
                (if (is_f64) 0xf2 else 0xe6)
            else
                (if (is_f64) 0xf3 else 0xe7);
            b.simdOp(fp_op);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // FMLA (u=0, sz_hi=0, op=25) / FMLS (u=0, sz_hi=1, op=25) via relaxed_madd / nmadd!
        if (!u and opcode == 0b11001 and ctx.canFuse()) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            getVFp(ctx, rm, is_f64);
            getVFp(ctx, rd, is_f64);
            const fma_op: u32 = if (sz_hi == 0)
                (if (is_f64) 0x107 else 0x105) // relaxed_madd: a*b + c
            else
                (if (is_f64) 0x108 else 0x106); // relaxed_nmadd: c - a*b
            emitFma(ctx, fma_op, if (q) .four else .two);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // FRECPS (u=0, sz_hi=0, op=31): 2.0 - a*b; FRSQRTS (u=0, sz_hi=1, op=31): (3.0 - a*b) * 0.5
        if (!u and opcode == 0b11111 and ctx.canFuse()) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            getVFp(ctx, rm, is_f64);
            if (is_f64) {
                const c: u64 = if (sz_hi == 0) @bitCast(@as(f64, 2.0)) else @bitCast(@as(f64, 3.0));
                b.v128Const(c, c);
                emitFma(ctx, 0x108, .two);
                if (sz_hi != 0) emitHalveStep(ctx, true);
            } else {
                const c32: u32 = if (sz_hi == 0) @bitCast(@as(f32, 2.0)) else @bitCast(@as(f32, 3.0));
                const c64: u64 = @as(u64, c32) | (@as(u64, c32) << 32);
                b.v128Const(c64, c64);
                emitFma(ctx, 0x106, if (q) .four else .two);
                if (sz_hi != 0) emitHalveStep(ctx, false);
            }
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // FMAX/FMIN (u=0, op=30) & FMAXNM/FMINNM (u=0, op=24)
        if (!u and (opcode == 0b11110 or opcode == 0b11000)) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            getVFp(ctx, rm, is_f64);
            const mm_op: u32 = if (sz_hi == 0)
                (if (is_f64) 0xf5 else 0xe9) // max
            else
                (if (is_f64) 0xf4 else 0xe8); // min
            b.simdOp(mm_op);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // FCMEQ (u=0, sz_hi=0, op=28), FCMGE (u=1, sz_hi=0, op=28), FCMGT (u=1, sz_hi=1, op=28)
        if (opcode == 0b11100 and (u or sz_hi == 0)) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            getVFp(ctx, rm, is_f64);
            const cmp_op: u32 = if (!u)
                (if (is_f64) 0x47 else 0x41) // eq
            else if (sz_hi == 0)
                (if (is_f64) 0x4c else 0x46) // ge
            else
                (if (is_f64) 0x4a else 0x44); // gt
            b.simdOp(cmp_op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // FACGE (u=1, sz_hi=0, op=29), FACGT (u=1, sz_hi=1, op=29): |a| >= |b| / |a| > |b|
        if (u and opcode == 0b11101) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            b.simdOp(if (is_f64) 0xec else 0xe0); // f64x2.abs / f32x4.abs
            getVFp(ctx, rm, is_f64);
            b.simdOp(if (is_f64) 0xec else 0xe0); // f64x2.abs / f32x4.abs
            const cmp_op: u32 = if (sz_hi == 0)
                (if (is_f64) 0x4c else 0x46) // ge
            else
                (if (is_f64) 0x4a else 0x44); // gt
            b.simdOp(cmp_op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // FABD (u=1, sz_hi=1, op=26): |a - b|
        if (u and sz_hi == 1 and opcode == 0b11010) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            getVFp(ctx, rm, is_f64);
            b.simdOp(if (is_f64) 0xf1 else 0xe5); // sub
            b.simdOp(if (is_f64) 0xec else 0xe0); // abs
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // FADDP (u=1, sz_hi=0, op=26)
        if (u and sz_hi == 0 and opcode == 0b11010) {
            if (!ctx.fpcr_rn) return false;
            const esz: u8 = if (is_f64) 8 else 4;
            if (!q) {
                getVFp(ctx, rn, is_f64);
                getVFp(ctx, rm, is_f64);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
                b.localSet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp1);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                b.localGet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp1);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            } else {
                getVFp(ctx, rn, is_f64);
                b.localSet(ctx.v_tmp0);
                getVFp(ctx, rm, is_f64);
                b.localSet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp1);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp1);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            }
            b.simdOp(if (is_f64) 0xf0 else 0xe4);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }
        }
    }

    // =========================================================================
    // 3. ADVSIMD TWO-REG MISC (REV, NOT, CNT, ABS, NEG, CM#0, XTN, ADDLP, Vec FP)
    // =========================================================================
    if ((insn & 0x9f3e_0c00) == 0x0e20_0800) {
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const opcode: u5 = @truncate((insn >> 12) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        // CNT (u=0, size=0, op=5) / NOT (u=1, size=0, op=5)
        if (opcode == 0b00101 and size == 0) {
            ctx.getV(rn);
            b.simdOp(if (u) 0x4d else 0x62); // v128.not / i8x16.popcnt
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // RBIT (u=1, size=1, op=5): reverse bits in each byte via 16-byte nibble swizzle LUT!
        if (u and size == 1 and opcode == 0b00101) {
            ctx.getV(rn);
            b.localSet(ctx.v_tmp0);
            b.v128Const(0x0e06_0a02_0c04_0800, 0x0f07_0b03_0d05_0901);
            b.localTee(ctx.v_tmp1);
            b.localGet(ctx.v_tmp0);
            b.v128Const(0x0f0f_0f0f_0f0f_0f0f, 0x0f0f_0f0f_0f0f_0f0f);
            b.simdOp(0x4e); // v128.and
            b.simdOp(0x0e); // i8x16.swizzle
            b.i32Const(4);
            b.simdOp(0x6b); // i8x16.shl
            b.localGet(ctx.v_tmp1);
            b.localGet(ctx.v_tmp0);
            b.i32Const(4);
            b.simdOp(0x6d); // i8x16.shr_u
            b.simdOp(0x0e); // i8x16.swizzle
            b.simdOp(0x50); // v128.or
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // SQABS (u=0, op=7) / SQNEG (u=1, op=7)
        if (opcode == 0b00111) {
            if (size == 3 and !q) return false;
            switch (size) {
                0, 1 => {
                    const sub_sat_s: u32 = if (size == 0) 0x72 else 0x92;
                    const max_s: u32 = if (size == 0) 0x78 else 0x98;
                    if (u) {
                        b.v128Const(0, 0);
                        ctx.getV(rn);
                        b.simdOp(sub_sat_s);
                    } else {
                        ctx.getV(rn);
                        b.localTee(ctx.v_tmp0);
                        b.v128Const(0, 0);
                        b.localGet(ctx.v_tmp0);
                        b.simdOp(sub_sat_s);
                        b.simdOp(max_s);
                    }
                },
                2 => {
                    ctx.getV(rn);
                    b.localTee(ctx.v_tmp0);
                    b.simdOp(if (u) 0xa1 else 0xa0); // i32x4.neg / i32x4.abs
                    b.localGet(ctx.v_tmp0);
                    b.v128Const(0x8000_0000_8000_0000, 0x8000_0000_8000_0000);
                    b.simdOp(0x37); // i32x4.eq (-1 where INT32_MIN)
                    b.simdOp(0xae); // i32x4.add (0x80000000 + -1 = 0x7fffffff)
                },
                3 => {
                    ctx.getV(rn);
                    b.localTee(ctx.v_tmp0);
                    b.simdOp(if (u) 0xc1 else 0xc0); // i64x2.neg / i64x2.abs
                    b.localGet(ctx.v_tmp0);
                    b.v128Const(0x8000_0000_0000_0000, 0x8000_0000_0000_0000);
                    b.simdOp(0xd6); // i64x2.eq (-1 where INT64_MIN)
                    b.simdOp(0xce); // i64x2.add
                },
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // CLS (u=0, op=4, size<=2) / CLZ (u=1, op=4, size<=2)
        if (opcode == 0b00100 and size <= 2) {
            const lanes: usize = (@as(usize, if (q) 16 else 8)) >> size;
            ctx.getV(rn);
            b.localSet(ctx.v_tmp0);
            b.v128Const(0, 0);
            for (0..lanes) |lane| {
                const l: u8 = @intCast(lane);
                b.localGet(ctx.v_tmp0);
                if (u) {
                    // CLZ
                    switch (size) {
                        0 => {
                            b.i8x16ExtractLaneU(l);
                            b.i32Const(24);
                            b.i32Shl();
                            b.u32Const(0x0080_0000);
                            b.i32Or();
                            b.i32Clz();
                            b.i8x16ReplaceLane(l);
                        },
                        1 => {
                            b.i16x8ExtractLaneU(l);
                            b.i32Const(16);
                            b.i32Shl();
                            b.u32Const(0x0000_8000);
                            b.i32Or();
                            b.i32Clz();
                            b.i16x8ReplaceLane(l);
                        },
                        2 => {
                            b.i32x4ExtractLane(l);
                            b.i32Clz();
                            b.i32x4ReplaceLane(l);
                        },
                        else => unreachable,
                    }
                } else {
                    // CLS: count leading copies of sign bit minus 1
                    switch (size) {
                        0 => b.i8x16ExtractLaneS(l),
                        1 => b.i16x8ExtractLaneS(l),
                        2 => b.i32x4ExtractLane(l),
                        else => unreachable,
                    }
                    b.localTee(EmitCtx.l_t32_0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(31);
                    b.i32ShrS();
                    b.i32Xor();
                    switch (size) {
                        0 => {
                            b.i32Const(24);
                            b.i32Shl();
                            b.u32Const(0x0080_0000);
                            b.i32Or();
                            b.i32Clz();
                            b.i32Const(1);
                            b.i32Sub();
                            b.i8x16ReplaceLane(l);
                        },
                        1 => {
                            b.i32Const(16);
                            b.i32Shl();
                            b.u32Const(0x0000_8000);
                            b.i32Or();
                            b.i32Clz();
                            b.i32Const(1);
                            b.i32Sub();
                            b.i16x8ReplaceLane(l);
                        },
                        2 => {
                            b.i32Clz();
                            b.i32Const(1);
                            b.i32Sub();
                            b.i32x4ReplaceLane(l);
                        },
                        else => unreachable,
                    }
                }
            }
            ctx.setV(rd);
            return true;
        }

        // REV64 (u=0, op=0, size<=2), REV32 (u=1, op=0, size<=1), REV16 (u=0, op=1, size==0)
        if ((!u and opcode == 0b00000 and size <= 2) or
            (u and opcode == 0b00000 and size <= 1) or
            (!u and opcode == 0b00001 and size == 0))
        {
            const block_bytes: u8 = if (opcode == 1) 2 else if (u) 4 else 8;
            const esz: u8 = @as(u8, 1) << size;
            var lanes: [16]u8 = undefined;
            for (0..16) |i| {
                const blk_start = (i / block_bytes) * block_bytes;
                const in_blk = i % block_bytes;
                const elem_idx = in_blk / esz;
                const elem_off = in_blk % esz;
                const rev_elem = (block_bytes / esz) - 1 - elem_idx;
                lanes[i] = @intCast(blk_start + rev_elem * esz + elem_off);
            }
            ctx.getV(rn);
            ctx.getV(rn);
            b.i8x16Shuffle(lanes);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // ABS (u=0, op=11) / NEG (u=1, op=11)
        if (opcode == 0b01011) {
            if (size == 3 and !q) return false;
            ctx.getV(rn);
            b.simdOp(switch (size) {
                0 => if (u) 0x61 else 0x60,
                1 => if (u) 0x81 else 0x80,
                2 => if (u) 0xa1 else 0xa0,
                3 => if (u) 0xc1 else 0xc0,
            });
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // Integer compare with zero: CMGT#0(u=0,op=8), CMGE#0(u=1,op=8), CMEQ#0(u=0,op=9), CMLE#0(u=1,op=9), CMLT#0(u=0,op=10)
        if ((opcode == 0b01000) or (opcode == 0b01001) or (opcode == 0b01010 and !u)) {
            if (size == 3 and !q) return false;
            ctx.getV(rn);
            b.v128Const(0, 0);
            const op: u32 = switch (opcode) {
                0b01000 => switch (size) { // CMGT / CMGE
                    0 => if (u) 0x2b else 0x27,
                    1 => if (u) 0x35 else 0x31,
                    2 => if (u) 0x3f else 0x3b,
                    3 => if (u) 0xdb else 0xd9,
                },
                0b01001 => switch (size) { // CMEQ / CMLE
                    0 => if (u) 0x29 else 0x23,
                    1 => if (u) 0x33 else 0x2d,
                    2 => if (u) 0x3d else 0x37,
                    3 => if (u) 0xda else 0xd6,
                },
                0b01010 => switch (size) { // CMLT
                    0 => 0x25,
                    1 => 0x2f,
                    2 => 0x39,
                    3 => 0xd8,
                },
                else => unreachable,
            };
            b.simdOp(op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // XTN / XTN2 (u=0, op=18, size<=2)
        if (!u and opcode == 0b10010 and size <= 2) {
            const narrow_sz: u8 = @as(u8, 1) << size;
            const wide_sz: u8 = narrow_sz * 2;
            const count: usize = 8 / narrow_sz;
            var lanes: [16]u8 = @splat(0);
            if (!q) {
                for (0..count) |e| {
                    for (0..narrow_sz) |bi| {
                        lanes[e * narrow_sz + bi] = @intCast(e * wide_sz + bi);
                    }
                }
                for (8..16) |i| lanes[i] = 16; // zero from second operand
                ctx.getV(rn);
                b.v128Const(0, 0);
                b.i8x16Shuffle(lanes);
            } else {
                // XTN2: keep lower 8 bytes of Vd, pack narrowed Vn into upper 8 bytes!
                for (0..8) |i| lanes[i] = @intCast(i);
                for (0..count) |e| {
                    for (0..narrow_sz) |bi| {
                        lanes[8 + e * narrow_sz + bi] = @intCast(16 + e * wide_sz + bi);
                    }
                }
                ctx.getV(rd);
                ctx.getV(rn);
                b.i8x16Shuffle(lanes);
            }
            ctx.setV(rd);
            return true;
        }

        // SADDLP/UADDLP (op=2) & SADALP/UADALP (op=6), size <= 2
        if ((opcode == 0b00010 or opcode == 0b00110) and size <= 2) {
            const acc = (opcode == 0b00110);
            const esz: u8 = @as(u8, 1) << size;
            if (acc) ctx.getV(rd);
            // Separate even & odd narrow elements into low halves of two vectors, widen, and add!
            var even_lanes: [16]u8 = @splat(0);
            var odd_lanes: [16]u8 = @splat(0);
            const pairs: usize = (if (q) @as(usize, 16) else @as(usize, 8)) / (esz * 2);
            for (0..pairs) |p| {
                for (0..esz) |bi| {
                    even_lanes[p * esz + bi] = @intCast(p * 2 * esz + bi);
                    odd_lanes[p * esz + bi] = @intCast(p * 2 * esz + esz + bi);
                }
            }
            const ext_low: u32 = switch (size) {
                0 => if (u) 0x89 else 0x87,
                1 => if (u) 0xa9 else 0xa7,
                2 => if (u) 0xc9 else 0xc7,
                else => unreachable,
            };
            const add_wide: u32 = switch (size) {
                0 => 0x8e,
                1 => 0xae,
                2 => 0xce,
                else => unreachable,
            };
            ctx.getV(rn);
            ctx.getV(rn);
            b.i8x16Shuffle(even_lanes);
            b.simdOp(ext_low);
            ctx.getV(rn);
            ctx.getV(rn);
            b.i8x16Shuffle(odd_lanes);
            b.simdOp(ext_low);
            b.simdOp(add_wide);
            if (acc) b.simdOp(add_wide);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // SQXTN/SQXTN2 (u=0, op=20), UQXTN/UQXTN2 (u=1, op=20), SQXTUN/SQXTUN2 (u=1, op=18), size <= 1
        // MUST run BEFORE `if (is_f64 and !q) return false` so `size=1, q=0` (.4H) is handled!
        if (size <= 1 and (opcode == 0b10100 or (u and opcode == 0b10010))) {
            const is_uqxtn = u and opcode == 0b10100;
            const is_sqxtun = u and opcode == 0b10010;
            ctx.getV(rn);
            if (is_uqxtn) {
                if (size == 0) {
                    b.v128Const(0x00ff_00ff_00ff_00ff, 0x00ff_00ff_00ff_00ff);
                    b.simdOp(0x97); // i16x8.min_u
                } else {
                    b.v128Const(0x0000_ffff_0000_ffff, 0x0000_ffff_0000_ffff);
                    b.simdOp(0xb7); // i32x4.min_u
                }
            }
            b.v128Const(0, 0);
            const narrow_op: u32 = if (size == 0)
                (if (is_uqxtn or is_sqxtun) 0x66 else 0x65) // i8x16.narrow_i16x8_{u,s}
            else
                (if (is_uqxtn or is_sqxtun) 0x86 else 0x85); // i16x8.narrow_i32x4_{u,s}
            b.simdOp(narrow_op);
            if (q) {
                b.localSet(ctx.v_tmp0);
                ctx.getV(rd);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
            }
            ctx.setV(rd);
            return true;
        }

        // SHLL / SHLL2 (u=1, op=19, size <= 2): widen + shift left by esize
        if (u and opcode == 0b10011 and size <= 2) {
            ctx.getV(rn);
            b.simdOp(switch (size) {
                0 => if (q) 0x8a else 0x89, // i16x8.extend_{high,low}_i8x16_u
                1 => if (q) 0xaa else 0xa9, // i32x4.extend_{high,low}_i16x8_u
                2 => if (q) 0xca else 0xc9, // i64x2.extend_{high,low}_i32x4_u
                else => unreachable,
            });
            b.i32Const(@as(i32, 8) << size);
            b.simdOp(switch (size) {
                0 => 0x8b, // i16x8.shl
                1 => 0xab, // i32x4.shl
                2 => 0xcb, // i64x2.shl
                else => unreachable,
            });
            ctx.setV(rd);
            return true;
        }

        // FCVTL / FCVTL2 (u=0, size=1, op=23): f32 -> f64 (q=0 low, q=1 high!)
        if (!u and size == 1 and opcode == 0b10111) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, false);
            if (q) {
                b.localTee(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
            }
            b.simdOp(0x5f); // f64x2.promote_low_f32x4
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, true, true);
            return true;
        }

        // FCVTN / FCVTN2 (u=0, size=1, op=22): f64 -> f32 (q=0 low, q=1 high!)
        if (!u and size == 1 and opcode == 0b10110) {
            if (!ctx.fpcr_rn) return false;
            // FCVTN2 reads Vd in one of two ways through; both must find it in its local.
            if (q) ctx.flushAllSha1Scalar();
            getVFp(ctx, rn, true);
            b.simdOp(0x5e); // f32x4.demote_f64x2_zero
            if (ctx.fpcr_fz) emitFlushSubnormalVec(b, ctx.v_tmp1, false);
            b.localSet(ctx.v_tmp0);
            const saved_fl = ctx.saveFlags();
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.simdOp(0x41); // f32x4.eq (lanes 2,3 are 0.0 -> non-NaN)
            if (ctx.fpcr_fz) {
                b.localGet(ctx.v_tmp0);
                b.v128Const(0x7fff_ffff_7fff_ffff, 0x7fff_ffff_7fff_ffff);
                b.simdOp(0x4e);
                b.v128Const(0x0080_0000_0080_0000, 0x0080_0000_0080_0000);
                b.simdOp(0x38); // i32x4.ne (not ±min_normal)
                b.simdOp(0x4e);
            }
            b.simdOp(0xa3); // i32x4.all_true
            b.ifHot(.void);
            if (!q) {
                b.localGet(ctx.v_tmp0);
                ctx.setV(rd);
            } else {
                ctx.getV(rd);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
                ctx.setV(rd);
            }
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
            ctx.restoreFlags(saved_fl);
            return true;
        }

        // Vector FP Two-Reg Misc
        const sz_hi = (size >> 1) & 1;
        const is_f64 = (size & 1) != 0;
        if (is_f64 and !q) return false;

        // Vector FRINT{N,M,P,Z,A,X,I} (op=24/25)
        if ((!u and (opcode == 0b11000 or opcode == 0b11001)) or (u and (opcode == 0b11001 or (sz_hi == 0 and opcode == 0b11000)))) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            if (u and sz_hi == 0 and opcode == 0b11000) {
                // FRINTA: trunc(x + copysign(prev_below_half, x))
                b.localTee(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                if (is_f64) {
                    b.v128Const(0x8000_0000_0000_0000, 0x8000_0000_0000_0000);
                    b.simdOp(0x4e);
                    b.v128Const(0x3fdf_ffff_ffff_ffff, 0x3fdf_ffff_ffff_ffff);
                    b.simdOp(0x50);
                    b.simdOp(0xf0); // f64x2.add
                    b.simdOp(0x7a); // f64x2.trunc
                } else {
                    b.v128Const(0x8000_0000_8000_0000, 0x8000_0000_8000_0000);
                    b.simdOp(0x4e);
                    b.v128Const(0x3eff_ffff_3eff_ffff, 0x3eff_ffff_3eff_ffff);
                    b.simdOp(0x50);
                    b.simdOp(0xe4); // f32x4.add
                    b.simdOp(0x69); // f32x4.trunc
                }
            } else {
                const rint_op: u32 = if (u)
                    (if (is_f64) 0x94 else 0x6a) // FRINTX/FRINTI under RMode==RN -> nearest_even
                else if (sz_hi == 0 and opcode == 0b11000)
                    (if (is_f64) 0x94 else 0x6a) // FRINTN (nearest)
                else if (sz_hi == 0 and opcode == 0b11001)
                    (if (is_f64) 0x75 else 0x68) // FRINTM (floor)
                else if (sz_hi == 1 and opcode == 0b11000)
                    (if (is_f64) 0x74 else 0x67) // FRINTP (ceil)
                else
                    (if (is_f64) 0x7a else 0x69); // FRINTZ (trunc)
                b.simdOp(rint_op);
            }
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // FABS (u=0, sz_hi=1, op=15) / FNEG (u=1, sz_hi=1, op=15) — exact even for NaN!
        if (sz_hi == 1 and opcode == 0b01111) {
            ctx.getV(rn);
            b.simdOp(if (u) (if (is_f64) 0xed else 0xe1) else (if (is_f64) 0xec else 0xe0));
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // FSQRT (u=1, sz_hi=1, op=31)
        if (u and sz_hi == 1 and opcode == 0b11111) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            b.simdOp(if (is_f64) 0xef else 0xe3);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // SCVTF (u=0, sz_hi=0, op=29) / UCVTF (u=1, sz_hi=0, op=29)
        if (sz_hi == 0 and opcode == 0b11101) {
            if (!ctx.fpcr_rn) return false;
            if (!is_f64) {
                ctx.getV(rn);
                b.simdOp(if (u) 0xfb else 0xfa); // f32x4.convert_i32x4_u / s
                clearUpperIfNotQ(b, q);
                ctx.setV(rd);
            } else {
                // 2D: convert 2 i64 lanes to f64
                b.v128Const(0, 0);
                ctx.getV(rn);
                b.i64x2ExtractLane(0);
                if (u) b.f64ConvertI64U() else b.f64ConvertI64S();
                b.f64x2ReplaceLane(0);
                ctx.getV(rn);
                b.i64x2ExtractLane(1);
                if (u) b.f64ConvertI64U() else b.f64ConvertI64S();
                b.f64x2ReplaceLane(1);
                ctx.setV(rd);
            }
            return true;
        }

        // FCVT{N,M,P,Z,A}{S,U} (op=26/27 or sz_hi=0,op=28): vector FP -> integer saturating!
        if (opcode == 0b11010 or opcode == 0b11011 or (sz_hi == 0 and opcode == 0b11100)) {
            if (!ctx.fpcr_rn) return false;
            const is_away = (opcode == 0b11100);
            // sz_hi=0,op=26 -> N; sz_hi=0,op=27 -> M; sz_hi=1,op=26 -> P; sz_hi=1,op=27 -> Z; sz_hi=0,op=28 -> A
            if (!is_f64) {
                getVFp(ctx, rn, false);
                if (is_away) {
                    b.localTee(ctx.v_tmp0);
                    b.localGet(ctx.v_tmp0);
                    b.v128Const(0x8000_0000_8000_0000, 0x8000_0000_8000_0000);
                    b.simdOp(0x4e);
                    b.v128Const(0x3eff_ffff_3eff_ffff, 0x3eff_ffff_3eff_ffff);
                    b.simdOp(0x50);
                    b.simdOp(0xe4); // f32x4.add
                } else if (sz_hi == 0 and opcode == 0b11010) b.simdOp(0x6a) // f32x4.nearest
                else if (sz_hi == 0 and opcode == 0b11011) b.simdOp(0x68) // f32x4.floor
                else if (sz_hi == 1 and opcode == 0b11010) b.simdOp(0x67); // f32x4.ceil
                b.simdOp(if (u) 0xf9 else 0xf8); // i32x4.trunc_sat_f32x4_u / s
                clearUpperIfNotQ(b, q);
                ctx.setV(rd);
            } else {
                getVFp(ctx, rn, true);
                b.localSet(ctx.v_tmp0);
                b.v128Const(0, 0);
                inline for (0..2) |lane| {
                    b.localGet(ctx.v_tmp0);
                    b.f64x2ExtractLane(@intCast(lane));
                    if (is_away) {
                        b.localTee(ctx.f64_loc0);
                        b.f64Const(@bitCast(@as(u64, 0x3fdf_ffff_ffff_ffff)));
                        b.localGet(ctx.f64_loc0);
                        b.f64Copysign();
                        b.f64Add();
                    } else if (sz_hi == 0 and opcode == 0b11010) b.f64Nearest()
                    else if (sz_hi == 0 and opcode == 0b11011) b.f64Floor()
                    else if (sz_hi == 1 and opcode == 0b11010) b.f64Ceil();
                    if (u) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                    b.i64x2ReplaceLane(@intCast(lane));
                }
                ctx.setV(rd);
            }
            return true;
        }

        // Vector FP compare with zero: FCMGT(u=0,op=12), FCMGE(u=1,op=12), FCMEQ(u=0,op=13), FCMLE(u=1,op=13), FCMLT(u=0,op=14)
        if (sz_hi == 1 and (opcode == 0b01100 or opcode == 0b01101 or (opcode == 0b01110 and !u))) {
            if (!ctx.fpcr_rn) return false;
            getVFp(ctx, rn, is_f64);
            b.v128Const(0, 0);
            const cmp_op: u32 = switch (opcode) {
                0b01100 => if (u) (if (is_f64) 0x4c else 0x46) else (if (is_f64) 0x4a else 0x44),
                0b01101 => if (u) (if (is_f64) 0x4b else 0x45) else (if (is_f64) 0x47 else 0x41),
                0b01110 => if (is_f64) 0x49 else 0x43,
                else => unreachable,
            };
            b.simdOp(cmp_op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }
    }

    // =========================================================================
    // 4. ADVSIMD PERMUTE (ZIP1/2, UZP1/2, TRN1/2) & EXT
    // =========================================================================
    if ((insn & 0xbf20_8c00) == 0x0e00_0800) {
        const q = ((insn >> 30) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const opcode: u3 = @truncate((insn >> 12) & 7);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (size == 3 and !q) return false;
        if (opcode == 0 or opcode == 4) return false;

        const esz: u8 = @as(u8, 1) << size;
        const total_bytes: usize = if (q) 16 else 8;
        const n_elems: usize = total_bytes / esz;
        var lanes: [16]u8 = @splat(0);

        switch (opcode) {
            1, 5 => { // UZP1 (even), UZP2 (odd)
                const odd: usize = if (opcode == 5) 1 else 0;
                const half = n_elems / 2;
                for (0..half) |e| {
                    for (0..esz) |bi| {
                        lanes[e * esz + bi] = @intCast((e * 2 + odd) * esz + bi);
                        lanes[(half + e) * esz + bi] = @intCast(16 + (e * 2 + odd) * esz + bi);
                    }
                }
            },
            2, 6 => { // TRN1 (even), TRN2 (odd)
                const odd: usize = if (opcode == 6) 1 else 0;
                const pairs = n_elems / 2;
                for (0..pairs) |p| {
                    for (0..esz) |bi| {
                        lanes[(p * 2) * esz + bi] = @intCast((p * 2 + odd) * esz + bi);
                        lanes[(p * 2 + 1) * esz + bi] = @intCast(16 + (p * 2 + odd) * esz + bi);
                    }
                }
            },
            3, 7 => { // ZIP1 (low), ZIP2 (high)
                const base_e: usize = if (opcode == 7) n_elems / 2 else 0;
                const pairs = n_elems / 2;
                for (0..pairs) |p| {
                    for (0..esz) |bi| {
                        lanes[(p * 2) * esz + bi] = @intCast((base_e + p) * esz + bi);
                        lanes[(p * 2 + 1) * esz + bi] = @intCast(16 + (base_e + p) * esz + bi);
                    }
                }
            },
            else => unreachable,
        }
        ctx.getV(rn);
        ctx.getV(rm);
        b.i8x16Shuffle(lanes);
        clearUpperIfNotQ(b, q);
        ctx.setV(rd);
        return true;
    }

    // ---- EXT Vd.<8B/16B>, Vn.<T>, Vm.<T>, #index ----------------------------
    if ((insn & 0xbfe0_8400) == 0x2e00_0000) {
        const q = ((insn >> 30) & 1) != 0;
        const imm4: u8 = @truncate((insn >> 11) & 0xf);
        if (!q and imm4 >= 8) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const width: u8 = if (q) 16 else 8;
        var lanes: [16]u8 = @splat(0);
        for (0..width) |i| {
            const idx: u8 = @as(u8, @intCast(i)) + imm4;
            lanes[i] = if (idx < width) idx else (16 + (idx - width));
        }
        ctx.getV(rn);
        ctx.getV(rm);
        b.i8x16Shuffle(lanes);
        clearUpperIfNotQ(b, q);
        ctx.setV(rd);
        return true;
    }

    // =========================================================================
    // 5. ADVSIMD COPY (DUP gen/elem, UMOV/SMOV B/H/S/D, INS gen/elem)
    // =========================================================================
    if ((insn & 0x9fe0_8400) == 0x0e00_0400) {
        const q = ((insn >> 30) & 1) != 0;
        const op = ((insn >> 29) & 1) != 0;
        const imm5: u5 = @truncate((insn >> 16) & 0x1f);
        if (imm5 == 0) return false;
        const imm4: u4 = @truncate((insn >> 11) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const tz: u3 = @intCast(@ctz(imm5));
        if (tz > 3) return false;
        const lane: u8 = @truncate(imm5 >> @intCast(tz + 1));

        if (!op) {
            switch (imm4) {
                0 => { // DUP (element)
                    if (tz == 3 and !q) return false;
                    pushBroadcastElem(ctx, rn, lane, @as(u8, 1) << @intCast(tz));
                    clearUpperIfNotQ(b, q);
                    ctx.setV(rd);
                    return true;
                },
                1 => { // DUP (general)
                    if (tz == 3 and !q) return false;
                    switch (tz) {
                        0 => { ctx.getW(rn); b.simdOp(0x0f); },
                        1 => { ctx.getW(rn); b.simdOp(0x10); },
                        2 => { ctx.getW(rn); b.simdOp(0x11); },
                        3 => { ctx.getX(rn); b.simdOp(0x12); },
                        else => unreachable,
                    }
                    clearUpperIfNotQ(b, q);
                    ctx.setV(rd);
                    return true;
                },
                3 => { // INS (general): Q must be 1
                    if (!q) return false;
                    ctx.getV(rd);
                    switch (tz) {
                        0 => { ctx.getW(rn); b.i8x16ReplaceLane(lane); },
                        1 => { ctx.getW(rn); b.i16x8ReplaceLane(lane); },
                        2 => { ctx.getW(rn); b.i32x4ReplaceLane(lane); },
                        3 => { ctx.getX(rn); b.i64x2ReplaceLane(lane); },
                        else => unreachable,
                    }
                    ctx.setV(rd);
                    return true;
                },
                5 => { // SMOV (B/H/S -> Wd if !q, Xd if q)
                    if (tz == 3 or (tz == 2 and !q)) return false;
                    if (rd == 31) return true;
                    ctx.getV(rn);
                    switch (tz) {
                        0 => b.i8x16ExtractLaneS(lane),
                        1 => b.i16x8ExtractLaneS(lane),
                        2 => b.i32x4ExtractLane(lane),
                        else => unreachable,
                    }
                    if (q) b.i64ExtendI32S() else b.i64ExtendI32U();
                    ctx.setX(rd);
                    return true;
                },
                7 => { // UMOV (B/H/S when !q, D when q)
                    if ((tz == 3 and !q) or (tz < 3 and q)) return false;
                    if (rd == 31) return true;
                    ctx.getV(rn);
                    switch (tz) {
                        0 => { b.i8x16ExtractLaneU(lane); b.i64ExtendI32U(); },
                        1 => { b.i16x8ExtractLaneU(lane); b.i64ExtendI32U(); },
                        2 => { b.i32x4ExtractLane(lane); b.i64ExtendI32U(); },
                        3 => b.i64x2ExtractLane(lane),
                        else => unreachable,
                    }
                    ctx.setX(rd);
                    return true;
                },
                else => return false,
            }
        } else if (q) {
            // INS (element): Vd.<T>[dst] = Vn.<T>[src] via single i8x16.shuffle!
            const esz: u8 = @as(u8, 1) << @intCast(tz);
            const src_lane: u8 = @truncate(imm4 >> @intCast(tz));
            var lanes: [16]u8 = undefined;
            for (0..16) |i| lanes[i] = @intCast(i);
            for (0..esz) |bi| {
                lanes[lane * esz + bi] = 16 + src_lane * esz + @as(u8, @intCast(bi));
            }
            ctx.getV(rd);
            ctx.getV(rn);
            b.i8x16Shuffle(lanes);
            ctx.setV(rd);
            return true;
        }
    }

    // =========================================================================
    // 6. ADVSIMD MODIFIED IMMEDIATE (MOVI / MVNI / ORR / BIC / FMOV imm)
    // =========================================================================
    if ((insn & 0x9ff8_0c00) == 0x0f00_0400) {
        const q = ((insn >> 30) & 1) != 0;
        const op = ((insn >> 29) & 1) != 0;
        const cmode: u4 = @truncate((insn >> 12) & 0xf);
        const abc: u8 = @truncate((insn >> 16) & 7);
        const defgh: u8 = @truncate((insn >> 5) & 0x1f);
        const imm8: u8 = (abc << 5) | defgh;
        const rd: u5 = @truncate(insn & 0x1f);

        // FMOV vector immediate (cmode == 0xf)
        if (cmode == 0xf) {
            if (op and !q) return false;
            if (!op) {
                const f32bits = decodeFpImm8(imm8, false);
                const w64 = f32bits | (f32bits << 32);
                b.v128Const(w64, if (q) w64 else 0);
            } else {
                const f64bits = decodeFpImm8(imm8, true);
                b.v128Const(f64bits, f64bits);
            }
            ctx.setV(rd);
            return true;
        }
        // MOVI 8-bit replicated (cmode=0xe, op=0)
        if (!op and cmode == 0xe) {
            const b64: u64 = @as(u64, imm8) * 0x0101_0101_0101_0101;
            b.v128Const(b64, if (q) b64 else 0);
            ctx.setV(rd);
            return true;
        }
        // MOVI 64-bit bytemask (cmode=0xe, op=1)
        if (op and cmode == 0xe) {
            var val: u64 = 0;
            for (0..8) |bit| {
                if (((imm8 >> @intCast(bit)) & 1) != 0) {
                    val |= @as(u64, 0xff) << @intCast(bit * 8);
                }
            }
            b.v128Const(val, if (q) val else 0);
            ctx.setV(rd);
            return true;
        }
        // 32-bit shifted MOVI/MVNI (cmode=0,2,4,6) & ORR/BIC (cmode=1,3,5,7)
        if (cmode <= 7) {
            const sh: u5 = @as(u5, cmode >> 1) * 8;
            var w32: u32 = @as(u32, imm8) << sh;
            const is_orr_bic = (cmode & 1) != 0;
            if (!is_orr_bic) {
                if (op) w32 = ~w32;
                const w64: u64 = @as(u64, w32) | (@as(u64, w32) << 32);
                b.v128Const(w64, if (q) w64 else 0);
            } else {
                const w64: u64 = @as(u64, w32) | (@as(u64, w32) << 32);
                ctx.getV(rd);
                b.v128Const(w64, if (q) w64 else 0);
                b.simdOp(if (op) 0x4f else 0x50); // BIC (andnot) / ORR (or)
                clearUpperIfNotQ(b, q);
            }
            ctx.setV(rd);
            return true;
        }
        // 16-bit shifted MOVI/MVNI (cmode=8,10) & ORR/BIC (cmode=9,11)
        if (cmode >= 8 and cmode <= 11) {
            const sh: u4 = if ((cmode & 2) != 0) 8 else 0;
            var h16: u16 = @as(u16, imm8) << sh;
            const is_orr_bic = (cmode & 1) != 0;
            if (!is_orr_bic) {
                if (op) h16 = ~h16;
                const w64: u64 = @as(u64, h16) * 0x0001_0001_0001_0001;
                b.v128Const(w64, if (q) w64 else 0);
            } else {
                const w64: u64 = @as(u64, h16) * 0x0001_0001_0001_0001;
                ctx.getV(rd);
                b.v128Const(w64, if (q) w64 else 0);
                b.simdOp(if (op) 0x4f else 0x50);
                clearUpperIfNotQ(b, q);
            }
            ctx.setV(rd);
            return true;
        }
        // 32-bit MSL MOVI/MVNI (cmode=12,13)
        if (cmode == 12 or cmode == 13) {
            const sh: u5 = if (cmode == 12) 8 else 16;
            var w32: u32 = (@as(u32, imm8) << sh) | ((@as(u32, 1) << sh) - 1);
            if (op) w32 = ~w32;
            const w64: u64 = @as(u64, w32) | (@as(u64, w32) << 32);
            b.v128Const(w64, if (q) w64 else 0);
            ctx.setV(rd);
            return true;
        }
        return false;
    }

    // =========================================================================
    // 7. ADVSIMD SHIFT BY IMMEDIATE (Vector + Scalar D: SHL, SSHR, USHR, SSRA,
    //    USRA, SRSHR, URSHR, SRSRA, URSRA, SRI, SLI, SSHLL/USHLL, SHRN)
    // =========================================================================
    if ((insn & 0x9f80_0400) == 0x0f00_0400 or (insn & 0xdf80_0400) == 0x5f00_0400) {
        const is_scalar = (insn & 0x1000_0000) != 0;
        const immh: u4 = @truncate((insn >> 19) & 0xf);
        if (immh == 0) return false;
        const q = if (is_scalar) false else ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const immb: u3 = @truncate((insn >> 16) & 7);
        const opcode: u5 = @truncate((insn >> 11) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const immhb: u7 = (@as(u7, immh) << 3) | immb;
        const size: u2 = if ((immh & 8) != 0) 3 else if ((immh & 4) != 0) 2 else if ((immh & 2) != 0) 1 else 0;

        // Fixed-point SCVTF/UCVTF (op=28) & FCVTZS/FCVTZU (op=31) with `#fbits` (Vector .2S/.4S/.2D + Scalar S/D)
        if ((opcode == 0b11100 or opcode == 0b11111) and (size == 2 or size == 3)) {
            if (!ctx.fpcr_rn) return false;
            if (!is_scalar and size == 3 and !q) return false;
            const fbits: u8 = if (size == 2) @as(u8, 64) - immhb else @as(u8, 128) - immhb;
            const is_f2i = (opcode == 0b11111);
            if (!is_f2i) {
                if (size == 2) {
                    const scale32: u32 = (@as(u32, 127) - fbits) << 23;
                    if (is_scalar) {
                        b.v128Const(0, 0);
                        ctx.getV(rn);
                        b.i32x4ExtractLane(0);
                        if (u) b.f32ConvertI32U() else b.f32ConvertI32S();
                        b.f32Const(@bitCast(scale32));
                        b.f32Mul();
                        b.f32x4ReplaceLane(0);
                        ctx.setV(rd);
                    } else {
                        const s64: u64 = (@as(u64, scale32) << 32) | scale32;
                        ctx.getV(rn);
                        b.simdOp(if (u) 0xfb else 0xfa);
                        b.v128Const(s64, s64);
                        b.simdOp(0xe6);
                        clearUpperIfNotQ(b, q);
                        ctx.setV(rd);
                    }
                } else {
                    const scale64: u64 = (@as(u64, 1023) - fbits) << 52;
                    ctx.getV(rn);
                    b.localSet(ctx.v_tmp0);
                    b.v128Const(0, 0);
                    b.localGet(ctx.v_tmp0);
                    b.i64x2ExtractLane(0);
                    if (u) b.f64ConvertI64U() else b.f64ConvertI64S();
                    b.f64Const(@bitCast(scale64));
                    b.f64Mul();
                    b.f64x2ReplaceLane(0);
                    if (!is_scalar) {
                        b.localGet(ctx.v_tmp0);
                        b.i64x2ExtractLane(1);
                        if (u) b.f64ConvertI64U() else b.f64ConvertI64S();
                        b.f64Const(@bitCast(scale64));
                        b.f64Mul();
                        b.f64x2ReplaceLane(1);
                    }
                    ctx.setV(rd);
                }
            } else {
                if (size == 2) {
                    const scale32: u32 = (@as(u32, 127) + fbits) << 23;
                    if (is_scalar) {
                        b.v128Const(0, 0);
                        getSFp(ctx, rn);
                        b.f32Const(@bitCast(scale32));
                        b.f32Mul();
                        if (u) b.i32TruncSatF32U() else b.i32TruncSatF32S();
                        b.i32x4ReplaceLane(0);
                        ctx.setV(rd);
                    } else {
                        const s64: u64 = (@as(u64, scale32) << 32) | scale32;
                        getVFp(ctx, rn, false);
                        b.v128Const(s64, s64);
                        b.simdOp(0xe6);
                        b.simdOp(if (u) 0xf9 else 0xf8);
                        clearUpperIfNotQ(b, q);
                        ctx.setV(rd);
                    }
                } else {
                    const scale64: u64 = (@as(u64, 1023) + fbits) << 52;
                    if (is_scalar) {
                        b.v128Const(0, 0);
                        getDFp(ctx, rn);
                        b.f64Const(@bitCast(scale64));
                        b.f64Mul();
                        if (u) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                        b.i64x2ReplaceLane(0);
                        ctx.setV(rd);
                    } else {
                        getVFp(ctx, rn, true);
                        b.v128Const(scale64, scale64);
                        b.simdOp(0xf2);
                        b.localSet(ctx.v_tmp0);
                        b.v128Const(0, 0);
                        b.localGet(ctx.v_tmp0);
                        b.f64x2ExtractLane(0);
                        if (u) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                        b.i64x2ReplaceLane(0);
                        b.localGet(ctx.v_tmp0);
                        b.f64x2ExtractLane(1);
                        if (u) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                        b.i64x2ReplaceLane(1);
                        ctx.setV(rd);
                    }
                }
            }
            return true;
        }

        if (is_scalar and size != 3) return false;
        const esize: u7 = @as(u7, 8) << size;

        // SHL (u=0, op=10)
        if (!u and opcode == 0b01010) {
            if (!is_scalar and size == 3 and !q) return false;
            const sh: u7 = immhb - esize;
            ctx.getV(rn);
            if (sh != 0) {
                b.i32Const(@intCast(sh));
                b.simdOp(switch (size) {
                    0 => 0x6b,
                    1 => 0x8b,
                    2 => 0xab,
                    3 => 0xcb,
                });
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // SSHR (u=0, op=0) / USHR (u=1, op=0)
        if (opcode == 0b00000) {
            if (!is_scalar and size == 3 and !q) return false;
            const sh: u7 = esize * 2 - immhb;
            if (u and sh == esize) {
                b.v128Const(0, 0);
            } else {
                const eff_sh: u7 = if (sh == esize) esize - 1 else sh; // SSHR by esize -> replicate sign bit!
                ctx.getV(rn);
                b.i32Const(@intCast(eff_sh));
                b.simdOp(switch (size) {
                    0 => if (u) 0x6d else 0x6c,
                    1 => if (u) 0x8d else 0x8c,
                    2 => if (u) 0xad else 0xac,
                    3 => if (u) 0xcd else 0xcc,
                });
            }
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // SSRA (u=0, op=2) / USRA (u=1, op=2): Vd = Vd + (Vn >> sh)
        if (opcode == 0b00010) {
            if (!is_scalar and size == 3 and !q) return false;
            const sh: u7 = esize * 2 - immhb;
            ctx.getV(rd);
            if (u and sh == esize) {
                b.v128Const(0, 0);
            } else {
                const eff_sh: u7 = if (sh == esize) esize - 1 else sh;
                ctx.getV(rn);
                b.i32Const(@intCast(eff_sh));
                b.simdOp(switch (size) {
                    0 => if (u) 0x6d else 0x6c,
                    1 => if (u) 0x8d else 0x8c,
                    2 => if (u) 0xad else 0xac,
                    3 => if (u) 0xcd else 0xcc,
                });
            }
            b.simdOp(switch (size) {
                0 => 0x6e,
                1 => 0x8e,
                2 => 0xae,
                3 => 0xce,
            });
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // SRI (u=1, op=8) / SLI (u=1, op=10): Shift Right/Left and Insert!
        if (u and (opcode == 0b01000 or opcode == 0b01010)) {
            if (!is_scalar and size == 3 and !q) return false;
            const is_sri = (opcode == 0b01000);
            const sh: u7 = if (is_sri) (esize * 2 - immhb) else (immhb - esize);
            if (is_sri and sh == esize) {
                // Keep all bits of Vd (zero upper 64 bits if !q)
                ctx.getV(rd);
                clearUpperIfNotQ(b, q);
                ctx.setV(rd);
                return true;
            }
            if (!is_sri and sh == 0) {
                ctx.getV(rn);
                clearUpperIfNotQ(b, q);
                ctx.setV(rd);
                return true;
            }
            const full_lane: u64 = if (esize == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(esize)) - 1;
            const keep_lane: u64 = if (is_sri)
                (~((@as(u64, 1) << @intCast(esize - sh)) - 1)) & full_lane
            else
                (@as(u64, 1) << @intCast(sh)) - 1;
            var w64: u64 = 0;
            const reps: usize = @as(usize, 64) / esize;
            for (0..reps) |r| w64 |= keep_lane << @intCast(r * esize);

            ctx.getV(rd);
            b.v128Const(w64, w64);
            b.simdOp(0x4e); // v128.and (preserved bits of Vd)
            ctx.getV(rn);
            b.i32Const(@intCast(sh));
            b.simdOp(if (is_sri) switch (size) {
                0 => 0x6d, // i8x16.shr_u
                1 => 0x8d, // i16x8.shr_u
                2 => 0xad, // i32x4.shr_u
                3 => 0xcd, // i64x2.shr_u
            } else switch (size) {
                0 => 0x6b, // i8x16.shl
                1 => 0x8b, // i16x8.shl
                2 => 0xab, // i32x4.shl
                3 => 0xcb, // i64x2.shl
            });
            b.simdOp(0x50); // v128.or
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // SSHLL/SSHLL2 (u=0, op=20) & USHLL/USHLL2 (u=1, op=20), size <= 2
        if (opcode == 0b10100 and size <= 2) {
            const sh: u7 = immhb - esize;
            ctx.getV(rn);
            const ext_op: u32 = switch (size) {
                0 => if (u) (if (q) 0x8a else 0x89) else (if (q) 0x88 else 0x87),
                1 => if (u) (if (q) 0xaa else 0xa9) else (if (q) 0xa8 else 0xa7),
                2 => if (u) (if (q) 0xca else 0xc9) else (if (q) 0xc8 else 0xc7),
                else => unreachable,
            };
            b.simdOp(ext_op);
            if (sh != 0) {
                b.i32Const(@intCast(sh));
                b.simdOp(switch (size) {
                    0 => 0x8b, // i16x8.shl
                    1 => 0xab, // i32x4.shl
                    2 => 0xcb, // i64x2.shl
                    else => unreachable,
                });
            }
            ctx.setV(rd);
            return true;
        }

        // SRSHR (u=0, op=4) / URSHR (u=1, op=4) & SRSRA (u=0, op=6) / URSRA (u=1, op=6)
        if (opcode == 0b00100 or opcode == 0b00110) {
            if (!is_scalar and size == 3 and !q) return false;
            const is_acc = (opcode == 0b00110);
            const sh: u7 = esize * 2 - immhb;
            const add_op: u32 = switch (size) {
                0 => 0x6e,
                1 => 0x8e,
                2 => 0xae,
                3 => 0xce,
            };
            const shr_op: u32 = switch (size) {
                0 => if (u) 0x6d else 0x6c,
                1 => if (u) 0x8d else 0x8c,
                2 => if (u) 0xad else 0xac,
                3 => if (u) 0xcd else 0xcc,
            };
            const shru_op: u32 = switch (size) {
                0 => 0x6d,
                1 => 0x8d,
                2 => 0xad,
                3 => 0xcd,
            };
            if (is_acc) ctx.getV(rd);
            if (sh == esize) {
                if (!u) {
                    // Signed rounding shift right by full width is ALWAYS 0!
                    b.v128Const(0, 0);
                } else {
                    // Unsigned rounding shift right by full width = MSB (0 or 1)!
                    ctx.getV(rn);
                    b.i32Const(@intCast(esize - 1));
                    b.simdOp(shru_op);
                }
            } else {
                // Exact zero-overflow rounding right shift: (vn >> sh) + ((vn >>u (sh - 1)) & 1)
                ctx.getV(rn);
                b.i32Const(@intCast(sh));
                b.simdOp(shr_op);
                ctx.getV(rn);
                if (sh > 1) {
                    b.i32Const(@intCast(sh - 1));
                    b.simdOp(shru_op);
                }
                const one_lane: u64 = switch (size) {
                    0 => 0x0101_0101_0101_0101,
                    1 => 0x0001_0001_0001_0001,
                    2 => 0x0000_0001_0000_0001,
                    3 => 0x0000_0000_0000_0001,
                };
                b.v128Const(one_lane, one_lane);
                b.simdOp(0x4e); // v128.and
                b.simdOp(add_op);
            }
            if (is_acc) b.simdOp(add_op);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // SHRN / RSHRN (u=0, op=16/17, size <= 2)
        if (!u and (opcode == 0b10000 or opcode == 0b10001) and size <= 2) {
            const is_round = (opcode == 0b10001);
            const sh: u7 = esize * 2 - immhb;
            ctx.getV(rn);
            if (is_round) {
                const r_val: u64 = @as(u64, 1) << @intCast(sh - 1);
                var r64: u64 = 0;
                const wide_bits: usize = @as(usize, 16) << size;
                const reps: usize = 64 / wide_bits;
                for (0..reps) |r| r64 |= r_val << @intCast(r * wide_bits);
                b.v128Const(r64, r64);
                b.simdOp(switch (size) {
                    0 => 0x8e, // i16x8.add
                    1 => 0xae, // i32x4.add
                    2 => 0xce, // i64x2.add
                    else => unreachable,
                });
            }
            b.i32Const(@intCast(sh));
            b.simdOp(switch (size) {
                0 => 0x8d, // i16x8.shr_u
                1 => 0xad, // i32x4.shr_u
                2 => 0xcd, // i64x2.shr_u
                else => unreachable,
            });
            b.localSet(ctx.v_tmp0);
            const narrow_sz: u8 = @as(u8, 1) << size;
            const wide_sz: u8 = narrow_sz * 2;
            const count: usize = 8 / narrow_sz;
            var lanes: [16]u8 = @splat(0);
            if (!q) {
                for (0..count) |e| {
                    for (0..narrow_sz) |bi| lanes[e * narrow_sz + bi] = @intCast(e * wide_sz + bi);
                }
                for (8..16) |i| lanes[i] = 16;
                b.localGet(ctx.v_tmp0);
                b.v128Const(0, 0);
                b.i8x16Shuffle(lanes);
            } else {
                for (0..8) |i| lanes[i] = @intCast(i);
                for (0..count) |e| {
                    for (0..narrow_sz) |bi| lanes[8 + e * narrow_sz + bi] = @intCast(16 + e * wide_sz + bi);
                }
                ctx.getV(rd);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(lanes);
            }
            ctx.setV(rd);
            return true;
        }

        // SQSHRN/SQRSHRN (u=0,op=18/19), UQSHRN/UQRSHRN (u=1,op=18/19), SQSHRUN/SQRSHRUN (u=1,op=16/17), size <= 1
        if (size <= 1 and ((opcode == 0b10010 or opcode == 0b10011) or (u and (opcode == 0b10000 or opcode == 0b10001)))) {
            const is_round = (opcode & 1) != 0;
            const is_unsigned_src = u and (opcode >= 0b10010); // UQSHRN / UQRSHRN
            const is_unsigned_dst = u; // UQ* or SQ*UN
            const sh: u7 = esize * 2 - immhb;
            const shru_w: u32 = if (size == 0) 0x8d else 0xad;
            const shr_w: u32 = if (size == 0) (if (is_unsigned_src) 0x8d else 0x8c) else (if (is_unsigned_src) 0xad else 0xac);
            const add_w: u32 = if (size == 0) 0x8e else 0xae;

            ctx.getV(rn);
            b.i32Const(@intCast(sh));
            b.simdOp(shr_w);
            if (is_round) {
                ctx.getV(rn);
                if (sh > 1) {
                    b.i32Const(@intCast(sh - 1));
                    b.simdOp(shru_w);
                }
                const one_w: u64 = if (size == 0) 0x0001_0001_0001_0001 else 0x0000_0001_0000_0001;
                b.v128Const(one_w, one_w);
                b.simdOp(0x4e);
                b.simdOp(add_w);
            }
            if (is_unsigned_src) {
                // Clamp before signed-input narrow_u so >= 0x8000 / 0x80000000 saturates to max!
                if (size == 0) {
                    b.v128Const(0x00ff_00ff_00ff_00ff, 0x00ff_00ff_00ff_00ff);
                    b.simdOp(0x97); // i16x8.min_u
                } else {
                    b.v128Const(0x0000_ffff_0000_ffff, 0x0000_ffff_0000_ffff);
                    b.simdOp(0xb7); // i32x4.min_u
                }
            }
            b.v128Const(0, 0);
            const narrow_op: u32 = if (size == 0)
                (if (is_unsigned_dst) 0x66 else 0x65)
            else
                (if (is_unsigned_dst) 0x86 else 0x85);
            b.simdOp(narrow_op);
            if (q) {
                b.localSet(ctx.v_tmp0);
                ctx.getV(rd);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
            }
            ctx.setV(rd);
            return true;
        }
    }

    // =========================================================================
    // 8. ADVSIMD THREE-DIFFERENT (MULL, MLAL, MLSL, ADDL, SUBL, ADDW, SUBW)
    // =========================================================================
    if ((insn & 0x9f20_0c00) == 0x0e20_0000) {
        const q = ((insn >> 30) & 1) != 0; // 0=low, 1=high (2)
        const u = ((insn >> 29) & 1) != 0; // 0=signed, 1=unsigned
        const size: u2 = @truncate((insn >> 22) & 3);
        if (size == 3) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const opcode: u4 = @truncate((insn >> 12) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        const ext_op: u32 = switch (size) {
            0 => if (u) (if (q) 0x8a else 0x89) else (if (q) 0x88 else 0x87),
            1 => if (u) (if (q) 0xaa else 0xa9) else (if (q) 0xa8 else 0xa7),
            2 => if (u) (if (q) 0xca else 0xc9) else (if (q) 0xc8 else 0xc7),
            else => unreachable,
        };
        const extmul_op: u32 = switch (size) {
            0 => if (u) (if (q) 0x9f else 0x9e) else (if (q) 0x9d else 0x9c),
            1 => if (u) (if (q) 0xbf else 0xbe) else (if (q) 0xbd else 0xbc),
            2 => if (u) (if (q) 0xdf else 0xde) else (if (q) 0xdd else 0xdc),
            else => unreachable,
        };
        const wide_add: u32 = switch (size) {
            0 => 0x8e,
            1 => 0xae,
            2 => 0xce,
            else => unreachable,
        };
        const wide_sub: u32 = switch (size) {
            0 => 0x91,
            1 => 0xb1,
            2 => 0xd1,
            else => unreachable,
        };

        switch (opcode) {
            0b0000, 0b0010 => { // SADDL/UADDL (0), SSUBL/USUBL (2)
                ctx.getV(rn);
                b.simdOp(ext_op);
                ctx.getV(rm);
                b.simdOp(ext_op);
                b.simdOp(if (opcode == 0) wide_add else wide_sub);
                ctx.setV(rd);
                return true;
            },
            0b0001, 0b0011 => { // SADDW/UADDW (1), SSUBW/USUBW (3)
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(ext_op);
                b.simdOp(if (opcode == 1) wide_add else wide_sub);
                ctx.setV(rd);
                return true;
            },
            0b0100, 0b0110 => { // ADDHN/RADDHN (4), SUBHN/RSUBHN (6)
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(if (opcode == 0b0100) wide_add else wide_sub);
                if (u) {
                    const r_val: u64 = switch (size) {
                        0 => 0x0080_0080_0080_0080,
                        1 => 0x0000_8000_0000_8000,
                        2 => 0x0000_0000_8000_0000,
                        else => unreachable,
                    };
                    b.v128Const(r_val, r_val);
                    b.simdOp(wide_add);
                }
                b.localSet(ctx.v_tmp0);
                const narrow_sz: u8 = @as(u8, 1) << size;
                const wide_sz: u8 = narrow_sz * 2;
                const count: usize = 8 / narrow_sz;
                var lanes: [16]u8 = @splat(0);
                if (!q) {
                    for (0..count) |e| {
                        for (0..narrow_sz) |bi| lanes[e * narrow_sz + bi] = @intCast(e * wide_sz + narrow_sz + bi);
                    }
                    for (8..16) |i| lanes[i] = 16;
                    b.localGet(ctx.v_tmp0);
                    b.v128Const(0, 0);
                    b.i8x16Shuffle(lanes);
                } else {
                    for (0..8) |i| lanes[i] = @intCast(i);
                    for (0..count) |e| {
                        for (0..narrow_sz) |bi| lanes[8 + e * narrow_sz + bi] = @intCast(16 + e * wide_sz + narrow_sz + bi);
                    }
                    ctx.getV(rd);
                    b.localGet(ctx.v_tmp0);
                    b.i8x16Shuffle(lanes);
                }
                ctx.setV(rd);
                return true;
            },
            0b0101, 0b0111 => { // SABAL/UABAL (5), SABDL/UABDL (7)
                if (opcode == 0b0101) ctx.getV(rd);
                ctx.getV(rn);
                b.simdOp(ext_op);
                ctx.getV(rm);
                b.simdOp(ext_op);
                b.simdOp(wide_sub);
                b.simdOp(switch (size) {
                    0 => 0x80, // i16x8.abs
                    1 => 0xa0, // i32x4.abs
                    2 => 0xc0, // i64x2.abs
                    else => unreachable,
                });
                if (opcode == 0b0101) b.simdOp(wide_add);
                ctx.setV(rd);
                return true;
            },
            0b1100 => { // SMULL/UMULL
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(extmul_op);
                ctx.setV(rd);
                return true;
            },
            0b1000, 0b1010 => { // SMLAL/UMLAL (8), SMLSL/UMLSL (10)
                ctx.getV(rd);
                ctx.getV(rn);
                ctx.getV(rm);
                b.simdOp(extmul_op);
                b.simdOp(if (opcode == 0b1000) wide_add else wide_sub);
                ctx.setV(rd);
                return true;
            },
            else => {},
        }
    }

    // =========================================================================
    // 9. ADVSIMD BY-ELEMENT (FMUL, FMLA, FMLS, MUL, MLA, MLS)
    // =========================================================================
    if ((insn & 0x9f00_0400) == 0x0f00_0000) {
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const l_bit: u8 = @truncate((insn >> 21) & 1);
        const h_bit: u8 = @truncate((insn >> 11) & 1);
        const opcode: u4 = @truncate((insn >> 12) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        // FP by-element: FMLA (1), FMLS (5), FMUL (9) — requires bit23 == 1 (size >= 2)
        if ((opcode == 0b0001 or opcode == 0b0101 or opcode == 0b1001) and (size & 2) != 0 and !u) {
            if (!ctx.fpcr_rn) return false;
            const is_f64 = (size & 1) != 0;
            if (is_f64 and (l_bit != 0 or !q)) return false;
            if (opcode != 0b1001 and !ctx.canFuse()) return false;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            const idx: u8 = if (is_f64) h_bit else ((h_bit << 1) | l_bit);
            const esz: u8 = if (is_f64) 8 else 4;

            getVFp(ctx, rn, is_f64);
            pushBroadcastElem(ctx, rm, idx, esz);
            if (ctx.fpcr_fz) emitFlushSubnormalVec(b, ctx.v_tmp1, is_f64);
            if (opcode == 0b1001) {
                b.simdOp(if (is_f64) 0xf2 else 0xe6); // mul
            } else {
                getVFp(ctx, rd, is_f64);
                const fma_op: u32 = if (opcode == 0b0001)
                    (if (is_f64) 0x107 else 0x105)
                else
                    (if (is_f64) 0x108 else 0x106);
                emitFma(ctx, fma_op, if (q) .four else .two);
            }
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // Integer by-element: MLA (u=1, op=0), MLS (u=1, op=4), MUL (u=0, op=8) on H(size=1) / S(size=2)
        if ((size == 1 or size == 2) and ((u and (opcode == 0b0000 or opcode == 0b0100)) or (!u and opcode == 0b1000))) {
            const rm: u5 = if (size == 1) @truncate((insn >> 16) & 0xf) else @truncate((insn >> 16) & 0x1f);
            const idx: u8 = if (size == 1)
                ((h_bit << 2) | (l_bit << 1) | @as(u8, @truncate((insn >> 20) & 1)))
            else
                ((h_bit << 1) | l_bit);
            const esz: u8 = @as(u8, 1) << size;

            if (opcode != 0b1000) ctx.getV(rd);
            ctx.getV(rn);
            pushBroadcastElem(ctx, rm, idx, esz);
            b.simdOp(if (size == 1) 0x95 else 0xb5);
            if (opcode == 0b0000) b.simdOp(if (size == 1) 0x8e else 0xae);
            if (opcode == 0b0100) b.simdOp(if (size == 1) 0x91 else 0xb1);
            clearUpperIfNotQ(b, q);
            ctx.setV(rd);
            return true;
        }

        // Integer widening by-element: SMLAL/UMLAL(2), SMLSL/UMLSL(6), SMULL/UMULL(10) on H(1)/S(2)
        if ((size == 1 or size == 2) and (opcode == 0b0010 or opcode == 0b0110 or opcode == 0b1010)) {
            const rm: u5 = if (size == 1) @truncate((insn >> 16) & 0xf) else @truncate((insn >> 16) & 0x1f);
            const idx: u8 = if (size == 1)
                ((h_bit << 2) | (l_bit << 1) | @as(u8, @truncate((insn >> 20) & 1)))
            else
                ((h_bit << 1) | l_bit);
            const esz: u8 = @as(u8, 1) << size;
            const extmul_op: u32 = if (size == 1)
                (if (u) (if (q) 0xbf else 0xbe) else (if (q) 0xbd else 0xbc))
            else
                (if (u) (if (q) 0xdf else 0xde) else (if (q) 0xdd else 0xdc));

            if (opcode != 0b1010) ctx.getV(rd);
            ctx.getV(rn);
            pushBroadcastElem(ctx, rm, idx, esz);
            b.simdOp(extmul_op);
            if (opcode == 0b0010) b.simdOp(if (size == 1) 0xae else 0xce); // add
            if (opcode == 0b0110) b.simdOp(if (size == 1) 0xb1 else 0xd1); // sub
            ctx.setV(rd);
            return true;
        }
    }

    // =========================================================================
    // 10. ADVSIMD TBL (1-reg), SCALAR ADDP 2D, ACROSS-LANES (ADDV/MAXV/MINV)
    // =========================================================================

    // ---- Scalar AdvSIMD FP by-element: FMLA(1), FMLS(5), FMUL(9) ------------
    if ((insn & 0xff00_0400) == 0x5f00_0000) {
        const size: u2 = @truncate((insn >> 22) & 3);
        const opcode: u4 = @truncate((insn >> 12) & 0xf);
        if ((size & 2) != 0 and (opcode == 0b0001 or opcode == 0b0101 or opcode == 0b1001)) {
            if (!ctx.fpcr_rn) return false;
            const is_f64 = (size & 1) != 0;
            const l_bit: u8 = @truncate((insn >> 21) & 1);
            const h_bit: u8 = @truncate((insn >> 11) & 1);
            if (is_f64 and l_bit != 0) return false;
            if (opcode != 0b1001 and !ctx.canFuse()) return false;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            const idx: u8 = if (is_f64) h_bit else ((h_bit << 1) | l_bit);
            const esz: u8 = if (is_f64) 8 else 4;

            getVFp(ctx, rn, is_f64);
            pushBroadcastElem(ctx, rm, idx, esz);
            if (ctx.fpcr_fz) emitFlushSubnormalVec(b, ctx.v_tmp1, is_f64);
            if (opcode == 0b1001) {
                b.simdOp(if (is_f64) 0xf2 else 0xe6); // mul
            } else {
                getVFp(ctx, rd, is_f64);
                const fma_op: u32 = if (opcode == 0b0001)
                    (if (is_f64) 0x107 else 0x105)
                else
                    (if (is_f64) 0x108 else 0x106);
                emitFma(ctx, fma_op, .one);
            }
            if (is_f64) {
                b.f64x2ExtractLane(0);
                commitScalarF64(ctx, pc, insn, rd);
            } else {
                b.f32x4ExtractLane(0);
                commitScalarF32(ctx, pc, insn, rd);
            }
            return true;
        }
    }

    // ---- Scalar DUP / MOV Bd/Hd/Sd/Dd, Vn[idx] (0x5e00_0400) ----------------
    if ((insn & 0xffe0_fc00) == 0x5e00_0400) {
        const imm5: u5 = @truncate((insn >> 16) & 0x1f);
        if (imm5 == 0) return false;
        const tz: u3 = @intCast(@ctz(imm5));
        if (tz > 3) return false;
        const lane: u8 = @truncate(imm5 >> @intCast(tz + 1));
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (tz >= 2) {
            ctx.getV(rn);
            if (tz == 2) {
                b.f32x4ExtractLane(lane);
                ctx.setS(rd);
            } else {
                b.f64x2ExtractLane(lane);
                ctx.setD(rd);
            }
            return true;
        }
        b.v128Const(0, 0);
        ctx.getV(rn);
        switch (tz) {
            0 => { b.i8x16ExtractLaneU(lane); b.i8x16ReplaceLane(0); },
            1 => { b.i16x8ExtractLaneU(lane); b.i16x8ReplaceLane(0); },
            else => unreachable,
        }
        ctx.setV(rd);
        return true;
    }

    // ---- Scalar AdvSIMD FCVT{N,M,P,Z,A}{S,U} Sd/Dd, Sn/Dn -------------------
    if ((insn & 0xdf3e_0c00) == 0x5e20_0800) {
        const u = ((insn >> 29) & 1) != 0;
        const sz_hi: u1 = @truncate((insn >> 23) & 1);
        const is_f64 = ((insn >> 22) & 1) != 0;
        const opcode: u5 = @truncate((insn >> 12) & 0x1f);
        if (opcode == 0b11010 or opcode == 0b11011 or (sz_hi == 0 and opcode == 0b11100)) {
            if (!ctx.fpcr_rn) return false;
            const is_away = (opcode == 0b11100);
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            b.v128Const(0, 0);
            if (!is_f64) {
                getSFp(ctx, rn);
                if (is_away) {
                    b.localTee(ctx.f32_loc0);
                    b.f32Const(@bitCast(@as(u32, 0x3eff_ffff)));
                    b.localGet(ctx.f32_loc0);
                    b.f32Copysign();
                    b.f32Add();
                    b.f32Trunc();
                } else if (sz_hi == 0 and opcode == 0b11010) b.f32Nearest()
                else if (sz_hi == 0 and opcode == 0b11011) b.f32Floor()
                else if (sz_hi == 1 and opcode == 0b11010) b.f32Ceil();
                if (u) b.i32TruncSatF32U() else b.i32TruncSatF32S();
                b.i32x4ReplaceLane(0);
            } else {
                getDFp(ctx, rn);
                if (is_away) {
                    b.localTee(ctx.f64_loc0);
                    b.f64Const(@bitCast(@as(u64, 0x3fdf_ffff_ffff_ffff)));
                    b.localGet(ctx.f64_loc0);
                    b.f64Copysign();
                    b.f64Add();
                    b.f64Trunc();
                } else if (sz_hi == 0 and opcode == 0b11010) b.f64Nearest()
                else if (sz_hi == 0 and opcode == 0b11011) b.f64Floor()
                else if (sz_hi == 1 and opcode == 0b11010) b.f64Ceil();
                if (u) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                b.i64x2ReplaceLane(0);
            }
            ctx.setV(rd);
            return true;
        }
    }

    // ---- Scalar AdvSIMD FCMEQ / FCMGE / FCMGT Sd/Dd, Sn/Dn, Sm/Dm -----------
    if ((insn & 0xdf20_fc00) == 0x5e20_e400) {
        const u = ((insn >> 29) & 1) != 0;
        const sz_hi: u1 = @truncate((insn >> 23) & 1);
        const is_f64 = ((insn >> 22) & 1) != 0;
        if (u or sz_hi == 0) {
            if (!ctx.fpcr_rn) return false;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            b.v128Const(0, 0);
            if (!is_f64) {
                b.i32Const(0);
                getSFp(ctx, rn);
                getSFp(ctx, rm);
                if (!u) b.f32Eq() else if (sz_hi == 0) b.f32Ge() else b.f32Gt();
                b.i32Sub(); // 0 - cond => 0 or -1 (0xffff_ffff)
                b.i32x4ReplaceLane(0);
            } else {
                b.i32Const(0);
                getDFp(ctx, rn);
                getDFp(ctx, rm);
                if (!u) b.f64Eq() else if (sz_hi == 0) b.f64Ge() else b.f64Gt();
                b.i32Sub(); // 0 or -1
                b.i64ExtendI32S(); // 0 or -1 (0xffff_ffff_ffff_ffff)
                b.i64x2ReplaceLane(0);
            }
            ctx.setV(rd);
            return true;
        }
    }

    // ---- Scalar AdvSIMD FACGE / FACGT Sd/Dd, Sn/Dn, Sm/Dm -------------------
    if ((insn & 0xff20_fc00) == 0x7e20_ec00) {
        if (!ctx.fpcr_rn) return false;
        const sz_hi: u1 = @truncate((insn >> 23) & 1);
        const is_f64 = ((insn >> 22) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        b.v128Const(0, 0);
        if (!is_f64) {
            b.i32Const(0);
            getSFp(ctx, rn);
            b.f32Abs();
            getSFp(ctx, rm);
            b.f32Abs();
            if (sz_hi == 0) b.f32Ge() else b.f32Gt();
            b.i32Sub();
            b.i32x4ReplaceLane(0);
        } else {
            b.i32Const(0);
            getDFp(ctx, rn);
            b.f64Abs();
            getDFp(ctx, rm);
            b.f64Abs();
            if (sz_hi == 0) b.f64Ge() else b.f64Gt();
            b.i32Sub();
            b.i64ExtendI32S();
            b.i64x2ReplaceLane(0);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- Scalar AdvSIMD SQABS / SQNEG (B/H/S/D) & SQXTN / UQXTN / SQXTUN ----
    if ((insn & 0xdf3e_0c00) == 0x5e20_0800) {
        const u = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const opcode: u5 = @truncate((insn >> 12) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (opcode == 0b00111) {
            switch (size) {
                0, 1 => {
                    const sub_sat_s: u32 = if (size == 0) 0x72 else 0x92;
                    const max_s: u32 = if (size == 0) 0x78 else 0x98;
                    if (u) {
                        b.v128Const(0, 0);
                        ctx.getV(rn);
                        b.simdOp(sub_sat_s);
                    } else {
                        ctx.getV(rn);
                        b.localTee(ctx.v_tmp0);
                        b.v128Const(0, 0);
                        b.localGet(ctx.v_tmp0);
                        b.simdOp(sub_sat_s);
                        b.simdOp(max_s);
                    }
                    b.v128Const(if (size == 0) 0xff else 0xffff, 0);
                    b.simdOp(0x4e);
                },
                2 => {
                    ctx.getV(rn);
                    b.localTee(ctx.v_tmp0);
                    b.simdOp(if (u) 0xa1 else 0xa0);
                    b.localGet(ctx.v_tmp0);
                    b.v128Const(0x8000_0000_8000_0000, 0x8000_0000_8000_0000);
                    b.simdOp(0x37);
                    b.simdOp(0xae);
                    b.v128Const(0xffff_ffff, 0);
                    b.simdOp(0x4e);
                },
                3 => {
                    ctx.getV(rn);
                    b.localTee(ctx.v_tmp0);
                    b.simdOp(if (u) 0xc1 else 0xc0);
                    b.localGet(ctx.v_tmp0);
                    b.v128Const(0x8000_0000_0000_0000, 0x8000_0000_0000_0000);
                    b.simdOp(0xd6);
                    b.simdOp(0xce);
                    clearUpperIfNotQ(b, false);
                },
            }
            ctx.setV(rd);
            return true;
        }

        if (size <= 2 and (opcode == 0b10100 or (u and opcode == 0b10010))) {
            const is_unsigned_src = u and (opcode == 0b10100);
            const is_unsigned_dst = u;
            if (size <= 1) {
                ctx.getV(rn);
                if (is_unsigned_src) {
                    if (size == 0) {
                        b.v128Const(0x00ff_00ff_00ff_00ff, 0x00ff_00ff_00ff_00ff);
                        b.simdOp(0x97);
                    } else {
                        b.v128Const(0x0000_ffff_0000_ffff, 0x0000_ffff_0000_ffff);
                        b.simdOp(0xb7);
                    }
                }
                b.v128Const(0, 0);
                const narrow_op: u32 = if (size == 0)
                    (if (is_unsigned_dst) 0x66 else 0x65)
                else
                    (if (is_unsigned_dst) 0x86 else 0x85);
                b.simdOp(narrow_op);
                b.v128Const(if (size == 0) 0xff else 0xffff, 0);
                b.simdOp(0x4e);
                ctx.setV(rd);
                return true;
            } else {
                ctx.getV(rn);
                b.i64x2ExtractLane(0);
                b.localSet(EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                if (is_unsigned_src) {
                    b.localGet(EmitCtx.l_t64_0);
                    b.u64Const(0xffff_ffff);
                    b.i64GtU();
                    b.if_(.i32);
                    b.u32Const(0xffff_ffff);
                    b.else_();
                    b.localGet(EmitCtx.l_t64_0);
                    b.i32WrapI64();
                    b.end();
                } else if (is_unsigned_dst) {
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(0);
                    b.i64LtS();
                    b.if_(.i32);
                    b.i32Const(0);
                    b.else_();
                    b.localGet(EmitCtx.l_t64_0);
                    b.u64Const(0xffff_ffff);
                    b.i64GtS();
                    b.if_(.i32);
                    b.u32Const(0xffff_ffff);
                    b.else_();
                    b.localGet(EmitCtx.l_t64_0);
                    b.i32WrapI64();
                    b.end();
                    b.end();
                } else {
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(-0x8000_0000);
                    b.i64LtS();
                    b.if_(.i32);
                    b.u32Const(0x8000_0000);
                    b.else_();
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(0x7fff_ffff);
                    b.i64GtS();
                    b.if_(.i32);
                    b.u32Const(0x7fff_ffff);
                    b.else_();
                    b.localGet(EmitCtx.l_t64_0);
                    b.i32WrapI64();
                    b.end();
                    b.end();
                }
                b.i32x4ReplaceLane(0);
                ctx.setV(rd);
                return true;
            }
        }
    }

    // ---- Scalar FADDP Sd, Vn.2S (0x7e30_d800) / Dd, Vn.2D (0x7e70_d800) -----
    if ((insn & 0xffbf_fc00) == 0x7e30_d800) {
        if (!ctx.fpcr_rn) return false;
        const is_f64 = ((insn >> 22) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        getVFp(ctx, rn, is_f64);
        b.localSet(ctx.v_tmp0);
        if (is_f64) {
            b.localGet(ctx.v_tmp0);
            b.f64x2ExtractLane(0);
            b.localGet(ctx.v_tmp0);
            b.f64x2ExtractLane(1);
            b.f64Add();
            commitScalarF64(ctx, pc, insn, rd);
        } else {
            b.localGet(ctx.v_tmp0);
            b.f32x4ExtractLane(0);
            b.localGet(ctx.v_tmp0);
            b.f32x4ExtractLane(1);
            b.f32Add();
            commitScalarF32(ctx, pc, insn, rd);
        }
        return true;
    }

    // ---- Scalar AdvSIMD SCVTF/UCVTF Sd, Sn (0x5e21_d800/0x7e21_d800) & Dd, Dn
    if ((insn & 0xdfbf_fc00) == 0x5e21_d800) {
        if (!ctx.fpcr_rn) return false;
        const is_u = ((insn >> 29) & 1) != 0;
        const is_f64 = ((insn >> 22) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (is_f64) {
            ctx.getD(rn);
            b.i64ReinterpretF64();
            if (is_u) b.f64ConvertI64U() else b.f64ConvertI64S();
            ctx.setD(rd);
        } else {
            ctx.getS(rn);
            b.i32ReinterpretF32();
            if (is_u) b.f32ConvertI32U() else b.f32ConvertI32S();
            ctx.setS(rd);
        }
        return true;
    }

    // ---- SQDMULH & SQRDMULH (.4H/.8H and .2S/.4S, vector & by-element!) -----
    {
        const is_vec_qdm = (insn & 0x9f20_fc00) == 0x0e20_b400;
        const is_elem_qdm = (insn & 0xbf00_e400) == 0x0f00_c000;
        if (is_vec_qdm or is_elem_qdm) {
            const size: u2 = @truncate((insn >> 22) & 3);
            if (size == 1 or size == 2) {
                const q = ((insn >> 30) & 1) != 0;
                const rounding = if (is_vec_qdm) (((insn >> 29) & 1) != 0) else (((insn >> 12) & 1) != 0);
                const rn: u5 = @truncate((insn >> 5) & 0x1f);
                const rd: u5 = @truncate(insn & 0x1f);

                // Compute RHS into v_tmp0 (for by-element or multi-use)
                if (is_elem_qdm) {
                    const h_bit: u8 = @truncate((insn >> 11) & 1);
                    const l_bit: u8 = @truncate((insn >> 21) & 1);
                    const rm: u5 = if (size == 1) @truncate((insn >> 16) & 0xf) else @truncate((insn >> 16) & 0x1f);
                    const idx: u8 = if (size == 1)
                        ((h_bit << 2) | (l_bit << 1) | @as(u8, @truncate((insn >> 20) & 1)))
                    else
                        ((h_bit << 1) | l_bit);
                    pushBroadcastElem(ctx, rm, idx, @as(u8, 1) << size);
                } else {
                    const rm: u5 = @truncate((insn >> 16) & 0x1f);
                    ctx.getV(rm);
                }

                if (size == 1 and rounding) {
                    // SQRDMULH .4H/.8H -> single native Wasm i16x8.q15mulr_sat_s!
                    b.localSet(ctx.v_tmp0);
                    ctx.getV(rn);
                    b.localGet(ctx.v_tmp0);
                    b.simdOp(0x82); // i16x8.q15mulr_sat_s
                    clearUpperIfNotQ(b, q);
                    ctx.setV(rd);
                    return true;
                }

                b.localSet(ctx.v_tmp0); // rhs
                if (size == 1) {
                    // SQDMULH .4H/.8H (non-rounding): extmul_low/high_i16x8_s -> <<1 -> hi16 -> sat(0x8000->0x7fff)
                    ctx.getV(rn);
                    b.localGet(ctx.v_tmp0);
                    b.simdOp(0xbc); // i32x4.extmul_low_i16x8_s
                    b.i32Const(1);
                    b.simdOp(0xab); // i32x4.shl
                    if (q) {
                        ctx.getV(rn);
                        b.localGet(ctx.v_tmp0);
                        b.simdOp(0xbd); // i32x4.extmul_high_i16x8_s
                        b.i32Const(1);
                        b.simdOp(0xab); // i32x4.shl
                    } else {
                        b.v128Const(0, 0);
                    }
                    b.i8x16Shuffle(.{ 2, 3, 6, 7, 10, 11, 14, 15, 18, 19, 22, 23, 26, 27, 30, 31 });
                    b.localTee(ctx.v_tmp1);
                    b.localGet(ctx.v_tmp1);
                    b.v128Const(0x8000_8000_8000_8000, 0x8000_8000_8000_8000);
                    b.simdOp(0x2d); // i16x8.eq (-1 if INT16_MIN*INT16_MIN overflow)
                    b.simdOp(0x8e); // i16x8.add (0x8000 + -1 = 0x7fff!)
                } else {
                    // SQDMULH / SQRDMULH .2S/.4S: extmul_low/high_i32x4_s -> <<1 (+ 2^31) -> hi32 -> sat(0x80000000->0x7fffffff)
                    ctx.getV(rn);
                    b.localGet(ctx.v_tmp0);
                    b.simdOp(0xdc); // i64x2.extmul_low_i32x4_s
                    b.i32Const(1);
                    b.simdOp(0xcb); // i64x2.shl
                    if (rounding) {
                        b.v128Const(0x8000_0000, 0x8000_0000);
                        b.simdOp(0xce); // i64x2.add
                    }
                    if (q) {
                        ctx.getV(rn);
                        b.localGet(ctx.v_tmp0);
                        b.simdOp(0xdd); // i64x2.extmul_high_i32x4_s
                        b.i32Const(1);
                        b.simdOp(0xcb); // i64x2.shl
                        if (rounding) {
                            b.v128Const(0x8000_0000, 0x8000_0000);
                            b.simdOp(0xce); // i64x2.add
                        }
                    } else {
                        b.v128Const(0, 0);
                    }
                    b.i8x16Shuffle(.{ 4, 5, 6, 7, 12, 13, 14, 15, 20, 21, 22, 23, 28, 29, 30, 31 });
                    b.localTee(ctx.v_tmp1);
                    b.localGet(ctx.v_tmp1);
                    b.v128Const(0x8000_0000_8000_0000, 0x8000_0000_8000_0000);
                    b.simdOp(0x37); // i32x4.eq (-1 if INT32_MIN*INT32_MIN overflow)
                    b.simdOp(0xae); // i32x4.add (0x80000000 + -1 = 0x7fffffff!)
                }
                clearUpperIfNotQ(b, q);
                ctx.setV(rd);
                return true;
            }
        }
    }

    // ---- AdvSIMD 1..4-register TBL / TBX ------------------------------------
    if ((insn & 0xbfe0_8c00) == 0x0e00_0000) {
        const q = ((insn >> 30) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const len_m1: u3 = @truncate((insn >> 13) & 3);
        const is_tbx = ((insn >> 12) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        ctx.getV(rn);
        ctx.getV(rm);
        b.simdOp(0x0e); // i8x16.swizzle (table reg 0)
        for (1..@as(usize, len_m1) + 1) |k| {
            const k_reg: u5 = rn +% @as(u5, @intCast(k));
            const off_b: u64 = @as(u64, @intCast(k * 16));
            const off_w: u64 = off_b * 0x0101_0101_0101_0101;
            ctx.getV(k_reg);
            ctx.getV(rm);
            b.v128Const(off_w, off_w);
            b.simdOp(0x71); // i8x16.sub (bijection mod 256 -> only [16k..16k+15] lands in 0..15!)
            b.simdOp(0x0e); // i8x16.swizzle
            b.simdOp(0x50); // v128.or
        }
        if (is_tbx) {
            const lim_b: u64 = @as(u64, @intCast((@as(usize, len_m1) + 1) * 16));
            const lim_w: u64 = lim_b * 0x0101_0101_0101_0101;
            ctx.getV(rd);
            ctx.getV(rm);
            b.v128Const(lim_w, lim_w);
            b.simdOp(0x26); // i8x16.lt_u (0xff if in-range else 0x00)
            b.simdOp(0x52); // v128.bitselect(tbl_res, rd, mask)
        }
        clearUpperIfNotQ(b, q);
        ctx.setV(rd);
        return true;
    }

    // ---- Across-Lanes Widening Sum: SADDLV / UADDLV -------------------------
    if ((insn & 0x9f3f_fc00) == 0x0e30_3800) {
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (size == 3 or (size == 2 and !q)) return false;

        ctx.getV(rn);
        if (!q) clearUpperIfNotQ(b, false);
        if (size == 0) {
            // 8B/16B -> 16-bit sum (zero-extended into Vd[15:0])
            b.simdOp(if (u) 0x7d else 0x7c); // i16x8.extadd_pairwise_i8x16_{u,s}
            b.localSet(ctx.v_tmp0);
            inline for (.{ 8, 4, 2 }) |span| {
                var shuf: [16]u8 = @splat(0);
                for (0..span) |i| shuf[i] = @intCast(i + span);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(shuf);
                b.simdOp(0x8e); // i16x8.add
                b.localSet(ctx.v_tmp0);
            }
            b.v128Const(0, 0);
            b.localGet(ctx.v_tmp0);
            b.i16x8ExtractLaneU(0);
            b.i16x8ReplaceLane(0);
        } else if (size == 1) {
            // 4H/8H -> 32-bit sum (zero-extended into Vd[31:0])
            b.simdOp(if (u) 0x7f else 0x7e); // i32x4.extadd_pairwise_i16x8_{u,s}
            b.localSet(ctx.v_tmp0);
            inline for (.{ 8, 4 }) |span| {
                var shuf: [16]u8 = @splat(0);
                for (0..span) |i| shuf[i] = @intCast(i + span);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(shuf);
                b.simdOp(0xae); // i32x4.add
                b.localSet(ctx.v_tmp0);
            }
            b.v128Const(0, 0);
            b.localGet(ctx.v_tmp0);
            b.i32x4ExtractLane(0);
            b.i32x4ReplaceLane(0);
        } else {
            // 4S -> 64-bit sum (zero-extended into Vd[63:0])
            b.localTee(ctx.v_tmp0);
            b.simdOp(if (u) 0xc9 else 0xc7); // i64x2.extend_low_i32x4_{u,s}
            b.localGet(ctx.v_tmp0);
            b.simdOp(if (u) 0xca else 0xc8); // i64x2.extend_high_i32x4_{u,s}
            b.simdOp(0xce); // i64x2.add
            b.localTee(ctx.v_tmp0);
            b.i64x2ExtractLane(0);
            b.localGet(ctx.v_tmp0);
            b.i64x2ExtractLane(1);
            b.i64Add();
            b.localSet(EmitCtx.l_t64_0);
            b.v128Const(0, 0);
            b.localGet(EmitCtx.l_t64_0);
            b.i64x2ReplaceLane(0);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- Scalar ADD/SUB Dd, Dn, Dm (AdvSIMD scalar 64-bit integer) ----------
    if ((insn & 0xdfe0_fc00) == 0x5ee0_8400) {
        const is_sub = ((insn >> 29) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.getV(rn);
        b.i64x2ExtractLane(0);
        ctx.getV(rm);
        b.i64x2ExtractLane(0);
        if (is_sub) b.i64Sub() else b.i64Add();
        b.localSet(EmitCtx.l_t64_0);
        b.v128Const(0, 0);
        b.localGet(EmitCtx.l_t64_0);
        b.i64x2ReplaceLane(0);
        ctx.setV(rd);
        return true;
    }

    // ---- FEAT_DotProd: SDOT / UDOT (vector & by-element) via Wasm v128 ------
    // Vector:     (insn & 0x9fe0_fc00) == 0x0e80_9400
    // By-element: (insn & 0x9fc0_f400) == 0x0f80_e000
    if ((insn & 0x9fe0_fc00) == 0x0e80_9400 or (insn & 0x9fc0_f400) == 0x0f80_e000) {
        const by_elem = (insn & 0x9fc0_f400) == 0x0f80_e000;
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const ext_lo: u32 = if (u) 0x89 else 0x87; // i16x8.extend_low_i8x16_{u,s}
        const ext_hi: u32 = if (u) 0x8a else 0x88; // i16x8.extend_high_i8x16_{u,s}

        if (by_elem) {
            const elem_idx: u8 = @truncate((((insn >> 11) & 1) << 1) | ((insn >> 21) & 1));
            pushBroadcastElem(ctx, rm, elem_idx, 4);
        } else {
            ctx.getV(rm);
        }
        b.localSet(ctx.v_tmp0); // rhs (16 bytes)

        // Low 8 bytes -> 4 pairwise i32 products: [p0+p1, p2+p3, p4+p5, p6+p7]
        ctx.getV(rn);
        b.simdOp(ext_lo);
        b.localGet(ctx.v_tmp0);
        b.simdOp(ext_lo);
        b.simdOp(0xba); // i32x4.dot_i16x8_s (exact for both signed i8 and zero-extended u8!)
        b.localSet(ctx.v_tmp1);

        if (q) {
            // High 8 bytes -> [p8+p9, p10+p11, p12+p13, p14+p15]
            ctx.getV(rn);
            b.simdOp(ext_hi);
            b.localGet(ctx.v_tmp0);
            b.simdOp(ext_hi);
            b.simdOp(0xba);
            b.localSet(ctx.v_tmp0); // hi

            // Sum adjacent pairs: [lo0+lo1, lo2+lo3, hi0+hi1, hi2+hi3]
            ctx.getV(rd);
            b.localGet(ctx.v_tmp1);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(.{ 0, 1, 2, 3, 8, 9, 10, 11, 16, 17, 18, 19, 24, 25, 26, 27 });
            b.localGet(ctx.v_tmp1);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(.{ 4, 5, 6, 7, 12, 13, 14, 15, 20, 21, 22, 23, 28, 29, 30, 31 });
            b.simdOp(0xae); // i32x4.add
            b.simdOp(0xae); // i32x4.add (acc + dot)
            ctx.setV(rd);
        } else {
            // Q == 0: 2 lanes [lo0+lo1, lo2+lo3, 0, 0]
            ctx.getV(rd);
            b.localGet(ctx.v_tmp1);
            b.localGet(ctx.v_tmp1);
            b.i8x16Shuffle(.{ 0, 1, 2, 3, 8, 9, 10, 11, 0, 1, 2, 3, 0, 1, 2, 3 });
            b.localGet(ctx.v_tmp1);
            b.localGet(ctx.v_tmp1);
            b.i8x16Shuffle(.{ 4, 5, 6, 7, 12, 13, 14, 15, 0, 1, 2, 3, 0, 1, 2, 3 });
            b.simdOp(0xae); // i32x4.add
            b.simdOp(0xae); // i32x4.add
            clearUpperIfNotQ(b, false);
            ctx.setV(rd);
        }
        return true;
    }

    // ---- Crypto AES (AESE/AESD/AESMC/AESIMC) — PURE INLINE WASM v128 SIMD! --
    if ((insn & 0xffff_cc00) == 0x4e28_4800) {
        const rd: u5 = @truncate(insn & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const aes_op: u3 = @truncate((insn >> 12) & 0x7); // 4=AESE, 5=AESD, 6=AESMC, 7=AESIMC

        if (aes_op == 4 or aes_op == 5) {
            // AESE/AESD: (Inv)SubBytes((Inv)ShiftRows(Vd ^ Vn)) via v128.load8_lane from .rodata S-box!
            const is_dec = (aes_op == 5);
            const sbox_ptr = if (is_dec) ctx.helpers.aes_inv_sbox_ptr else ctx.helpers.aes_sbox_ptr;
            ctx.getV(rd);
            ctx.getV(rn);
            b.simdOp(0x51); // v128.xor
            b.localTee(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            if (is_dec) {
                b.i8x16Shuffle(.{ 0, 13, 10, 7, 4, 1, 14, 11, 8, 5, 2, 15, 12, 9, 6, 3 });
            } else {
                b.i8x16Shuffle(.{ 0, 5, 10, 15, 4, 9, 14, 3, 8, 13, 2, 7, 12, 1, 6, 11 });
            }
            b.localSet(ctx.v_tmp0);

            b.v128Const(0, 0);
            b.localSet(ctx.v_tmp1);
            inline for (0..16) |lane| {
                b.localGet(ctx.v_tmp0);
                b.i8x16ExtractLaneU(@intCast(lane));
                b.localGet(ctx.v_tmp1);
                b.v128LoadLane(0, 0, sbox_ptr, @intCast(lane));
                if (lane == 15) {
                    ctx.setV(rd);
                } else {
                    b.localSet(ctx.v_tmp1);
                }
            }
            return true;
        } else {
            // AESMC / AESIMC: 100% pure Wasm v128 SIMD (ZERO memory loads, ZERO calls!)
            // xtime(t) = i8x16.shl(t, 1) ^ (i8x16.shr_s(t, 7) & splat(0x1b))
            const is_inv = (aes_op == 7);
            const emitXtime = struct {
                fn run(buf: *W.Buf, src_loc: u32) void {
                    buf.localGet(src_loc);
                    buf.i32Const(1);
                    buf.simdOp(0x6b); // i8x16.shl
                    buf.localGet(src_loc);
                    buf.i32Const(7);
                    buf.simdOp(0x6c); // i8x16.shr_s (0xff if bit7 else 0x00)
                    buf.v128Const(0x1b1b_1b1b_1b1b_1b1b, 0x1b1b_1b1b_1b1b_1b1b);
                    buf.simdOp(0x4e); // v128.and
                    buf.simdOp(0x51); // v128.xor
                }
            }.run;

            ctx.getV(rn);
            b.localSet(ctx.v_tmp0); // x
            if (is_inv) {
                // y = x ^ xtime(xtime(x ^ rotr4(x, 16)))
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.localGet(ctx.v_tmp0);
                b.i8x16Shuffle(.{ 2, 3, 0, 1, 6, 7, 4, 5, 10, 11, 8, 9, 14, 15, 12, 13 }); // r2
                b.simdOp(0x51); // x ^ r2
                b.localSet(ctx.v_tmp1);
                emitXtime(b, ctx.v_tmp1);
                b.localSet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp0);
                emitXtime(b, ctx.v_tmp1);
                b.simdOp(0x51); // x ^ xtime(xtime(x ^ r2))
                b.localSet(ctx.v_tmp0); // x = y
            }
            // r1 = rotr4(x, 8)
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(.{ 1, 2, 3, 0, 5, 6, 7, 4, 9, 10, 11, 8, 13, 14, 15, 12 });
            b.localTee(ctx.v_tmp1); // v_tmp1 = r1, stack: [r1]
            // x ^ r1 -> store in v_tmp1? Keep r1 on stack, compute x ^ r1 into v_tmp1!
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp1);
            b.simdOp(0x51); // x ^ r1
            b.localSet(ctx.v_tmp1); // v_tmp1 = x ^ r1
            emitXtime(b, ctx.v_tmp1); // stack: [r1, xtime(x ^ r1)]
            b.simdOp(0x51); // r1 ^ xtime(x ^ r1)
            // ^ r2 = rotr4(x, 16)
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(.{ 2, 3, 0, 1, 6, 7, 4, 5, 10, 11, 8, 9, 14, 15, 12, 13 });
            b.simdOp(0x51);
            // ^ r3 = rotr4(x, 24)
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(.{ 3, 0, 1, 2, 7, 4, 5, 6, 11, 8, 9, 10, 15, 12, 13, 14 });
            b.simdOp(0x51);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- Crypto PMULL / PMULL2 Vd.1Q, Vn.1D, Vm.1D (0x0ee0_e000 / 0x4ee0_e000)
    // 100% pure-leaf Karatsuba 64x64->128 carry-less multiply (ZERO call_indirect)!
    if ((insn & 0xbfe0_fc00) == 0x0ee0_e000 and ctx.pmull_i64_base != 0xffff_ffff) {
        const rd: u5 = @truncate(insn & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const lane: u8 = if (((insn >> 30) & 1) != 0) 1 else 0;
        const lt = ctx.pmull_i64_base; // 8 scratch i64s: lt + 0..7
        const lu = ctx.pmull_i64_base + 8; // 7 i64s: a0, a1, b0, b1, L, H, M
        const nf: u32 = 0xffff_ffff;
        const clmul32 = struct {
            fn run(buf: *W.Buf, scratch: u32, xa: u32, xb: u32, ya: u32, yb: u32) void {
                const m0: u64 = 0x1111_1111;
                inline for (0..2) |s| {
                    inline for (0..4) |i| {
                        buf.localGet(if (s == 0) xa else ya);
                        const bx = if (s == 0) xb else yb;
                        if (bx != 0xffff_ffff) {
                            buf.localGet(bx);
                            buf.i64Xor();
                        }
                        buf.u64Const(m0 << @intCast(i));
                        buf.i64And();
                        buf.localSet(scratch + @as(u32, @intCast(4 * s + i)));
                    }
                }
                const mk: u64 = 0x1111_1111_1111_1111;
                inline for (0..4) |k| {
                    inline for (0..4) |i| {
                        buf.localGet(scratch + @as(u32, @intCast(i)));
                        buf.localGet(scratch + 4 + @as(u32, @intCast((k + 4 - i) % 4)));
                        buf.i64Mul();
                        if (i > 0) buf.i64Xor();
                    }
                    buf.u64Const(mk << @intCast(k));
                    buf.i64And();
                    if (k > 0) buf.i64Or();
                }
            }
        }.run;

        // Extract 32-bit halves a0, a1, b0, b1 into lu+0..3
        inline for (0..2) |s| {
            ctx.getV(if (s == 0) rn else rm);
            b.i64x2ExtractLane(lane);
            b.localTee(lu + 4);
            b.u64Const(0xffff_ffff);
            b.i64And();
            b.localSet(lu + 2 * @as(u32, @intCast(s)));
            b.localGet(lu + 4);
            b.i64Const(32);
            b.i64ShrU();
            b.localSet(lu + 2 * @as(u32, @intCast(s)) + 1);
        }
        clmul32(b, lt, lu, nf, lu + 2, nf);
        b.localSet(lu + 4); // L
        clmul32(b, lt, lu + 1, nf, lu + 3, nf);
        b.localSet(lu + 5); // H
        clmul32(b, lt, lu, lu + 1, lu + 2, lu + 3);
        b.localGet(lu + 4);
        b.i64Xor();
        b.localGet(lu + 5);
        b.i64Xor();
        b.localSet(lu + 6); // M = mid ^ L ^ H
        // Result lo = L ^ (M << 32), hi = H ^ (M >> 32)
        b.localGet(lu + 4);
        b.localGet(lu + 6);
        b.i64Const(32);
        b.i64Shl();
        b.i64Xor();
        b.simdOp(0x12); // i64x2.splat
        b.localGet(lu + 5);
        b.localGet(lu + 6);
        b.i64Const(32);
        b.i64ShrU();
        b.i64Xor();
        b.i64x2ReplaceLane(1);
        ctx.setV(rd);
        return true;
    }

    // ---- Crypto SHA1 & SHA256 (100% PURE INLINE LEAF WASM — ZERO call_indirect!) ---
    // Eliminates 64-80 call_indirects + 192 v128 spills per 64B SHA-1 / SHA-256 block!
    {
        const sha_op: u3 = @truncate((insn >> 12) & 0x7);
        const is_sha3 = (insn & 0xffe0_8c00) == 0x5e00_0000 and sha_op <= 6;
        const is_sha2 = (insn & 0xffff_cc00) == 0x5e28_0800 and sha_op <= 2;
        if (is_sha3 or is_sha2) {
            const rd: u5 = @truncate(insn & 0x1f);
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rm: u5 = @truncate((insn >> 16) & 0x1f);

            // SHA1H Sd, Sn: rd = zeroext128(rotl32(rn[0], 30))
            if (is_sha2 and sha_op == 0) {
                if (ctx.sha1_sc_base != 0xffff_ffff and ctx.v_loc[rd] != 0xffff_ffff) {
                    if (ctx.findSha1Slot(rn)) |sn| {
                        ctx.touchSha1Slot(sn);
                        b.localGet(ctx.sha1SlotLocal(sn, 0));
                    } else {
                        ctx.getV(rn);
                        b.i32x4ExtractLane(0);
                    }
                    b.i32Const(30);
                    b.i32Rotl();
                    b.localSet(compiler.EmitCtx.l_t32_0);
                    const sd = ctx.allocSha1Slot(rd);
                    b.localGet(compiler.EmitCtx.l_t32_0);
                    b.localSet(ctx.sha1SlotLocal(sd, 0));
                    ctx.markSha1SlotWritten(sd, true);
                    return true;
                }
                ctx.getV(rn);
                b.localTee(ctx.v_tmp0);
                b.i32Const(30);
                b.simdOp(0xab); // i32x4.shl 30
                b.localGet(ctx.v_tmp0);
                b.i32Const(2);
                b.simdOp(0xad); // i32x4.shr_u 2
                b.simdOp(0x50); // v128.or
                b.v128Const(0, 0);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16 });
                ctx.setV(rd);
                return true;
            }

            // SHA1SU0 Vd.4S, Vn.4S, Vm.4S: ((n << 64) | (d >> 64)) ^ d ^ m
            if (is_sha3 and sha_op == 3) {
                ctx.getV(rd);
                ctx.getV(rn);
                b.i8x16Shuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23 });
                ctx.getV(rd);
                b.simdOp(0x51); // v128.xor
                ctx.getV(rm);
                b.simdOp(0x51); // v128.xor
                ctx.setV(rd);
                return true;
            }

            // SHA1SU1 Vd.4S, Vn.4S: t = d ^ (n >> 32); rot1 = rotl32(t, 1); rot1[3] ^= rotl32(t[0], 2)
            // Pure NEON/SIMD128: zero GPR <-> SIMD lane transfers!
            if (is_sha2 and sha_op == 1) {
                ctx.getV(rd);
                ctx.getV(rn);
                b.v128Const(0, 0);
                b.i8x16Shuffle(.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
                b.simdOp(0x51); // t = d ^ (n >> 32)
                b.localTee(ctx.v_tmp0);
                b.i32Const(1);
                b.simdOp(0xab); // i32x4.shl 1
                b.localGet(ctx.v_tmp0);
                b.i32Const(31);
                b.simdOp(0xad); // i32x4.shr_u 31
                b.simdOp(0x50); // rot1 = v128.or
                b.v128Const(0, 0);
                b.localGet(ctx.v_tmp0);
                b.i32Const(2);
                b.simdOp(0xab); // i32x4.shl 2
                b.localGet(ctx.v_tmp0);
                b.i32Const(30);
                b.simdOp(0xad); // i32x4.shr_u 30
                b.simdOp(0x50); // rot2 = rotl32(t, 2)
                b.i8x16Shuffle(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 16, 17, 18, 19 });
                b.simdOp(0x51); // v128.xor
                ctx.setV(rd);
                return true;
            }

            // SHA1C (op 0) / SHA1P (op 1) / SHA1M (op 2): Qd, Sn, Vm.4S (4 unrolled scalar i32 rounds!)
            if (is_sha3 and sha_op <= 2 and ctx.sha256_i32_base != 0xffff_ffff) {
                const base = ctx.sha256_i32_base;
                var x = [4]u32{ base, base + 1, base + 2, base + 3 };
                var y: u32 = base + 4;
                const w = [4]u32{ base + 5, base + 6, base + 7, base + 8 };
                if (ctx.findSha1Slot(rd)) |sr| {
                    ctx.touchSha1Slot(sr);
                    const l0_only = (ctx.sha1_sc_lane0_only & (@as(u4, 1) << sr)) != 0;
                    b.localGet(ctx.sha1SlotLocal(sr, 0));
                    b.localSet(x[0]);
                    inline for (1..4) |i| {
                        if (l0_only) b.i32Const(0) else b.localGet(ctx.sha1SlotLocal(sr, i));
                        b.localSet(x[i]);
                    }
                } else {
                    ctx.getV(rd);
                    b.localSet(ctx.v_tmp0);
                    inline for (0..4) |i| {
                        b.localGet(ctx.v_tmp0);
                        b.i32x4ExtractLane(@intCast(i));
                        b.localSet(x[i]);
                    }
                }
                if (ctx.findSha1Slot(rn)) |sn| {
                    ctx.touchSha1Slot(sn);
                    b.localGet(ctx.sha1SlotLocal(sn, 0));
                    b.localSet(y);
                } else {
                    ctx.getV(rn);
                    b.i32x4ExtractLane(0);
                    b.localSet(y);
                }
                if (ctx.findSha1Slot(rm)) |sm| {
                    ctx.touchSha1Slot(sm);
                    const l0_only = (ctx.sha1_sc_lane0_only & (@as(u4, 1) << sm)) != 0;
                    b.localGet(ctx.sha1SlotLocal(sm, 0));
                    b.localSet(w[0]);
                    inline for (1..4) |i| {
                        if (l0_only) b.i32Const(0) else b.localGet(ctx.sha1SlotLocal(sm, i));
                        b.localSet(w[i]);
                    }
                } else {
                    ctx.getV(rm);
                    b.localSet(ctx.v_tmp0);
                    inline for (0..4) |i| {
                        b.localGet(ctx.v_tmp0);
                        b.i32x4ExtractLane(@intCast(i));
                        b.localSet(w[i]);
                    }
                }
                inline for (0..4) |r| {
                    // y = y +% rotl(x[0], 5) +% f(x[1], x[2], x[3]) +% w[r]
                    b.localGet(y);
                    b.localGet(x[0]);
                    b.i32Const(5);
                    b.i32Rotl();
                    b.i32Add();
                    if (sha_op == 0) {
                        // Choose: ((c ^ d) & b) ^ d
                        b.localGet(x[2]);
                        b.localGet(x[3]);
                        b.i32Xor();
                        b.localGet(x[1]);
                        b.i32And();
                        b.localGet(x[3]);
                        b.i32Xor();
                    } else if (sha_op == 1) {
                        // Parity: b ^ c ^ d
                        b.localGet(x[1]);
                        b.localGet(x[2]);
                        b.i32Xor();
                        b.localGet(x[3]);
                        b.i32Xor();
                    } else {
                        // Majority: (b & c) | ((b | c) & d)
                        b.localGet(x[1]);
                        b.localGet(x[2]);
                        b.i32And();
                        b.localGet(x[1]);
                        b.localGet(x[2]);
                        b.i32Or();
                        b.localGet(x[3]);
                        b.i32And();
                        b.i32Or();
                    }
                    b.i32Add();
                    b.localGet(w[r]);
                    b.i32Add();
                    b.localSet(y);
                    // x[1] = rotl(x[1], 30)
                    b.localGet(x[1]);
                    b.i32Const(30);
                    b.i32Rotl();
                    b.localSet(x[1]);
                    // ROL(Y:X, 32): new (x0, x1, x2, x3, y) = (y, x0, x1, x2, x3)
                    const nx = [4]u32{ y, x[0], x[1], x[2] };
                    y = x[3];
                    x = nx;
                }
                if (ctx.sha1_sc_base != 0xffff_ffff and ctx.v_loc[rd] != 0xffff_ffff) {
                    const sd = ctx.allocSha1Slot(rd);
                    inline for (0..4) |i| {
                        b.localGet(x[i]);
                        b.localSet(ctx.sha1SlotLocal(sd, i));
                    }
                    ctx.markSha1SlotWritten(sd, false);
                } else {
                    b.localGet(x[0]);
                    b.simdOp(0x11); // i32x4.splat
                    b.localGet(x[1]);
                    b.i32x4ReplaceLane(1);
                    b.localGet(x[2]);
                    b.i32x4ReplaceLane(2);
                    b.localGet(x[3]);
                    b.i32x4ReplaceLane(3);
                    ctx.setV(rd);
                }
                return true;
            }

            const emitSigmaVec32 = struct {
                fn run(buf: *W.Buf, loc: u32, comptime r0: i32, comptime r1: i32, comptime sh: i32) void {
                    // rotr32(loc, r0) ^ rotr32(loc, r1) ^ (loc >>u sh)
                    buf.localGet(loc);
                    buf.i32Const(r0);
                    buf.simdOp(0xad); // i32x4.shr_u
                    buf.localGet(loc);
                    buf.i32Const(32 - r0);
                    buf.simdOp(0xab); // i32x4.shl
                    buf.simdOp(0x50); // v128.or

                    buf.localGet(loc);
                    buf.i32Const(r1);
                    buf.simdOp(0xad);
                    buf.localGet(loc);
                    buf.i32Const(32 - r1);
                    buf.simdOp(0xab);
                    buf.simdOp(0x50);
                    buf.simdOp(0x51); // v128.xor

                    buf.localGet(loc);
                    buf.i32Const(sh);
                    buf.simdOp(0xad);
                    buf.simdOp(0x51);
                }
            }.run;

            // SHA256SU0 Vd.4S, Vn.4S: d + sigma0(n<31:0> : d<127:32>)
            if (is_sha2 and sha_op == 2) {
                ctx.getV(rd);
                ctx.getV(rn);
                b.i8x16Shuffle(.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
                b.localSet(ctx.v_tmp0);
                ctx.getV(rd);
                emitSigmaVec32(b, ctx.v_tmp0, 7, 18, 3);
                b.simdOp(0xae); // i32x4.add
                ctx.setV(rd);
                return true;
            }

            // SHA256SU1 Vd.4S, Vn.4S, Vm.4S
            if (is_sha3 and sha_op == 6) {
                ctx.getV(rd);
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(.{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 });
                b.simdOp(0xae); // a = d + (m[0] : n[1..3])
                b.localSet(ctx.v_tmp0);
                ctx.getV(rm);
                ctx.getV(rm);
                b.i8x16Shuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 8, 9, 10, 11, 12, 13, 14, 15 });
                b.localSet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp0);
                emitSigmaVec32(b, ctx.v_tmp1, 17, 19, 10);
                b.simdOp(0xae); // lo_res (words 0..1 exact)
                b.localTee(ctx.v_tmp1); // keep lo_res on stack!
                b.localGet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp1);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 0, 1, 2, 3, 4, 5, 6, 7 });
                b.localSet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp0);
                emitSigmaVec32(b, ctx.v_tmp1, 17, 19, 10);
                b.simdOp(0xae); // hi_res (words 2..3 exact)
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 24, 25, 26, 27, 28, 29, 30, 31 });
                ctx.setV(rd);
                return true;
            }

            // SHA256H / SHA256H2 Qd, Qn, Vm.4S (4 unrolled scalar i32 rounds, 0 calls, 0 spills!)
            if (is_sha3 and (sha_op == 4 or sha_op == 5) and ctx.sha256_i32_base != 0xffff_ffff) {
                const h1 = (sha_op == 4);
                const base = ctx.sha256_i32_base;
                var x = [4]u32{ base, base + 1, base + 2, base + 3 };
                var y = [4]u32{ base + 4, base + 5, base + 6, base + 7 };
                const w = [4]u32{ base + 8, base + 9, base + 10, base + 11 };
                const t = base + 12;
                inline for (0..4) |i| {
                    ctx.getV(if (h1) rd else rn);
                    b.i32x4ExtractLane(@intCast(i));
                    b.localSet(x[i]);
                }
                inline for (0..4) |i| {
                    ctx.getV(if (h1) rn else rd);
                    b.i32x4ExtractLane(@intCast(i));
                    b.localSet(y[i]);
                }
                inline for (0..4) |i| {
                    ctx.getV(rm);
                    b.i32x4ExtractLane(@intCast(i));
                    b.localSet(w[i]);
                }
                inline for (0..4) |r| {
                    // t1 = y[3] + Sigma1(y[0]) + Ch(y[0], y[1], y[2]) + w[r]
                    b.localGet(y[3]);
                    b.localGet(y[0]);
                    b.i32Const(6);
                    b.i32Rotr();
                    b.localGet(y[0]);
                    b.i32Const(11);
                    b.i32Rotr();
                    b.i32Xor();
                    b.localGet(y[0]);
                    b.i32Const(25);
                    b.i32Rotr();
                    b.i32Xor();
                    b.i32Add();
                    b.localGet(y[1]);
                    b.localGet(y[2]);
                    b.i32Xor();
                    b.localGet(y[0]);
                    b.i32And();
                    b.localGet(y[2]);
                    b.i32Xor();
                    b.i32Add();
                    b.localGet(w[r]);
                    b.i32Add();
                    b.localTee(t);
                    // x[3] += t1
                    b.localGet(x[3]);
                    b.i32Add();
                    b.localSet(x[3]);
                    // y[3] = t1 + Sigma0(x[0]) + Maj(x[0], x[1], x[2])
                    b.localGet(t);
                    b.localGet(x[0]);
                    b.i32Const(2);
                    b.i32Rotr();
                    b.localGet(x[0]);
                    b.i32Const(13);
                    b.i32Rotr();
                    b.i32Xor();
                    b.localGet(x[0]);
                    b.i32Const(22);
                    b.i32Rotr();
                    b.i32Xor();
                    b.i32Add();
                    b.localGet(x[0]);
                    b.localGet(x[1]);
                    b.i32And();
                    b.localGet(x[0]);
                    b.localGet(x[1]);
                    b.i32Or();
                    b.localGet(x[2]);
                    b.i32And();
                    b.i32Or();
                    b.i32Add();
                    b.localSet(y[3]);
                    const nx = [4]u32{ y[3], x[0], x[1], x[2] };
                    const ny = [4]u32{ x[3], y[0], y[1], y[2] };
                    x = nx;
                    y = ny;
                }
                const out = if (h1) x else y;
                b.localGet(out[0]);
                b.simdOp(0x11); // i32x4.splat
                b.localGet(out[1]);
                b.i32x4ReplaceLane(1);
                b.localGet(out[2]);
                b.i32x4ReplaceLane(2);
                b.localGet(out[3]);
                b.i32x4ReplaceLane(3);
                ctx.setV(rd);
                return true;
            }

            // SHA1 fallback helper (spills ONLY 1..3 touched V-regs)
            const reads_rd = is_sha3 or (is_sha2 and sha_op >= 1);
            b.localGet(EmitCtx.p_cpu);
            ctx.getV(rn);
            b.v128Store(4, off_cpu_vregs + @as(u32, rn) * 16);
            if (reads_rd and rd != rn) {
                b.localGet(EmitCtx.p_cpu);
                ctx.getV(rd);
                b.v128Store(4, off_cpu_vregs + @as(u32, rd) * 16);
            }
            if (is_sha3 and rm != rn and rm != rd) {
                b.localGet(EmitCtx.p_cpu);
                ctx.getV(rm);
                b.v128Store(4, off_cpu_vregs + @as(u32, rm) * 16);
            }
            b.localGet(EmitCtx.p_cpu);
            b.u32Const(insn);
            b.u32Const(ctx.helpers.crypto);
            b.callIndirect(W.TypeIdx.crypto);
            b.localGet(EmitCtx.p_cpu);
            b.v128Load(4, off_cpu_vregs + @as(u32, rd) * 16);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- Scalar ADDP Dd, Vn.2D (0x5ef1_b800) --------------------------------
    if ((insn & 0xffff_fc00) == 0x5ef1_b800) {
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.getV(rn);
        b.i64x2ExtractLane(0);
        ctx.getV(rn);
        b.i64x2ExtractLane(1);
        b.i64Add();
        b.localSet(EmitCtx.l_t64_0);
        b.v128Const(0, 0);
        b.localGet(EmitCtx.l_t64_0);
        b.i64x2ReplaceLane(0);
        ctx.setV(rd);
        return true;
    }

    // ---- Scalar AdvSIMD FABD Sd/Dd, Sn/Dn, Sm/Dm (0x7ea0_d400) --------------
    if ((insn & 0xffa0_fc00) == 0x7ea0_d400) {
        if (!ctx.fpcr_rn) return false;
        const is_f64 = ((insn >> 22) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (is_f64) {
            getDFp(ctx, rn);
            getDFp(ctx, rm);
            b.f64Sub();
            b.f64Abs();
            commitScalarF64(ctx, pc, insn, rd);
        } else {
            getSFp(ctx, rn);
            getSFp(ctx, rm);
            b.f32Sub();
            b.f32Abs();
            commitScalarF32(ctx, pc, insn, rd);
        }
        return true;
    }

    // ---- Scalar AdvSIMD FRECPS / FRSQRTS Sd/Dd, Sn/Dn, Sm/Dm ----------------
    if (ctx.canFuse() and ctx.fpcr_rn and ((insn & 0xffa0_fc00) == 0x5e20_fc00 or (insn & 0xffa0_fc00) == 0x5ea0_fc00)) {
        const is_rsqrts = ((insn >> 23) & 1) != 0;
        const is_f64 = ((insn >> 22) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        getVFp(ctx, rn, is_f64);
        getVFp(ctx, rm, is_f64);
        if (is_f64) {
            const c: u64 = if (is_rsqrts) @bitCast(@as(f64, 3.0)) else @bitCast(@as(f64, 2.0));
            b.v128Const(c, c);
            emitFma(ctx, 0x108, .one);
            if (is_rsqrts) emitHalveStep(ctx, true);
            b.f64x2ExtractLane(0);
            commitScalarF64(ctx, pc, insn, rd);
        } else {
            const c32: u32 = if (is_rsqrts) @bitCast(@as(f32, 3.0)) else @bitCast(@as(f32, 2.0));
            const c64: u64 = @as(u64, c32) | (@as(u64, c32) << 32);
            b.v128Const(c64, c64);
            emitFma(ctx, 0x106, .one);
            if (is_rsqrts) emitHalveStep(ctx, false);
            b.f32x4ExtractLane(0);
            commitScalarF32(ctx, pc, insn, rd);
        }
        return true;
    }

    // ---- Scalar AdvSIMD integer Three-Same: CMGT/CMGE/CMHI/CMHS/CMEQ/CMTST (D)
    if ((insn & 0xdfe0_0400) == 0x5ee0_0400) {
        const u = ((insn >> 29) & 1) != 0;
        const opcode: u5 = @truncate((insn >> 11) & 0x1f);
        if (opcode == 0b00110 or opcode == 0b00111 or opcode == 0b10001) {
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            b.v128Const(0, 0);
            b.i32Const(0);
            ctx.getV(rn);
            b.i64x2ExtractLane(0);
            ctx.getV(rm);
            b.i64x2ExtractLane(0);
            switch (opcode) {
                0b00110 => if (u) b.i64GtU() else b.i64GtS(), // CMHI / CMGT
                0b00111 => if (u) b.i64GeU() else b.i64GeS(), // CMHS / CMGE
                0b10001 => if (u) b.i64Eq() else { // CMEQ / CMTST
                    b.i64And();
                    b.i64Const(0);
                    b.i64Ne();
                },
                else => unreachable,
            }
            b.i32Sub(); // 0 or -1
            b.i64ExtendI32S(); // 0 or 0xffff_ffff_ffff_ffff
            b.i64x2ReplaceLane(0);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- Scalar AdvSIMD integer ABS / NEG Dd, Dn ----------------------------
    if ((insn & 0xdffe_fc00) == 0x5ee0_b800) {
        const is_neg = ((insn >> 29) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (is_neg) {
            b.v128Const(0, 0);
            b.i64Const(0);
            ctx.getV(rn);
            b.i64x2ExtractLane(0);
            b.i64Sub();
            b.i64x2ReplaceLane(0);
        } else {
            ctx.getV(rn);
            b.simdOp(0xc0); // i64x2.abs
            clearUpperIfNotQ(b, false);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- Scalar AdvSIMD integer compare-with-zero: CMGT/CMGE/CMEQ/CMLE/CMLT Dd, Dn, #0
    if ((insn & 0xdffe_0c00) == 0x5ee0_0800) {
        const u = ((insn >> 29) & 1) != 0;
        const opcode: u5 = @truncate((insn >> 12) & 0x1f);
        if (opcode == 0b01000 or opcode == 0b01001 or (opcode == 0b01010 and !u)) {
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            b.v128Const(0, 0);
            b.i32Const(0);
            ctx.getV(rn);
            b.i64x2ExtractLane(0);
            switch (opcode) {
                0b01000 => { b.i64Const(0); if (u) b.i64GeS() else b.i64GtS(); }, // CMGE#0 / CMGT#0
                0b01001 => if (u) { b.i64Const(0); b.i64LeS(); } else b.i64Eqz(), // CMLE#0 / CMEQ#0
                0b01010 => { b.i64Const(0); b.i64LtS(); }, // CMLT#0
                else => unreachable,
            }
            b.i32Sub();
            b.i64ExtendI32S();
            b.i64x2ReplaceLane(0);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- FRECPE / FRSQRTE / FRECPX (inline fast path for FRECPE.4S/.2S/S + 1-reg helper!)
    {
        const is_frecpe_vec = (insn & 0xbfbf_fc00) == 0x0ea1_d800;
        const is_frsqrte_vec = (insn & 0xbfbf_fc00) == 0x2ea1_d800;
        const is_frecpe_sc = (insn & 0xffbf_fc00) == 0x5ea1_d800;
        const is_frsqrte_sc = (insn & 0xffbf_fc00) == 0x7ea1_d800;
        const is_frecpx = (insn & 0xffbf_fc00) == 0x5ea1_f800;
        if (is_frecpe_vec or is_frsqrte_vec or is_frecpe_sc or is_frsqrte_sc or is_frecpx) {
            const q = ((insn >> 30) & 1) != 0;
            const is_f64 = ((insn >> 22) & 1) != 0;
            const is_scalar = is_frecpe_sc or is_frsqrte_sc or is_frecpx;
            if (!is_scalar and is_f64 and !q) return false;
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);

            // Ultra-fast inline normal path for FRECPE f32 (.4S, .2S, S):
            // 100% bit-exact for exp in [1..252] (both FPCR=0 & FPCR.FZ=1), zero helper call!
            if ((is_frecpe_vec or is_frecpe_sc) and !is_f64 and ctx.fpcr_rn) {
                const n_lanes: usize = if (is_frecpe_sc) 1 else if (q) 4 else 2;
                ctx.getV(rn);
                b.localSet(ctx.v_tmp0);
                // Check if all active lanes have biased exponent in [1..252]:
                // ((bits & 0x7f800000) - 0x00800000) <u 0x7e000000 (252 << 23)
                b.localGet(ctx.v_tmp0);
                if (n_lanes < 4) {
                    // Mask inactive lanes to 1.0 (0x3f800000) so they never trigger edge path!
                    const one_w: u64 = 0x3f80_0000_3f80_0000;
                    b.v128Const(one_w, one_w);
                    if (n_lanes == 1) {
                        b.i8x16Shuffle(.{ 0, 1, 2, 3, 16, 17, 18, 19, 16, 17, 18, 19, 16, 17, 18, 19 });
                    } else {
                        b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 16, 17, 18, 19 });
                    }
                }
                b.v128Const(0x7f80_0000_7f80_0000, 0x7f80_0000_7f80_0000);
                b.simdOp(0x4e); // v128.and (exp bits)
                b.v128Const(0x0080_0000_0080_0000, 0x0080_0000_0080_0000);
                b.simdOp(0xb1); // i32x4.sub (exp - 1)
                b.v128Const(0x7e00_0000_7e00_0000, 0x7e00_0000_7e00_0000); // 252 << 23
                b.simdOp(0x40); // i32x4.ge_u (non-zero if exp==0 or exp>=253)
                b.simdOp(0x53); // v128.any_true
                b.ifCold(.void);
                // Rare edge lane (0/subnormal/Inf/NaN/overflow): 1-reg helper!
                b.localGet(EmitCtx.p_cpu);
                b.localGet(ctx.v_tmp0);
                b.v128Store(4, off_cpu_vregs + @as(u32, rn) * 16);
                b.localGet(EmitCtx.p_cpu);
                b.u32Const(insn);
                b.u32Const(ctx.helpers.float_est);
                b.callIndirect(W.TypeIdx.crypto);
                b.localGet(EmitCtx.p_cpu);
                b.v128Load(4, off_cpu_vregs + @as(u32, rd) * 16);
                ctx.setV(rd);
                b.else_();
                // Fast inline bit-exact FRECPE via 256-byte recip_est_table!
                b.v128Const(0, 0);
                inline for (0..4) |lane| {
                    if (lane < n_lanes) {
                        b.localGet(ctx.v_tmp0);
                        b.i32x4ExtractLane(@intCast(lane));
                        b.localTee(EmitCtx.l_t32_0);
                        // sign | ((253 << 23) - (x & 0x7f800000))
                        b.u32Const(0x8000_0000);
                        b.i32And();
                        b.u32Const(253 << 23);
                        b.localGet(EmitCtx.l_t32_0);
                        b.u32Const(0x7f80_0000);
                        b.i32And();
                        b.i32Sub();
                        b.i32Or();
                        // | (recip_est_table[(x >> 15) & 0xff] << 15)
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(15);
                        b.i32ShrU();
                        b.i32Const(0xff);
                        b.i32And();
                        b.i32Load8U(ctx.helpers.recip_est_ptr);
                        b.i32Const(15);
                        b.i32Shl();
                        b.i32Or();
                        b.i32x4ReplaceLane(@intCast(lane));
                    }
                }
                ctx.setV(rd);
                b.end();
                return true;
            }

            // All other forms (FRECPE.2D/D, FRSQRTE, FRECPX): 1-reg lightweight helper (ZERO full spill!)
            b.localGet(EmitCtx.p_cpu);
            ctx.getV(rn);
            b.v128Store(4, off_cpu_vregs + @as(u32, rn) * 16);
            b.localGet(EmitCtx.p_cpu);
            b.u32Const(insn);
            b.u32Const(ctx.helpers.float_est);
            b.callIndirect(W.TypeIdx.crypto);
            b.localGet(EmitCtx.p_cpu);
            b.v128Load(4, off_cpu_vregs + @as(u32, rd) * 16);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- Across-Lanes Float: FMAXV / FMINV / FMAXNMV / FMINNMV (.4S) --------
    if ((insn & 0xff7f_cc00) == 0x6e30_c800) {
        const opcode: u5 = @truncate((insn >> 12) & 0x1f);
        if (ctx.fpcr_rn and (opcode == 0x0c or opcode == 0x0f)) {
            const is_min = ((insn >> 23) & 1) != 0;
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            const mm_op: u32 = if (is_min) 0xe8 else 0xe9; // f32x4.min / f32x4.max
            getVFp(ctx, rn, false);
            b.localTee(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(.{ 4, 5, 6, 7, 0, 1, 2, 3, 12, 13, 14, 15, 8, 9, 10, 11 });
            b.simdOp(mm_op); // [mm(0,1), mm(0,1), mm(2,3), mm(2,3)]
            b.localTee(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(.{ 8, 9, 10, 11, 12, 13, 14, 15, 0, 1, 2, 3, 4, 5, 6, 7 });
            b.simdOp(mm_op); // lane 0 = mm(mm(0,1), mm(2,3))
            b.f32x4ExtractLane(0);
            commitScalarF32(ctx, pc, insn, rd);
            return true;
        }
    }

    // ---- Across-Lanes: ADDV / SMAXV / UMAXV / SMINV / UMINV -----------------
    if ((insn & 0x9f3e_0c00) == 0x0e30_0800) {
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const opcode: u5 = @truncate((insn >> 12) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (size == 3 or (size == 2 and !q)) return false;

        const reduce_op: u32 = switch (opcode) {
            0b11011 => if (u) return false else switch (size) { // ADDV
                0 => 0x6e,
                1 => 0x8e,
                2 => 0xae,
                else => unreachable,
            },
            0b01010 => switch (size) { // SMAXV / UMAXV
                0 => if (u) 0x79 else 0x78,
                1 => if (u) 0x99 else 0x98,
                2 => if (u) 0xb9 else 0xb8,
                else => unreachable,
            },
            0b11010 => switch (size) { // SMINV / UMINV
                0 => if (u) 0x77 else 0x76,
                1 => if (u) 0x97 else 0x96,
                2 => if (u) 0xb7 else 0xb6,
                else => unreachable,
            },
            else => return false,
        };

        // Tree reduction in log2(n_lanes) Wasm SIMD shuffles + ops!
        ctx.getV(rn);
        b.localSet(ctx.v_tmp0);
        const esz: u8 = @as(u8, 1) << size;
        var span: u8 = if (q) 8 else 4;
        while (span >= esz) : (span >>= 1) {
            var shuf: [16]u8 = @splat(0);
            for (0..span) |i| shuf[i] = @intCast(i + span);
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.localGet(ctx.v_tmp0);
            b.i8x16Shuffle(shuf);
            b.simdOp(reduce_op);
            b.localSet(ctx.v_tmp0);
        }
        // Extract lane 0, zero upper bits of Vd!
        b.v128Const(0, 0);
        b.localGet(ctx.v_tmp0);
        switch (size) {
            0 => { b.i8x16ExtractLaneU(0); b.i8x16ReplaceLane(0); },
            1 => { b.i16x8ExtractLaneU(0); b.i16x8ReplaceLane(0); },
            2 => { b.i32x4ExtractLane(0); b.i32x4ReplaceLane(0); },
            else => unreachable,
        }
        ctx.setV(rd);
        return true;
    }

    return false;
}
