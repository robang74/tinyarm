//! AArch64 integer ALU, bitfield, shift, multiply/divide, bit-manipulation,
//! conditional select/compare, address generation, and CRC32 emitter for Wasm32.
const std = @import("std");
const W = @import("wasm_emit.zig");
const compiler = @import("compiler.zig");
const EmitCtx = compiler.EmitCtx;
const FlagState = compiler.FlagState;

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
    if (s == levels) return null; // all ones not valid in logical imm
    const r = immr & levels;
    const esize: u7 = @as(u7, 1) << len;
    if (esize > reg_size) return null;
    const welem: u64 = if (s + 1 >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(s + 1)) - 1;
    // Rotate right `welem` within `esize` bits by `r`
    const rotated: u64 = if (r == 0) welem else blk: {
        const sh_r: u6 = @intCast(r);
        const sh_l: u6 = @intCast(esize - r);
        const mask_e: u64 = if (esize == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(esize)) - 1;
        break :blk ((welem >> sh_r) | (welem << sh_l)) & mask_e;
    };
    // Replicate across `reg_size`
    var out: u64 = rotated;
    var step: u7 = esize;
    while (step < reg_size) : (step <<= 1) {
        out |= out << @intCast(step);
    }
    return if (is64) out else (out & 0xffff_ffff);
}

/// Emit shifted register value (LSL/LSR/ASR/ROR) onto the Wasm stack as i64 (zero-extended for 32-bit).
fn emitShiftedReg(ctx: *EmitCtx, is64: bool, rm: u5, shift_type: u2, amount: u6) void {
    const b = &ctx.buf;
    if (rm == 31) {
        b.i64Const(0);
        return;
    }
    if (is64) {
        ctx.getX(rm);
        if (amount == 0) return;
        b.i64Const(amount);
        switch (shift_type) {
            0 => b.i64Shl(),
            1 => b.i64ShrU(),
            2 => b.i64ShrS(),
            3 => b.i64Rotr(),
        }
    } else {
        ctx.getW(rm);
        if (amount != 0) {
            b.i32Const(@intCast(amount & 31));
            switch (shift_type) {
                0 => b.i32Shl(),
                1 => b.i32ShrU(),
                2 => b.i32ShrS(),
                3 => b.i32Rotr(),
            }
        }
        b.i64ExtendI32U();
    }
}

/// Emit extended register value (UXTB/H/W/X, SXTB/H/W/X) with optional shift `0..4`, as i64.
fn emitExtendedReg(ctx: *EmitCtx, is64: bool, rm: u5, option: u3, shift: u3) void {
    const b = &ctx.buf;
    if (rm == 31) {
        b.i64Const(0);
        return;
    }
    ctx.getX(rm);
    switch (option) {
        0 => { // UXTB
            b.u64Const(0xff);
            b.i64And();
        },
        1 => { // UXTH
            b.u64Const(0xffff);
            b.i64And();
        },
        2 => { // UXTW
            b.u64Const(0xffff_ffff);
            b.i64And();
        },
        3 => {}, // UXTX
        4 => b.i64Extend8S(), // SXTB
        5 => b.i64Extend16S(), // SXTH
        6 => b.i64Extend32S(), // SXTW
        7 => {}, // SXTX
    }
    if (shift != 0) {
        b.i64Const(shift);
        b.i64Shl();
    }
    if (!is64) {
        b.u64Const(0xffff_ffff);
        b.i64And();
    }
}

/// Shared ADD/ADDS/SUB/SUBS emitter. `lhs` and `rhs` must already be in `l_t64_0` and `l_t64_1`
/// (zero-extended to 64 bits when `!is64`).
fn finishAddSub(ctx: *EmitCtx, is64: bool, is_sub: bool, set_flags: bool, rd: u5, rd_is_sp: bool) void {
    const b = &ctx.buf;
    if (set_flags) {
        b.localGet(EmitCtx.l_t64_0);
        b.localSet(EmitCtx.l_fl_a);
        b.localGet(EmitCtx.l_t64_1);
        b.localSet(EmitCtx.l_fl_b);
        ctx.flag_imm = null;
    }
    if (is64) {
        b.localGet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_t64_1);
        if (is_sub) b.i64Sub() else b.i64Add();
    } else {
        b.localGet(EmitCtx.l_t64_0);
        b.i32WrapI64();
        b.localGet(EmitCtx.l_t64_1);
        b.i32WrapI64();
        if (is_sub) b.i32Sub() else b.i32Add();
        b.i64ExtendI32U();
    }
    if (set_flags) {
        b.localTee(EmitCtx.l_fl_r);
        ctx.flag_state = if (is_sub) (if (is64) .sub64 else .sub32) else (if (is64) .add64 else .add32);
        ctx.deferred_loop_state = .materialized;
        ctx.flags_dirty = true;
    }
    if (rd_is_sp) {
        ctx.setXOrSp(rd);
    } else {
        ctx.setX(rd);
    }
}

/// Try to emit an integer/ALU/bitfield/mul/div/cond/crc instruction.
/// Returns `true` if handled inline, `false` to let another family or fallback handle it.
pub fn tryEmit(ctx: *EmitCtx, pc: u64, insn: u32) bool {
    @setEvalBranchQuota(10000);
    const b = &ctx.buf;
    const op0 = (insn >> 25) & 0xf;

    // ---- PC-relative addressing: ADR / ADRP ---------------------------------
    if ((insn & 0x1f00_0000) == 0x1000_0000) {
        const is_adrp = (insn & 0x8000_0000) != 0;
        const rd: u5 = @truncate(insn & 0x1f);
        const immlo: u64 = (insn >> 29) & 3;
        const immhi: u64 = (insn >> 5) & 0x7_ffff;
        const imm21_u: u64 = (immhi << 2) | immlo;
        const imm21_s: i64 = @as(i64, @bitCast(imm21_u << 43)) >> 43;
        const target: u64 = if (is_adrp)
            (pc & ~@as(u64, 0xfff)) +% @as(u64, @bitCast(imm21_s << 12))
        else
            pc +% @as(u64, @bitCast(imm21_s));
        if (rd != 31) {
            b.u64Const(target);
            ctx.setX(rd);
        }
        return true;
    }

    // ---- ADD/ADDS/SUB/SUBS (immediate) --------------------------------------
    if ((insn & 0x1f80_0000) == 0x1100_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags_arch = (insn & 0x2000_0000) != 0;
        const sh = (insn >> 22) & 3;
        if (sh > 1) return false; // unallocated
        const imm12: u64 = (insn >> 10) & 0xfff;
        const imm: u64 = if (sh == 1) imm12 << 12 else imm12;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags = set_flags_arch and !ctx.isCurrentInsnFlagsDead();
        if (set_flags_arch and !set_flags and rd == 31) return true; // dead CMP/CMN imm!

        // Fast-path: ADD/ADDS/SUB/SUBS immediate directly on Wasm stack (zero l_fl_a/l_fl_b writes!).
        if (!set_flags_arch and imm == 0) {
            if (is64) {
                ctx.getXOrSp(rn);
                ctx.setXOrSp(rd);
            } else {
                ctx.getWOrSp(rn);
                b.i64ExtendI32U();
                ctx.setXOrSp(rd);
            }
            return true;
        }
        if (is64) {
            ctx.getXOrSp(rn);
            if (imm != 0) {
                b.u64Const(imm);
                if (is_sub) b.i64Sub() else b.i64Add();
            }
        } else {
            ctx.getWOrSp(rn);
            if (imm != 0) {
                b.u32Const(@truncate(imm));
                if (is_sub) b.i32Sub() else b.i32Add();
            }
            b.i64ExtendI32U();
        }
        if (set_flags) {
            b.localTee(EmitCtx.l_fl_r);
            ctx.flag_state = if (is_sub) (if (is64) .sub64 else .sub32) else (if (is64) .add64 else .add32);
            ctx.flag_imm = imm;
            ctx.deferred_loop_state = .materialized;
            ctx.flags_dirty = true;
            ctx.setX(rd);
        } else if (set_flags_arch) {
            ctx.setX(rd);
        } else {
            ctx.setXOrSp(rd);
        }
        return true;
    }

    // ---- Logical (immediate): AND/ORR/EOR/ANDS ------------------------------
    if ((insn & 0x1f80_0000) == 0x1200_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u2 = @truncate((insn >> 29) & 3);
        const n: u1 = @truncate((insn >> 22) & 1);
        const immr: u6 = @truncate((insn >> 16) & 0x3f);
        const imms: u6 = @truncate((insn >> 10) & 0x3f);
        const imm = decodeBitmaskImm(is64, n, immr, imms) orelse return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags = (opc == 3);

        if (is64) ctx.getX(rn) else {
            ctx.getW(rn);
            b.i64ExtendI32U();
        }
        b.u64Const(imm);
        switch (opc) {
            0, 3 => b.i64And(),
            1 => b.i64Or(),
            2 => b.i64Xor(),
        }
        if (set_flags) {
            if (ctx.isCurrentInsnFlagsDead()) {
                ctx.setX(rd);
            } else {
                b.localTee(EmitCtx.l_fl_r);
                ctx.flag_state = if (is64) .logic64 else .logic32;
                ctx.flag_imm = null;
                ctx.deferred_loop_state = .materialized;
                ctx.flags_dirty = true;
                ctx.setX(rd);
            }
        } else {
            ctx.setXOrSp(rd);
        }
        return true;
    }

    // ---- Move wide (immediate): MOVN / MOVZ / MOVK --------------------------
    if ((insn & 0x1f80_0000) == 0x1280_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc: u2 = @truncate((insn >> 29) & 3);
        const hw: u2 = @truncate((insn >> 21) & 3);
        if (!is64 and hw >= 2) return false;
        if (opc == 1) return false;
        const imm16: u64 = (insn >> 5) & 0xffff;
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        const shift: u6 = @as(u6, hw) * 16;
        const shifted = imm16 << shift;
        switch (opc) {
            0 => { // MOVN
                const val = if (is64) ~shifted else (~shifted) & 0xffff_ffff;
                b.u64Const(val);
                ctx.setX(rd);
            },
            2 => { // MOVZ
                b.u64Const(shifted);
                ctx.setX(rd);
            },
            3 => { // MOVK
                const mask: u64 = ~(@as(u64, 0xffff) << shift);
                ctx.getX(rd);
                b.u64Const(if (is64) mask else (mask & 0xffff_ffff));
                b.i64And();
                if (shifted != 0) {
                    b.u64Const(shifted);
                    b.i64Or();
                }
                ctx.setX(rd);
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
            // UBFM fast paths: LSR, LSL, UXTB, UXTH, UBFX, UBFIZ
            if (imms == reg_bits - 1) {
                // LSR #immr
                if (is64) {
                    ctx.getX(rn);
                    if (immr != 0) {
                        b.i64Const(immr);
                        b.i64ShrU();
                    }
                    ctx.setX(rd);
                } else {
                    ctx.getW(rn);
                    if (immr != 0) {
                        b.i32Const(immr);
                        b.i32ShrU();
                    }
                    b.i64ExtendI32U();
                    ctx.setX(rd);
                }
                return true;
            }
            if (imms + 1 == immr) {
                // LSL #(reg_bits - immr)
                const sh = reg_bits - immr;
                if (is64) {
                    ctx.getX(rn);
                    b.i64Const(sh);
                    b.i64Shl();
                    ctx.setX(rd);
                } else {
                    ctx.getW(rn);
                    b.i32Const(sh);
                    b.i32Shl();
                    b.i64ExtendI32U();
                    ctx.setX(rd);
                }
                return true;
            }
            if (imms >= immr) {
                // UBFX: (src >> immr) & ((1 << (imms - immr + 1)) - 1)
                const width: u7 = @as(u7, imms) - @as(u7, immr) + 1;
                const mask: u64 = if (width >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
                ctx.getX(rn);
                if (immr != 0) {
                    b.i64Const(immr);
                    b.i64ShrU();
                }
                b.u64Const(mask);
                b.i64And();
                ctx.setX(rd);
                return true;
            } else {
                // UBFIZ: (src & ((1 << (imms + 1)) - 1)) << (reg_bits - immr)
                const width: u7 = @as(u7, imms) + 1;
                const sh: u6 = @intCast(reg_bits - immr);
                const mask: u64 = (@as(u64, 1) << @intCast(width)) - 1;
                ctx.getX(rn);
                b.u64Const(mask);
                b.i64And();
                b.i64Const(sh);
                b.i64Shl();
                if (!is64) {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                }
                ctx.setX(rd);
                return true;
            }
        } else if (opc == 0) {
            // SBFM: ASR, SXTB, SXTH, SXTW, SBFX, SBFIZ
            if (imms == reg_bits - 1) {
                // ASR #immr
                if (is64) {
                    ctx.getX(rn);
                    if (immr != 0) {
                        b.i64Const(immr);
                        b.i64ShrS();
                    }
                    ctx.setX(rd);
                } else {
                    ctx.getW(rn);
                    if (immr != 0) {
                        b.i32Const(immr);
                        b.i32ShrS();
                    }
                    b.i64ExtendI32U();
                    ctx.setX(rd);
                }
                return true;
            }
            if (imms >= immr) {
                // SBFX: (src << (64 - 1 - imms)) >>s (64 - 1 - imms + immr)
                const lsh: u6 = @intCast(63 - @as(u7, imms));
                const rsh: u6 = @intCast(63 - @as(u7, imms) + @as(u7, immr));
                ctx.getX(rn);
                if (lsh != 0) {
                    b.i64Const(lsh);
                    b.i64Shl();
                }
                if (rsh != 0) {
                    b.i64Const(rsh);
                    b.i64ShrS();
                }
                if (!is64) {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                }
                ctx.setX(rd);
                return true;
            } else {
                // SBFIZ: sign-extend low (imms+1) bits, then shift left by (reg_bits - immr)
                const lsh1: u6 = @intCast(63 - @as(u7, imms));
                const rsh1: u6 = @intCast(63 - @as(u7, imms) - (reg_bits - @as(u7, immr)));
                // Wait: lsh1 >= rsh1 always? If (reg_bits - immr) > (63 - imms) use 2 shifts cleanly:
                const sh_left: u6 = @intCast(reg_bits - @as(u7, immr));
                _ = rsh1;
                ctx.getX(rn);
                if (lsh1 != 0) {
                    b.i64Const(lsh1);
                    b.i64Shl();
                    b.i64Const(lsh1);
                    b.i64ShrS();
                }
                b.i64Const(sh_left);
                b.i64Shl();
                if (!is64) {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                }
                ctx.setX(rd);
                return true;
            }
        } else {
            // BFM (opc == 1): BFI / BFXIL
            if (imms >= immr) {
                // BFXIL: dst = (dst & ~mask) | ((src >> immr) & mask)
                const width: u7 = @as(u7, imms) - @as(u7, immr) + 1;
                const mask: u64 = if (width >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
                ctx.getX(rd);
                b.u64Const(if (is64) ~mask else (~mask & 0xffff_ffff));
                b.i64And();
                ctx.getX(rn);
                if (immr != 0) {
                    b.i64Const(immr);
                    b.i64ShrU();
                }
                b.u64Const(mask);
                b.i64And();
                b.i64Or();
                ctx.setX(rd);
            } else {
                // BFI: lsb = reg_bits - immr, width = imms + 1
                const lsb: u6 = @intCast(reg_bits - @as(u7, immr));
                const width: u7 = @as(u7, imms) + 1;
                const low_mask: u64 = (@as(u64, 1) << @intCast(width)) - 1;
                const shifted_mask: u64 = (low_mask << lsb) & @as(u64, if (is64) std.math.maxInt(u64) else 0xffff_ffff);
                ctx.getX(rd);
                b.u64Const(if (is64) ~shifted_mask else (~shifted_mask & 0xffff_ffff));
                b.i64And();
                ctx.getX(rn);
                b.u64Const(low_mask);
                b.i64And();
                b.i64Const(lsb);
                b.i64Shl();
                if (!is64) {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                }
                b.i64Or();
                ctx.setX(rd);
            }
            return true;
        }
    }

    // ---- Extract: EXTR ------------------------------------------------------
    if ((insn & 0x1f80_0000) == 0x1380_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const op21 = (insn >> 29) & 3;
        const n: u1 = @truncate((insn >> 22) & 1);
        const o0 = (insn >> 21) & 1;
        if (op21 != 0 or o0 != 0 or (is64 != (n == 1))) return false;
        const imms: u6 = @truncate((insn >> 10) & 0x3f);
        if (!is64 and imms >= 32) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        if (imms == 0) {
            if (is64) ctx.getX(rm) else {
                ctx.getW(rm);
                b.i64ExtendI32U();
            }
            ctx.setX(rd);
            return true;
        }
        if (rn == rm) {
            // ROR #imms
            if (is64) {
                ctx.getX(rn);
                b.i64Const(imms);
                b.i64Rotr();
            } else {
                ctx.getW(rn);
                b.i32Const(imms);
                b.i32Rotr();
                b.i64ExtendI32U();
            }
            ctx.setX(rd);
            return true;
        }
        if (is64) {
            ctx.getX(rm);
            b.i64Const(imms);
            b.i64ShrU();
            ctx.getX(rn);
            b.i64Const(64 - @as(i64, imms));
            b.i64Shl();
            b.i64Or();
        } else {
            ctx.getW(rm);
            b.i32Const(imms);
            b.i32ShrU();
            ctx.getW(rn);
            b.i32Const(32 - @as(i32, imms));
            b.i32Shl();
            b.i32Or();
            b.i64ExtendI32U();
        }
        ctx.setX(rd);
        return true;
    }

    // ---- Data Processing (Register): op0 == 0b0101 or 0b1101 ----------------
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
        const set_flags = (opc == 3) and !ctx.isCurrentInsnFlagsDead();
        if (opc == 3 and !set_flags and rd == 31) return true; // dead TST reg!

        // Fast-path: MOV Xd, Xm (`ORR Xd, XZR, Xm`)
        if (opc == 1 and !invert and rn == 31 and imm6 == 0) {
            if (is64) ctx.getX(rm) else {
                ctx.getW(rm);
                b.i64ExtendI32U();
            }
            ctx.setX(rd);
            return true;
        }

        if (is64) {
            ctx.getX(rn);
            emitShiftedReg(ctx, true, rm, shift_type, imm6);
            if (invert) {
                b.u64Const(std.math.maxInt(u64));
                b.i64Xor();
            }
            switch (opc) {
                0, 3 => b.i64And(),
                1 => b.i64Or(),
                2 => b.i64Xor(),
            }
        } else {
            ctx.getW(rn);
            if (rm == 31) {
                b.i32Const(0);
            } else {
                ctx.getW(rm);
                if (imm6 != 0) {
                    b.i32Const(@intCast(imm6 & 31));
                    switch (shift_type) {
                        0 => b.i32Shl(),
                        1 => b.i32ShrU(),
                        2 => b.i32ShrS(),
                        3 => b.i32Rotr(),
                    }
                }
            }
            if (invert) {
                b.i32Const(-1);
                b.i32Xor();
            }
            switch (opc) {
                0, 3 => b.i32And(),
                1 => b.i32Or(),
                2 => b.i32Xor(),
            }
            b.i64ExtendI32U();
        }
        if (set_flags) {
            if (rd == 31) {
                b.localSet(EmitCtx.l_fl_r);
            } else {
                b.localTee(EmitCtx.l_fl_r);
                ctx.setX(rd);
            }
            ctx.flag_state = if (is64) .logic64 else .logic32;
            ctx.flag_imm = null;
            ctx.deferred_loop_state = .materialized;
            ctx.flags_dirty = true;
        } else {
            ctx.setX(rd);
        }
        return true;
    }

    // ADD/ADDS/SUB/SUBS (shifted register)
    if ((insn & 0x1f20_0000) == 0x0b00_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags_arch = (insn & 0x2000_0000) != 0;
        const shift_type: u2 = @truncate((insn >> 22) & 3);
        if (shift_type == 3) return false; // reserved
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const imm6: u6 = @truncate((insn >> 10) & 0x3f);
        if (!is64 and imm6 >= 32) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const set_flags = set_flags_arch and !ctx.isCurrentInsnFlagsDead();
        if (set_flags_arch and !set_flags and rd == 31) return true; // dead CMP/CMN reg!

        if (!set_flags) {
            // Direct-on-stack fast path (zero l_t64_0 / l_t64_1 spills!)
            if (is64) {
                ctx.getX(rn);
                emitShiftedReg(ctx, true, rm, shift_type, imm6);
                if (is_sub) b.i64Sub() else b.i64Add();
            } else {
                ctx.getW(rn);
                ctx.getW(rm);
                if (imm6 != 0) {
                    b.i32Const(@intCast(imm6 & 31));
                    switch (shift_type) {
                        0 => b.i32Shl(),
                        1 => b.i32ShrU(),
                        2 => b.i32ShrS(),
                        3 => unreachable,
                    }
                }
                if (is_sub) b.i32Sub() else b.i32Add();
                b.i64ExtendI32U();
            }
            ctx.setX(rd);
            return true;
        }

        if (is64) {
            ctx.getX(rn);
            b.localTee(EmitCtx.l_fl_a);
            emitShiftedReg(ctx, true, rm, shift_type, imm6);
            b.localTee(EmitCtx.l_fl_b);
            if (is_sub) b.i64Sub() else b.i64Add();
        } else {
            ctx.getW(rn);
            b.localTee(EmitCtx.l_t32_0);
            b.i64ExtendI32U();
            b.localSet(EmitCtx.l_fl_a);
            if (rm == 31) {
                b.i32Const(0);
            } else {
                ctx.getW(rm);
                if (imm6 != 0) {
                    b.i32Const(@intCast(imm6 & 31));
                    switch (shift_type) {
                        0 => b.i32Shl(),
                        1 => b.i32ShrU(),
                        2 => b.i32ShrS(),
                        3 => unreachable,
                    }
                }
            }
            b.localTee(EmitCtx.l_t32_1);
            b.i64ExtendI32U();
            b.localSet(EmitCtx.l_fl_b);
            b.localGet(EmitCtx.l_t32_0);
            b.localGet(EmitCtx.l_t32_1);
            if (is_sub) b.i32Sub() else b.i32Add();
            b.i64ExtendI32U();
        }
        if (rd == 31) {
            b.localSet(EmitCtx.l_fl_r);
        } else {
            b.localTee(EmitCtx.l_fl_r);
            ctx.setX(rd);
        }
        ctx.flag_state = if (is_sub) (if (is64) .sub64 else .sub32) else (if (is64) .add64 else .add32);
        ctx.flag_imm = null;
        ctx.deferred_loop_state = .materialized;
        ctx.flags_dirty = true;
        return true;
    }

    // ADD/ADDS/SUB/SUBS (extended register)
    if ((insn & 0x1f20_0000) == 0x0b20_0000) {
        const opt = (insn >> 22) & 3;
        if (opt != 0) return false;
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const option: u3 = @truncate((insn >> 13) & 7);
        const imm3: u3 = @truncate((insn >> 10) & 7);
        if (imm3 > 4) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        if (is64) ctx.getXOrSp(rn) else {
            ctx.getWOrSp(rn);
            b.i64ExtendI32U();
        }
        b.localSet(EmitCtx.l_t64_0);
        emitExtendedReg(ctx, is64, rm, option, imm3);
        b.localSet(EmitCtx.l_t64_1);
        const emit_flags = set_flags and !ctx.isCurrentInsnFlagsDead();
        finishAddSub(ctx, is64, is_sub, emit_flags, rd, !set_flags);
        return true;
    }

    // ADC / ADCS / SBC / SBCS
    if ((insn & 0x1fe0_fc00) == 0x1a00_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        // Read carry_in directly via lazy emitCondTest(CS) — ZERO 30-op materialization!
        ctx.emitCondTest(2);
        b.i64ExtendI32U();
        b.localSet(EmitCtx.l_t64_2);

        if (is64) ctx.getX(rn) else {
            ctx.getW(rn);
            b.i64ExtendI32U();
        }
        b.localSet(EmitCtx.l_t64_0);

        if (is64) ctx.getX(rm) else {
            ctx.getW(rm);
            b.i64ExtendI32U();
        }
        if (is_sub) {
            b.u64Const(if (is64) std.math.maxInt(u64) else 0xffff_ffff);
            b.i64Xor();
        }
        b.localSet(EmitCtx.l_t64_1);

        // res = a + b_eff + carry_in (mod 2^w)
        b.localGet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_t64_1);
        b.i64Add();
        b.localGet(EmitCtx.l_t64_2);
        b.i64Add();
        if (!is64) {
            b.u64Const(0xffff_ffff);
            b.i64And();
        }
        b.localTee(EmitCtx.l_t64_3);
        ctx.setX(rd);

        if (set_flags) {
            // Compute exact NZCV directly into l_nzcv!
            if (is64) {
                // N = (res >> 63) << 31
                b.localGet(EmitCtx.l_t64_3);
                b.i64Const(63);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(31);
                b.i32Shl();
                // Z = (res == 0) << 30
                b.localGet(EmitCtx.l_t64_3);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                // C: sum1 = a + b_eff; c1 = sum1 <u a; sum2 = sum1 + c_in; c2 = sum2 <u sum1; C = c1 | c2
                b.localGet(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t64_1);
                b.i64Add();
                b.localTee(EmitCtx.l_fl_a); // sum1
                b.localGet(EmitCtx.l_t64_0);
                b.i64LtU();
                b.localGet(EmitCtx.l_t64_3);
                b.localGet(EmitCtx.l_fl_a);
                b.i64LtU();
                b.i32Or();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = ((~(a ^ b_eff) & (a ^ res)) >> 63) << 28
                b.localGet(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t64_1);
                b.i64Xor();
                b.i64Const(-1);
                b.i64Xor();
                b.localGet(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t64_3);
                b.i64Xor();
                b.i64And();
                b.i64Const(63);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(28);
                b.i32Shl();
                b.i32Or();
            } else {
                // 32-bit exact NZCV using 64-bit full sum = a + b_eff + c_in!
                b.localGet(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t64_1);
                b.i64Add();
                b.localGet(EmitCtx.l_t64_2);
                b.i64Add();
                b.localSet(EmitCtx.l_fl_a); // full 33-bit sum

                // N = (res & 0x80000000)
                b.localGet(EmitCtx.l_t64_3);
                b.i32WrapI64();
                b.u32Const(0x8000_0000);
                b.i32And();
                // Z
                b.localGet(EmitCtx.l_t64_3);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                // C = ((full_sum >> 32) & 1) << 29
                b.localGet(EmitCtx.l_fl_a);
                b.i64Const(32);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(1);
                b.i32And();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = ((~(a ^ b_eff) & (a ^ res)) >> 31) & 1 << 28
                b.localGet(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t64_1);
                b.i64Xor();
                b.i64Const(-1);
                b.i64Xor();
                b.localGet(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t64_3);
                b.i64Xor();
                b.i64And();
                b.i64Const(31);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(1);
                b.i32And();
                b.i32Const(28);
                b.i32Shl();
                b.i32Or();
            }
            b.localSet(EmitCtx.l_nzcv);
            ctx.flag_state = .materialized;
            ctx.flag_imm = null;
            ctx.deferred_loop_state = .materialized;
            ctx.flags_dirty = true;
        }
        return true;
    }

    // ---- Conditional Compare: CCMP / CCMN (register & immediate) ------------
    // 100% branchless & lazy: saves outer condition in `l_fl_cc`, evaluates A +- B
    // unconditionally into lazy flag locals, and folds `B.cond`/`CSEL` via `select`/`and`!
    if ((insn & 0x1fe0_0410) == 0x1a40_0000) {
        if ((insn & 0x2000_0000) == 0) return false; // S must be 1
        if (ctx.isCurrentInsnFlagsDead()) return true;
        const is64 = (insn & 0x8000_0000) != 0;
        const is_ccmp = (insn & 0x4000_0000) != 0;
        const is_imm = ((insn >> 11) & 1) != 0;
        const cond: u4 = @truncate((insn >> 12) & 0xf);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rm_or_imm: u5 = @truncate((insn >> 16) & 0x1f);
        const nzcv_imm: u4 = @truncate(insn & 0xf);

        ctx.emitCondTest(cond);
        b.localSet(EmitCtx.l_fl_cc);
        if (is_imm) {
            if (is64) {
                ctx.getX(rn);
                if (rm_or_imm != 0) {
                    b.u64Const(rm_or_imm);
                    if (is_ccmp) b.i64Sub() else b.i64Add();
                }
            } else {
                ctx.getW(rn);
                if (rm_or_imm != 0) {
                    b.u32Const(rm_or_imm);
                    if (is_ccmp) b.i32Sub() else b.i32Add();
                }
                b.i64ExtendI32U();
            }
            b.localSet(EmitCtx.l_fl_r);
            ctx.flag_imm = @as(u64, rm_or_imm);
        } else {
            if (is64) {
                ctx.getX(rn);
                b.localTee(EmitCtx.l_fl_a);
                ctx.getX(rm_or_imm);
                b.localTee(EmitCtx.l_fl_b);
                if (is_ccmp) b.i64Sub() else b.i64Add();
            } else {
                ctx.getW(rn);
                b.localTee(EmitCtx.l_t32_0);
                b.i64ExtendI32U();
                b.localSet(EmitCtx.l_fl_a);
                ctx.getW(rm_or_imm);
                b.localTee(EmitCtx.l_t32_1);
                b.i64ExtendI32U();
                b.localSet(EmitCtx.l_fl_b);
                b.localGet(EmitCtx.l_t32_0);
                b.localGet(EmitCtx.l_t32_1);
                if (is_ccmp) b.i32Sub() else b.i32Add();
                b.i64ExtendI32U();
            }
            b.localSet(EmitCtx.l_fl_r);
            ctx.flag_imm = null;
        }
        ctx.flag_state = if (is_ccmp) (if (is64) .ccmp_sub64 else .ccmp_sub32) else (if (is64) .ccmp_add64 else .ccmp_add32);
        ctx.ccmp_def = nzcv_imm;
        ctx.deferred_loop_state = .materialized;
        ctx.flags_dirty = true;
        return true;
    }

    // ---- Conditional Select: CSEL / CSINC / CSINV / CSNEG -------------------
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

        // True value
        if (is64) ctx.getX(rn) else {
            ctx.getW(rn);
            b.i64ExtendI32U();
        }
        // False value
        if (is64) ctx.getX(rm) else {
            ctx.getW(rm);
            b.i64ExtendI32U();
        }
        if (op == 1) {
            // CSINV / CSNEG: invert Rm
            b.u64Const(if (is64) std.math.maxInt(u64) else 0xffff_ffff);
            b.i64Xor();
        }
        if (o2 == 1) {
            // CSINC / CSNEG: +1
            b.i64Const(1);
            b.i64Add();
            if (!is64) {
                b.u64Const(0xffff_ffff);
                b.i64And();
            }
        }
        ctx.emitCondTest(cond);
        b.select();
        ctx.setX(rd);
        return true;
    }

    // ---- Data Processing (2 source): UDIV/SDIV/LSLV/LSRV/ASRV/RORV/CRC32 ----
    if ((insn & 0x7fe0_0000) == 0x1ac0_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opcode: u6 = @truncate((insn >> 10) & 0x3f);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);

        switch (opcode) {
            2 => { // UDIV
                if (rd == 31) return true;
                if (is64) {
                    ctx.getX(rm);
                    b.localTee(EmitCtx.l_t64_1);
                    b.i64Eqz();
                    b.ifCold(.i64);
                    b.i64Const(0);
                    b.else_();
                    ctx.getX(rn);
                    b.localGet(EmitCtx.l_t64_1);
                    b.i64DivU();
                    b.end();
                } else {
                    ctx.getW(rm);
                    b.localTee(EmitCtx.l_t32_1);
                    b.i32Eqz();
                    b.ifCold(.i64);
                    b.i64Const(0);
                    b.else_();
                    ctx.getW(rn);
                    b.localGet(EmitCtx.l_t32_1);
                    b.i32DivU();
                    b.i64ExtendI32U();
                    b.end();
                }
                ctx.setX(rd);
                return true;
            },
            3 => { // SDIV
                if (rd == 31) return true;
                if (is64) {
                    ctx.getX(rn);
                    b.localSet(EmitCtx.l_t64_0);
                    ctx.getX(rm);
                    b.localTee(EmitCtx.l_t64_1);
                    b.i64Eqz();
                    b.ifCold(.i64);
                    b.i64Const(0);
                    b.else_();
                    // Check INT64_MIN / -1 -> INT64_MIN
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(std.math.minInt(i64));
                    b.i64Eq();
                    b.localGet(EmitCtx.l_t64_1);
                    b.i64Const(-1);
                    b.i64Eq();
                    b.i32And();
                    b.ifCold(.i64);
                    b.i64Const(std.math.minInt(i64));
                    b.else_();
                    b.localGet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t64_1);
                    b.i64DivS();
                    b.end();
                    b.end();
                } else {
                    ctx.getW(rn);
                    b.localSet(EmitCtx.l_t32_0);
                    ctx.getW(rm);
                    b.localTee(EmitCtx.l_t32_1);
                    b.i32Eqz();
                    b.ifCold(.i64);
                    b.i64Const(0);
                    b.else_();
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(std.math.minInt(i32));
                    b.i32Eq();
                    b.localGet(EmitCtx.l_t32_1);
                    b.i32Const(-1);
                    b.i32Eq();
                    b.i32And();
                    b.ifCold(.i64);
                    b.u64Const(0x8000_0000);
                    b.else_();
                    b.localGet(EmitCtx.l_t32_0);
                    b.localGet(EmitCtx.l_t32_1);
                    b.i32DivS();
                    b.i64ExtendI32U();
                    b.end();
                    b.end();
                }
                ctx.setX(rd);
                return true;
            },
            8, 9, 10, 11 => { // LSLV, LSRV, ASRV, RORV
                if (rd == 31) return true;
                if (is64) {
                    ctx.getX(rn);
                    ctx.getX(rm);
                    switch (opcode) {
                        8 => b.i64Shl(),
                        9 => b.i64ShrU(),
                        10 => b.i64ShrS(),
                        11 => b.i64Rotr(),
                        else => unreachable,
                    }
                } else {
                    ctx.getW(rn);
                    ctx.getW(rm);
                    switch (opcode) {
                        8 => b.i32Shl(),
                        9 => b.i32ShrU(),
                        10 => b.i32ShrS(),
                        11 => b.i32Rotr(),
                        else => unreachable,
                    }
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
                return true;
            },
            16...23 => { // CRC32B/H/W/X & CRC32CB/CH/CW/CX (slicing-by-4 parallel table lookups)
                if ((insn & 0x2000_0000) != 0) return false;
                const size_bits: u2 = @truncate(opcode & 0x3);
                if (is64 != (size_bits == 3)) return false;
                if (rd == 31) return true;
                const tbl: u32 = if (opcode >= 20) ctx.helpers.crc32c_table_ptr else ctx.helpers.crc32_table_ptr;
                switch (size_bits) {
                    0 => { // 1 byte: (acc >> 8) ^ T0[(acc ^ val) & 0xff]
                        ctx.getW(rn);
                        b.localTee(EmitCtx.l_t32_0);
                        b.i32Const(8);
                        b.i32ShrU();
                        b.localGet(EmitCtx.l_t32_0);
                        ctx.getW(rm);
                        b.i32Xor();
                        b.i32Const(2);
                        b.i32Shl();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl);
                        b.i32Xor();
                    },
                    1 => { // 2 bytes: c = acc ^ (val & 0xffff); (c >> 16) ^ T1[b0] ^ T0[b1]
                        ctx.getW(rn);
                        ctx.getW(rm);
                        b.u32Const(0xffff);
                        b.i32And();
                        b.i32Xor();
                        b.localTee(EmitCtx.l_t32_0);
                        b.i32Const(16);
                        b.i32ShrU();
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(2);
                        b.i32Shl();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 1024);
                        b.i32Xor();
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(6);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl);
                        b.i32Xor();
                    },
                    2 => { // 4 bytes: c = acc ^ val32; T3[b0] ^ T2[b1] ^ T1[b2] ^ T0[b3]
                        ctx.getW(rn);
                        ctx.getW(rm);
                        b.i32Xor();
                        b.localTee(EmitCtx.l_t32_0);
                        b.i32Const(2);
                        b.i32Shl();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 3072);
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(6);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 2048);
                        b.i32Xor();
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(14);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 1024);
                        b.i32Xor();
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(22);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl);
                        b.i32Xor();
                    },
                    3 => { // 8 bytes: single-stage slicing-by-8 (8 parallel independent loads!)
                        ctx.getX(rm);
                        b.localTee(EmitCtx.l_t64_0);
                        b.i32WrapI64();
                        ctx.getW(rn);
                        b.i32Xor();
                        b.localSet(EmitCtx.l_t32_0);
                        b.localGet(EmitCtx.l_t64_0);
                        b.i64Const(32);
                        b.i64ShrU();
                        b.i32WrapI64();
                        b.localSet(EmitCtx.l_t32_1);

                        // Low 4 bytes (T7..T4)
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(2);
                        b.i32Shl();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 7168);
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(6);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 6144);
                        b.i32Xor();
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(14);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 5120);
                        b.i32Xor();
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(22);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 4096);
                        b.i32Xor();
                        // High 4 bytes (T3..T0) — completely independent of low 4!
                        b.localGet(EmitCtx.l_t32_1);
                        b.i32Const(2);
                        b.i32Shl();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 3072);
                        b.localGet(EmitCtx.l_t32_1);
                        b.i32Const(6);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 2048);
                        b.i32Xor();
                        b.localGet(EmitCtx.l_t32_1);
                        b.i32Const(14);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl + 1024);
                        b.i32Xor();
                        b.localGet(EmitCtx.l_t32_1);
                        b.i32Const(22);
                        b.i32ShrU();
                        b.i32Const(0x3fc);
                        b.i32And();
                        b.i32Load(2, tbl);
                        b.i32Xor();
                        b.i32Xor();
                    },
                }
                b.i64ExtendI32U();
                ctx.setX(rd);
                return true;
            },
            else => return false,
        }
    }

    // ---- Data Processing (1 source): RBIT / REV16 / REV32 / REV / CLZ / CLS -
    if ((insn & 0x7fe0_0000) == 0x5ac0_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opcode2 = (insn >> 16) & 0x1f;
        const opcode: u6 = @truncate((insn >> 10) & 0x3f);
        if (opcode2 != 0) return false;
        const valid_1src = switch (opcode) {
            0, 1, 2, 4, 5 => true,
            3 => is64,
            else => false,
        };
        if (!valid_1src) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;

        switch (opcode) {
            0 => { // RBIT
                if (is64) {
                    ctx.getX(rn);
                    b.localSet(EmitCtx.l_t64_0);
                    // Swap odd/even bits, pairs, nibbles, bytes, 16-bit, 32-bit
                    inline for (.{
                        .{ @as(u64, 0x5555_5555_5555_5555), @as(i64, 1) },
                        .{ @as(u64, 0x3333_3333_3333_3333), @as(i64, 2) },
                        .{ @as(u64, 0x0f0f_0f0f_0f0f_0f0f), @as(i64, 4) },
                        .{ @as(u64, 0x00ff_00ff_00ff_00ff), @as(i64, 8) },
                        .{ @as(u64, 0x0000_ffff_0000_ffff), @as(i64, 16) },
                    }) |step| {
                        b.localGet(EmitCtx.l_t64_0);
                        b.i64Const(step[1]);
                        b.i64ShrU();
                        b.u64Const(step[0]);
                        b.i64And();
                        b.localGet(EmitCtx.l_t64_0);
                        b.u64Const(step[0]);
                        b.i64And();
                        b.i64Const(step[1]);
                        b.i64Shl();
                        b.i64Or();
                        b.localSet(EmitCtx.l_t64_0);
                    }
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(32);
                    b.i64Rotr();
                    ctx.setX(rd);
                } else {
                    ctx.getW(rn);
                    b.localSet(EmitCtx.l_t32_0);
                    inline for (.{
                        .{ @as(u32, 0x5555_5555), @as(i32, 1) },
                        .{ @as(u32, 0x3333_3333), @as(i32, 2) },
                        .{ @as(u32, 0x0f0f_0f0f), @as(i32, 4) },
                        .{ @as(u32, 0x00ff_00ff), @as(i32, 8) },
                    }) |step| {
                        b.localGet(EmitCtx.l_t32_0);
                        b.i32Const(step[1]);
                        b.i32ShrU();
                        b.u32Const(step[0]);
                        b.i32And();
                        b.localGet(EmitCtx.l_t32_0);
                        b.u32Const(step[0]);
                        b.i32And();
                        b.i32Const(step[1]);
                        b.i32Shl();
                        b.i32Or();
                        b.localSet(EmitCtx.l_t32_0);
                    }
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(16);
                    b.i32Rotr();
                    b.i64ExtendI32U();
                    ctx.setX(rd);
                }
                return true;
            },
            1 => { // REV16
                if (is64) {
                    ctx.getX(rn);
                    b.localSet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(8);
                    b.i64ShrU();
                    b.u64Const(0x00ff_00ff_00ff_00ff);
                    b.i64And();
                    b.localGet(EmitCtx.l_t64_0);
                    b.u64Const(0x00ff_00ff_00ff_00ff);
                    b.i64And();
                    b.i64Const(8);
                    b.i64Shl();
                    b.i64Or();
                } else {
                    ctx.getW(rn);
                    b.localSet(EmitCtx.l_t32_0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(8);
                    b.i32ShrU();
                    b.u32Const(0x00ff_00ff);
                    b.i32And();
                    b.localGet(EmitCtx.l_t32_0);
                    b.u32Const(0x00ff_00ff);
                    b.i32And();
                    b.i32Const(8);
                    b.i32Shl();
                    b.i32Or();
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
                return true;
            },
            2 => { // REV (32-bit) / REV32 (64-bit)
                if (is64) {
                    // Swap bytes within each 32-bit half
                    ctx.getX(rn);
                    b.localSet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(8);
                    b.i64ShrU();
                    b.u64Const(0x00ff_00ff_00ff_00ff);
                    b.i64And();
                    b.localGet(EmitCtx.l_t64_0);
                    b.u64Const(0x00ff_00ff_00ff_00ff);
                    b.i64And();
                    b.i64Const(8);
                    b.i64Shl();
                    b.i64Or();
                    b.localSet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(16);
                    b.i64ShrU();
                    b.u64Const(0x0000_ffff_0000_ffff);
                    b.i64And();
                    b.localGet(EmitCtx.l_t64_0);
                    b.u64Const(0x0000_ffff_0000_ffff);
                    b.i64And();
                    b.i64Const(16);
                    b.i64Shl();
                    b.i64Or();
                } else {
                    ctx.getW(rn);
                    b.localSet(EmitCtx.l_t32_0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(8);
                    b.i32ShrU();
                    b.u32Const(0x00ff_00ff);
                    b.i32And();
                    b.localGet(EmitCtx.l_t32_0);
                    b.u32Const(0x00ff_00ff);
                    b.i32And();
                    b.i32Const(8);
                    b.i32Shl();
                    b.i32Or();
                    b.i32Const(16);
                    b.i32Rotr();
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
                return true;
            },
            3 => { // REV (64-bit)
                if (!is64) return false;
                ctx.getX(rn);
                b.localSet(EmitCtx.l_t64_0);
                inline for (.{
                    .{ @as(u64, 0x00ff_00ff_00ff_00ff), @as(i64, 8) },
                    .{ @as(u64, 0x0000_ffff_0000_ffff), @as(i64, 16) },
                }) |step| {
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(step[1]);
                    b.i64ShrU();
                    b.u64Const(step[0]);
                    b.i64And();
                    b.localGet(EmitCtx.l_t64_0);
                    b.u64Const(step[0]);
                    b.i64And();
                    b.i64Const(step[1]);
                    b.i64Shl();
                    b.i64Or();
                    b.localSet(EmitCtx.l_t64_0);
                }
                b.localGet(EmitCtx.l_t64_0);
                b.i64Const(32);
                b.i64Rotr();
                ctx.setX(rd);
                return true;
            },
            4 => { // CLZ
                if (is64) {
                    ctx.getX(rn);
                    b.i64Clz();
                } else {
                    ctx.getW(rn);
                    b.i32Clz();
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
                return true;
            },
            5 => { // CLS = clz((x ^ (x >>s 63)) << 1) (or clz(x ^ (x >>s 1)) - 1? Careful: x == 0 or -1 -> w-1!)
                // Exact: clz((x ^ (x >>s (w-1))) << 1) for w=64: wait if x==0 -> 0 -> clz=64, wrong!
                // Exact formula: let y = x ^ (x >>s 1); for bit (w-1), sign bit == sign bit -> bit(w-1)=0!
                // Wait: x = 0 -> y = 0 -> clz(y) = 64 -> 64-1 = 63!
                // x = -1 -> x>>s1 = -1 -> y = 0 -> clz(y) = 64 -> 64-1 = 63!
                // x = 0x8000... -> x>>s1 = 0xc000... -> y = 0x4000... -> clz(y) = 1 -> 1-1 = 0!
                // x = 0x4000... -> x>>s1 = 0x2000... -> y = 0x6000... -> clz(y) = 1 -> 1-1 = 0!
                // x = 0x3fff... -> x>>s1 = 0x1fff... -> y = 0x2000... -> clz(y) = 2 -> 2-1 = 1!
                // Exact for EVERY possible 32-bit and 64-bit integer!!
                if (is64) {
                    ctx.getX(rn);
                    b.localTee(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(1);
                    b.i64ShrS();
                    b.i64Xor();
                    b.i64Clz();
                    b.i64Const(1);
                    b.i64Sub();
                } else {
                    ctx.getW(rn);
                    b.localTee(EmitCtx.l_t32_0);
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Const(1);
                    b.i32ShrS();
                    b.i32Xor();
                    b.i32Clz();
                    b.i32Const(1);
                    b.i32Sub();
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
                return true;
            },
            else => return false,
        }
    }

    // ---- Data Processing (3 source): MADD/MSUB/SMADDL/SMSUBL/UMADDL/UMSUBL/SMULH/UMULH
    if ((insn & 0x1f00_0000) == 0x1b00_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const op54 = (insn >> 29) & 3;
        if (op54 != 0) return false;
        const op31: u3 = @truncate((insn >> 21) & 7);
        const o0: u1 = @truncate((insn >> 15) & 1);
        const valid_3src = switch (op31) {
            0 => true,
            1, 5 => is64,
            2, 6 => is64 and o0 == 0,
            else => false,
        };
        if (!valid_3src) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const ra: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;

        switch (op31) {
            0 => { // MADD / MSUB
                if (is64) {
                    if (ra == 31 and o0 == 0) {
                        ctx.getX(rn);
                        ctx.getX(rm);
                        b.i64Mul();
                    } else {
                        ctx.getX(ra);
                        ctx.getX(rn);
                        ctx.getX(rm);
                        b.i64Mul();
                        if (o0 == 1) b.i64Sub() else b.i64Add();
                    }
                } else {
                    if (ra == 31 and o0 == 0) {
                        ctx.getW(rn);
                        ctx.getW(rm);
                        b.i32Mul();
                    } else {
                        ctx.getW(ra);
                        ctx.getW(rn);
                        ctx.getW(rm);
                        b.i32Mul();
                        if (o0 == 1) b.i32Sub() else b.i32Add();
                    }
                    b.i64ExtendI32U();
                }
                ctx.setX(rd);
                return true;
            },
            1, 5 => { // SMADDL/SMSUBL (1), UMADDL/UMSUBL (5)
                if (!is64) return false;
                const is_unsigned = (op31 == 5);
                if (ra != 31 or o0 != 0) ctx.getX(ra);
                ctx.getW(rn);
                if (is_unsigned) b.i64ExtendI32U() else b.i64ExtendI32S();
                ctx.getW(rm);
                if (is_unsigned) b.i64ExtendI32U() else b.i64ExtendI32S();
                b.i64Mul();
                if (ra != 31 or o0 != 0) {
                    if (o0 == 1) b.i64Sub() else b.i64Add();
                }
                ctx.setX(rd);
                return true;
            },
            2, 6 => { // SMULH (2), UMULH (6)
                if (!is64 or o0 != 0) return false;
                const is_unsigned = (op31 == 6);
                if (ctx.has_wide_mul) {
                    ctx.getX(rn);
                    ctx.getX(rm);
                    if (is_unsigned) b.i64MulWideU() else b.i64MulWideS();
                    b.localSet(EmitCtx.l_t64_0); // hi
                    b.drop(); // lo
                    b.localGet(EmitCtx.l_t64_0);
                    ctx.setX(rd);
                    return true;
                }
                // Software 64x64->hi64 fallback:
                // a = a1*2^32 + a0, b = b1*2^32 + b0
                ctx.getX(rn);
                b.localSet(EmitCtx.l_t64_0);
                ctx.getX(rm);
                b.localSet(EmitCtx.l_t64_1);
                // l_t64_2 = lo_lo >> 32
                b.localGet(EmitCtx.l_t64_0);
                b.u64Const(0xffff_ffff);
                b.i64And();
                b.localGet(EmitCtx.l_t64_1);
                b.u64Const(0xffff_ffff);
                b.i64And();
                b.i64Mul();
                b.i64Const(32);
                b.i64ShrU();
                b.localSet(EmitCtx.l_t64_2);
                // mid1 = a1 * b0 + (lo_lo >> 32)
                b.localGet(EmitCtx.l_t64_0);
                b.i64Const(32);
                b.i64ShrU();
                b.localGet(EmitCtx.l_t64_1);
                b.u64Const(0xffff_ffff);
                b.i64And();
                b.i64Mul();
                b.localGet(EmitCtx.l_t64_2);
                b.i64Add();
                b.localSet(EmitCtx.l_t64_2); // mid1
                // mid2 = (mid1 & 0xffffffff) + a0 * b1
                b.localGet(EmitCtx.l_t64_2);
                b.u64Const(0xffff_ffff);
                b.i64And();
                b.localGet(EmitCtx.l_t64_0);
                b.u64Const(0xffff_ffff);
                b.i64And();
                b.localGet(EmitCtx.l_t64_1);
                b.i64Const(32);
                b.i64ShrU();
                b.i64Mul();
                b.i64Add();
                b.localSet(EmitCtx.l_t64_3); // mid2
                // hi = a1*b1 + (mid1 >> 32) + (mid2 >> 32)
                b.localGet(EmitCtx.l_t64_0);
                b.i64Const(32);
                b.i64ShrU();
                b.localGet(EmitCtx.l_t64_1);
                b.i64Const(32);
                b.i64ShrU();
                b.i64Mul();
                b.localGet(EmitCtx.l_t64_2);
                b.i64Const(32);
                b.i64ShrU();
                b.i64Add();
                b.localGet(EmitCtx.l_t64_3);
                b.i64Const(32);
                b.i64ShrU();
                b.i64Add();
                if (!is_unsigned) {
                    // Signed correction: if (a < 0) hi -= b; if (b < 0) hi -= a;
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64Const(63);
                    b.i64ShrS();
                    b.localGet(EmitCtx.l_t64_1);
                    b.i64And();
                    b.i64Sub();
                    b.localGet(EmitCtx.l_t64_1);
                    b.i64Const(63);
                    b.i64ShrS();
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64And();
                    b.i64Sub();
                }
                ctx.setX(rd);
                return true;
            },
            else => return false,
        }
    }

    return false;
}
