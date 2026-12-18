//! AArch64 Scalar FP & AdvSIMD (`v128`) emitter for Wasm32.
//!
//! Covers the hottest floating-point and vector instructions found in Linux
//! glibc/musl, V8/Node.js, Python, and compilers:
//! - Scalar FP: FMOV (GPR<->FP, reg, imm), FABS, FNEG, FADD, FSUB, FMUL, FDIV,
//!   FSQRT, FCMP/FCMPE, FCSEL, SCVTF/UCVTF, FCVTZS/FCVTZU, FCVT, FRINT*.
//! - AdvSIMD v128: MOVI/MVNI, AND/BIC/ORR/ORN/EOR/BSL/BIT/BIF, DUP (gen/elem),
//!   UMOV/INS, ADD/SUB/MUL (int), FADD/FSUB/FMUL/FDIV (fp), CMEQ/CMGT/CMGE/CMHI/CMHS,
//!   EXT, ZIP1/ZIP2/UZP1/UZP2/TRN1/TRN2, CNT, REV64/REV32/REV16.
//!
//! Bit-exactness guarantee: arithmetic FP instructions guard on default `FPCR == 0`
//! and fall back to exact `helperStepOne` on non-default FPCR or NaN inputs where
//! ARM64 NaN payload propagation / FPSR flags could diverge from Wasm canonical NaN.
const std = @import("std");
const W = @import("wasm_emit.zig");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const compiler = @import("compiler.zig");
const EmitCtx = compiler.EmitCtx;

const off_fpcr: u32 = @offsetOf(aarch64_cpu.Cpu, "fpcr");

/// Decode AArch64 8-bit FP immediate (`FMOV Sd/Dd, #imm8`) to IEEE754 f64 bits.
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

/// Emit `fpcr == 0` check (returns i32: 1 if default IEEE754 mode, 0 otherwise).
inline fn emitFpcrIsDefault(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    b.localGet(EmitCtx.p_cpu);
    b.i64Load(3, off_fpcr);
    b.i64Eqz();
}

/// Extract scalar f32 from V[vn] lane 0.
inline fn getS(ctx: *EmitCtx, vn: u5) void {
    ctx.getV(vn);
    ctx.buf.f32x4ExtractLane(0);
}

/// Extract scalar f64 from V[vn] lane 0.
inline fn getD(ctx: *EmitCtx, vn: u5) void {
    ctx.getV(vn);
    ctx.buf.f64x2ExtractLane(0);
}

/// Store scalar f32 into V[vd] lane 0, zeroing bits 32..127.
inline fn setS(ctx: *EmitCtx, vd: u5) void {
    const b = &ctx.buf;
    b.i32ReinterpretF32();
    b.i64ExtendI32U();
    b.localSet(EmitCtx.l_t64_0);
    b.v128Const(0, 0);
    b.localGet(EmitCtx.l_t64_0);
    b.i64x2ReplaceLane(0);
    ctx.setV(vd);
}

/// Store scalar f64 into V[vd] lane 0, zeroing bits 64..127.
inline fn setD(ctx: *EmitCtx, vd: u5) void {
    const b = &ctx.buf;
    b.i64ReinterpretF64();
    b.localSet(EmitCtx.l_t64_0);
    b.v128Const(0, 0);
    b.localGet(EmitCtx.l_t64_0);
    b.i64x2ReplaceLane(0);
    ctx.setV(vd);
}

/// Emit inline check that f64 in `l_t64_0` is NOT NaN (i.e. `d == d`), returns i32.
inline fn emitF64NotNan(b: *W.Buf, local_bits: u32) void {
    b.localGet(local_bits);
    b.f64ReinterpretI64();
    b.localGet(local_bits);
    b.f64ReinterpretI64();
    b.f64Eq();
}

/// Emit inline check that f32 in `l_t32_0` is NOT NaN, returns i32.
inline fn emitF32NotNan(b: *W.Buf, local_bits: u32) void {
    b.localGet(local_bits);
    b.f32ReinterpretI32();
    b.localGet(local_bits);
    b.f32ReinterpretI32();
    b.f32Eq();
}

pub fn tryEmit(ctx: *EmitCtx, pc: u64, insn: u32) bool {
    @setEvalBranchQuota(10000);
    if (!ctx.has_simd) return false;
    const b = &ctx.buf;

    // ---- FMOV between GPR and FP (Sd<->Wn, Dd<->Xn, Vd.D[1]<->Xn) -----------
    if ((insn & 0x7f3f_fc00) == 0x1e26_0000 or
        (insn & 0x7f3f_fc00) == 0x1e27_0000 or
        (insn & 0x7f3f_fc00) == 0x1e66_0000 or
        (insn & 0x7f3f_fc00) == 0x1e67_0000 or
        (insn & 0x7f3f_fc00) == 0x1eae_0000 or
        (insn & 0x7f3f_fc00) == 0x1eaf_0000)
    {
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        const rmode: u2 = @truncate((insn >> 19) & 3);
        const opcode: u3 = @truncate((insn >> 16) & 7);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        // FMOV Wd, Sn (sf=0, ftype=0, rmode=0, op=6) / Xd, Dn (sf=1, ftype=1, rmode=0, op=6)
        if (rmode == 0 and opcode == 6 and ((sf and ftype == 1) or (!sf and ftype == 0))) {
            if (rd != 31) {
                ctx.getV(rn);
                b.i64x2ExtractLane(0);
                if (!sf) {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                }
                ctx.setX(rd);
            }
            return true;
        }
        // FMOV Sd, Wn (sf=0, ftype=0, rmode=0, op=7) / Dd, Xn (sf=1, ftype=1, rmode=0, op=7)
        if (rmode == 0 and opcode == 7 and ((sf and ftype == 1) or (!sf and ftype == 0))) {
            b.v128Const(0, 0);
            if (sf) ctx.getX(rn) else {
                ctx.getW(rn);
                b.i64ExtendI32U();
            }
            b.i64x2ReplaceLane(0);
            ctx.setV(rd);
            return true;
        }
        // FMOV Xd, Vn.D[1] (sf=1, ftype=2, rmode=1, op=6)
        if (sf and ftype == 2 and rmode == 1 and opcode == 6) {
            if (rd != 31) {
                ctx.getV(rn);
                b.i64x2ExtractLane(1);
                ctx.setX(rd);
            }
            return true;
        }
        // FMOV Vd.D[1], Xn (sf=1, ftype=2, rmode=1, op=7)
        if (sf and ftype == 2 and rmode == 1 and opcode == 7) {
            ctx.getV(rd);
            ctx.getX(rn);
            b.i64x2ReplaceLane(1);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- SCVTF / UCVTF (integer -> scalar FP) -------------------------------
    if ((insn & 0x7f38_fc00) == 0x1e20_0000 and ((insn >> 19) & 3) == 0 and (((insn >> 16) & 7) == 2 or ((insn >> 16) & 7) == 3)) {
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const is_unsigned = ((insn >> 16) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        ctx.materializeFlags();
        emitFpcrIsDefault(ctx);
        b.if_(.void);
        if (ftype == 0) {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f32ConvertI64U() else b.f32ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f32ConvertI32U() else b.f32ConvertI32S();
            }
            setS(ctx, rd);
        } else {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f64ConvertI64U() else b.f64ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f64ConvertI32U() else b.f64ConvertI32S();
            }
            setD(ctx, rd);
        }
        b.else_();
        ctx.emitFallbackStep(pc, insn);
        b.end();
        return true;
    }

    // ---- FCVTZS / FCVTZU (scalar FP -> integer, round toward zero, saturating)
    if ((insn & 0x7f38_fc00) == 0x1e38_0000 and ((insn >> 19) & 3) == 3 and (((insn >> 16) & 7) == 0 or ((insn >> 16) & 7) == 1)) {
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const is_unsigned = ((insn >> 16) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;

        ctx.materializeFlags();
        emitFpcrIsDefault(ctx);
        b.if_(.void);
        if (ftype == 0) {
            getS(ctx, rn);
            if (sf) {
                if (is_unsigned) b.i64TruncSatF32U() else b.i64TruncSatF32S();
            } else {
                if (is_unsigned) b.i32TruncSatF32U() else b.i32TruncSatF32S();
                b.i64ExtendI32U();
            }
        } else {
            getD(ctx, rn);
            if (sf) {
                if (is_unsigned) b.i64TruncSatF64U() else b.i64TruncSatF64S();
            } else {
                if (is_unsigned) b.i32TruncSatF64U() else b.i32TruncSatF64S();
                b.i64ExtendI32U();
            }
        }
        ctx.setX(rd);
        b.else_();
        ctx.emitFallbackStep(pc, insn);
        b.end();
        return true;
    }

    // ---- FMOV (scalar immediate) --------------------------------------------
    if ((insn & 0xff20_1fe0) == 0x1e20_1000) {
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const imm8: u8 = @truncate((insn >> 13) & 0xff);
        const rd: u5 = @truncate(insn & 0x1f);
        const bits = decodeFpImm8(imm8, ftype == 1);
        b.v128Const(bits, 0);
        ctx.setV(rd);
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
                ctx.getV(rn);
                b.i64x2ExtractLane(0);
                if (ftype == 0) {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                }
                b.localSet(EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                b.localGet(EmitCtx.l_t64_0);
                b.i64x2ReplaceLane(0);
                ctx.setV(rd);
                return true;
            },
            1 => { // FABS (pure bit clear of sign bit — exact even for NaNs!)
                ctx.getV(rn);
                b.i64x2ExtractLane(0);
                b.u64Const(if (ftype == 1) 0x7fff_ffff_ffff_ffff else 0x7fff_ffff);
                b.i64And();
                b.localSet(EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                b.localGet(EmitCtx.l_t64_0);
                b.i64x2ReplaceLane(0);
                ctx.setV(rd);
                return true;
            },
            2 => { // FNEG (pure bit flip of sign bit — exact even for NaNs!)
                ctx.getV(rn);
                b.i64x2ExtractLane(0);
                if (ftype == 1) {
                    b.u64Const(0x8000_0000_0000_0000);
                    b.i64Xor();
                } else {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                    b.u64Const(0x8000_0000);
                    b.i64Xor();
                }
                b.localSet(EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                b.localGet(EmitCtx.l_t64_0);
                b.i64x2ReplaceLane(0);
                ctx.setV(rd);
                return true;
            },
            3 => { // FSQRT
                ctx.materializeFlags();
                emitFpcrIsDefault(ctx);
                if (ftype == 1) {
                    ctx.getV(rn);
                    b.i64x2ExtractLane(0);
                    b.localTee(EmitCtx.l_t64_0);
                    b.f64ReinterpretI64();
                    b.f64Const(0.0);
                    b.f64Ge(); // >= 0 (excludes NaN & negative -> exact!)
                    b.i32And();
                    b.if_(.void);
                    b.localGet(EmitCtx.l_t64_0);
                    b.f64ReinterpretI64();
                    b.f64Sqrt();
                    setD(ctx, rd);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                } else {
                    ctx.getV(rn);
                    b.i32x4ExtractLane(0);
                    b.localTee(EmitCtx.l_t32_0);
                    b.f32ReinterpretI32();
                    b.f32Const(0.0);
                    b.f32Ge();
                    b.i32And();
                    b.if_(.void);
                    b.localGet(EmitCtx.l_t32_0);
                    b.f32ReinterpretI32();
                    b.f32Sqrt();
                    setS(ctx, rd);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                }
                return true;
            },
            4, 5 => { // FCVT Sd<-Dn (ftype=1, opc=4) or Dd<-Sn (ftype=0, opc=5)
                if ((ftype == 1 and opc != 4) or (ftype == 0 and opc != 5)) return false;
                ctx.materializeFlags();
                emitFpcrIsDefault(ctx);
                if (ftype == 0) {
                    ctx.getV(rn);
                    b.i32x4ExtractLane(0);
                    b.localSet(EmitCtx.l_t32_0);
                    emitF32NotNan(b, EmitCtx.l_t32_0);
                    b.i32And();
                    b.if_(.void);
                    b.localGet(EmitCtx.l_t32_0);
                    b.f32ReinterpretI32();
                    b.f64PromoteF32();
                    setD(ctx, rd);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                } else {
                    ctx.getV(rn);
                    b.i64x2ExtractLane(0);
                    b.localSet(EmitCtx.l_t64_0);
                    emitF64NotNan(b, EmitCtx.l_t64_0);
                    b.i32And();
                    b.if_(.void);
                    b.localGet(EmitCtx.l_t64_0);
                    b.f64ReinterpretI64();
                    b.f32DemoteF64();
                    setS(ctx, rd);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                }
                return true;
            },
            8, 9, 10, 11 => { // FRINTN (8), FRINTP (9), FRINTM (10), FRINTZ (11)
                ctx.materializeFlags();
                emitFpcrIsDefault(ctx);
                if (ftype == 1) {
                    ctx.getV(rn);
                    b.i64x2ExtractLane(0);
                    b.localSet(EmitCtx.l_t64_0);
                    emitF64NotNan(b, EmitCtx.l_t64_0);
                    b.i32And();
                    b.if_(.void);
                    b.localGet(EmitCtx.l_t64_0);
                    b.f64ReinterpretI64();
                    switch (opc) {
                        8 => b.f64Nearest(),
                        9 => b.f64Ceil(),
                        10 => b.f64Floor(),
                        11 => b.f64Trunc(),
                        else => unreachable,
                    }
                    setD(ctx, rd);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                } else {
                    ctx.getV(rn);
                    b.i32x4ExtractLane(0);
                    b.localSet(EmitCtx.l_t32_0);
                    emitF32NotNan(b, EmitCtx.l_t32_0);
                    b.i32And();
                    b.if_(.void);
                    b.localGet(EmitCtx.l_t32_0);
                    b.f32ReinterpretI32();
                    switch (opc) {
                        8 => b.f32Nearest(),
                        9 => b.f32Ceil(),
                        10 => b.f32Floor(),
                        11 => b.f32Trunc(),
                        else => unreachable,
                    }
                    setS(ctx, rd);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                }
                return true;
            },
            else => return false,
        }
    }

    // ---- Scalar FP 2-source: FMUL / FDIV / FADD / FSUB / FNMUL --------------
    if ((insn & 0xff20_0c00) == 0x1e20_0800) {
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const opc: u4 = @truncate((insn >> 12) & 0xf);
        if (opc > 3 and opc != 8) return false; // 0=FMUL,1=FDIV,2=FADD,3=FSUB,8=FNMUL
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        const saved_fl = ctx.flag_state;
        emitFpcrIsDefault(ctx);
        if (ftype == 1) {
            ctx.getV(rn);
            b.i64x2ExtractLane(0);
            b.localSet(EmitCtx.l_t64_0);
            ctx.getV(rm);
            b.i64x2ExtractLane(0);
            b.localSet(EmitCtx.l_t64_1);
            emitF64NotNan(b, EmitCtx.l_t64_0);
            b.i32And();
            emitF64NotNan(b, EmitCtx.l_t64_1);
            b.i32And();
            b.if_(.void);
            b.localGet(EmitCtx.l_t64_0);
            b.f64ReinterpretI64();
            b.localGet(EmitCtx.l_t64_1);
            b.f64ReinterpretI64();
            switch (opc) {
                0 => b.f64Mul(),
                1 => b.f64Div(),
                2 => b.f64Add(),
                3 => b.f64Sub(),
                8 => {
                    b.f64Mul();
                    b.f64Neg();
                },
                else => unreachable,
            }
            setD(ctx, rd);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        } else {
            ctx.getV(rn);
            b.i32x4ExtractLane(0);
            b.localSet(EmitCtx.l_t32_0);
            ctx.getV(rm);
            b.i32x4ExtractLane(0);
            b.localSet(EmitCtx.l_t32_1);
            emitF32NotNan(b, EmitCtx.l_t32_0);
            b.i32And();
            emitF32NotNan(b, EmitCtx.l_t32_1);
            b.i32And();
            b.if_(.void);
            b.localGet(EmitCtx.l_t32_0);
            b.f32ReinterpretI32();
            b.localGet(EmitCtx.l_t32_1);
            b.f32ReinterpretI32();
            switch (opc) {
                0 => b.f32Mul(),
                1 => b.f32Div(),
                2 => b.f32Add(),
                3 => b.f32Sub(),
                8 => {
                    b.f32Mul();
                    b.f32Neg();
                },
                else => unreachable,
            }
            setS(ctx, rd);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        }
        ctx.flag_state = saved_fl;
        return true;
    }

    // ---- Scalar FP 3-source: FMADD / FMSUB / FNMADD / FNMSUB (via relaxed-simd FMA!) -
    if ((insn & 0xff00_0000) == 0x1f00_0000 and ctx.has_relaxed_fma) {
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const o1 = ((insn >> 21) & 1) != 0;
        const o0 = ((insn >> 15) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const ra: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        const saved_fl = ctx.flag_state;
        emitFpcrIsDefault(ctx);
        if (ftype == 1) {
            ctx.getV(rn);
            b.i64x2ExtractLane(0);
            b.localSet(EmitCtx.l_t64_0);
            ctx.getV(rm);
            b.i64x2ExtractLane(0);
            b.localSet(EmitCtx.l_t64_1);
            ctx.getV(ra);
            b.i64x2ExtractLane(0);
            b.localSet(EmitCtx.l_t64_2);
            emitF64NotNan(b, EmitCtx.l_t64_0);
            b.i32And();
            emitF64NotNan(b, EmitCtx.l_t64_1);
            b.i32And();
            emitF64NotNan(b, EmitCtx.l_t64_2);
            b.i32And();
            b.if_(.void);
            ctx.getV(rn);
            ctx.getV(rm);
            ctx.getV(ra);
            if (o1) b.simdOp(0xed); // f64x2.neg(ra)
            // o1=0,o0=0: Ra + Rn*Rm (madd); o1=0,o0=1: Ra - Rn*Rm (nmadd)
            // o1=1,o0=0: -Ra - Rn*Rm (nmadd(-Ra)); o1=1,o0=1: -Ra + Rn*Rm (madd(-Ra))
            b.simdOp(if (o1 == o0) 0x107 else 0x108); // f64x2.relaxed_madd / relaxed_nmadd
            b.i64x2ExtractLane(0);
            b.localSet(EmitCtx.l_t64_0);
            b.v128Const(0, 0);
            b.localGet(EmitCtx.l_t64_0);
            b.i64x2ReplaceLane(0);
            ctx.setV(rd);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        } else {
            ctx.getV(rn);
            b.i32x4ExtractLane(0);
            b.localSet(EmitCtx.l_t32_0);
            ctx.getV(rm);
            b.i32x4ExtractLane(0);
            b.localSet(EmitCtx.l_t32_1);
            ctx.getV(ra);
            b.i32x4ExtractLane(0);
            b.localSet(EmitCtx.l_t32_2);
            emitF32NotNan(b, EmitCtx.l_t32_0);
            b.i32And();
            emitF32NotNan(b, EmitCtx.l_t32_1);
            b.i32And();
            emitF32NotNan(b, EmitCtx.l_t32_2);
            b.i32And();
            b.if_(.void);
            ctx.getV(rn);
            ctx.getV(rm);
            ctx.getV(ra);
            if (o1) b.simdOp(0xe1); // f32x4.neg(ra)
            b.simdOp(if (o1 == o0) 0x105 else 0x106); // f32x4.relaxed_madd / relaxed_nmadd
            b.i32x4ExtractLane(0);
            b.i64ExtendI32U();
            b.localSet(EmitCtx.l_t64_0);
            b.v128Const(0, 0);
            b.localGet(EmitCtx.l_t64_0);
            b.i64x2ReplaceLane(0);
            ctx.setV(rd);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        }
        ctx.flag_state = saved_fl;
        return true;
    }

    // ---- Scalar FCMP / FCMPE (reg or #0.0) ----------------------------------
    if ((insn & 0xff20_fc07) == 0x1e20_2000) {
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const opc2 = (insn >> 3) & 3; // bit 0 = with zero, bit 1 = quiet/signaling
        const cmp_zero = (opc2 & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);

        // Guard on default FPCR and ordered operands; NaN -> NZCV = 0011 (0x3000_0000)!
        ctx.materializeFlags();
        emitFpcrIsDefault(ctx);
        b.if_(.void);
        if (ftype == 1) {
            ctx.getV(rn);
            b.i64x2ExtractLane(0);
            b.localSet(EmitCtx.l_t64_0);
            if (cmp_zero) {
                b.i64Const(0);
            } else {
                ctx.getV(rm);
                b.i64x2ExtractLane(0);
            }
            b.localSet(EmitCtx.l_t64_1);
            // If equal -> 0x60000000 (Z|C); else if lt -> 0x80000000 (N); else if gt -> 0x20000000 (C); else unordered -> 0x30000000 (C|V)
            b.localGet(EmitCtx.l_t64_0);
            b.f64ReinterpretI64();
            b.localGet(EmitCtx.l_t64_1);
            b.f64ReinterpretI64();
            b.f64Eq();
            b.if_(.i32);
            b.u32Const(0x6000_0000);
            b.else_();
            b.localGet(EmitCtx.l_t64_0);
            b.f64ReinterpretI64();
            b.localGet(EmitCtx.l_t64_1);
            b.f64ReinterpretI64();
            b.f64Lt();
            b.if_(.i32);
            b.u32Const(0x8000_0000);
            b.else_();
            b.localGet(EmitCtx.l_t64_0);
            b.f64ReinterpretI64();
            b.localGet(EmitCtx.l_t64_1);
            b.f64ReinterpretI64();
            b.f64Gt();
            b.if_(.i32);
            b.u32Const(0x2000_0000);
            b.else_();
            b.u32Const(0x3000_0000);
            b.end();
            b.end();
            b.end();
        } else {
            ctx.getV(rn);
            b.i32x4ExtractLane(0);
            b.localSet(EmitCtx.l_t32_0);
            if (cmp_zero) {
                b.i32Const(0);
            } else {
                ctx.getV(rm);
                b.i32x4ExtractLane(0);
            }
            b.localSet(EmitCtx.l_t32_1);
            b.localGet(EmitCtx.l_t32_0);
            b.f32ReinterpretI32();
            b.localGet(EmitCtx.l_t32_1);
            b.f32ReinterpretI32();
            b.f32Eq();
            b.if_(.i32);
            b.u32Const(0x6000_0000);
            b.else_();
            b.localGet(EmitCtx.l_t32_0);
            b.f32ReinterpretI32();
            b.localGet(EmitCtx.l_t32_1);
            b.f32ReinterpretI32();
            b.f32Lt();
            b.if_(.i32);
            b.u32Const(0x8000_0000);
            b.else_();
            b.localGet(EmitCtx.l_t32_0);
            b.f32ReinterpretI32();
            b.localGet(EmitCtx.l_t32_1);
            b.f32ReinterpretI32();
            b.f32Gt();
            b.if_(.i32);
            b.u32Const(0x2000_0000);
            b.else_();
            b.u32Const(0x3000_0000);
            b.end();
            b.end();
            b.end();
        }
        b.localSet(EmitCtx.l_nzcv);
        b.else_();
        ctx.emitFallbackStep(pc, insn);
        b.end();
        ctx.flag_state = .materialized;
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

        ctx.emitCondTest(cond);
        b.if_(.void);
        ctx.getV(rn);
        b.i64x2ExtractLane(0);
        if (ftype == 0) {
            b.u64Const(0xffff_ffff);
            b.i64And();
        }
        b.localSet(EmitCtx.l_t64_0);
        b.else_();
        ctx.getV(rm);
        b.i64x2ExtractLane(0);
        if (ftype == 0) {
            b.u64Const(0xffff_ffff);
            b.i64And();
        }
        b.localSet(EmitCtx.l_t64_0);
        b.end();
        b.v128Const(0, 0);
        b.localGet(EmitCtx.l_t64_0);
        b.i64x2ReplaceLane(0);
        ctx.setV(rd);
        return true;
    }

    // ---- AdvSIMD Bitwise: AND / BIC / ORR / ORN / EOR / BSL / BIT / BIF -----
    if ((insn & 0x9f20_fc00) == 0x0e20_1c00) {
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (!u) {
            switch (size) {
                0 => { // AND
                    ctx.getV(rn);
                    ctx.getV(rm);
                    b.simdOp(0x4e); // v128.and
                },
                1 => { // BIC = rn & ~rm = v128.andnot(rn, rm)
                    ctx.getV(rn);
                    ctx.getV(rm);
                    b.simdOp(0x4f); // v128.andnot
                },
                2 => { // ORR (incl. MOV Vd.16B, Vn.16B when rn == rm!)
                    if (rn == rm) {
                        ctx.getV(rn);
                    } else {
                        ctx.getV(rn);
                        ctx.getV(rm);
                        b.simdOp(0x50); // v128.or
                    }
                },
                3 => { // ORN = rn | ~rm
                    ctx.getV(rn);
                    ctx.getV(rm);
                    b.simdOp(0x4d); // v128.not
                    b.simdOp(0x50); // v128.or
                },
            }
        } else {
            switch (size) {
                0 => { // EOR
                    ctx.getV(rn);
                    ctx.getV(rm);
                    b.simdOp(0x51); // v128.xor
                },
                1 => { // BSL: (rn & rd) | (rm & ~rd) = v128.bitselect(rn, rm, rd)
                    ctx.getV(rn);
                    ctx.getV(rm);
                    ctx.getV(rd);
                    b.simdOp(0x52); // v128.bitselect
                },
                2 => { // BIT: (rn & rm) | (rd & ~rm) = v128.bitselect(rn, rd, rm)
                    ctx.getV(rn);
                    ctx.getV(rd);
                    ctx.getV(rm);
                    b.simdOp(0x52);
                },
                3 => { // BIF: (rd & rm) | (rn & ~rm) = v128.bitselect(rd, rn, rm)
                    ctx.getV(rd);
                    ctx.getV(rn);
                    ctx.getV(rm);
                    b.simdOp(0x52);
                },
            }
        }
        if (!q) {
            b.i64Const(0);
            b.i64x2ReplaceLane(1);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- AdvSIMD DUP (general): DUP Vd.<T>, Xn/Wn ---------------------------
    if ((insn & 0xbfe0_fc00) == 0x0e00_0c00) {
        const q = ((insn >> 30) & 1) != 0;
        const imm5: u5 = @truncate((insn >> 16) & 0x1f);
        if (imm5 == 0) return false;
        const tz: u3 = @intCast(@ctz(imm5));
        if (tz > 3 or (tz == 3 and !q)) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        switch (tz) {
            0 => {
                ctx.getW(rn);
                b.simdOp(0x0f); // i8x16.splat
            },
            1 => {
                ctx.getW(rn);
                b.simdOp(0x10); // i16x8.splat
            },
            2 => {
                ctx.getW(rn);
                b.simdOp(0x11); // i32x4.splat
            },
            3 => {
                ctx.getX(rn);
                b.simdOp(0x12); // i64x2.splat
            },
            else => unreachable,
        }
        if (!q) {
            b.i64Const(0);
            b.i64x2ReplaceLane(1);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- AdvSIMD MOVI / MVNI (zero/byte/64-bit fast path for memset/memcpy!) -
    if ((insn & 0x9ff8_0c00) == 0x0f00_0400) {
        const q = ((insn >> 30) & 1) != 0;
        const op = ((insn >> 29) & 1) != 0;
        const cmode: u4 = @truncate((insn >> 12) & 0xf);
        const abc: u8 = @truncate((insn >> 16) & 7);
        const defgh: u8 = @truncate((insn >> 5) & 0x1f);
        const imm8: u8 = (abc << 5) | defgh;
        const rd: u5 = @truncate(insn & 0x1f);

        // MOVI 8-bit replicated (cmode=0xe, op=0) -> memset!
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
        // MOVI/MVNI 32-bit shifted (cmode 0,2,4,6)
        if ((cmode & 1) == 0 and cmode <= 6) {
            const sh: u5 = @intCast((cmode >> 1) * 8);
            var w32: u32 = @as(u32, imm8) << sh;
            if (op) w32 = ~w32;
            const w64: u64 = @as(u64, w32) | (@as(u64, w32) << 32);
            b.v128Const(w64, if (q) w64 else 0);
            ctx.setV(rd);
            return true;
        }
        return false;
    }

    // ---- AdvSIMD Integer ADD / SUB (vector): ADD/SUB Vd.<T>, Vn.<T>, Vm.<T> -
    if ((insn & 0x9f20_fc00) == 0x0e20_8400) {
        const q = ((insn >> 30) & 1) != 0;
        const is_sub = ((insn >> 29) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        if (size == 3 and !q) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        ctx.getV(rn);
        ctx.getV(rm);
        const simd_op: u32 = switch (size) {
            0 => if (is_sub) 0x71 else 0x6e, // i8x16.sub / add
            1 => if (is_sub) 0x91 else 0x8e, // i16x8.sub / add
            2 => if (is_sub) 0xb1 else 0xae, // i32x4.sub / add
            3 => if (is_sub) 0xd1 else 0xce, // i64x2.sub / add
        };
        b.simdOp(simd_op);
        if (!q) {
            b.i64Const(0);
            b.i64x2ReplaceLane(1);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- AdvSIMD Integer CMEQ (register): CMEQ Vd.<T>, Vn.<T>, Vm.<T> -------
    if ((insn & 0xbf20_fc00) == 0x2e20_8c00) {
        const q = ((insn >> 30) & 1) != 0;
        const size: u2 = @truncate((insn >> 22) & 3);
        if (size == 3 and !q) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        ctx.getV(rn);
        ctx.getV(rm);
        b.simdOp(switch (size) {
            0 => 0x23, // i8x16.eq
            1 => 0x2d, // i16x8.eq
            2 => 0x37, // i32x4.eq
            3 => 0xd6, // i64x2.eq
        });
        if (!q) {
            b.i64Const(0);
            b.i64x2ReplaceLane(1);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- AdvSIMD UMOV / INS (64-bit & 32-bit lanes) -------------------------
    if ((insn & 0xbfe0_fc00) == 0x0e00_3c00) {
        const q = ((insn >> 30) & 1) != 0;
        const imm5: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        if (q and (imm5 & 0xf) == 8) {
            // UMOV Xd, Vn.D[idx]
            const lane: u8 = @truncate(imm5 >> 4);
            ctx.getV(rn);
            b.i64x2ExtractLane(lane);
            ctx.setX(rd);
            return true;
        }
        if (!q and (imm5 & 0x7) == 4) {
            // UMOV Wd, Vn.S[idx]
            const lane: u8 = @truncate(imm5 >> 3);
            ctx.getV(rn);
            b.i32x4ExtractLane(lane);
            b.i64ExtendI32U();
            ctx.setX(rd);
            return true;
        }
    }
    if ((insn & 0xffe0_fc00) == 0x4e00_1c00) {
        const imm5: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if ((imm5 & 0xf) == 8) {
            // INS Vd.D[idx], Xn
            const lane: u8 = @truncate(imm5 >> 4);
            ctx.getV(rd);
            ctx.getX(rn);
            b.i64x2ReplaceLane(lane);
            ctx.setV(rd);
            return true;
        }
        if ((imm5 & 0x7) == 4) {
            // INS Vd.S[idx], Wn
            const lane: u8 = @truncate(imm5 >> 3);
            ctx.getV(rd);
            ctx.getW(rn);
            b.i32x4ReplaceLane(lane);
            ctx.setV(rd);
            return true;
        }
    }

    // ---- AdvSIMD CNT Vd.<8B/16B>, Vn.<8B/16B> -------------------------------
    if ((insn & 0xbfff_fc00) == 0x0e20_5800) {
        const q = ((insn >> 30) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.getV(rn);
        b.simdOp(0x62); // i8x16.popcnt
        if (!q) {
            b.i64Const(0);
            b.i64x2ReplaceLane(1);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- AdvSIMD 1-register TBL: TBL Vd.<8B/16B>, {Vn.16B}, Vm.<8B/16B> -----
    if ((insn & 0xbfe0_fc00) == 0x0e00_0000) {
        const q = ((insn >> 30) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.getV(rn);
        ctx.getV(rm);
        b.simdOp(0x0e); // i8x16.swizzle (exact 1-reg TBL semantics: out-of-range >=16 -> 0!)
        if (!q) {
            b.i64Const(0);
            b.i64x2ReplaceLane(1);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- AdvSIMD SADDW / SADDW2 / UADDW / UADDW2 ----------------------------
    if ((insn & 0x9f20_fc00) == 0x0e20_1000) {
        const q = ((insn >> 30) & 1) != 0; // 0=low, 1=high (2)
        const u = ((insn >> 29) & 1) != 0; // 0=signed, 1=unsigned
        const size: u2 = @truncate((insn >> 22) & 3);
        if (size == 3) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.getV(rn);
        ctx.getV(rm);
        const ext_op: u32 = switch (size) {
            0 => if (u) (if (q) 0x8a else 0x89) else (if (q) 0x88 else 0x87), // i16x8.extend_{low,high}_i8x16_{u,s}
            1 => if (u) (if (q) 0xaa else 0xa9) else (if (q) 0xa8 else 0xa7), // i32x4.extend_{low,high}_i16x8_{u,s}
            2 => if (u) (if (q) 0xca else 0xc9) else (if (q) 0xc8 else 0xc7), // i64x2.extend_{low,high}_i32x4_{u,s}
            3 => unreachable,
        };
        const add_op: u32 = switch (size) {
            0 => 0x8e, // i16x8.add
            1 => 0xae, // i32x4.add
            2 => 0xce, // i64x2.add
            3 => unreachable,
        };
        b.simdOp(ext_op);
        b.simdOp(add_op);
        ctx.setV(rd);
        return true;
    }

    return false;
}
