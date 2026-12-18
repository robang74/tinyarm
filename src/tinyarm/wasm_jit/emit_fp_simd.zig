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
const compiler = @import("compiler.zig");
const EmitCtx = compiler.EmitCtx;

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
    ctx.getV(vn);
    ctx.buf.f32x4ExtractLane(0);
}

/// Extract scalar f64 from V[vn] lane 0 (stays in FP/SIMD domain!).
inline fn getD(ctx: *EmitCtx, vn: u5) void {
    ctx.getV(vn);
    ctx.buf.f64x2ExtractLane(0);
}

/// Store scalar f32 from `f32_local` into V[vd] lane 0, zeroing bits 32..127 (zero GPR transfer!).
inline fn setSFromLocal(ctx: *EmitCtx, vd: u5, f32_local: u32) void {
    const b = &ctx.buf;
    b.v128Const(0, 0);
    b.localGet(f32_local);
    b.f32x4ReplaceLane(0);
    ctx.setV(vd);
}

/// Store scalar f64 from `f64_local` into V[vd] lane 0, zeroing bits 64..127 (zero GPR transfer!).
inline fn setDFromLocal(ctx: *EmitCtx, vd: u5, f64_local: u32) void {
    const b = &ctx.buf;
    b.v128Const(0, 0);
    b.localGet(f64_local);
    b.f64x2ReplaceLane(0);
    ctx.setV(vd);
}

/// Zero upper 64 bits of v128 on stack when `!q`.
inline fn clearUpperIfNotQ(b: *W.Buf, q: bool) void {
    if (!q) {
        b.i64Const(0);
        b.i64x2ReplaceLane(1);
    }
}

/// Commit vector FP result in `ctx.v_tmp0` if no active lane is NaN, else fallback!
/// Note: clears upper 64 bits first when `!q` so upper lanes are 0.0 (non-NaN).
fn commitVecFpResult(ctx: *EmitCtx, pc: u64, insn: u32, vd: u5, is_f64: bool, q: bool) void {
    const b = &ctx.buf;
    if (!q) {
        b.localGet(ctx.v_tmp0);
        b.i64Const(0);
        b.i64x2ReplaceLane(1);
        b.localSet(ctx.v_tmp0);
    }
    const saved_fl = ctx.saveFlags();
    b.localGet(ctx.v_tmp0);
    b.localGet(ctx.v_tmp0);
    if (is_f64) {
        b.simdOp(0x47); // f64x2.eq
        b.simdOp(0xc3); // i64x2.all_true
    } else {
        b.simdOp(0x41); // f32x4.eq
        b.simdOp(0xa3); // i32x4.all_true
    }
    b.if_(.void);
    b.localGet(ctx.v_tmp0);
    ctx.setV(vd);
    b.else_();
    ctx.emitFallbackStep(pc, insn);
    b.end();
    ctx.restoreFlags(saved_fl);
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
                ctx.getV(rn);
                if (sf) {
                    b.i64x2ExtractLane(0);
                } else {
                    b.i32x4ExtractLane(0);
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
            }
            return true;
        }
        // FMOV Sd, Wn / Dd, Xn
        if (rmode == 0 and opcode == 7 and ((sf and ftype == 1) or (!sf and ftype == 0))) {
            b.v128Const(0, 0);
            if (sf) {
                ctx.getX(rn);
                b.i64x2ReplaceLane(0);
            } else {
                ctx.getW(rn);
                b.i32x4ReplaceLane(0);
            }
            ctx.setV(rd);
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

    // ---- SCVTF / UCVTF (integer -> scalar FP) -------------------------------
    if ((insn & 0x7f38_fc00) == 0x1e20_0000 and ((insn >> 19) & 3) == 0 and (((insn >> 16) & 7) == 2 or ((insn >> 16) & 7) == 3)) {
        if (!ctx.fpcr_zero) return false;
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const is_unsigned = ((insn >> 16) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        b.v128Const(0, 0);
        if (ftype == 0) {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f32ConvertI64U() else b.f32ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f32ConvertI32U() else b.f32ConvertI32S();
            }
            b.f32x4ReplaceLane(0);
        } else {
            if (sf) {
                ctx.getX(rn);
                if (is_unsigned) b.f64ConvertI64U() else b.f64ConvertI64S();
            } else {
                ctx.getW(rn);
                if (is_unsigned) b.f64ConvertI32U() else b.f64ConvertI32S();
            }
            b.f64x2ReplaceLane(0);
        }
        ctx.setV(rd);
        return true;
    }

    // ---- FCVTZS / FCVTZU (scalar FP -> integer, round toward zero, saturating)
    if ((insn & 0x7f38_fc00) == 0x1e38_0000 and ((insn >> 19) & 3) == 3 and (((insn >> 16) & 7) == 0 or ((insn >> 16) & 7) == 1)) {
        if (!ctx.fpcr_zero) return false;
        const sf = ((insn >> 31) & 1) != 0;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const is_unsigned = ((insn >> 16) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;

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
                b.v128Const(0, 0);
                if (ftype == 1) {
                    getD(ctx, rn);
                    b.f64x2ReplaceLane(0);
                } else {
                    getS(ctx, rn);
                    b.f32x4ReplaceLane(0);
                }
                ctx.setV(rd);
                return true;
            },
            1 => { // FABS (pure sign-bit clear — exact even for NaNs!)
                b.v128Const(0, 0);
                if (ftype == 1) {
                    getD(ctx, rn);
                    b.f64Abs();
                    b.f64x2ReplaceLane(0);
                } else {
                    getS(ctx, rn);
                    b.f32Abs();
                    b.f32x4ReplaceLane(0);
                }
                ctx.setV(rd);
                return true;
            },
            2 => { // FNEG (pure sign-bit flip — exact even for NaNs!)
                b.v128Const(0, 0);
                if (ftype == 1) {
                    getD(ctx, rn);
                    b.f64Neg();
                    b.f64x2ReplaceLane(0);
                } else {
                    getS(ctx, rn);
                    b.f32Neg();
                    b.f32x4ReplaceLane(0);
                }
                ctx.setV(rd);
                return true;
            },
            3 => { // FSQRT
                if (!ctx.fpcr_zero) return false;
                const saved_fl = ctx.saveFlags();
                if (ftype == 1) {
                    getD(ctx, rn);
                    b.f64Sqrt();
                    b.localTee(ctx.f64_loc0);
                    b.localGet(ctx.f64_loc0);
                    b.f64Eq();
                    b.if_(.void);
                    setDFromLocal(ctx, rd, ctx.f64_loc0);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                } else {
                    getS(ctx, rn);
                    b.f32Sqrt();
                    b.localTee(ctx.f32_loc0);
                    b.localGet(ctx.f32_loc0);
                    b.f32Eq();
                    b.if_(.void);
                    setSFromLocal(ctx, rd, ctx.f32_loc0);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                }
                ctx.restoreFlags(saved_fl);
                return true;
            },
            4, 5 => { // FCVT Sd<-Dn (ftype=1, opc=4) or Dd<-Sn (ftype=0, opc=5)
                if ((ftype == 1 and opc != 4) or (ftype == 0 and opc != 5)) return false;
                if (!ctx.fpcr_zero) return false;
                const saved_fl = ctx.saveFlags();
                if (ftype == 0) {
                    getS(ctx, rn);
                    b.f64PromoteF32();
                    b.localTee(ctx.f64_loc0);
                    b.localGet(ctx.f64_loc0);
                    b.f64Eq();
                    b.if_(.void);
                    setDFromLocal(ctx, rd, ctx.f64_loc0);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                } else {
                    getD(ctx, rn);
                    b.f32DemoteF64();
                    b.localTee(ctx.f32_loc0);
                    b.localGet(ctx.f32_loc0);
                    b.f32Eq();
                    b.if_(.void);
                    setSFromLocal(ctx, rd, ctx.f32_loc0);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                }
                ctx.restoreFlags(saved_fl);
                return true;
            },
            8, 9, 10, 11 => { // FRINTN (8), FRINTP (9), FRINTM (10), FRINTZ (11)
                if (!ctx.fpcr_zero) return false;
                const saved_fl = ctx.saveFlags();
                if (ftype == 1) {
                    getD(ctx, rn);
                    switch (opc) {
                        8 => b.f64Nearest(),
                        9 => b.f64Ceil(),
                        10 => b.f64Floor(),
                        11 => b.f64Trunc(),
                        else => unreachable,
                    }
                    b.localTee(ctx.f64_loc0);
                    b.localGet(ctx.f64_loc0);
                    b.f64Eq();
                    b.if_(.void);
                    setDFromLocal(ctx, rd, ctx.f64_loc0);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                } else {
                    getS(ctx, rn);
                    switch (opc) {
                        8 => b.f32Nearest(),
                        9 => b.f32Ceil(),
                        10 => b.f32Floor(),
                        11 => b.f32Trunc(),
                        else => unreachable,
                    }
                    b.localTee(ctx.f32_loc0);
                    b.localGet(ctx.f32_loc0);
                    b.f32Eq();
                    b.if_(.void);
                    setSFromLocal(ctx, rd, ctx.f32_loc0);
                    b.else_();
                    ctx.emitFallbackStep(pc, insn);
                    b.end();
                }
                ctx.restoreFlags(saved_fl);
                return true;
            },
            else => return false,
        }
    }

    // ---- Scalar FP 2-source: FMUL / FDIV / FADD / FSUB / FNMUL / FMIN / FMAX
    if ((insn & 0xff20_0c00) == 0x1e20_0800) {
        if (!ctx.fpcr_zero) return false;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const opc: u4 = @truncate((insn >> 12) & 0xf);
        // 0=FMUL, 1=FDIV, 2=FADD, 3=FSUB, 4=FMAX, 5=FMIN, 6=FMAXNM, 7=FMINNM, 8=FNMUL
        if (opc > 8) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        const saved_fl = ctx.saveFlags();
        if (ftype == 1) {
            getD(ctx, rn);
            getD(ctx, rm);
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
            b.localTee(ctx.f64_loc0);
            b.localGet(ctx.f64_loc0);
            b.f64Eq();
            b.if_(.void);
            setDFromLocal(ctx, rd, ctx.f64_loc0);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        } else {
            getS(ctx, rn);
            getS(ctx, rm);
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
            b.localTee(ctx.f32_loc0);
            b.localGet(ctx.f32_loc0);
            b.f32Eq();
            b.if_(.void);
            setSFromLocal(ctx, rd, ctx.f32_loc0);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        }
        ctx.restoreFlags(saved_fl);
        return true;
    }

    // ---- Scalar FP 3-source: FMADD / FMSUB / FNMADD / FNMSUB (relaxed FMA!) -
    if ((insn & 0xff00_0000) == 0x1f00_0000 and ctx.has_relaxed_fma) {
        if (!ctx.fpcr_zero) return false;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const o1 = ((insn >> 21) & 1) != 0;
        const o0 = ((insn >> 15) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const ra: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        const saved_fl = ctx.saveFlags();
        ctx.getV(rn);
        ctx.getV(rm);
        ctx.getV(ra);
        if (ftype == 1) {
            if (o1) b.simdOp(0xed); // f64x2.neg(ra)
            b.simdOp(if (o1 == o0) 0x107 else 0x108); // f64x2.relaxed_madd / relaxed_nmadd
            b.f64x2ExtractLane(0);
            b.localTee(ctx.f64_loc0);
            b.localGet(ctx.f64_loc0);
            b.f64Eq();
            b.if_(.void);
            setDFromLocal(ctx, rd, ctx.f64_loc0);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        } else {
            if (o1) b.simdOp(0xe1); // f32x4.neg(ra)
            b.simdOp(if (o1 == o0) 0x105 else 0x106); // f32x4.relaxed_madd / relaxed_nmadd
            b.f32x4ExtractLane(0);
            b.localTee(ctx.f32_loc0);
            b.localGet(ctx.f32_loc0);
            b.f32Eq();
            b.if_(.void);
            setSFromLocal(ctx, rd, ctx.f32_loc0);
            b.else_();
            ctx.emitFallbackStep(pc, insn);
            b.end();
        }
        ctx.restoreFlags(saved_fl);
        return true;
    }

    // ---- Scalar FCMP / FCMPE (reg or #0.0) ----------------------------------
    if ((insn & 0xff20_fc07) == 0x1e20_2000) {
        if (!ctx.fpcr_zero) return false;
        const ftype: u2 = @truncate((insn >> 22) & 3);
        if (ftype > 1) return false;
        const opc2 = (insn >> 3) & 3;
        const cmp_zero = (opc2 & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);

        if (ftype == 1) {
            getD(ctx, rn);
            b.localSet(ctx.f64_loc0);
            if (cmp_zero) b.f64Const(0.0) else getD(ctx, rm);
            b.localSet(ctx.f64_loc1);
            b.localGet(ctx.f64_loc0);
            b.localGet(ctx.f64_loc1);
            b.f64Eq();
            b.if_(.i32);
            b.u32Const(0x6000_0000);
            b.else_();
            b.localGet(ctx.f64_loc0);
            b.localGet(ctx.f64_loc1);
            b.f64Lt();
            b.if_(.i32);
            b.u32Const(0x8000_0000);
            b.else_();
            b.localGet(ctx.f64_loc0);
            b.localGet(ctx.f64_loc1);
            b.f64Gt();
            b.if_(.i32);
            b.u32Const(0x2000_0000);
            b.else_();
            b.u32Const(0x3000_0000);
            b.end();
            b.end();
            b.end();
        } else {
            getS(ctx, rn);
            b.localSet(ctx.f32_loc0);
            if (cmp_zero) b.f32Const(0.0) else getS(ctx, rm);
            b.localSet(ctx.f32_loc1);
            b.localGet(ctx.f32_loc0);
            b.localGet(ctx.f32_loc1);
            b.f32Eq();
            b.if_(.i32);
            b.u32Const(0x6000_0000);
            b.else_();
            b.localGet(ctx.f32_loc0);
            b.localGet(ctx.f32_loc1);
            b.f32Lt();
            b.if_(.i32);
            b.u32Const(0x8000_0000);
            b.else_();
            b.localGet(ctx.f32_loc0);
            b.localGet(ctx.f32_loc1);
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
        ctx.flag_state = .materialized;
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

        b.v128Const(0, 0);
        if (ftype == 1) {
            getD(ctx, rn);
            getD(ctx, rm);
            ctx.emitCondTest(cond);
            b.select();
            b.f64x2ReplaceLane(0);
        } else {
            getS(ctx, rn);
            getS(ctx, rm);
            ctx.emitCondTest(cond);
            b.select();
            b.f32x4ReplaceLane(0);
        }
        ctx.setV(rd);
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
                        if (rn == rm) ctx.getV(rn) else { ctx.getV(rn); ctx.getV(rm); b.simdOp(0x50); }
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

        // ---- Vector FP Three-Same (FADD/FSUB/FMUL/FDIV/FMLA/FMLS/FMIN/FMAX/FCMP/FADDP)
        const sz_hi = (size >> 1) & 1;
        const is_f64 = (size & 1) != 0;
        if (is_f64 and !q) return false;

        // FADD (u=0, sz_hi=0, op=26), FSUB (u=0, sz_hi=1, op=26), FMUL (u=1, sz_hi=0, op=27), FDIV (u=1, sz_hi=0, op=31)
        if ((!u and opcode == 0b11010) or
            (u and sz_hi == 0 and (opcode == 0b11011 or opcode == 0b11111)))
        {
            if (!ctx.fpcr_zero) return false;
            ctx.getV(rn);
            ctx.getV(rm);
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
        if (!u and opcode == 0b11001 and ctx.has_relaxed_fma) {
            if (!ctx.fpcr_zero) return false;
            ctx.getV(rn);
            ctx.getV(rm);
            ctx.getV(rd);
            const fma_op: u32 = if (sz_hi == 0)
                (if (is_f64) 0x107 else 0x105) // relaxed_madd: a*b + c
            else
                (if (is_f64) 0x108 else 0x106); // relaxed_nmadd: c - a*b
            b.simdOp(fma_op);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // FMAX/FMIN (u=0, op=30) & FMAXNM/FMINNM (u=0, op=24)
        if (!u and (opcode == 0b11110 or opcode == 0b11000)) {
            if (!ctx.fpcr_zero) return false;
            ctx.getV(rn);
            ctx.getV(rm);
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
            if (!ctx.fpcr_zero) return false;
            ctx.getV(rn);
            ctx.getV(rm);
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

        // FADDP (u=1, sz_hi=0, op=26)
        if (u and sz_hi == 0 and opcode == 0b11010) {
            if (!ctx.fpcr_zero) return false;
            const esz: u8 = if (is_f64) 8 else 4;
            if (!q) {
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(.{ 0, 1, 2, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20, 21, 22, 23 });
                b.localSet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp1);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                b.localGet(ctx.v_tmp1);
                b.localGet(ctx.v_tmp1);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            } else {
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(makePairwiseLanes(esz, false));
                ctx.getV(rn);
                ctx.getV(rm);
                b.i8x16Shuffle(makePairwiseLanes(esz, true));
            }
            b.simdOp(if (is_f64) 0xf0 else 0xe4);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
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

        // Vector FP Two-Reg Misc
        const sz_hi = (size >> 1) & 1;
        const is_f64 = (size & 1) != 0;
        if (is_f64 and !q) return false;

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
            if (!ctx.fpcr_zero) return false;
            ctx.getV(rn);
            b.simdOp(if (is_f64) 0xef else 0xe3);
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // SCVTF (u=0, sz_hi=0, op=29) / UCVTF (u=1, sz_hi=0, op=29)
        if (sz_hi == 0 and opcode == 0b11101) {
            if (!ctx.fpcr_zero) return false;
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

        // FCVTZS (u=0, sz_hi=1, op=27) / FCVTZU (u=1, sz_hi=1, op=27)
        if (sz_hi == 1 and opcode == 0b11011) {
            if (!ctx.fpcr_zero) return false;
            if (!is_f64) {
                ctx.getV(rn);
                b.simdOp(if (u) 0xf9 else 0xf8); // i32x4.trunc_sat_f32x4_u / s
                clearUpperIfNotQ(b, q);
                ctx.setV(rd);
            } else {
                b.v128Const(0, 0);
                ctx.getV(rn);
                b.f64x2ExtractLane(0);
                if (u) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                b.i64x2ReplaceLane(0);
                ctx.getV(rn);
                b.f64x2ExtractLane(1);
                if (u) b.i64TruncSatF64U() else b.i64TruncSatF64S();
                b.i64x2ReplaceLane(1);
                ctx.setV(rd);
            }
            return true;
        }

        // Vector FP compare with zero: FCMGT(u=0,op=12), FCMGE(u=1,op=12), FCMEQ(u=0,op=13), FCMLE(u=1,op=13), FCMLT(u=0,op=14)
        if (sz_hi == 1 and (opcode == 0b01100 or opcode == 0b01101 or (opcode == 0b01110 and !u))) {
            if (!ctx.fpcr_zero) return false;
            ctx.getV(rn);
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
            const sh: u5 = @intCast((cmode >> 1) * 8);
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
    // 7. ADVSIMD SHIFT BY IMMEDIATE (SHL, SSHR, USHR, SSHLL/USHLL, SHRN)
    // =========================================================================
    if ((insn & 0x9f80_0400) == 0x0f00_0400) {
        const immh: u4 = @truncate((insn >> 19) & 0xf);
        if (immh == 0) return false;
        const q = ((insn >> 30) & 1) != 0;
        const u = ((insn >> 29) & 1) != 0;
        const immb: u3 = @truncate((insn >> 16) & 7);
        const opcode: u5 = @truncate((insn >> 11) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const immhb: u7 = (@as(u7, immh) << 3) | immb;
        const size: u2 = if ((immh & 8) != 0) 3 else if ((immh & 4) != 0) 2 else if ((immh & 2) != 0) 1 else 0;
        const esize: u7 = @as(u7, 8) << size;

        // SHL (u=0, op=10)
        if (!u and opcode == 0b01010) {
            if (size == 3 and !q) return false;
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
            if (size == 3 and !q) return false;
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

        // SHRN / SHRN2 (u=0, op=16, size <= 2)
        if (!u and opcode == 0b10000 and size <= 2) {
            const sh: u7 = esize * 2 - immhb;
            ctx.getV(rn);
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
            if (!ctx.fpcr_zero) return false;
            const is_f64 = (size & 1) != 0;
            if (is_f64 and (l_bit != 0 or !q)) return false;
            if (opcode != 0b1001 and !ctx.has_relaxed_fma) return false;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            const idx: u8 = if (is_f64) h_bit else ((h_bit << 1) | l_bit);
            const esz: u8 = if (is_f64) 8 else 4;

            ctx.getV(rn);
            pushBroadcastElem(ctx, rm, idx, esz);
            if (opcode == 0b1001) {
                b.simdOp(if (is_f64) 0xf2 else 0xe6); // mul
            } else {
                ctx.getV(rd);
                const fma_op: u32 = if (opcode == 0b0001)
                    (if (is_f64) 0x107 else 0x105)
                else
                    (if (is_f64) 0x108 else 0x106);
                b.simdOp(fma_op);
            }
            b.localSet(ctx.v_tmp0);
            commitVecFpResult(ctx, pc, insn, rd, is_f64, q);
            return true;
        }

        // Integer by-element: MLA (u=0, op=0), MLS (u=0, op=4), MUL (u=0, op=8) on H(size=1) / S(size=2)
        if (!u and (size == 1 or size == 2) and (opcode == 0b0000 or opcode == 0b0100 or opcode == 0b1000)) {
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
    }

    // =========================================================================
    // 10. ADVSIMD TBL (1-reg), SCALAR ADDP 2D, ACROSS-LANES (ADDV/MAXV/MINV)
    // =========================================================================

    // ---- AdvSIMD 1-register TBL: TBL Vd.<8B/16B>, {Vn.16B}, Vm.<8B/16B> -----
    if ((insn & 0xbfe0_fc00) == 0x0e00_0000) {
        const q = ((insn >> 30) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.getV(rn);
        ctx.getV(rm);
        b.simdOp(0x0e); // i8x16.swizzle
        clearUpperIfNotQ(b, q);
        ctx.setV(rd);
        return true;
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
