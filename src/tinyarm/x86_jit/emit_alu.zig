//! AArch64 integer ALU, bitfield, shift, multiply/divide, bit-manipulation,
//! conditional select/compare, address generation, and CRC32 emitter for Native x86-64.
const std = @import("std");
const enc = @import("enc.zig");
const R = enc.Reg;
const Cond = enc.Cond;
const compiler = @import("compiler.zig");
const Ctx = compiler.Ctx;

/// Exact ARMv8 DecodeBitMasks (immediate logical / bitfield masks).
pub fn decodeBitmaskImm(is64: bool, n: u1, immr: u6, imms: u6) ?u64 {
    const reg_size: u7 = if (is64) 64 else 32;
    if (!is64 and n != 0) return null;
    const combined: u7 = (@as(u7, n) << 6) | (~imms & 0x3f);
    if (combined == 0) return null;
    const len: u3 = @intCast(6 - @clz(@as(u7, combined)));
    if (len < 1) return null;
    const levels: u6 = @intCast((@as(u7, 1) << len) - 1);
    const s = imms & levels;
    if (s == levels) return null;
    const r = immr & levels;
    const esize: u7 = @as(u7, 1) << len;
    if (esize > reg_size) return null;
    const welem: u64 = if (s + 1 >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(s + 1)) - 1;
    const rotated: u64 = if (r == 0) welem else blk: {
        const sh_r: u6 = @intCast(r);
        const sh_l: u6 = @intCast(esize - r);
        const mask_e: u64 = if (esize == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(esize)) - 1;
        break :blk ((welem >> sh_r) | (welem << sh_l)) & mask_e;
    };
    var out: u64 = rotated;
    var step: u7 = esize;
    while (step < reg_size) : (step <<= 1) {
        out |= out << @intCast(step);
    }
    return if (is64) out else (out & 0xffff_ffff);
}

/// Materialize shifted `Rm` into `scratch` (`rax`/`rcx`/`rdx`), zero-extending 32-bit results.
fn emitShiftedRm(ctx: *Ctx, is64: bool, rm: u5, shift_type: u2, amount: u6, scratch: u4) u4 {
    if (rm == 31) {
        ctx.cb.movImm64(scratch, 0);
        return scratch;
    }
    const hm = ctx.loadX(rm, scratch);
    if (amount == 0) {
        if (is64) return hm;
        ctx.cb.movReg32(scratch, hm);
        return scratch;
    }
    // BMI2 RORX is flagless for ROR!
    if (shift_type == 3 and ctx.caps.bmi2) {
        ctx.cb.rorx(is64, scratch, hm, amount);
        return scratch;
    }
    ctx.clobberFlags();
    if (is64) {
        ctx.cb.movReg64(scratch, hm);
    } else {
        ctx.cb.movReg32(scratch, hm);
    }
    switch (shift_type) {
        0 => ctx.cb.shlImm(is64, scratch, amount),
        1 => ctx.cb.shrImm(is64, scratch, amount),
        2 => ctx.cb.sarImm(is64, scratch, amount),
        3 => ctx.cb.rorImm(is64, scratch, amount),
    }
    return scratch;
}

/// Materialize extended `Rm` (`UXTB..SXTX << shift`) into `scratch` (`ZERO EFLAGS CLOBBER` when `shift == 0`!).
pub fn emitExtendedRm(ctx: *Ctx, is64: bool, rm: u5, option: u3, shift: u3, scratch: u4) void {
    if (rm == 31) {
        ctx.cb.movImm64(scratch, 0);
        return;
    }
    const hm = ctx.loadX(rm, scratch);
    switch (option) {
        0 => ctx.cb.movzx8(scratch, hm), // UXTB
        1 => ctx.cb.movzx16(scratch, hm), // UXTH
        2 => ctx.cb.movReg32(scratch, hm), // UXTW
        3 => { // UXTX
            if (is64) ctx.cb.movReg64(scratch, hm) else ctx.cb.movReg32(scratch, hm);
        },
        4 => ctx.cb.movsx8(is64, scratch, hm), // SXTB
        5 => ctx.cb.movsx16(is64, scratch, hm), // SXTH
        6 => { // SXTW
            if (is64) ctx.cb.movsxd64(scratch, hm) else ctx.cb.movReg32(scratch, hm);
        },
        7 => { // SXTX
            if (is64) ctx.cb.movReg64(scratch, hm) else ctx.cb.movReg32(scratch, hm);
        },
    }
    if (shift != 0) {
        if (shift <= 3 and scratch != R.rsp) {
            // Flagless shift by 1..3 via `LEA scratch, [0 + ...]`? Simpler: `add`/`lea`:
            // shift == 1: `lea scratch, [scratch + scratch]`!
            if (shift == 1) {
                if (is64) ctx.cb.leaSib64(scratch, scratch, scratch, 0, 0) else ctx.cb.leaSib32(scratch, scratch, scratch, 0, 0);
                return;
            }
        }
        ctx.clobberFlags();
        ctx.cb.shlImm(is64, scratch, shift);
    }
}

pub fn tryEmitAlu(ctx: *Ctx, pc: u64, insn: u32) bool {
    @setEvalBranchQuota(100_000);
    const op0 = (insn >> 25) & 0xf;

    // ---- ADR / ADRP (ZERO EFLAGS clobber!) ----------------------------------
    if ((insn & 0x1f00_0000) == 0x1000_0000) {
        const is_adrp = (insn & 0x8000_0000) != 0;
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        const immlo: u64 = (insn >> 29) & 3;
        const immhi: u64 = (insn >> 5) & 0x7_ffff;
        const imm21_u: u64 = (immhi << 2) | immlo;
        const imm21_s: i64 = @as(i64, @bitCast(imm21_u << 43)) >> 43;
        const target: u64 = if (is_adrp)
            (pc & ~@as(u64, 0xfff)) +% @as(u64, @bitCast(imm21_s << 12))
        else
            pc +% @as(u64, @bitCast(imm21_s));
        const hd = ctx.dstX(rd, R.rax);
        ctx.cb.movImm64(hd, target);
        ctx.commitX(rd, R.rax);
        return true;
    }

    // ---- ADD/ADDS/SUB/SUBS (immediate) --------------------------------------
    if ((insn & 0x1f80_0000) == 0x1100_0000) {
        const sh = (insn >> 22) & 3;
        if (sh > 1) return false;
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags_arch = (insn & 0x2000_0000) != 0;
        const imm12: i32 = @intCast((insn >> 10) & 0xfff);
        const imm: i32 = if (sh == 1) (imm12 << 12) else imm12;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags = set_flags_arch and !ctx.cur_flags_dead;
        if (set_flags_arch and !set_flags and rd == 31) return true; // dead CMP/CMN imm!

        if (!set_flags) {
            // Non-flag ADD/SUB immediate -> emit `LEA` (`ZERO EFLAGS CLOBBER`!!)!
            const hn = ctx.loadXOrSp(rn, R.rax);
            const hd = if (set_flags_arch) ctx.dstX(rd, R.rcx) else ctx.dstXOrSp(rd, R.rcx);
            const signed_disp: i32 = if (is_sub) -imm else imm;
            if (signed_disp == 0) {
                if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
            } else {
                if (is64) ctx.cb.lea64(hd, hn, signed_disp) else ctx.cb.lea32(hd, hn, signed_disp);
            }
            if (set_flags_arch) ctx.commitX(rd, R.rcx) else ctx.commitXOrSp(rd, R.rcx);
            return true;
        }

        // Flag-setting ADDS / SUBS / CMP / CMN immediate:
        const hn = ctx.loadXOrSp(rn, R.rax);
        if (rd == 31 and is_sub) {
            // CMP Xn/Wn, #imm -> 1 native x86 `cmp` instruction!
            ctx.cb.cmpImm(is64, hn, imm);
            ctx.setLiveFlags(.live_sub);
            return true;
        }
        const hd = ctx.dstX(rd, R.rcx);
        if (hd != hn) {
            if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
        }
        if (is_sub) {
            ctx.cb.subImm(is64, hd, imm);
            ctx.setLiveFlags(.live_sub);
        } else {
            ctx.cb.addImm(is64, hd, imm);
            ctx.setLiveFlags(.live_add);
        }
        ctx.commitX(rd, R.rcx);
        return true;
    }

    // ---- Logical (immediate): AND / ORR / EOR / ANDS ------------------------
    if ((insn & 0x1f80_0000) == 0x1200_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u2 = @truncate((insn >> 29) & 3);
        const n: u1 = @truncate((insn >> 22) & 1);
        const immr: u6 = @truncate((insn >> 16) & 0x3f);
        const imms: u6 = @truncate((insn >> 10) & 0x3f);
        const imm = decodeBitmaskImm(is64, n, immr, imms) orelse return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags_arch = (opc == 3);
        const set_flags = set_flags_arch and !ctx.cur_flags_dead;
        if (set_flags_arch and !set_flags and rd == 31) return true; // dead TST imm!

        if (!set_flags) ctx.clobberFlags();
        const hn = ctx.loadX(rn, R.rax);

        // TST Xn/Wn, #imm (`ANDS XZR, Xn, #imm`)
        if (set_flags and rd == 31) {
            const simm64: i64 = @bitCast(imm);
            if (!is64) {
                ctx.cb.testImm32(false, hn, @truncate(imm));
            } else if (simm64 >= std.math.minInt(i32) and simm64 <= std.math.maxInt(i32)) {
                ctx.cb.testImm32(true, hn, @bitCast(@as(i32, @intCast(simm64))));
            } else {
                ctx.cb.movImm64(R.rdx, imm);
                ctx.cb.testReg(true, hn, R.rdx);
            }
            ctx.setLiveFlags(.live_logic);
            return true;
        }

        const hd = if (set_flags_arch) ctx.dstX(rd, R.rcx) else ctx.dstXOrSp(rd, R.rcx);
        if (hd != hn) {
            if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
        }
        const simm64: i64 = @bitCast(imm);
        if (!is64) {
            const imm32: i32 = @bitCast(@as(u32, @truncate(imm)));
            switch (opc) {
                0, 3 => ctx.cb.andImm(false, hd, imm32),
                1 => ctx.cb.orImm(false, hd, imm32),
                2 => ctx.cb.xorImm(false, hd, imm32),
            }
        } else if (simm64 >= std.math.minInt(i32) and simm64 <= std.math.maxInt(i32)) {
            const imm32: i32 = @intCast(simm64);
            switch (opc) {
                0, 3 => ctx.cb.andImm(true, hd, imm32),
                1 => ctx.cb.orImm(true, hd, imm32),
                2 => ctx.cb.xorImm(true, hd, imm32),
            }
        } else {
            ctx.cb.movImm64(R.rdx, imm);
            switch (opc) {
                0, 3 => ctx.cb.andReg(true, hd, R.rdx),
                1 => ctx.cb.orReg(true, hd, R.rdx),
                2 => ctx.cb.xorReg(true, hd, R.rdx),
            }
        }
        if (set_flags) ctx.setLiveFlags(.live_logic);
        if (set_flags_arch) ctx.commitX(rd, R.rcx) else ctx.commitXOrSp(rd, R.rcx);
        return true;
    }

    // ---- MOVN / MOVZ / MOVK (MOVN & MOVZ have ZERO EFLAGS clobber!) ---------
    if ((insn & 0x1f80_0000) == 0x1280_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u2 = @truncate((insn >> 29) & 3);
        const hw: u2 = @truncate((insn >> 21) & 3);
        if (opc == 1 or (!is64 and hw >= 2)) return false;
        const imm16: u64 = (insn >> 5) & 0xffff;
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        const shift: u6 = @as(u6, hw) * 16;
        const shifted = imm16 << shift;
        switch (opc) {
            0 => { // MOVN
                const val = if (is64) ~shifted else (~shifted) & 0xffff_ffff;
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.movImm64(hd, val);
                ctx.commitX(rd, R.rax);
            },
            2 => { // MOVZ
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.movImm64(hd, shifted);
                ctx.commitX(rd, R.rax);
            },
            3 => { // MOVK
                ctx.clobberFlags();
                const hd = ctx.loadX(rd, R.rax);
                const mask: u64 = ~(@as(u64, 0xffff) << shift);
                ctx.cb.movImm64(R.rdx, if (is64) mask else (mask & 0xffff_ffff));
                ctx.cb.andReg(true, hd, R.rdx);
                if (shifted != 0) {
                    ctx.cb.movImm64(R.rdx, shifted);
                    ctx.cb.orReg(true, hd, R.rdx);
                }
                ctx.commitX(rd, R.rax);
            },
            else => unreachable,
        }
        return true;
    }

    // ---- Bitfield: SBFM / BFM / UBFM ----------------------------------------
    if ((insn & 0x1f80_0000) == 0x1300_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u2 = @truncate((insn >> 29) & 3);
        const n: u1 = @truncate((insn >> 22) & 1);
        if (opc == 3 or (is64 != (n == 1))) return false;
        const immr: u6 = @truncate((insn >> 16) & 0x3f);
        const imms: u6 = @truncate((insn >> 10) & 0x3f);
        if (!is64 and (immr >= 32 or imms >= 32)) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        const reg_bits: u7 = if (is64) 64 else 32;

        if (opc == 2) {
            // UBFM: UXTB (immr=0, imms=7), UXTH (immr=0, imms=15) -> ZERO EFLAGS CLOBBER!
            if (immr == 0 and imms == 7) {
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movzx8(hd, hn);
                ctx.commitX(rd, R.rcx);
                return true;
            }
            if (immr == 0 and imms == 15) {
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movzx16(hd, hn);
                ctx.commitX(rd, R.rcx);
                return true;
            }
            if (immr == 0 and imms == 31) {
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movReg32(hd, hn);
                ctx.commitX(rd, R.rcx);
                return true;
            }
            ctx.clobberFlags();
            const hn = ctx.loadX(rn, R.rax);
            const hd = ctx.dstX(rd, R.rcx);
            if (imms == reg_bits - 1) {
                // LSR #immr
                if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
                ctx.cb.shrImm(is64, hd, immr);
            } else if (imms + 1 == immr) {
                // LSL #(reg_bits - immr)
                const sh: u6 = @intCast(reg_bits - immr);
                if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
                ctx.cb.shlImm(is64, hd, sh);
            } else if (imms >= immr) {
                // UBFX
                const width: u7 = @as(u7, imms) - @as(u7, immr) + 1;
                const mask: u64 = if (width >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
                ctx.cb.movReg64(hd, hn);
                if (immr != 0) ctx.cb.shrImm(true, hd, immr);
                if (width < 32) {
                    ctx.cb.andImm(false, hd, @intCast(mask));
                } else if (width == 32) {
                    ctx.cb.movReg32(hd, hd);
                } else if (width < 64) {
                    ctx.cb.movImm64(R.rdx, mask);
                    ctx.cb.andReg(true, hd, R.rdx);
                }
            } else {
                // UBFIZ
                const width: u7 = @as(u7, imms) + 1;
                const sh: u6 = @intCast(reg_bits - immr);
                const mask: u64 = (@as(u64, 1) << @intCast(width)) - 1;
                ctx.cb.movReg64(hd, hn);
                if (width < 32) {
                    ctx.cb.andImm(false, hd, @intCast(mask));
                } else if (width == 32) {
                    ctx.cb.movReg32(hd, hd);
                } else {
                    ctx.cb.movImm64(R.rdx, mask);
                    ctx.cb.andReg(true, hd, R.rdx);
                }
                ctx.cb.shlImm(is64, hd, sh);
            }
            ctx.commitX(rd, R.rcx);
            return true;
        } else if (opc == 0) {
            // SBFM: SXTB (immr=0,imms=7), SXTH (0,15), SXTW (0,31) -> ZERO EFLAGS CLOBBER!
            if (immr == 0 and imms == 7) {
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movsx8(is64, hd, hn);
                ctx.commitX(rd, R.rcx);
                return true;
            }
            if (immr == 0 and imms == 15) {
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movsx16(is64, hd, hn);
                ctx.commitX(rd, R.rcx);
                return true;
            }
            if (is64 and immr == 0 and imms == 31) {
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movsxd64(hd, hn);
                ctx.commitX(rd, R.rcx);
                return true;
            }
            ctx.clobberFlags();
            const hn = ctx.loadX(rn, R.rax);
            const hd = ctx.dstX(rd, R.rcx);
            if (imms == reg_bits - 1) {
                // ASR #immr
                if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
                ctx.cb.sarImm(is64, hd, immr);
            } else if (imms >= immr) {
                // SBFX
                const lsh: u6 = @intCast(63 - @as(u7, imms));
                const rsh: u6 = @intCast(63 - @as(u7, imms) + @as(u7, immr));
                ctx.cb.movReg64(hd, hn);
                if (lsh != 0) ctx.cb.shlImm(true, hd, lsh);
                if (rsh != 0) ctx.cb.sarImm(true, hd, rsh);
                if (!is64) ctx.cb.movReg32(hd, hd);
            } else {
                // SBFIZ
                const lsh1: u6 = @intCast(63 - @as(u7, imms));
                const sh_left: u6 = @intCast(reg_bits - @as(u7, immr));
                ctx.cb.movReg64(hd, hn);
                if (lsh1 != 0) {
                    ctx.cb.shlImm(true, hd, lsh1);
                    ctx.cb.sarImm(true, hd, lsh1);
                }
                ctx.cb.shlImm(is64, hd, sh_left);
            }
            ctx.commitX(rd, R.rcx);
            return true;
        } else {
            // BFM (opc == 1): BFI / BFXIL
            ctx.clobberFlags();
            const hn = ctx.loadX(rn, R.rax);
            ctx.cb.movReg64(R.rax, hn);
            const hd = ctx.loadX(rd, R.rcx);
            if (imms >= immr) {
                const width: u7 = @as(u7, imms) - @as(u7, immr) + 1;
                const mask: u64 = if (width >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
                if (immr != 0) ctx.cb.shrImm(true, R.rax, immr);
                ctx.cb.movImm64(R.rdx, mask);
                ctx.cb.andReg(true, R.rax, R.rdx);
                ctx.cb.movImm64(R.rdx, if (is64) ~mask else (~mask & 0xffff_ffff));
                ctx.cb.andReg(true, hd, R.rdx);
                ctx.cb.orReg(is64, hd, R.rax);
            } else {
                const lsb: u6 = @intCast(reg_bits - @as(u7, immr));
                const width: u7 = @as(u7, imms) + 1;
                const low_mask: u64 = (@as(u64, 1) << @intCast(width)) - 1;
                const shifted_mask: u64 = (low_mask << lsb) & @as(u64, if (is64) std.math.maxInt(u64) else 0xffff_ffff);
                ctx.cb.movImm64(R.rdx, low_mask);
                ctx.cb.andReg(true, R.rax, R.rdx);
                ctx.cb.shlImm(is64, R.rax, lsb);
                ctx.cb.movImm64(R.rdx, if (is64) ~shifted_mask else (~shifted_mask & 0xffff_ffff));
                ctx.cb.andReg(true, hd, R.rdx);
                ctx.cb.orReg(is64, hd, R.rax);
            }
            ctx.commitX(rd, R.rcx);
            return true;
        }
    }

    // ---- EXTR (`SHRD` / `RORX`) ---------------------------------------------
    if ((insn & 0x1f80_0000) == 0x1380_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        if (((insn >> 29) & 3) != 0 or ((insn >> 21) & 1) != 0 or (is64 != (((insn >> 22) & 1) == 1))) return false;
        const imms: u6 = @truncate((insn >> 10) & 0x3f);
        if (!is64 and imms >= 32) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;

        if (imms == 0) {
            const hm = ctx.loadX(rm, R.rax);
            const hd = ctx.dstX(rd, R.rcx);
            if (is64) ctx.cb.movReg64(hd, hm) else ctx.cb.movReg32(hd, hm);
            ctx.commitX(rd, R.rcx);
            return true;
        }
        if (rn == rm and ctx.caps.bmi2) {
            const hn = ctx.loadX(rn, R.rax);
            const hd = ctx.dstX(rd, R.rcx);
            ctx.cb.rorx(is64, hd, hn, imms);
            ctx.commitX(rd, R.rcx);
            return true;
        }
        ctx.clobberFlags();
        const hm = ctx.loadX(rm, R.rax);
        ctx.cb.movReg64(R.rax, hm);
        const hn = ctx.loadX(rn, R.rdx);
        if (rn == rm) {
            const hd = ctx.dstX(rd, R.rcx);
            if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
            ctx.cb.rorImm(is64, hd, imms);
            ctx.commitX(rd, R.rcx);
        } else {
            const hd = ctx.dstX(rd, R.rcx);
            if (hd == hn) {
                // Keep hn safe in rdx first!
                ctx.cb.movReg64(R.rdx, hn);
                if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                ctx.cb.shrdImm(is64, hd, R.rdx, imms);
            } else {
                if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                ctx.cb.shrdImm(is64, hd, hn, imms);
            }
            ctx.commitX(rd, R.rcx);
        }
        return true;
    }

    // ---- Data Processing (Register): op0 == 0b0101 / 0b1101 -----------------
    if ((op0 & 0x7) != 0x5) return false;

    // Logical (shifted register): AND/BIC/ORR/ORN/EOR/EON/ANDS/BICS
    if ((insn & 0x1f00_0000) == 0x0a00_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u2 = @truncate((insn >> 29) & 3);
        const shift_type: u2 = @truncate((insn >> 22) & 3);
        const invert = ((insn >> 21) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const imm6: u6 = @truncate((insn >> 10) & 0x3f);
        if (!is64 and imm6 >= 32) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags_arch = (opc == 3);
        const set_flags = set_flags_arch and !ctx.cur_flags_dead;
        if (set_flags_arch and !set_flags and rd == 31) return true; // dead TST reg!

        // Fast path: MOV Xd/Wd, Xm/Wm (`ORR Xd, XZR, Xm, LSL #0`) -> ZERO EFLAGS CLOBBER!
        if (opc == 1 and !invert and rn == 31 and imm6 == 0) {
            if (rd != 31) {
                const hm = ctx.loadX(rm, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                if (is64) ctx.cb.movReg64(hd, hm) else ctx.cb.movReg32(hd, hm);
                ctx.commitX(rd, R.rcx);
            }
            return true;
        }
        // Fast path: MVN Xd/Wd, Xm/Wm (`ORN Xd, XZR, Xm, LSL #0`) -> `MOV + NOT`, ZERO EFLAGS CLOBBER!
        if (opc == 1 and invert and rn == 31 and imm6 == 0) {
            if (rd != 31) {
                const hm = ctx.loadX(rm, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                if (is64) ctx.cb.movReg64(hd, hm) else ctx.cb.movReg32(hd, hm);
                ctx.cb.notReg(is64, hd);
                ctx.commitX(rd, R.rcx);
            }
            return true;
        }

        // Fast path: TST Xn, Xm (imm6 == 0, !invert)
        if (set_flags and rd == 31 and imm6 == 0 and !invert) {
            const hn = ctx.loadX(rn, R.rax);
            const hm = ctx.loadX(rm, R.rdx);
            ctx.cb.testReg(is64, hn, hm);
            ctx.setLiveFlags(.live_logic);
            return true;
        }

        if (set_flags) {
            ctx.live_flags = .synced_mem;
        } else {
            ctx.clobberFlags();
        }
        const hm_sh = emitShiftedRm(ctx, is64, rm, shift_type, imm6, R.rdx);

        // BMI1 `ANDN` fast path for `BIC` (`opc == 0, invert == true`)!
        if (opc == 0 and invert and ctx.caps.bmi1) {
            if (rd != 31) {
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.andn(is64, hd, hm_sh, hn);
                ctx.commitX(rd, R.rcx);
            }
            return true;
        }

        if (invert) {
            if (hm_sh != R.rdx) {
                if (is64) ctx.cb.movReg64(R.rdx, hm_sh) else ctx.cb.movReg32(R.rdx, hm_sh);
            }
            ctx.cb.notReg(is64, R.rdx);
        }
        const rhs: u4 = if (invert) R.rdx else hm_sh;
        const hn = ctx.loadX(rn, R.rax);

        if (set_flags and rd == 31) {
            ctx.cb.testReg(is64, hn, rhs);
            ctx.setLiveFlags(.live_logic);
            return true;
        }

        const hd = ctx.dstX(rd, R.rcx);
        if (hd == rhs and hd != hn) {
            ctx.cb.movReg64(R.rax, hn);
            if (opc == 0 or opc == 3) {
                ctx.cb.andReg(is64, hd, R.rax);
            } else if (opc == 1) {
                ctx.cb.orReg(is64, hd, R.rax);
            } else {
                ctx.cb.xorReg(is64, hd, R.rax);
            }
        } else {
            if (hd != hn) {
                if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
            }
            switch (opc) {
                0, 3 => ctx.cb.andReg(is64, hd, rhs),
                1 => ctx.cb.orReg(is64, hd, rhs),
                2 => ctx.cb.xorReg(is64, hd, rhs),
            }
        }
        if (set_flags) ctx.setLiveFlags(.live_logic);
        ctx.commitX(rd, R.rcx);
        return true;
    }

    // ADD/ADDS/SUB/SUBS (shifted register)
    if ((insn & 0x1f20_0000) == 0x0b00_0000) {
        const shift_type: u2 = @truncate((insn >> 22) & 3);
        if (shift_type == 3) return false;
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags_arch = (insn & 0x2000_0000) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const imm6: u6 = @truncate((insn >> 10) & 0x3f);
        if (!is64 and imm6 >= 32) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags = set_flags_arch and !ctx.cur_flags_dead;
        if (set_flags_arch and !set_flags and rd == 31) return true; // dead CMP/CMN reg!

        // Flagless `LEA` fast-path for `ADD Xd, Xn, Xm, LSL #0..3` (`ZERO EFLAGS CLOBBER`!)
        if (!set_flags and !is_sub and shift_type == 0 and imm6 <= 3 and rn != 31 and rm != 31) {
            if (rd != 31) {
                const hn = ctx.loadX(rn, R.rax);
                const hm = ctx.loadX(rm, R.rdx);
                const hd = ctx.dstX(rd, R.rcx);
                if (is64) {
                    ctx.cb.leaSib64(hd, hn, hm, @intCast(imm6), 0);
                } else {
                    ctx.cb.leaSib32(hd, hn, hm, @intCast(imm6), 0);
                }
                ctx.commitX(rd, R.rcx);
            }
            return true;
        }

        // Fast 1-instruction `CMP Xn, Xm` (`SUBS XZR, Xn, Xm, LSL #0`)!
        if (set_flags and is_sub and rd == 31 and imm6 == 0) {
            const hn = ctx.loadX(rn, R.rax);
            const hm = ctx.loadX(rm, R.rdx);
            ctx.cb.cmpReg(is64, hn, hm);
            ctx.setLiveFlags(.live_sub);
            return true;
        }

        if (set_flags) {
            ctx.live_flags = .synced_mem;
        } else {
            ctx.clobberFlags();
        }
        const hm_sh = emitShiftedRm(ctx, is64, rm, shift_type, imm6, R.rdx);
        const hn = ctx.loadX(rn, R.rax);

        if (set_flags and is_sub and rd == 31) {
            ctx.cb.cmpReg(is64, hn, hm_sh);
            ctx.setLiveFlags(.live_sub);
            return true;
        }

        const hd = ctx.dstX(rd, R.rcx);
        if (hd == hm_sh) {
            // Avoid overwriting `hm_sh` before reading it!
            ctx.cb.movReg64(R.rdx, hm_sh);
            if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
            if (is_sub) ctx.cb.subReg(is64, hd, R.rdx) else ctx.cb.addReg(is64, hd, R.rdx);
        } else {
            if (hd != hn) {
                if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
            }
            if (is_sub) ctx.cb.subReg(is64, hd, hm_sh) else ctx.cb.addReg(is64, hd, hm_sh);
        }
        if (set_flags) ctx.setLiveFlags(if (is_sub) .live_sub else .live_add);
        ctx.commitX(rd, R.rcx);
        return true;
    }

    // ADD/ADDS/SUB/SUBS (extended register)
    if ((insn & 0x1f20_0000) == 0x0b20_0000) {
        if (((insn >> 22) & 3) != 0) return false;
        const imm3: u3 = @truncate((insn >> 10) & 7);
        if (imm3 > 4) return false;
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags_arch = (insn & 0x2000_0000) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const option: u3 = @truncate((insn >> 13) & 7);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags = set_flags_arch and !ctx.cur_flags_dead;
        if (set_flags_arch and !set_flags and rd == 31) return true;

        if (set_flags) {
            ctx.live_flags = .synced_mem;
        } else {
            ctx.clobberFlags();
        }
        emitExtendedRm(ctx, is64, rm, option, imm3, R.rdx);
        const hn = ctx.loadXOrSp(rn, R.rax);

        if (set_flags and is_sub and rd == 31) {
            ctx.cb.cmpReg(is64, hn, R.rdx);
            ctx.setLiveFlags(.live_sub);
            return true;
        }
        const hd = if (set_flags_arch) ctx.dstX(rd, R.rcx) else ctx.dstXOrSp(rd, R.rcx);
        if (hd != hn) {
            if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
        }
        if (is_sub) ctx.cb.subReg(is64, hd, R.rdx) else ctx.cb.addReg(is64, hd, R.rdx);
        if (set_flags) ctx.setLiveFlags(if (is_sub) .live_sub else .live_add);
        if (set_flags_arch) ctx.commitX(rd, R.rcx) else ctx.commitXOrSp(rd, R.rcx);
        return true;
    }

    // ADC / ADCS / SBC / SBCS
    // Exact mapping: ARM64 `ADC` uses `CF = C`, while ARM64 `SBC` (`a + ~b + C = a - b - (1 - C)`) uses x86 `SBB` with `CF = !C`!
    if ((insn & 0x1fe0_fc00) == 0x1a00_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags_arch = (insn & 0x2000_0000) != 0;
        const set_flags = set_flags_arch and !ctx.cur_flags_dead;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        // Materialize current NZCV so `[rbx + off_cpu_nzcv]` bit 29 holds ARM64 `C`.
        ctx.flushLiveFlags();
        const hn = ctx.loadX(rn, R.rax);
        ctx.cb.movReg64(R.rax, hn);
        const hm = ctx.loadX(rm, R.rdx);
        ctx.cb.movReg64(R.rdx, hm);

        // Load ARM64 C (bit 29) into x86 CF:
        // For ADC: we want `CF = C` -> `bt [nzcv], 29` or `ldr ecx, [nzcv]; shr ecx, 30` (shifts bit 29 into CF!).
        // For SBC (`x86 SBB`): we want `CF = !C` -> `ldr ecx, [nzcv]; xor ecx, (1<<29); shr ecx, 30`!
        ctx.cb.ldr32(R.rcx, compiler.r_cpu, @intCast(compiler.off_cpu_nzcv));
        if (is_sub) {
            ctx.cb.xorImm(false, R.rcx, 1 << 29);
        }
        ctx.cb.shrImm(false, R.rcx, 30); // bit 29 shifted out last -> CF = (C or !C)!

        if (is_sub) {
            ctx.cb.sbbReg(is64, R.rax, R.rdx);
            if (set_flags) ctx.setLiveFlags(.live_sub);
        } else {
            ctx.cb.adcReg(is64, R.rax, R.rdx);
            if (set_flags) ctx.setLiveFlags(.live_add);
        }
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rcx);
            if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
            ctx.commitX(rd, R.rcx);
        }
        return true;
    }

    // CCMP / CCMN (register & immediate)
    if ((insn & 0x1fe0_0410) == 0x1a40_0000) {
        if ((insn & 0x2000_0000) == 0) return false;
        if (ctx.cur_flags_dead) return true;
        const is64 = (insn & 0x8000_0000) != 0;
        const is_ccmp = (insn & 0x4000_0000) != 0;
        const is_imm = ((insn >> 11) & 1) != 0;
        const cond: u4 = @truncate((insn >> 12) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rm_or_imm: u5 = @truncate((insn >> 16) & 0x1f);
        const nzcv_imm: u32 = @as(u32, insn & 0xf) << 28;

        // If `cond` (< 14) fails, jump to `else_lbl` which writes `nzcv_imm` directly to `cpu.nzcv`!
        // Note: in AArch64, BOTH `cond == 14` (AL) and `cond == 15` (NV) always evaluate to TRUE!
        const else_br: ?usize = if (cond < 14) ctx.emitBranchOnArmCond(cond ^ 1) else null;
        const hn = ctx.loadX(rn, R.rax);
        if (is_imm) {
            if (is_ccmp) {
                ctx.cb.cmpImm(is64, hn, @intCast(rm_or_imm));
                ctx.materializeEflagsToNzcv(.live_sub);
            } else {
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                ctx.cb.addImm(is64, R.rax, @intCast(rm_or_imm));
                ctx.materializeEflagsToNzcv(.live_add);
            }
        } else {
            const hm = ctx.loadX(rm_or_imm, R.rdx);
            if (is_ccmp) {
                ctx.cb.cmpReg(is64, hn, hm);
                ctx.materializeEflagsToNzcv(.live_sub);
            } else {
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                ctx.cb.addReg(is64, R.rax, hm);
                ctx.materializeEflagsToNzcv(.live_add);
            }
        }
        if (else_br) |eb| {
            const done_br = ctx.cb.jmpRel32();
            ctx.cb.patchRel32(eb, ctx.cb.pos);
            ctx.cb.strImm32(compiler.r_cpu, @intCast(compiler.off_cpu_nzcv), nzcv_imm);
            ctx.cb.patchRel32(done_br, ctx.cb.pos);
        }
        ctx.live_flags = .synced_mem;
        return true;
    }

    // CSEL / CSINC / CSINV / CSNEG
    if ((insn & 0x1fe0_0800) == 0x1a80_0000) {
        if ((insn & 0x2000_0000) != 0) return false;
        const is64 = (insn & 0x8000_0000) != 0;
        const op = (insn >> 30) & 1;
        const o2 = (insn >> 10) & 1;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const cond: u4 = @truncate((insn >> 12) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;

        // In AArch64, BOTH `cond == 14` (AL) and `cond == 15` (NV) always evaluate to TRUE!
        if (cond >= 14) {
            const hn = ctx.loadX(rn, R.rax);
            const hd = ctx.dstX(rd, R.rcx);
            if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
            ctx.commitX(rd, R.rcx);
            return true;
        }

        // If `!cond` cannot be tested directly from `live_flags` (e.g. `HI`/`LS` after `live_add`),
        // flush `live_flags` BEFORE computing the false-value in `rdx` (`flushLiveFlags` uses `rdx` as scratch!).
        if (compiler.Ctx.directArmCondCc(ctx.live_flags, cond ^ 1) == null) {
            ctx.flushLiveFlags();
        }

        // Prepare false-value in `rdx` using flagless `NOT` + `LEA +1` so `live_flags` is NEVER clobbered!
        const hm = ctx.loadX(rm, R.rdx);
        if (is64) ctx.cb.movReg64(R.rdx, hm) else ctx.cb.movReg32(R.rdx, hm);
        if (op == 1) ctx.cb.notReg(is64, R.rdx);
        if (o2 == 1) {
            if (is64) ctx.cb.lea64(R.rdx, R.rdx, 1) else ctx.cb.lea32(R.rdx, R.rdx, 1);
        }

        // Prepare x86 condition code `cc` for `!cond` BEFORE loading `hd` (uses only `rax`/`rcx` if testing mem; `MOV` preserves `EFLAGS`!).
        const cc = ctx.prepareArmCondCc(cond ^ 1);
        const hn = ctx.loadX(rn, R.rax);
        const hd = ctx.dstX(rd, R.rcx);
        if (is64) ctx.cb.movReg64(hd, hn) else ctx.cb.movReg32(hd, hn);
        ctx.cb.cmovcc(is64, cc, hd, R.rdx);
        ctx.commitX(rd, R.rcx);
        return true;
    }

    // Data Processing (2 source): UDIV/SDIV/LSLV/LSRV/ASRV/RORV/CRC32
    if ((insn & 0x5fe0_0000) == 0x1ac0_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u6 = @truncate((insn >> 10) & 0x3f);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        switch (opc) {
            2 => { // UDIV (ARMv8: x / 0 == 0, never traps!)
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hm = ctx.loadX(rm, R.rcx);
                if (is64) ctx.cb.movReg64(R.rcx, hm) else ctx.cb.movReg32(R.rcx, hm);
                ctx.cb.testReg(is64, R.rcx, R.rcx);
                const zero_br = ctx.cb.jccRel32(Cond.e);
                const hn = ctx.loadX(rn, R.rax);
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                ctx.cb.movImm64(R.rdx, 0);
                ctx.cb.divRax(is64, R.rcx);
                const done_br = ctx.cb.jmpRel32();
                ctx.cb.patchRel32(zero_br, ctx.cb.pos);
                ctx.cb.movImm64(R.rax, 0);
                ctx.cb.patchRel32(done_br, ctx.cb.pos);
                const hd = ctx.dstX(rd, R.rax);
                if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                ctx.commitX(rd, R.rax);
                return true;
            },
            3 => { // SDIV (ARMv8: x / 0 == 0, INT_MIN / -1 == INT_MIN, never traps!)
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hm = ctx.loadX(rm, R.rcx);
                if (is64) ctx.cb.movReg64(R.rcx, hm) else ctx.cb.movReg32(R.rcx, hm);
                const hn = ctx.loadX(rn, R.rax);
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);

                ctx.cb.testReg(is64, R.rcx, R.rcx);
                const zero_br = ctx.cb.jccRel32(Cond.e);
                ctx.cb.cmpImm(is64, R.rcx, -1);
                const neg1_br = ctx.cb.jccRel32(Cond.e);

                if (is64) ctx.cb.cqo() else ctx.cb.cdq();
                ctx.cb.idivRax(is64, R.rcx);
                const done_br = ctx.cb.jmpRel32();

                ctx.cb.patchRel32(neg1_br, ctx.cb.pos);
                ctx.cb.negReg(is64, R.rax); // wraps INT_MIN -> INT_MIN cleanly!
                const done_br2 = ctx.cb.jmpRel32();

                ctx.cb.patchRel32(zero_br, ctx.cb.pos);
                ctx.cb.movImm64(R.rax, 0);

                ctx.cb.patchRel32(done_br, ctx.cb.pos);
                ctx.cb.patchRel32(done_br2, ctx.cb.pos);
                const hd = ctx.dstX(rd, R.rax);
                if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                ctx.commitX(rd, R.rax);
                return true;
            },
            8, 9, 10, 11 => { // LSLV, LSRV, ASRV, RORV
                if (rd == 31) return true;
                // BMI2 flagless shifts for LSLV(8), LSRV(9), ASRV(10)!
                if (opc != 11 and ctx.caps.bmi2) {
                    const hn = ctx.loadX(rn, R.rax);
                    const hm = ctx.loadX(rm, R.rdx);
                    const hd = ctx.dstX(rd, R.rcx);
                    const pp: u2 = switch (opc) {
                        8 => 1, // SHLX (66)
                        9 => 3, // SHRX (F2)
                        10 => 2, // SARX (F3)
                        else => unreachable,
                    };
                    ctx.cb.bmi2Shift(is64, pp, hd, hn, hm);
                    ctx.commitX(rd, R.rcx);
                    return true;
                }
                ctx.clobberFlags();
                const hm = ctx.loadX(rm, R.rcx);
                ctx.cb.movReg64(R.rcx, hm);
                const hn = ctx.loadX(rn, R.rax);
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                switch (opc) {
                    8 => ctx.cb.shlCl(is64, R.rax),
                    9 => ctx.cb.shrCl(is64, R.rax),
                    10 => ctx.cb.sarCl(is64, R.rax),
                    11 => ctx.cb.rorCl(is64, R.rax),
                    else => unreachable,
                }
                const hd = ctx.dstX(rd, R.rax);
                if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                ctx.commitX(rd, R.rax);
                return true;
            },
            16...23 => { // CRC32B/H/W/X (16..19) & CRC32CB/CH/CW/CX (20..23)
                if ((insn & 0x2000_0000) != 0) return false;
                const size_log2: u2 = @truncate(opc & 3);
                if (is64 != (size_log2 == 3)) return false;
                if (rd == 31) return true;
                if (opc >= 20 and ctx.caps.sse4_2) {
                    // 1-instruction hardware SSE4.2 Castagnoli CRC32C!
                    ctx.clobberFlags();
                    const hn = ctx.loadX(rn, R.rax);
                    const hm = ctx.loadX(rm, R.rdx);
                    ctx.cb.movReg32(R.rax, hn);
                    ctx.cb.crc32c(size_log2, R.rax, hm);
                    const hd = ctx.dstX(rd, R.rax);
                    ctx.cb.movReg32(hd, R.rax);
                    ctx.commitX(rd, R.rax);
                    return true;
                }
                // IEEE 802.3 CRC32 (or non-SSE4.2): fast leaf helperCrc32Ieee!
                if (opc < 20) {
                    ctx.emitCrc32IeeeCall(rd, rn, rm, size_log2);
                    return true;
                }
                return false;
            },
            else => return false,
        }
    }

    // Data Processing (1 source): RBIT / REV16 / REV32 / REV / CLZ / CLS
    if ((insn & 0x5fe0_0000) == 0x5ac0_0000 and ((insn >> 16) & 0x1f) == 0) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u6 = @truncate((insn >> 10) & 0x3f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        switch (opc) {
            0 => { // RBIT
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hn = ctx.loadX(rn, R.rax);
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                // Byte-swap first via BSWAP (reverses all 8 or 4 bytes in 1 instruction!),
                // then reverse bits within each byte in 3 parallel steps (0x0f, 0x33, 0x55)!
                ctx.cb.bswap(is64, R.rax);
                inline for (.{
                    .{ @as(u64, 0x0f0f_0f0f_0f0f_0f0f), @as(u6, 4) },
                    .{ @as(u64, 0x3333_3333_3333_3333), @as(u6, 2) },
                    .{ @as(u64, 0x5555_5555_5555_5555), @as(u6, 1) },
                }) |step| {
                    ctx.cb.movReg64(R.rcx, R.rax);
                    ctx.cb.shrImm(is64, R.rcx, step[1]);
                    ctx.cb.movImm64(R.rdx, if (is64) step[0] else (step[0] & 0xffff_ffff));
                    ctx.cb.andReg(is64, R.rcx, R.rdx);
                    ctx.cb.andReg(is64, R.rax, R.rdx);
                    ctx.cb.shlImm(is64, R.rax, step[1]);
                    ctx.cb.orReg(is64, R.rax, R.rcx);
                }
                const hd = ctx.dstX(rd, R.rax);
                if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                ctx.commitX(rd, R.rax);
                return true;
            },
            1 => { // REV16
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hn = ctx.loadX(rn, R.rax);
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                ctx.cb.movReg64(R.rcx, R.rax);
                ctx.cb.shrImm(is64, R.rcx, 8);
                ctx.cb.movImm64(R.rdx, if (is64) 0x00ff_00ff_00ff_00ff else 0x00ff_00ff);
                ctx.cb.andReg(is64, R.rcx, R.rdx);
                ctx.cb.andReg(is64, R.rax, R.rdx);
                ctx.cb.shlImm(is64, R.rax, 8);
                ctx.cb.orReg(is64, R.rax, R.rcx);
                const hd = ctx.dstX(rd, R.rax);
                if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                ctx.commitX(rd, R.rax);
                return true;
            },
            2 => { // REV (32-bit) / REV32 (64-bit)
                if (rd == 31) return true;
                if (!is64) {
                    // 32-bit REV Wd, Wn -> 1-instruction `BSWAP r32` (ZERO EFLAGS clobber!)
                    const hn = ctx.loadX(rn, R.rax);
                    const hd = ctx.dstX(rd, R.rcx);
                    ctx.cb.movReg32(hd, hn);
                    ctx.cb.bswap(false, hd);
                    ctx.commitX(rd, R.rcx);
                    return true;
                }
                // 64-bit REV32 Xd, Xn -> `BSWAP r64` + `ROR r64, 32`!
                ctx.clobberFlags();
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movReg64(hd, hn);
                ctx.cb.bswap(true, hd);
                ctx.cb.rorImm(true, hd, 32);
                ctx.commitX(rd, R.rcx);
                return true;
            },
            3 => { // REV (64-bit) -> 1-instruction `BSWAP r64` (ZERO EFLAGS clobber!)
                if (!is64) return false;
                if (rd == 31) return true;
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.movReg64(hd, hn);
                ctx.cb.bswap(true, hd);
                ctx.commitX(rd, R.rcx);
                return true;
            },
            4 => { // CLZ (`LZCNT` when supported!)
                if (!ctx.caps.lzcnt) return false;
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hn = ctx.loadX(rn, R.rax);
                const hd = ctx.dstX(rd, R.rcx);
                ctx.cb.lzcnt(is64, hd, hn);
                ctx.commitX(rd, R.rcx);
                return true;
            },
            5 => { // CLS = lzcnt(x ^ (x >>s 1)) - 1
                if (!ctx.caps.lzcnt) return false;
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hn = ctx.loadX(rn, R.rax);
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                ctx.cb.movReg64(R.rcx, R.rax);
                ctx.cb.sarImm(is64, R.rcx, 1);
                ctx.cb.xorReg(is64, R.rax, R.rcx);
                ctx.cb.lzcnt(is64, R.rax, R.rax);
                ctx.cb.subImm(false, R.rax, 1);
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.movReg32(hd, R.rax);
                ctx.commitX(rd, R.rax);
                return true;
            },
            else => return false,
        }
    }

    // Data Processing (3 source): MADD/MSUB/SMADDL/SMSUBL/UMADDL/UMSUBL/SMULH/UMULH
    if ((insn & 0x7f00_0000) == 0x1b00_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const op31: u3 = @truncate((insn >> 21) & 7);
        const o0: u1 = @truncate((insn >> 15) & 1);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const ra: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        switch (op31) {
            0 => { // MADD / MSUB
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hn = ctx.loadX(rn, R.rax);
                if (is64) ctx.cb.movReg64(R.rax, hn) else ctx.cb.movReg32(R.rax, hn);
                const hm = ctx.loadX(rm, R.rdx);
                ctx.cb.imulReg(is64, R.rax, hm);
                if (o0 == 0 and ra == 31) {
                    const hd = ctx.dstX(rd, R.rax);
                    if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                    ctx.commitX(rd, R.rax);
                } else if (o0 == 0) {
                    const ha = ctx.loadX(ra, R.rdx);
                    ctx.cb.addReg(is64, R.rax, ha);
                    const hd = ctx.dstX(rd, R.rax);
                    if (is64) ctx.cb.movReg64(hd, R.rax) else ctx.cb.movReg32(hd, R.rax);
                    ctx.commitX(rd, R.rax);
                } else {
                    const ha = ctx.loadX(ra, R.rcx);
                    if (is64) ctx.cb.movReg64(R.rcx, ha) else ctx.cb.movReg32(R.rcx, ha);
                    ctx.cb.subReg(is64, R.rcx, R.rax);
                    const hd = ctx.dstX(rd, R.rcx);
                    if (is64) ctx.cb.movReg64(hd, R.rcx) else ctx.cb.movReg32(hd, R.rcx);
                    ctx.commitX(rd, R.rcx);
                }
                return true;
            },
            1, 5 => { // SMADDL/SMSUBL (1), UMADDL/UMSUBL (5)
                if (!is64) return false;
                if (rd == 31) return true;
                ctx.clobberFlags();
                const is_unsigned = (op31 == 5);
                const hn = ctx.loadX(rn, R.rax);
                if (is_unsigned) ctx.cb.movReg32(R.rax, hn) else ctx.cb.movsxd64(R.rax, hn);
                const hm = ctx.loadX(rm, R.rdx);
                if (is_unsigned) ctx.cb.movReg32(R.rdx, hm) else ctx.cb.movsxd64(R.rdx, hm);
                ctx.cb.imulReg(true, R.rax, R.rdx);
                if (o0 == 0 and ra == 31) {
                    const hd = ctx.dstX(rd, R.rax);
                    ctx.cb.movReg64(hd, R.rax);
                    ctx.commitX(rd, R.rax);
                } else if (o0 == 0) {
                    const ha = ctx.loadX(ra, R.rdx);
                    ctx.cb.addReg(true, R.rax, ha);
                    const hd = ctx.dstX(rd, R.rax);
                    ctx.cb.movReg64(hd, R.rax);
                    ctx.commitX(rd, R.rax);
                } else {
                    const ha = ctx.loadX(ra, R.rcx);
                    ctx.cb.movReg64(R.rcx, ha);
                    ctx.cb.subReg(true, R.rcx, R.rax);
                    const hd = ctx.dstX(rd, R.rcx);
                    ctx.cb.movReg64(hd, R.rcx);
                    ctx.commitX(rd, R.rcx);
                }
                return true;
            },
            2, 6 => { // SMULH (2), UMULH (6) -> 1-instruction hardware `IMUL` / `MUL` into `rdx`!
                if (!is64 or o0 != 0) return false;
                if (rd == 31) return true;
                ctx.clobberFlags();
                const hn = ctx.loadX(rn, R.rax);
                ctx.cb.movReg64(R.rax, hn);
                const hm = ctx.loadX(rm, R.rcx);
                if (op31 == 6) ctx.cb.mulRax(true, hm) else ctx.cb.imulRax(true, hm);
                const hd = ctx.dstX(rd, R.rdx);
                ctx.cb.movReg64(hd, R.rdx);
                ctx.commitX(rd, R.rdx);
                return true;
            },
            else => return false,
        }
    }

    return false;
}
