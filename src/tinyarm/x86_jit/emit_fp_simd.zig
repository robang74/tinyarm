//! AArch64 Scalar FP, AdvSIMD Vector (`AVX`/`AVX2`/`FMA`), and Hardware `AES-NI` / `PCLMULQDQ`
//! emitter for Native x86-64 (`X86Jit`).
//!
//! Bit-exactness guarantees:
//! - Scalar FP results ALWAYS zero bits `32..127` (`f32`) or `64..127` (`f64`) via
//!   `vinsertps` / `vmovq`, matching ARMv8 architectural register semantics.
//! - Arithmetic FP instructions require compile-time `FPCR == 0` and check output
//!   for `NaN` (`vucomiss`/`vucomisd` `JP` or `vcmpunordps`/`pd`), falling back to
//!   `helperFpSimd` on NaN so ARMv8 NaN payload propagation is 100% bit-exact.
//! - Unhandled / exotic NEON / SHA / BF16 / FP16 instructions call `helperFpSimd`
//!   (direct execution on `Cpu` with zero I-TLB fetch overhead).
const std = @import("std");
const enc = @import("enc.zig");
const R = enc.Reg;
const Cond = enc.Cond;
const rt = @import("runtime.zig");
const compiler = @import("compiler.zig");
const Ctx = compiler.Ctx;

const x_scr0: u4 = 12; // xmm12
const x_scr1: u4 = 13; // xmm13
const x_scr2: u4 = 14; // xmm14
const x_scr3: u4 = 15; // xmm15

fn offConst(comptime field: []const u8) i32 {
    return @intCast(@offsetOf(rt.X86Jit, "const_pool") + @offsetOf(rt.X86Jit.ConstPool, field));
}

/// Decode AArch64 8-bit FP immediate (`FMOV Sd/Dd, #imm8`) to IEEE-754 bits.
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

/// Expand AdvSIMD modified immediate (`MOVI` / `MVNI` / `ORR` / `BIC` / `FMOV` vec imm) into 128 bits.
fn decodeSimdModImm(op: u1, cmode: u4, abcdefgh: u8) ?struct { kind: enum { mov, orr, bic }, lo: u64 } {
    const b64: u64 = abcdefgh;
    if (op == 0) {
        switch (cmode) {
            0x0 => return .{ .kind = .mov, .lo = b64 | (b64 << 32) },
            0x2 => return .{ .kind = .mov, .lo = (b64 << 8) | (b64 << 40) },
            0x4 => return .{ .kind = .mov, .lo = (b64 << 16) | (b64 << 48) },
            0x6 => return .{ .kind = .mov, .lo = (b64 << 24) | (b64 << 56) },
            0x1 => return .{ .kind = .orr, .lo = b64 | (b64 << 32) },
            0x3 => return .{ .kind = .orr, .lo = (b64 << 8) | (b64 << 40) },
            0x5 => return .{ .kind = .orr, .lo = (b64 << 16) | (b64 << 48) },
            0x7 => return .{ .kind = .orr, .lo = (b64 << 24) | (b64 << 56) },
            0x8 => return .{ .kind = .mov, .lo = b64 | (b64 << 16) | (b64 << 32) | (b64 << 48) },
            0xa => return .{ .kind = .mov, .lo = (b64 << 8) | (b64 << 24) | (b64 << 40) | (b64 << 56) },
            0x9 => return .{ .kind = .orr, .lo = b64 | (b64 << 16) | (b64 << 32) | (b64 << 48) },
            0xb => return .{ .kind = .orr, .lo = (b64 << 8) | (b64 << 24) | (b64 << 40) | (b64 << 56) },
            0xc => {
                const v32: u64 = (b64 << 8) | 0xff;
                return .{ .kind = .mov, .lo = v32 | (v32 << 32) };
            },
            0xd => {
                const v32: u64 = (b64 << 16) | 0xffff;
                return .{ .kind = .mov, .lo = v32 | (v32 << 32) };
            },
            0xe => {
                var rep: u64 = 0;
                inline for (0..8) |i| rep |= b64 << @intCast(i * 8);
                return .{ .kind = .mov, .lo = rep };
            },
            0xf => {
                const f32_bits = decodeFpImm8(abcdefgh, false);
                return .{ .kind = .mov, .lo = f32_bits | (f32_bits << 32) };
            },
        }
    } else {
        switch (cmode) {
            0x0 => return .{ .kind = .mov, .lo = ~(b64 | (b64 << 32)) },
            0x2 => return .{ .kind = .mov, .lo = ~((b64 << 8) | (b64 << 40)) },
            0x4 => return .{ .kind = .mov, .lo = ~((b64 << 16) | (b64 << 48)) },
            0x6 => return .{ .kind = .mov, .lo = ~((b64 << 24) | (b64 << 56)) },
            0x1 => return .{ .kind = .bic, .lo = b64 | (b64 << 32) },
            0x3 => return .{ .kind = .bic, .lo = (b64 << 8) | (b64 << 40) },
            0x5 => return .{ .kind = .bic, .lo = (b64 << 16) | (b64 << 48) },
            0x7 => return .{ .kind = .bic, .lo = (b64 << 24) | (b64 << 56) },
            0x8 => return .{ .kind = .mov, .lo = ~(b64 | (b64 << 16) | (b64 << 32) | (b64 << 48)) },
            0xa => return .{ .kind = .mov, .lo = ~((b64 << 8) | (b64 << 24) | (b64 << 40) | (b64 << 56)) },
            0x9 => return .{ .kind = .bic, .lo = b64 | (b64 << 16) | (b64 << 32) | (b64 << 48) },
            0xb => return .{ .kind = .bic, .lo = (b64 << 8) | (b64 << 24) | (b64 << 40) | (b64 << 56) },
            0xc => {
                const v32: u64 = (b64 << 8) | 0xff;
                return .{ .kind = .mov, .lo = ~(v32 | (v32 << 32)) };
            },
            0xd => {
                const v32: u64 = (b64 << 16) | 0xffff;
                return .{ .kind = .mov, .lo = ~(v32 | (v32 << 32)) };
            },
            0xe => {
                var mask: u64 = 0;
                inline for (0..8) |i| {
                    if (((abcdefgh >> @intCast(i)) & 1) != 0) {
                        mask |= @as(u64, 0xff) << @intCast(i * 8);
                    }
                }
                return .{ .kind = .mov, .lo = mask };
            },
            0xf => return .{ .kind = .mov, .lo = decodeFpImm8(abcdefgh, true) },
        }
    }
}

/// Emit runtime guard `if (cpu.fpcr != 0) -> helperFpSimd` + post-op NaN check on `res_xmm`.
fn emitFpcrZeroGuard(ctx: *Ctx) usize {
    ctx.clobberFlags();
    ctx.cb.cmpMem32Imm(compiler.r_cpu, @intCast(compiler.off_cpu_fpcr), 0);
    return ctx.cb.jccRel32(Cond.ne);
}

/// Commit scalar `f32` or `f64` computed in `x_scr2`: if NaN (`vucomiss/sd x_scr2, x_scr2` sets `PF=1`),
/// jump to `slow_lbl` (`helperFpSimd`), else zero upper bits and commit to `vd`!
fn commitCheckedScalarFp(ctx: *Ctx, pc: u64, insn: u32, vd: u5, is_double: bool, fpcr_miss_br: usize) void {
    // vucomiss (pp=0) / vucomisd (pp=1): op=0x2e
    ctx.cb.vexOp(1, if (is_double) 1 else 0, 0, 0x2e, x_scr2, 0, x_scr2);
    const nan_br = ctx.cb.jccRel32(Cond.p);

    const xd = ctx.dstV(vd, x_scr2);
    if (is_double) {
        ctx.cb.vmovdqa(xd, x_scr2);
        ctx.cb.vzeroUpper64(xd);
    } else {
        ctx.cb.vmovdqa(xd, x_scr2);
        ctx.cb.vzeroUpper96(xd);
    }
    ctx.commitV(vd, x_scr2);
    const done_br = ctx.cb.jmpRel32();

    const slow_pos = ctx.cb.pos;
    ctx.cb.patchRel32(fpcr_miss_br, slow_pos);
    ctx.cb.patchRel32(nan_br, slow_pos);
    ctx.emitFpSimdHelper(pc, insn);
    ctx.cb.patchRel32(done_br, ctx.cb.pos);
}

pub fn tryEmitFpSimd(ctx: *Ctx, pc: u64, insn: u32, next_insn_opt: ?u32) u2 {
    @setEvalBranchQuota(100_000);
    const op0 = (insn >> 25) & 0xf;
    if ((op0 & 0x7) != 0x7) return 0;

    // ---- Hardware AES-NI: AESE (+ fused AESMC), AESD (+ fused AESIMC), AESMC, AESIMC -
    if (ctx.caps.aes and (insn & 0xffff_fc00) == 0x4e28_4800) { // AESE Vd.16B, Vn.16B
        const vd: u5 = @truncate(insn & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const xd = ctx.loadV(vd, x_scr0);
        const xn = ctx.loadV(vn, x_scr1);
        ctx.cb.vexOp(1, 1, 0, 0xef, x_scr2, xd, xn); // x_scr2 = Vd ^ Vn
        ctx.cb.vpxorZero(x_scr3); // x_scr3 = 0
        // Check if next instruction in block is `AESMC Vd.16B, Vd.16B`!
        const expected_aesmc: u32 = 0x4e28_6800 | (@as(u32, vd) << 5) | vd;
        if (next_insn_opt != null and next_insn_opt.? == expected_aesmc) {
            const dst = ctx.dstV(vd, x_scr2);
            ctx.cb.vexOp(2, 1, 0, 0xdc, dst, x_scr2, x_scr3); // vaesenc dst, (Vd^Vn), 0
            ctx.commitV(vd, x_scr2);
            return 2; // Consumed BOTH AESE and AESMC in 2 instructions!!
        }
        const dst = ctx.dstV(vd, x_scr2);
        ctx.cb.vexOp(2, 1, 0, 0xdd, dst, x_scr2, x_scr3); // vaesenclast dst, (Vd^Vn), 0
        ctx.commitV(vd, x_scr2);
        return 1;
    }
    if (ctx.caps.aes and (insn & 0xffff_fc00) == 0x4e28_5800) { // AESD Vd.16B, Vn.16B
        const vd: u5 = @truncate(insn & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const xd = ctx.loadV(vd, x_scr0);
        const xn = ctx.loadV(vn, x_scr1);
        ctx.cb.vexOp(1, 1, 0, 0xef, x_scr2, xd, xn);
        ctx.cb.vpxorZero(x_scr3);
        const expected_aesimc: u32 = 0x4e28_7800 | (@as(u32, vd) << 5) | vd;
        if (next_insn_opt != null and next_insn_opt.? == expected_aesimc) {
            const dst = ctx.dstV(vd, x_scr2);
            ctx.cb.vexOp(2, 1, 0, 0xde, dst, x_scr2, x_scr3); // vaesdec dst, (Vd^Vn), 0
            ctx.commitV(vd, x_scr2);
            return 2; // Consumed BOTH AESD and AESIMC!!
        }
        const dst = ctx.dstV(vd, x_scr2);
        ctx.cb.vexOp(2, 1, 0, 0xdf, dst, x_scr2, x_scr3); // vaesdeclast dst, (Vd^Vn), 0
        ctx.commitV(vd, x_scr2);
        return 1;
    }
    if (ctx.caps.aes and (insn & 0xffff_fc00) == 0x4e28_7800) { // AESIMC Vd.16B, Vn.16B
        const vd: u5 = @truncate(insn & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        const xd = ctx.dstV(vd, x_scr1);
        ctx.cb.vexOp(2, 1, 0, 0xdb, xd, 0, xn); // vaesimc
        ctx.commitV(vd, x_scr1);
        return 1;
    }
    if (ctx.caps.aes and (insn & 0xffff_fc00) == 0x4e28_6800) { // Standalone AESMC Vd.16B, Vn.16B
        const vd: u5 = @truncate(insn & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        ctx.cb.vpxorZero(x_scr3);
        ctx.cb.vexOp(2, 1, 0, 0xdf, x_scr2, xn, x_scr3); // vaesdeclast x_scr2, Vn, 0
        const xd = ctx.dstV(vd, x_scr2);
        ctx.cb.vexOp(2, 1, 0, 0xdc, xd, x_scr2, x_scr3); // vaesenc xd, x_scr2, 0
        ctx.commitV(vd, x_scr2);
        return 1;
    }

    // ---- Hardware PCLMULQDQ: PMULL / PMULL2 (1Q: 64x64 -> 128 polynomial mul!) -
    if (ctx.caps.pclmul and (insn & 0xbfe0_fc00) == 0x0ee0_e000) {
        const q = ((insn >> 30) & 1) != 0;
        const vd: u5 = @truncate(insn & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const vm: u5 = @truncate((insn >> 16) & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        const xm = ctx.loadV(vm, x_scr1);
        const xd = ctx.dstV(vd, x_scr2);
        ctx.cb.vexOpImm(3, 1, 0, 0x44, xd, xn, xm, if (q) 0x11 else 0x00);
        ctx.commitV(vd, x_scr2);
        return 1;
    }

    // ---- FMOV GPR <-> Scalar FP (independent of FPCR, ZERO EFLAGS clobber!) -
    if ((insn & 0xffff_fc00) == 0x1e26_0000) { // FMOV Wd, Sn
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.vmovdFromXmm(hd, xn);
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_fc00) == 0x1e27_0000) { // FMOV Sd, Wn
        const vd: u5 = @truncate(insn & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const hn = ctx.loadX(rn, R.rax);
        const xd = ctx.dstV(vd, x_scr0);
        ctx.cb.vmovdToXmm(xd, hn); // zeroes bits 32..127!
        ctx.commitV(vd, x_scr0);
        return 1;
    }
    if ((insn & 0xffff_fc00) == 0x9e66_0000) { // FMOV Xd, Dn
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.vmovqFromXmm(hd, xn);
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_fc00) == 0x9e67_0000) { // FMOV Dd, Xn
        const vd: u5 = @truncate(insn & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const hn = ctx.loadX(rn, R.rax);
        const xd = ctx.dstV(vd, x_scr0);
        ctx.cb.vmovqToXmm(xd, hn); // zeroes bits 64..127!
        ctx.commitV(vd, x_scr0);
        return 1;
    }
    if ((insn & 0xffff_fc00) == 0x9eae_0000) { // FMOV Xd, Vn.D[1]
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.vexOpImm(3, 1, 1, 0x16, xn, 0, hd, 1); // vpextrq hd, xn, 1
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_fc00) == 0x9eaf_0000) { // FMOV Vd.D[1], Xn
        const vd: u5 = @truncate(insn & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const hn = ctx.loadX(rn, R.rax);
        const xd = ctx.loadV(vd, x_scr0);
        ctx.cb.vexOpImm(3, 1, 1, 0x22, xd, xd, hn, 1); // vpinsrq xd, xd, hn, 1
        ctx.commitV(vd, x_scr0);
        return 1;
    }

    // ---- Scalar FMOV immediate (`FMOV Sd/Dd, #imm8`, independent of FPCR!) --
    if ((insn & 0xff20_1fe0) == 0x1e20_1000) {
        const ftype = (insn >> 22) & 3;
        if (ftype <= 1) {
            const is_double = (ftype == 1);
            const imm8: u8 = @truncate((insn >> 13) & 0xff);
            const vd: u5 = @truncate(insn & 0x1f);
            const bits = decodeFpImm8(imm8, is_double);
            ctx.cb.movImm64(R.rax, bits);
            const xd = ctx.dstV(vd, x_scr0);
            if (is_double) ctx.cb.vmovqToXmm(xd, R.rax) else ctx.cb.vmovdToXmm(xd, R.rax);
            ctx.commitV(vd, x_scr0);
            return 1;
        }
    }

    // ---- Scalar FMOV / FABS / FNEG (bitwise, independent of FPCR!) ----------
    if ((insn & 0xff20_7c00) == 0x1e20_4000) {
        const ftype = (insn >> 22) & 3;
        const opc = (insn >> 15) & 0x3f;
        if (ftype <= 1 and opc <= 2) {
            const is_double = (ftype == 1);
            const vd: u5 = @truncate(insn & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xd = ctx.dstV(vd, x_scr1);
            if (opc == 0) { // FMOV
                ctx.cb.vmovdqa(xd, xn);
            } else if (opc == 1) { // FABS
                ctx.cb.vexMem(1, 1, 0, 0xdb, xd, xn, compiler.r_jit, if (is_double) offConst("f64_abs_mask") else offConst("f32_abs_mask"));
            } else { // FNEG
                ctx.cb.vexMem(1, 1, 0, 0xef, xd, xn, compiler.r_jit, if (is_double) offConst("f64_sign_mask") else offConst("f32_sign_mask"));
            }
            if (is_double) ctx.cb.vzeroUpper64(xd) else ctx.cb.vzeroUpper96(xd);
            ctx.commitV(vd, x_scr1);
            return 1;
        }
    }

    // ---- Scalar FCSEL (independent of FPCR!) --------------------------------
    if ((insn & 0xff20_0c00) == 0x1e20_0c00) {
        const ftype = (insn >> 22) & 3;
        if (ftype <= 1) {
            const is_double = (ftype == 1);
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const cond: u4 = @truncate((insn >> 12) & 0xf);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            if (cond >= 14) {
                const xn = ctx.loadV(vn, x_scr0);
                const xd = ctx.dstV(vd, x_scr2);
                ctx.cb.vmovdqa(xd, xn);
                if (is_double) ctx.cb.vzeroUpper64(xd) else ctx.cb.vzeroUpper96(xd);
                ctx.commitV(vd, x_scr2);
                return 1;
            }
            const false_br = ctx.emitBranchOnArmCond(cond ^ 1);
            const xn = ctx.loadV(vn, x_scr0);
            const xd = ctx.dstV(vd, x_scr2);
            ctx.cb.vmovdqa(xd, xn);
            if (is_double) ctx.cb.vzeroUpper64(xd) else ctx.cb.vzeroUpper96(xd);
            ctx.commitV(vd, x_scr2);
            const done_br = ctx.cb.jmpRel32();
            ctx.cb.patchRel32(false_br, ctx.cb.pos);
            const xm = ctx.loadV(vm, x_scr1);
            const xd2 = ctx.dstV(vd, x_scr2);
            ctx.cb.vmovdqa(xd2, xm);
            if (is_double) ctx.cb.vzeroUpper64(xd2) else ctx.cb.vzeroUpper96(xd2);
            ctx.commitV(vd, x_scr2);
            ctx.cb.patchRel32(done_br, ctx.cb.pos);
            return 1;
        }
    }

    // ---- Scalar FP Arithmetic, Compare & Conversions (when FPCR == 0) -------
    if (ctx.fpcr_zero_at_compile) {
        // Scalar FSQRT / FCVT (S<->D)
        if ((insn & 0xff20_7c00) == 0x1e20_4000) {
            const ftype = (insn >> 22) & 3;
            const opc = (insn >> 15) & 0x3f;
            if (ftype <= 1 and (opc == 3 or (opc == 4 and ftype == 1) or (opc == 5 and ftype == 0))) {
                const vd: u5 = @truncate(insn & 0x1f);
                const vn: u5 = @truncate((insn >> 5) & 0x1f);
                const fpcr_miss = emitFpcrZeroGuard(ctx);
                const xn = ctx.loadV(vn, x_scr0);
                if (opc == 3) {
                    // FSQRT Sd/Dd, Sn/Dn
                    const is_double = (ftype == 1);
                    ctx.cb.vexOp(1, if (is_double) 3 else 2, 0, 0x51, x_scr2, x_scr2, xn);
                    commitCheckedScalarFp(ctx, pc, insn, vd, is_double, fpcr_miss);
                } else if (opc == 5) {
                    // FCVT Dd, Sn (f32 -> f64): vcvtss2sd
                    ctx.cb.vexOp(1, 2, 0, 0x5a, x_scr2, x_scr2, xn);
                    commitCheckedScalarFp(ctx, pc, insn, vd, true, fpcr_miss);
                } else {
                    // FCVT Sd, Dn (f64 -> f32): vcvtsd2ss
                    ctx.cb.vexOp(1, 3, 0, 0x5a, x_scr2, x_scr2, xn);
                    commitCheckedScalarFp(ctx, pc, insn, vd, false, fpcr_miss);
                }
                return 1;
            }
        }

        // Scalar 2-source: FMUL(0), FDIV(1), FADD(2), FSUB(3)
        if ((insn & 0xff20_0c00) == 0x1e20_0800) {
            const ftype = (insn >> 22) & 3;
            const opc = (insn >> 12) & 0xf;
            if (ftype <= 1 and opc <= 3) {
                const is_double = (ftype == 1);
                const pp: u2 = if (is_double) 3 else 2;
                const x86_op: u8 = switch (@as(u2, @truncate(opc))) {
                    0 => 0x59, // vmulss/sd
                    1 => 0x5e, // vdivss/sd
                    2 => 0x58, // vaddss/sd
                    3 => 0x5c, // vsubss/sd
                };
                const vd: u5 = @truncate(insn & 0x1f);
                const vn: u5 = @truncate((insn >> 5) & 0x1f);
                const vm: u5 = @truncate((insn >> 16) & 0x1f);
                const fpcr_miss = emitFpcrZeroGuard(ctx);
                const xn = ctx.loadV(vn, x_scr0);
                const xm = ctx.loadV(vm, x_scr1);
                ctx.cb.vexOp(1, pp, 0, x86_op, x_scr2, xn, xm);
                commitCheckedScalarFp(ctx, pc, insn, vd, is_double, fpcr_miss);
                return 1;
            }
        }

        // Scalar 3-source FMA: FMADD / FMSUB / FNMADD / FNMSUB
        if (ctx.caps.fma and (insn & 0xff20_0000) == 0x1f00_0000) {
            const ftype = (insn >> 22) & 3;
            if (ftype <= 1) {
                const is_double = (ftype == 1);
                const o1 = (insn >> 21) & 1;
                const o0 = (insn >> 15) & 1;
                const vm: u5 = @truncate((insn >> 16) & 0x1f);
                const va: u5 = @truncate((insn >> 10) & 0x1f);
                const vn: u5 = @truncate((insn >> 5) & 0x1f);
                const vd: u5 = @truncate(insn & 0x1f);
                const fma_op: u8 = switch ((o1 << 1) | o0) {
                    0 => 0xb9, // FMADD:  +Sn*Sm + Sa  (vfmadd231ss/sd)
                    1 => 0xbd, // FMSUB:  -Sn*Sm + Sa  (vfnmadd231ss/sd)
                    2 => 0xbf, // FNMADD: -Sn*Sm - Sa  (vfnmsub231ss/sd)
                    3 => 0xbb, // FNMSUB: +Sn*Sm - Sa  (vfmsub231ss/sd)
                    else => unreachable,
                };
                const fpcr_miss = emitFpcrZeroGuard(ctx);
                const xa = ctx.loadV(va, x_scr2);
                ctx.cb.vmovdqa(x_scr2, xa);
                const xn = ctx.loadV(vn, x_scr0);
                const xm = ctx.loadV(vm, x_scr1);
                ctx.cb.vexOp(2, 1, @intFromBool(is_double), fma_op, x_scr2, xn, xm);
                commitCheckedScalarFp(ctx, pc, insn, vd, is_double, fpcr_miss);
                return 1;
            }
        }

        // Scalar FCMP / FCMPE (reg & #0.0): branchless 7-insn exact ARMv8 NZCV!
        if ((insn & 0xff20_fc07) == 0x1e20_2000) {
            const ftype = (insn >> 22) & 3;
            const cmp_zero = (insn & 8) != 0;
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            if (ftype <= 1 and (!cmp_zero or vm == 0)) {
                const is_double = (ftype == 1);
                const vn: u5 = @truncate((insn >> 5) & 0x1f);
                const fpcr_miss = emitFpcrZeroGuard(ctx);
                const xn = ctx.loadV(vn, x_scr0);
                const xm: u4 = if (cmp_zero) blk: {
                    ctx.cb.vpxorZero(x_scr1);
                    break :blk x_scr1;
                } else ctx.loadV(vm, x_scr1);

                ctx.cb.vexOp(1, if (is_double) 1 else 0, 0, 0x2e, xn, 0, xm); // vucomiss / vucomisd
                ctx.cb.movImm64(R.rax, 0x2000_0000); // >  (0010)
                ctx.cb.movImm64(R.rcx, 0x8000_0000); // <  (1000)
                ctx.cb.cmovcc(false, Cond.b, R.rax, R.rcx);
                ctx.cb.movImm64(R.rcx, 0x6000_0000); // == (0110)
                ctx.cb.cmovcc(false, Cond.e, R.rax, R.rcx);
                ctx.cb.movImm64(R.rcx, 0x3000_0000); // NaN (0011)
                ctx.cb.cmovcc(false, Cond.p, R.rax, R.rcx);
                ctx.cb.str32(R.rax, compiler.r_cpu, @intCast(compiler.off_cpu_nzcv));
                ctx.live_flags = .synced_mem;
                const done_br = ctx.cb.jmpRel32();

                ctx.cb.patchRel32(fpcr_miss, ctx.cb.pos);
                ctx.emitFpSimdHelper(pc, insn);
                ctx.live_flags = .synced_mem;
                ctx.cb.patchRel32(done_br, ctx.cb.pos);
                return 1;
            }
        }

        // SCVTF (signed int -> FP) & FCVTZS (FP -> signed int, exact overflow/NaN guard!)
        if ((insn & 0x7fbf_fc00) == 0x1e22_0000) { // SCVTF Sd/Dd, Wn/Xn
            const is64 = (insn & 0x8000_0000) != 0;
            const ftype = (insn >> 22) & 3;
            if (ftype <= 1) {
                const is_double = (ftype == 1);
                const rn: u5 = @truncate((insn >> 5) & 0x1f);
                const vd: u5 = @truncate(insn & 0x1f);
                const fpcr_miss = emitFpcrZeroGuard(ctx);
                const hn = ctx.loadX(rn, R.rax);
                const xd = ctx.dstV(vd, x_scr2);
                ctx.cb.vpxorZero(xd); // zero upper lanes first!
                ctx.cb.vexOp(1, if (is_double) 3 else 2, @intFromBool(is64), 0x2a, xd, xd, hn); // vcvtsi2ss/sd
                ctx.commitV(vd, x_scr2);
                const done_br = ctx.cb.jmpRel32();
                ctx.cb.patchRel32(fpcr_miss, ctx.cb.pos);
                ctx.emitFpSimdHelper(pc, insn);
                ctx.cb.patchRel32(done_br, ctx.cb.pos);
                return 1;
            }
        }
        if ((insn & 0x7fbf_fc00) == 0x1e38_0000) { // FCVTZS Wd/Xd, Sn/Dn
            const is64 = (insn & 0x8000_0000) != 0;
            const ftype = (insn >> 22) & 3;
            if (ftype <= 1) {
                const is_double = (ftype == 1);
                const vn: u5 = @truncate((insn >> 5) & 0x1f);
                const rd: u5 = @truncate(insn & 0x1f);
                const fpcr_miss = emitFpcrZeroGuard(ctx);
                const xn = ctx.loadV(vn, x_scr0);
                ctx.cb.vexOp(1, if (is_double) 3 else 2, @intFromBool(is64), 0x2c, R.rax, 0, xn); // vcvttss2si/sd2si
                // Check x86 integer-indefinite sentinel (`0x8000...0`), which signals NaN / overflow / INT_MIN!
                if (is64) {
                    ctx.cb.movImm64(R.rcx, 0x8000_0000_0000_0000);
                    ctx.cb.cmpReg(true, R.rax, R.rcx);
                } else {
                    ctx.cb.cmpImm(false, R.rax, @bitCast(@as(u32, 0x8000_0000)));
                }
                const indef_br = ctx.cb.jccRel32(Cond.e);
                if (rd != 31) {
                    const hd = ctx.dstX(rd, R.rax);
                    if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                    ctx.commitX(rd, R.rax);
                }
                const done_br = ctx.cb.jmpRel32();
                const slow_pos = ctx.cb.pos;
                ctx.cb.patchRel32(fpcr_miss, slow_pos);
                ctx.cb.patchRel32(indef_br, slow_pos);
                ctx.emitFpSimdHelper(pc, insn);
                ctx.cb.patchRel32(done_br, ctx.cb.pos);
                return 1;
            }
        }
    }

    // =========================================================================
    // AdvSIMD Integer & Permute Operations (100% independent of FPCR!)
    // =========================================================================

    // ---- Modified immediate: MOVI / MVNI / ORR / BIC / FMOV (vec imm) -------
    if ((insn & 0x9ff8_0c00) == 0x0f00_0400) {
        const q = ((insn >> 30) & 1) != 0;
        const op: u1 = @truncate((insn >> 29) & 1);
        const cmode: u4 = @truncate((insn >> 12) & 0xf);
        // Reject unallocated encodings (`op=1` with `cmode=15, !q` or odd `cmode=13`)
        const valid = if (op == 0) true else ((cmode == 14) or (cmode <= 12 and (cmode & 1) == 0) or (cmode == 15 and q) or (cmode <= 11 and (cmode & 1) == 1));
        if (valid) {
            const abc: u8 = @truncate(((insn >> 16) & 7) << 5);
            const defgh: u8 = @truncate((insn >> 5) & 0x1f);
            if (decodeSimdModImm(op, cmode, abc | defgh)) |imm| {
                const vd: u5 = @truncate(insn & 0x1f);
                if (imm.kind == .mov and imm.lo == 0) {
                    const xd = ctx.dstV(vd, x_scr0);
                    ctx.cb.vpxorZero(xd);
                    ctx.commitV(vd, x_scr0);
                    return 1;
                }
                ctx.cb.movImm64(R.rax, imm.lo);
                ctx.cb.vmovqToXmm(x_scr2, R.rax);
                if (q) {
                    ctx.cb.vexOp(1, 1, 0, 0x6c, x_scr2, x_scr2, x_scr2); // vpunpcklqdq x_scr2, x_scr2, x_scr2
                }
                switch (imm.kind) {
                    .mov => {
                        const xd = ctx.dstV(vd, x_scr2);
                        ctx.cb.vmovdqa(xd, x_scr2);
                        ctx.commitV(vd, x_scr2);
                    },
                    .orr => {
                        const xd = ctx.loadV(vd, x_scr0);
                        ctx.cb.vexOp(1, 1, 0, 0xeb, xd, xd, x_scr2);
                        if (!q) ctx.cb.vzeroUpper64(xd);
                        ctx.commitV(vd, x_scr0);
                    },
                    .bic => {
                        const xd = ctx.loadV(vd, x_scr0);
                        ctx.cb.vexOp(1, 1, 0, 0xdf, xd, x_scr2, xd); // vpandn xd, mask, xd = (~mask) & xd
                        if (!q) ctx.cb.vzeroUpper64(xd);
                        ctx.commitV(vd, x_scr0);
                    },
                }
                return 1;
            }
        }
    }

    // ---- AdvSIMD Bitwise: AND / BIC / ORR / ORN / EOR / BSL / BIT / BIF -----
    if ((insn & 0x9f20_fc00) == 0x0e20_1c00) {
        const q = ((insn >> 30) & 1) != 0;
        const u_bit = ((insn >> 29) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        const vm: u5 = @truncate((insn >> 16) & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const vd: u5 = @truncate(insn & 0x1f);

        if (!u_bit) {
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            switch (sz) {
                0 => { // AND
                    const xd = ctx.dstV(vd, x_scr2);
                    ctx.cb.vexOp(1, 1, 0, 0xdb, xd, xn, xm);
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr2);
                },
                1 => { // BIC: Vn & ~Vm -> vpandn(vvvv=Vm, rm=Vn)!
                    const xd = ctx.dstV(vd, x_scr2);
                    ctx.cb.vexOp(1, 1, 0, 0xdf, xd, xm, xn);
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr2);
                },
                2 => { // ORR (also MOV Vd, Vn when Vn == Vm!)
                    const xd = ctx.dstV(vd, x_scr2);
                    if (vn == vm) ctx.cb.vmovdqa(xd, xn) else ctx.cb.vexOp(1, 1, 0, 0xeb, xd, xn, xm);
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr2);
                },
                3 => { // ORN: Vn | ~Vm
                    ctx.cb.vexOp(1, 1, 0, 0x76, x_scr3, x_scr3, x_scr3); // vpcmpeqd -> all 1s
                    ctx.cb.vexOp(1, 1, 0, 0xef, x_scr2, xm, x_scr3); // ~Vm
                    const xd = ctx.dstV(vd, x_scr2);
                    ctx.cb.vexOp(1, 1, 0, 0xeb, xd, xn, x_scr2);
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr2);
                },
            }
            return 1;
        } else {
            switch (sz) {
                0 => { // EOR
                    if (vn == vm and vd == vn) {
                        const xd = ctx.dstV(vd, x_scr2);
                        ctx.cb.vpxorZero(xd);
                        ctx.commitV(vd, x_scr2);
                    } else {
                        const xn = ctx.loadV(vn, x_scr0);
                        const xm = ctx.loadV(vm, x_scr1);
                        const xd = ctx.dstV(vd, x_scr2);
                        ctx.cb.vexOp(1, 1, 0, 0xef, xd, xn, xm);
                        if (!q) ctx.cb.vzeroUpper64(xd);
                        ctx.commitV(vd, x_scr2);
                    }
                },
                1 => { // BSL: (Vd & Vn) | (~Vd & Vm) = Vm ^ ((Vn ^ Vm) & Vd)
                    const xd_in = ctx.loadV(vd, x_scr0);
                    const xn = ctx.loadV(vn, x_scr1);
                    const xm = ctx.loadV(vm, x_scr2);
                    ctx.cb.vexOp(1, 1, 0, 0xef, x_scr3, xn, xm); // Vn ^ Vm
                    ctx.cb.vexOp(1, 1, 0, 0xdb, x_scr3, x_scr3, xd_in); // & Vd
                    const xd = ctx.dstV(vd, x_scr3);
                    ctx.cb.vexOp(1, 1, 0, 0xef, xd, xm, x_scr3); // ^ Vm
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr3);
                },
                2 => { // BIT: Vd = (Vn & Vm) | (Vd & ~Vm) = Vd ^ ((Vd ^ Vn) & Vm)
                    const xd_in = ctx.loadV(vd, x_scr0);
                    const xn = ctx.loadV(vn, x_scr1);
                    const xm = ctx.loadV(vm, x_scr2);
                    ctx.cb.vexOp(1, 1, 0, 0xef, x_scr3, xd_in, xn);
                    ctx.cb.vexOp(1, 1, 0, 0xdb, x_scr3, x_scr3, xm);
                    const xd = ctx.dstV(vd, x_scr3);
                    ctx.cb.vexOp(1, 1, 0, 0xef, xd, xd_in, x_scr3);
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr3);
                },
                3 => { // BIF: Vd = (Vd & Vm) | (Vn & ~Vm) = Vn ^ ((Vd ^ Vn) & Vm)
                    const xd_in = ctx.loadV(vd, x_scr0);
                    const xn = ctx.loadV(vn, x_scr1);
                    const xm = ctx.loadV(vm, x_scr2);
                    ctx.cb.vexOp(1, 1, 0, 0xef, x_scr3, xd_in, xn);
                    ctx.cb.vexOp(1, 1, 0, 0xdb, x_scr3, x_scr3, xm);
                    const xd = ctx.dstV(vd, x_scr3);
                    ctx.cb.vexOp(1, 1, 0, 0xef, xd, xn, x_scr3);
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr3);
                },
            }
            return 1;
        }
    }

    // ---- AdvSIMD Integer ADD / SUB (`8B/16B, 4H/8H, 2S/4S, 2D`) & Scalar `ADD Dd, Dn, Dm` -
    if ((insn & 0x9f20_fc00) == 0x0e20_8400 or (insn & 0xdf20_fc00) == 0x5e20_8400) {
        const is_scalar_d = (insn & 0xdf20_fc00) == 0x5e20_8400;
        const q = !is_scalar_d and ((insn >> 30) & 1) != 0;
        const is_sub = ((insn >> 29) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (!is_scalar_d and sz == 3 and !q) return 0; // unallocated
        if (is_scalar_d and sz != 3) return 0;
        const vm: u5 = @truncate((insn >> 16) & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const vd: u5 = @truncate(insn & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        const xm = ctx.loadV(vm, x_scr1);
        const xd = ctx.dstV(vd, x_scr2);
        const op: u8 = if (is_sub) switch (sz) {
            0 => 0xf8,
            1 => 0xf9,
            2 => 0xfa,
            3 => 0xfb,
        } else switch (sz) {
            0 => 0xfc,
            1 => 0xfd,
            2 => 0xfe,
            3 => 0xd4,
        };
        ctx.cb.vexOp(1, 1, 0, op, xd, xn, xm);
        if (!q) ctx.cb.vzeroUpper64(xd);
        ctx.commitV(vd, x_scr2);
        return 1;
    }

    // ---- AdvSIMD Integer MUL / MLA / MLS (`4H/8H` and `2S/4S`) --------------
    if ((insn & 0xbf20_fc00) == 0x0e20_9c00) { // MUL (sz=1 -> H, sz=2 -> S)
        const q = ((insn >> 30) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (sz == 1 or sz == 2) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            const xd = ctx.dstV(vd, x_scr2);
            if (sz == 1) {
                ctx.cb.vexOp(1, 1, 0, 0xd5, xd, xn, xm); // vpmullw
            } else {
                ctx.cb.vexOp(2, 1, 0, 0x40, xd, xn, xm); // vpmulld
            }
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }
    if ((insn & 0x9f20_fc00) == 0x0e20_9400) { // MLA (u=0) / MLS (u=1) (`H` and `S`)
        const q = ((insn >> 30) & 1) != 0;
        const is_mls = ((insn >> 29) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (sz == 1 or sz == 2) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            if (sz == 1) {
                ctx.cb.vexOp(1, 1, 0, 0xd5, x_scr2, xn, xm);
            } else {
                ctx.cb.vexOp(2, 1, 0, 0x40, x_scr2, xn, xm);
            }
            const xd = ctx.loadV(vd, x_scr3);
            const add_sub_op: u8 = if (is_mls) (if (sz == 1) 0xf9 else 0xfa) else (if (sz == 1) 0xfd else 0xfe);
            ctx.cb.vexOp(1, 1, 0, add_sub_op, xd, xd, x_scr2);
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr3);
            return 1;
        }
    }

    // ---- AdvSIMD Compares: CMEQ / CMGT / CMGE / CMHI / CMHS -----------------
    if ((insn & 0xbf20_fc00) == 0x2e20_8c00) { // CMEQ (reg)
        const q = ((insn >> 30) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (!(sz == 3 and !q)) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            const xd = ctx.dstV(vd, x_scr2);
            if (sz < 3) {
                ctx.cb.vexOp(1, 1, 0, 0x74 + @as(u8, sz), xd, xn, xm);
            } else {
                ctx.cb.vexOp(2, 1, 0, 0x29, xd, xn, xm); // vpcmpeqq
            }
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }
    if ((insn & 0xbf20_fc00) == 0x0e20_3400) { // CMGT (signed >)
        const q = ((insn >> 30) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (!(sz == 3 and !q)) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            const xd = ctx.dstV(vd, x_scr2);
            if (sz < 3) {
                ctx.cb.vexOp(1, 1, 0, 0x64 + @as(u8, sz), xd, xn, xm);
            } else {
                ctx.cb.vexOp(2, 1, 0, 0x37, xd, xn, xm); // vpcmpgtq
            }
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }
    if ((insn & 0xbf20_fc00) == 0x2e20_3400) { // CMHI (unsigned >): flip sign bits + vpcmpgt!
        const q = ((insn >> 30) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (!(sz == 3 and !q)) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const flip_off: i32 = switch (sz) {
                0 => offConst("sign8_flip"),
                1 => offConst("sign16_flip"),
                2 => offConst("sign32_flip"),
                3 => offConst("sign64_flip"),
            };
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            ctx.cb.vexMem(1, 1, 0, 0xef, x_scr2, xn, compiler.r_jit, flip_off);
            ctx.cb.vexMem(1, 1, 0, 0xef, x_scr3, xm, compiler.r_jit, flip_off);
            const xd = ctx.dstV(vd, x_scr2);
            if (sz < 3) {
                ctx.cb.vexOp(1, 1, 0, 0x64 + @as(u8, sz), xd, x_scr2, x_scr3);
            } else {
                ctx.cb.vexOp(2, 1, 0, 0x37, xd, x_scr2, x_scr3);
            }
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }
    if ((insn & 0xbf20_fc00) == 0x0e20_8c00) { // CMTST: (Vn & Vm) != 0 -> ~(vpcmpeq(Vn & Vm, 0))
        const q = ((insn >> 30) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (!(sz == 3 and !q)) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            ctx.cb.vexOp(1, 1, 0, 0xdb, x_scr2, xn, xm); // Vn & Vm
            ctx.cb.vpxorZero(x_scr3);
            if (sz < 3) {
                ctx.cb.vexOp(1, 1, 0, 0x74 + @as(u8, sz), x_scr2, x_scr2, x_scr3);
            } else {
                ctx.cb.vexOp(2, 1, 0, 0x29, x_scr2, x_scr2, x_scr3);
            }
            ctx.cb.vexOp(1, 1, 0, 0x76, x_scr3, x_scr3, x_scr3); // all 1s
            const xd = ctx.dstV(vd, x_scr2);
            ctx.cb.vexOp(1, 1, 0, 0xef, xd, x_scr2, x_scr3); // invert
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }

    // ---- AdvSIMD SMAX / UMAX / SMIN / UMIN (`8B/16B, 4H/8H, 2S/4S`) ---------
    if ((insn & 0x9f20_f400) == 0x0e20_6400) {
        const q = ((insn >> 30) & 1) != 0;
        const u_bit = ((insn >> 29) & 1) != 0;
        const is_min = ((insn >> 11) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        if (sz <= 2) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            const xd = ctx.dstV(vd, x_scr2);
            const info: struct { map: u2, op: u8 } = switch (sz) {
                0 => if (u_bit) (if (is_min) .{ .map = 1, .op = 0xda } else .{ .map = 1, .op = 0xde }) else (if (is_min) .{ .map = 2, .op = 0x38 } else .{ .map = 2, .op = 0x3c }),
                1 => if (u_bit) (if (is_min) .{ .map = 2, .op = 0x3a } else .{ .map = 2, .op = 0x3e }) else (if (is_min) .{ .map = 1, .op = 0xea } else .{ .map = 1, .op = 0xee }),
                2 => if (u_bit) (if (is_min) .{ .map = 2, .op = 0x3b } else .{ .map = 2, .op = 0x3f }) else (if (is_min) .{ .map = 2, .op = 0x39 } else .{ .map = 2, .op = 0x3d }),
                else => unreachable,
            };
            ctx.cb.vexOp(info.map, 1, 0, info.op, xd, xn, xm);
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }

    // ---- AdvSIMD Shifts by Immediate: SHL / USHR / SSHR (`H, S, D`) ---------
    if ((insn & 0x9f80_fc00) == 0x0f00_5400 or // SHL (u=0)
        (insn & 0x9f80_fc00) == 0x0f00_0400) // SSHR (u=0) / USHR (u=1)
    {
        const is_shl = (insn & 0x0000_fc00) == 0x0000_5400;
        const u_bit = ((insn >> 29) & 1) != 0;
        if (!(is_shl and u_bit)) {
            const q = ((insn >> 30) & 1) != 0;
            const immh: u4 = @truncate((insn >> 19) & 0xf);
            const immb: u3 = @truncate((insn >> 16) & 7);
            const immhb: u8 = (@as(u8, immh) << 3) | immb;
            const vd: u5 = @truncate(insn & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);

            // Handle 16-bit (immh in 2..3), 32-bit (immh in 4..7), and 64-bit (immh in 8..15, Q=1)
            if (immh >= 2 and (immh < 8 or (q and (is_shl or u_bit)))) {
                const esize: u8 = if (immh >= 8) 64 else if (immh >= 4) 32 else 16;
                const sh: u8 = if (is_shl) (immhb - esize) else (2 * esize - immhb);
                const shift_op: u8 = if (esize == 16) 0x71 else if (esize == 32) 0x72 else 0x73;
                const subop: u4 = if (is_shl) 6 else if (u_bit) 2 else 4;
                if (sh < esize) {
                    const xn = ctx.loadV(vn, x_scr0);
                    const xd = ctx.dstV(vd, x_scr2);
                    ctx.cb.vexShiftImm(shift_op, subop, xd, xn, sh);
                    if (!q) ctx.cb.vzeroUpper64(xd);
                    ctx.commitV(vd, x_scr2);
                    return 1;
                }
            }
        }
    }

    // ---- AdvSIMD EXT (`VPALIGNR`), ZIP1, ZIP2, TBL (1-reg `VPSHUFB`) --------
    if ((insn & 0xbfe0_8400) == 0x2e00_0000) { // EXT Vd, Vn, Vm, #imm4
        const q = ((insn >> 30) & 1) != 0;
        const imm4: u8 = @truncate((insn >> 11) & 0xf);
        if (q or (imm4 & 8) == 0) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            const xd = ctx.dstV(vd, x_scr2);
            if (q) {
                // VPALIGNR dst, Vm (vvvv = HIGH 128b), Vn (rm = LOW 128b), imm4!
                ctx.cb.vexOpImm(3, 1, 0, 0x0f, xd, xm, xn, imm4);
            } else {
                // 64-bit EXT: pack Vn[63:0] and Vm[63:0] via vpunpcklqdq, then vpsrldq by imm4!
                ctx.cb.vexOp(1, 1, 0, 0x6c, x_scr2, xn, xm); // [Vm_lo64 : Vn_lo64]
                ctx.cb.vexShiftImm(0x73, 3, xd, x_scr2, imm4); // vpsrldq
                ctx.cb.vzeroUpper64(xd);
            }
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }
    if ((insn & 0xbf20_bc00) == 0x0e00_3800) { // ZIP1 (op=0) / ZIP2 (op=1)
        const q = ((insn >> 30) & 1) != 0;
        const sz: u2 = @truncate((insn >> 22) & 3);
        const is_zip2 = ((insn >> 14) & 1) != 0;
        if (!(sz == 3 and !q)) {
            const vm: u5 = @truncate((insn >> 16) & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xm = ctx.loadV(vm, x_scr1);
            const xd = ctx.dstV(vd, x_scr2);
            if (!is_zip2) {
                const op: u8 = switch (sz) {
                    0 => 0x60,
                    1 => 0x61,
                    2 => 0x62,
                    3 => 0x6c,
                };
                ctx.cb.vexOp(1, 1, 0, op, xd, xn, xm);
            } else if (q) {
                const op: u8 = switch (sz) {
                    0 => 0x68,
                    1 => 0x69,
                    2 => 0x6a,
                    3 => 0x6d,
                };
                ctx.cb.vexOp(1, 1, 0, op, xd, xn, xm);
            } else {
                // 64-bit ZIP2: unpack low 64b then move high 64b down!
                const op: u8 = switch (sz) {
                    0 => 0x60,
                    1 => 0x61,
                    2 => 0x62,
                    else => unreachable,
                };
                ctx.cb.vexOp(1, 1, 0, op, x_scr2, xn, xm);
                ctx.cb.vexShiftImm(0x73, 3, xd, x_scr2, 8); // vpsrldq 8
            }
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }

    // ---- 1-Register TBL (`TBL Vd.8B/16B, {Vn.16B}, Vm.8B/16B`) --------------
    // Note: ARMv8 TBL zeroes out-of-range indices (`>= 16`), whereas x86 `vpshufb` only
    // zeroes when bit 7 is set (`>= 128`) and masks by `& 0x0f`!
    // Comparing `idx >u 15` (`vpcmpgtb(idx ^ 0x80, 15 ^ 0x80)`) and ORing into `idx` sets bit 7
    // for ALL `idx >= 16`, making `vpshufb` 100% bit-exact with ARMv8 `TBL` in 4 instructions!
    if ((insn & 0xbfe0_fc00) == 0x0e00_0000) {
        const q = ((insn >> 30) & 1) != 0;
        const vm: u5 = @truncate((insn >> 16) & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const vd: u5 = @truncate(insn & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        const xm = ctx.loadV(vm, x_scr1);
        // Unsigned `xm >= 16`: `vpminub(xm, 0x0f)` != `xm` -> `vpcmpeqb` + `vpandn` or `vpsubb`?
        // Even cleaner in 3 instructions (ZERO constant loads beyond `nibble_mask` = `0x0f`!!):
        // `vpminub x_scr2, xm, [0x0f]`; `vpcmpeqb x_scr2, x_scr2, xm` (0xff if <=15, 0x00 if >=16!);
        // `vpshufb x_scr3, xn, xm`; `vpand xd, x_scr3, x_scr2`!!
        ctx.cb.vexMem(1, 1, 0, 0xda, x_scr2, xm, compiler.r_jit, offConst("nibble_mask")); // vpminub(xm, 15)
        ctx.cb.vexOp(1, 1, 0, 0x74, x_scr2, x_scr2, xm); // 0xff iff xm <= 15!
        ctx.cb.vexOp(2, 1, 0, 0x00, x_scr3, xn, xm); // vpshufb
        const xd = ctx.dstV(vd, x_scr3);
        ctx.cb.vexOp(1, 1, 0, 0xdb, xd, x_scr3, x_scr2); // zero lanes where xm >= 16!
        if (!q) ctx.cb.vzeroUpper64(xd);
        ctx.commitV(vd, x_scr3);
        return 1;
    }

    // ---- AdvSIMD Unary: REV64 / REV32 / REV16 / CNT / MVN(NOT) / ABS / NEG --
    if ((insn & 0x9f3f_fc00) == 0x0e20_0800 or // REV64
        (insn & 0xbf3f_fc00) == 0x2e20_0800 or // REV32
        (insn & 0xbf3f_fc00) == 0x0e20_1800) // REV16
    {
        const q = ((insn >> 30) & 1) != 0;
        const u_bit = ((insn >> 29) & 1) != 0;
        const is_rev16 = (insn & 0x0000_fc00) == 0x0000_1800;
        const sz: u2 = @truncate((insn >> 22) & 3);
        const mask_off: ?i32 = if (is_rev16)
            (if (sz == 0) offConst("rev16_b") else null)
        else if (u_bit) // REV32
            (if (sz == 0) offConst("rev32_b") else if (sz == 1) offConst("rev32_h") else null)
        else // REV64
            (if (sz == 0) offConst("rev64_b") else if (sz == 1) offConst("rev64_h") else if (sz == 2) offConst("rev64_s") else null);
        if (mask_off) |off| {
            const vd: u5 = @truncate(insn & 0x1f);
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const xn = ctx.loadV(vn, x_scr0);
            const xd = ctx.dstV(vd, x_scr2);
            ctx.cb.vexMem(2, 1, 0, 0x00, xd, xn, compiler.r_jit, off); // vpshufb
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }
    if ((insn & 0xbfff_fc00) == 0x0e20_5800) { // CNT (byte popcount via 2x vpshufb!)
        const q = ((insn >> 30) & 1) != 0;
        const vd: u5 = @truncate(insn & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        ctx.cb.vexMem(1, 1, 0, 0x6f, x_scr3, 0, compiler.r_jit, offConst("cnt_lo")); // load 16B popcnt LUT
        ctx.cb.vexMem(1, 1, 0, 0xdb, x_scr1, xn, compiler.r_jit, offConst("nibble_mask")); // lo nibbles
        ctx.cb.vexShiftImm(0x71, 2, x_scr2, xn, 4); // vpsrlw 4
        ctx.cb.vexMem(1, 1, 0, 0xdb, x_scr2, x_scr2, compiler.r_jit, offConst("nibble_mask")); // hi nibbles
        ctx.cb.vexOp(2, 1, 0, 0x00, x_scr1, x_scr3, x_scr1);
        ctx.cb.vexOp(2, 1, 0, 0x00, x_scr2, x_scr3, x_scr2);
        const xd = ctx.dstV(vd, x_scr2);
        ctx.cb.vexOp(1, 1, 0, 0xfc, xd, x_scr1, x_scr2); // vpaddb
        if (!q) ctx.cb.vzeroUpper64(xd);
        ctx.commitV(vd, x_scr2);
        return 1;
    }
    if ((insn & 0xbfff_fc00) == 0x2e20_5800) { // MVN / NOT
        const q = ((insn >> 30) & 1) != 0;
        const vd: u5 = @truncate(insn & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        ctx.cb.vexOp(1, 1, 0, 0x76, x_scr3, x_scr3, x_scr3);
        const xd = ctx.dstV(vd, x_scr2);
        ctx.cb.vexOp(1, 1, 0, 0xef, xd, xn, x_scr3);
        if (!q) ctx.cb.vzeroUpper64(xd);
        ctx.commitV(vd, x_scr2);
        return 1;
    }

    // ---- AdvSIMD DUP (from GPR), UMOV, INS (from GPR) -----------------------
    if (ctx.caps.avx2 and (insn & 0xbfe0_fc00) == 0x0e00_0c00) { // DUP Vd.<T>, Rn/Wn
        const q = ((insn >> 30) & 1) != 0;
        const imm5: u5 = @truncate((insn >> 16) & 0x1f);
        const tz = @ctz(@as(u8, imm5));
        if (tz <= 3 and !(tz == 3 and !q)) {
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const vd: u5 = @truncate(insn & 0x1f);
            const hn = ctx.loadX(rn, R.rax);
            if (tz == 3) ctx.cb.vmovqToXmm(x_scr1, hn) else ctx.cb.vmovdToXmm(x_scr1, hn);
            const xd = ctx.dstV(vd, x_scr2);
            const bcast_op: u8 = switch (@as(u2, @intCast(tz))) {
                0 => 0x78, // vpbroadcastb
                1 => 0x79, // vpbroadcastw
                2 => 0x58, // vpbroadcastd
                3 => 0x59, // vpbroadcastq
            };
            ctx.cb.vexOp(2, 1, 0, bcast_op, xd, 0, x_scr1);
            if (!q) ctx.cb.vzeroUpper64(xd);
            ctx.commitV(vd, x_scr2);
            return 1;
        }
    }
    if ((insn & 0xbfe0_fc00) == 0x0e00_3c00) { // UMOV Wd/Xd, Vn.<T>[idx]
        const q = ((insn >> 30) & 1) != 0;
        const imm5: u5 = @truncate((insn >> 16) & 0x1f);
        const tz = @ctz(@as(u8, imm5));
        if (tz <= 3 and (q == (tz == 3))) {
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd == 31) return 1;
            const vn: u5 = @truncate((insn >> 5) & 0x1f);
            const idx: u8 = @intCast(imm5 >> @intCast(tz + 1));
            const xn = ctx.loadV(vn, x_scr0);
            const hd = ctx.dstX(rd, R.rax);
            switch (@as(u2, @intCast(tz))) {
                0 => ctx.cb.vexOpImm(3, 1, 0, 0x14, xn, 0, hd, idx), // vpextrb (zero-extends to 64b!)
                1 => ctx.cb.vexOpImm(1, 1, 0, 0xc5, hd, 0, xn, idx), // vpextrw (zero-extends to 64b!)
                2 => {
                    if (idx == 0) ctx.cb.vmovdFromXmm(hd, xn) else ctx.cb.vexOpImm(3, 1, 0, 0x16, xn, 0, hd, idx);
                },
                3 => {
                    if (idx == 0) ctx.cb.vmovqFromXmm(hd, xn) else ctx.cb.vexOpImm(3, 1, 1, 0x16, xn, 0, hd, idx);
                },
            }
            ctx.commitX(rd, R.rax);
            return 1;
        }
    }

    // ---- AdvSIMD Dot Product: SDOT / UDOT / USDOT (vector & by-element 4B!) -
    // 100% overflow-free 128-bit AVX widening (`vpmov{s,z}xbw` + `vpmaddwd` + `vphaddd` + `vpaddd`)!
    const is_sdot_vec = (insn & 0xbf20_fc00) == 0x0e80_9400 and (((insn >> 22) & 3) == 2);
    const is_usdot_vec = (insn & 0xff20_fc00) == 0x4e80_9c00 and (((insn >> 22) & 3) == 2);
    if (is_sdot_vec or is_usdot_vec) {
        const q = is_usdot_vec or ((insn >> 30) & 1) != 0;
        const n_unsigned = is_usdot_vec or (((insn >> 29) & 1) != 0);
        const m_unsigned = !is_usdot_vec and (((insn >> 29) & 1) != 0);
        const vm: u5 = @truncate((insn >> 16) & 0x1f);
        const vn: u5 = @truncate((insn >> 5) & 0x1f);
        const vd: u5 = @truncate(insn & 0x1f);
        const xn = ctx.loadV(vn, x_scr0);
        const xm = ctx.loadV(vm, x_scr1);

        // Low 8 bytes -> 4x i32 partial sums in x_scr2
        ctx.cb.vexOp(2, 1, 0, if (n_unsigned) 0x30 else 0x20, x_scr2, 0, xn); // vpmov{z,s}xbw
        ctx.cb.vexOp(2, 1, 0, if (m_unsigned) 0x30 else 0x20, x_scr3, 0, xm);
        ctx.cb.vexOp(1, 1, 0, 0xf5, x_scr2, x_scr2, x_scr3); // vpmaddwd

        if (q) {
            // High 8 bytes -> 4x i32 partial sums in x_scr3
            ctx.cb.vexOpImm(1, 1, 0, 0x70, x_scr3, 0, xn, 0xee); // vpshufd hi64->lo64
            ctx.cb.vexOp(2, 1, 0, if (n_unsigned) 0x30 else 0x20, x_scr3, 0, x_scr3);
            // Note: we can't overwrite xm if xm == x_scr1, so widen xm_hi into x_scr0 after xn is done!
            ctx.cb.vexOpImm(1, 1, 0, 0x70, x_scr0, 0, xm, 0xee);
            ctx.cb.vexOp(2, 1, 0, if (m_unsigned) 0x30 else 0x20, x_scr0, 0, x_scr0);
            ctx.cb.vexOp(1, 1, 0, 0xf5, x_scr3, x_scr3, x_scr0);
            ctx.cb.vexOp(2, 1, 0, 0x02, x_scr2, x_scr2, x_scr3); // vphaddd -> 4 lanes!
        } else {
            ctx.cb.vpxorZero(x_scr3);
            ctx.cb.vexOp(2, 1, 0, 0x02, x_scr2, x_scr2, x_scr3); // vphaddd -> 2 lanes, upper 0!
        }
        const xd = ctx.loadV(vd, x_scr3);
        ctx.cb.vexOp(1, 1, 0, 0xfe, xd, xd, x_scr2); // vpaddd
        if (!q) ctx.cb.vzeroUpper64(xd);
        ctx.commitV(vd, x_scr3);
        return 1;
    }

    // ---- Remaining FP/AdvSIMD instructions -> fast zero-fetch `helperFpSimd`! -
    ctx.emitFpSimdHelper(pc, insn);
    return 1;
}
