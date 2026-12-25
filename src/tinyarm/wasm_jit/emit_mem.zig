//! AArch64 load/store, pair, SIMD load/store, acquire/release, LSE atomic,
//! and cache-maintenance emitter for Wasm32 using SoftTLB + base hoisting.
const std = @import("std");
const W = @import("wasm_emit.zig");
const rt = @import("runtime.zig");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const compiler = @import("compiler.zig");
const EmitCtx = compiler.EmitCtx;

const off_tlb_r: u32 = @offsetOf(rt.WasmJit, "tlb_r");
const off_tlb_w: u32 = @offsetOf(rt.WasmJit, "tlb_w");
const off_exit_pc: u32 = @offsetOf(rt.WasmJit, "exit_pc");
const off_faulted: u32 = @offsetOf(rt.WasmJit, "faulted");
const off_temp_v128: u32 = @offsetOf(rt.WasmJit, "temp_v128");
const off_helpers: u32 = @offsetOf(rt.WasmJit, "helpers");
const off_last_ic_vpage: u32 = @offsetOf(rt.WasmJit, "last_ic_vpage");
const off_cpu_sctlr: u32 = @offsetOf(aarch64_cpu.Cpu, "sctlr_el1");
const off_cpu_excl_valid: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_valid");
const off_cpu_excl_addr: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_addr");
const off_cpu_excl_val: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_value");

// ---- Intra-block symbolic SoftTLB coalescer & Shape C region hoister --------

const SymVal = struct {
    is_const: bool = false,
    root: u16 = 0,
    off: i64 = 0,
    const_val: u64 = 0,
};

const MemOpDesc = struct {
    rn: u5,
    acc_off: i64,
    wb_off: i64,
    size: u16,
    is_write: bool,
    is_vec: bool,
    rt1: u5,
    rt2: u5,
    is_pair: bool,
};

const max_sym_off: i64 = 0x1000_0000;
const max_cluster_span: i64 = 128;
const max_cluster_span_sp: i64 = 256;
const max_cluster_span_rg: i64 = 128;
const max_clusters: usize = 16;

fn inSymRange(v: i64) bool {
    return v >= -max_sym_off and v <= max_sym_off;
}

fn decodeCoalescableMemOp(insn: u32, has_simd: bool) ?MemOpDesc {
    // 1. Unsigned-offset load/store: [Xn, #uimm * scale]
    if ((insn & 0x3b00_0000) == 0x3900_0000) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const imm12: u64 = (insn >> 10) & 0xfff;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        if (is_vec) {
            if (!has_simd) return null;
            if (size != 0 and (opc & 2) != 0) return null;
            const is_128 = (size == 0 and (opc & 2) != 0);
            const shift: u3 = if (is_128) 4 else size;
            return .{
                .rn = rn,
                .acc_off = @intCast(imm12 << shift),
                .wb_off = 0,
                .size = @as(u16, 1) << shift,
                .is_write = (opc & 1) == 0,
                .is_vec = true,
                .rt1 = rt_reg,
                .rt2 = 31,
                .is_pair = false,
            };
        }
        if ((size == 3 and opc >= 2) or (size == 2 and opc == 3)) return null;
        return .{
            .rn = rn,
            .acc_off = @intCast(imm12 << size),
            .wb_off = 0,
            .size = @as(u16, 1) << size,
            .is_write = (opc == 0),
            .is_vec = false,
            .rt1 = rt_reg,
            .rt2 = 31,
            .is_pair = false,
        };
    }
    // 2. Unscaled / pre-index / post-index load/store (exclude mode==2 LDTR/STTR)
    if ((insn & 0x3b20_0000) == 0x3800_0000) {
        const mode: u2 = @truncate((insn >> 10) & 3);
        if (mode == 2) return null;
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const simm9_raw: u64 = (insn >> 12) & 0x1ff;
        const simm9: i64 = @as(i64, @bitCast(simm9_raw << 55)) >> 55;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        if (is_vec) {
            if (!has_simd) return null;
            if (size != 0 and (opc & 2) != 0) return null;
            const is_128 = (size == 0 and (opc & 2) != 0);
            const shift: u3 = if (is_128) 4 else size;
            return .{
                .rn = rn,
                .acc_off = if (mode == 1) 0 else simm9,
                .wb_off = if (mode == 1 or mode == 3) simm9 else 0,
                .size = @as(u16, 1) << shift,
                .is_write = (opc & 1) == 0,
                .is_vec = true,
                .rt1 = rt_reg,
                .rt2 = 31,
                .is_pair = false,
            };
        }
        if ((size == 3 and opc >= 2) or (size == 2 and opc == 3)) return null;
        if ((mode == 1 or mode == 3) and rn != 31 and rt_reg == rn) return null;
        return .{
            .rn = rn,
            .acc_off = if (mode == 1) 0 else simm9,
            .wb_off = if (mode == 1 or mode == 3) simm9 else 0,
            .size = @as(u16, 1) << size,
            .is_write = (opc == 0),
            .is_vec = false,
            .rt1 = rt_reg,
            .rt2 = 31,
            .is_pair = false,
        };
    }
    // 3. Load/Store Pair (LDP / STP / LDPSW / LDNP / STNP)
    if ((insn & 0x3a00_0000) == 0x2800_0000) {
        const opc: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const mode: u3 = @truncate((insn >> 23) & 7);
        if (mode > 3) return null;
        const is_load = ((insn >> 22) & 1) != 0;
        const imm7_raw: u64 = (insn >> 15) & 0x7f;
        const imm7: i64 = @as(i64, @bitCast(imm7_raw << 57)) >> 57;
        const rt2: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt1: u5 = @truncate(insn & 0x1f);
        if (is_vec) {
            if (!has_simd or opc == 3) return null;
            const shift: u3 = @as(u3, opc) + 2;
            const byte_off: i64 = imm7 << shift;
            return .{
                .rn = rn,
                .acc_off = if (mode == 1) 0 else byte_off,
                .wb_off = if (mode == 1 or mode == 3) byte_off else 0,
                .size = (@as(u16, 1) << shift) * 2,
                .is_write = !is_load,
                .is_vec = true,
                .rt1 = rt1,
                .rt2 = rt2,
                .is_pair = true,
            };
        }
        if (opc == 3 or (opc == 1 and (!is_load or mode == 0))) return null;
        if (is_load and rt1 == rt2) return null;
        if ((mode == 1 or mode == 3) and rn != 31 and (rt1 == rn or rt2 == rn)) return null;
        const shift: u3 = if (opc == 2) 3 else 2;
        const byte_off: i64 = imm7 << shift;
        return .{
            .rn = rn,
            .acc_off = if (mode == 1) 0 else byte_off,
            .wb_off = if (mode == 1 or mode == 3) byte_off else 0,
            .size = (@as(u16, 1) << shift) * 2,
            .is_write = !is_load,
            .is_vec = false,
            .rt1 = rt1,
            .rt2 = rt2,
            .is_pair = true,
        };
    }
    return null;
}

fn stepSymNonMem(syms: *[32]SymVal, next_root: *u16, pc: u64, insn: u32) void {
    const r0: u5 = @truncate(insn & 0x1f);
    const r5: u5 = @truncate((insn >> 5) & 0x1f);
    const r16: u5 = @truncate((insn >> 16) & 0x1f);
    const op0 = (insn >> 25) & 0xf;

    // ADR / ADRP: exact constant page/address tracking!
    if ((insn & 0x1f00_0000) == 0x1000_0000) {
        if (r0 != 31) {
            const immlo: u64 = (insn >> 29) & 3;
            const immhi: u64 = (insn >> 5) & 0x7_ffff;
            const imm21_u: u64 = (immhi << 2) | immlo;
            const imm21_s: i64 = @as(i64, @bitCast(imm21_u << 43)) >> 43;
            const val: u64 = if ((insn & 0x8000_0000) != 0)
                (pc & ~@as(u64, 0xfff)) +% @as(u64, @bitCast(imm21_s << 12))
            else
                pc +% @as(u64, @bitCast(imm21_s));
            syms[r0] = .{ .is_const = true, .const_val = val };
        }
        return;
    }
    // 64-bit ADD/SUB Xd, Xn, #imm12 (S=0): exact symbolic & constant propagation!
    if ((insn & 0xbf80_0000) == 0x9100_0000) {
        const sh = (insn >> 22) & 3;
        if (sh <= 1) {
            const is_sub = (insn & 0x4000_0000) != 0;
            const imm12: i64 = @intCast((insn >> 10) & 0xfff);
            const delta: i64 = if (sh == 1) (imm12 << 12) else imm12;
            const signed_d = if (is_sub) -delta else delta;
            const src = syms[r5];
            if (src.is_const) {
                syms[r0] = .{ .is_const = true, .const_val = src.const_val +% @as(u64, @bitCast(signed_d)) };
            } else if (inSymRange(src.off + signed_d)) {
                syms[r0] = .{ .root = src.root, .off = src.off + signed_d };
            } else {
                syms[r0] = .{ .root = next_root.*, .off = 0 };
                next_root.* +%= 1;
            }
            return;
        }
    }
    // 64-bit MOV Xd, Xm (ORR Xd, XZR, Xm, lsl #0): exact symbolic/constant copy!
    if ((insn & 0xffe0_ffe0) == 0xaa00_03e0) {
        if (r0 != 31) {
            if (r16 != 31) {
                syms[r0] = syms[r16];
            } else {
                syms[r0] = .{ .root = next_root.*, .off = 0 };
                next_root.* +%= 1;
            }
        }
        return;
    }
    // Pure FP/SIMD data-processing ops (non-GPR-writing) leave all GPR syms untouched!
    if ((op0 & 0x7) == 0x7) {
        const may_touch_gpr =
            ((insn & 0x5f20_fc00) == 0x1e20_0000) or
            ((insn & 0x7f20_0000) == 0x1e00_0000) or
            ((insn & 0x9f20_8400) == 0x0e00_0400);
        if (may_touch_gpr and r0 != 31) {
            syms[r0] = .{ .root = next_root.*, .off = 0 };
            next_root.* +%= 1;
        }
        return;
    }
    // Conservative GPR invalidation for all other ALU/load-store/atomic instructions.
    const is_ls = (op0 & 0x5) == 0x4;
    if (is_ls) {
        if (r0 != 31) {
            syms[r0] = .{ .root = next_root.*, .off = 0 };
            next_root.* +%= 1;
        }
        if ((insn & 0x3b20_0c00) != 0x3820_0800 and (insn & 0x3b00_0000) != 0x1800_0000) {
            syms[r5] = .{ .root = next_root.*, .off = 0 };
            next_root.* +%= 1;
            const r10: u5 = @truncate((insn >> 10) & 0x1f);
            if (r10 != 31) {
                syms[r10] = .{ .root = next_root.*, .off = 0 };
                next_root.* +%= 1;
            }
            if (r16 != 31) {
                syms[r16] = .{ .root = next_root.*, .off = 0 };
                next_root.* +%= 1;
            }
        }
    } else {
        const writes_sp = ((insn & 0x3f80_0000) == 0x1100_0000) or
            ((insn & 0x3f20_0000) == 0x0b20_0000) or
            ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) != 3);
        if (r0 != 31 or writes_sp) {
            syms[r0] = .{ .root = next_root.*, .off = 0 };
            next_root.* +%= 1;
        }
    }
}

/// True iff `insn` is a plain loop-invariant memory op covered by a dominated
/// `rg_hoist` slot in `dom_rg_mask` (guaranteed non-faulting, zero TLB/SP checks).
pub fn isInsnDominatedRgHoist(ctx: *const EmitCtx, insn: u32, dom_rg_mask: u8) bool {
    if (dom_rg_mask == 0 or ctx.rg_hoist_count == 0) return false;
    const m = decodeCoalescableMemOp(insn, ctx.has_simd) orelse return false;
    if (m.wb_off != 0) return false;
    if (ctx.sa_enabled and m.rn == 31) return false;
    for (0..ctx.rg_hoist_count) |s| {
        if ((dom_rg_mask & (@as(u8, 1) << @intCast(s))) == 0) continue;
        const h = ctx.rg_hoists[s];
        if (!h.is_const and h.rn == m.rn and (h.is_write or !m.is_write) and
            m.acc_off >= h.min_off and m.acc_off + @as(i64, m.size) <= h.min_off + @as(i64, h.span))
        {
            return true;
        }
    }
    return false;
}

/// Region-wide loop-invariant SoftTLB hoisting planner for cyclic Shape C clusters!
/// Finds up to 4 loop-invariant base registers (never written anywhere in the cluster)
/// or constant `ADRP`/`ADR` pages and installs them into `ctx.rg_hoists`.
pub fn findClusterRgHoists(
    ctx: *EmitCtx,
    cl_blocks: []const usize,
    all_blocks: []const compiler.Block,
    entries: []const compiler.InsnEntry,
) u8 {
    // Reject if any block in the cluster contains an exit_step or TLB-mutating system op.
    for (cl_blocks) |gbi| {
        const blk = &all_blocks[gbi];
        if (blk.term == .exit_step) return 0;
        const body_len: usize = switch (blk.term) {
            .fallthrough => blk.insn_len,
            else => blk.insn_len - 1,
        };
        for (entries[blk.insn_start .. blk.insn_start + body_len]) |e| {
            if (e.kind != .normal) continue;
            const insn = e.word;
            if ((insn & 0xffc0_0000) == 0xd500_0000) {
                if ((insn & 0xffff_f01f) == 0xd503_201f and insn != 0xd503_207f and (ctx.smp_active or insn != 0xd503_205f)) continue;
                if ((insn & 0xffff_f0ff) == 0xd503_30bf) continue; // DMB
                if ((insn & 0xfff0_0000) == 0xd530_0000) continue; // MRS
                if (isNonMmuMsr(insn, ctx.el)) continue;
                return 0;
            }
        }
    }

    const Cand = struct {
        valid: bool = false,
        is_const: bool = false,
        is_write: bool = false,
        rn: u5 = 0,
        min_off: i64 = 0, // or const_page << 12 when is_const
        max_end: i64 = 0,
        hits: u16 = 0,
    };
    var cands: [16]Cand = @splat(.{});
    var n_cand: usize = 0;

    for (cl_blocks, 0..) |gbi, cl_pos| {
        const blk = &all_blocks[gbi];
        const body_len: usize = switch (blk.term) {
            .fallthrough => blk.insn_len,
            else => blk.insn_len - 1,
        };
        const body = entries[blk.insn_start .. blk.insn_start + body_len];
        var syms: [32]SymVal = undefined;
        for (0..32) |r| syms[r] = .{ .root = @intCast(r), .off = 0 };
        var next_root: u16 = 32;

        var i: usize = 0;
        while (i < body.len) {
            const e = body[i];
            if (e.kind == .skip_if) {
                // Only clobber registers actually written by the 1..6 instructions inside `skip_if`,
                // preserving SP & unmodified struct base pointers across short `if`-skips!
                const skip_end = @min(i + 1 + e.extra, body.len);
                for (body[i + 1 .. skip_end]) |se| {
                    if (decodeCoalescableMemOp(se.word, ctx.has_simd)) |sm| {
                        if (sm.wb_off != 0) {
                            syms[sm.rn] = .{ .root = next_root, .off = 0 };
                            next_root +%= 1;
                        }
                        if (!sm.is_write and !sm.is_vec) {
                            if (sm.rt1 != 31) {
                                syms[sm.rt1] = .{ .root = next_root, .off = 0 };
                                next_root +%= 1;
                            }
                            if (sm.is_pair and sm.rt2 != 31) {
                                syms[sm.rt2] = .{ .root = next_root, .off = 0 };
                                next_root +%= 1;
                            }
                        }
                    } else {
                        var tmp_syms = syms;
                        stepSymNonMem(&tmp_syms, &next_root, se.pc, se.word);
                        for (0..32) |r| {
                            if (tmp_syms[r].root != syms[r].root or tmp_syms[r].off != syms[r].off or
                                tmp_syms[r].is_const != syms[r].is_const or tmp_syms[r].const_val != syms[r].const_val)
                            {
                                syms[r] = .{ .root = next_root, .off = 0 };
                                next_root +%= 1;
                            }
                        }
                    }
                }
                i += 1 + e.extra;
                continue;
            }
            if (e.kind == .set_lr) {
                syms[30] = .{ .root = next_root, .off = 0 };
                next_root +%= 1;
                i += 1;
                continue;
            }
            const insn = e.word;
            if (decodeCoalescableMemOp(insn, ctx.has_simd)) |m| {
                const sv = syms[m.rn];
                if (sv.is_const) {
                    const addr = sv.const_val +% @as(u64, @bitCast(m.acc_off));
                    if ((addr & 0xfff) + m.size <= 4096) {
                        const page_addr: i64 = @bitCast(addr & ~@as(u64, 0xfff));
                        var matched = false;
                        for (0..n_cand) |ci| {
                            const c = &cands[ci];
                            if (c.is_const and c.min_off == page_addr and (c.is_write or !m.is_write or cl_pos == 0)) {
                                if (m.is_write) c.is_write = true;
                                c.hits +|= 1;
                                matched = true;
                                break;
                            }
                        }
                        if (!matched and n_cand < cands.len) {
                            cands[n_cand] = .{
                                .valid = true,
                                .is_const = true,
                                .is_write = m.is_write,
                                .min_off = page_addr,
                                .max_end = page_addr + 1,
                                .hits = 1,
                            };
                            n_cand += 1;
                        }
                    }
                } else if (sv.root < 32 and ((ctx.x_write_mask >> @intCast(sv.root)) & 1) == 0 and inSymRange(sv.off) and inSymRange(m.acc_off)) {
                    const eff = sv.off + m.acc_off;
                    if (inSymRange(eff)) {
                        const rn_root: u5 = @intCast(sv.root);
                        var matched = false;
                        for (0..n_cand) |ci| {
                            const c = &cands[ci];
                            // Unify reads into an existing write hoist (in ARMv8 every writable page is readable!),
                            // and allow B0 writes to promote a B0 read candidate of the same base.
                            if (!c.is_const and c.rn == rn_root and (c.is_write or !m.is_write or cl_pos == 0)) {
                                const lo = @min(c.min_off, eff);
                                const hi = @max(c.max_end, eff + @as(i64, m.size));
                                if (hi - lo <= max_cluster_span_rg) {
                                    c.min_off = lo;
                                    c.max_end = hi;
                                    if (m.is_write) c.is_write = true;
                                    c.hits +|= 1;
                                    matched = true;
                                    break;
                                }
                            }
                        }
                        if (!matched and n_cand < cands.len) {
                            cands[n_cand] = .{
                                .valid = true,
                                .is_const = false,
                                .is_write = m.is_write,
                                .rn = rn_root,
                                .min_off = eff,
                                .max_end = eff + @as(i64, m.size),
                                .hits = 1,
                            };
                            n_cand += 1;
                        }
                    }
                }
                if (m.wb_off != 0) {
                    if (syms[m.rn].is_const) {
                        syms[m.rn].const_val +%= @as(u64, @bitCast(m.wb_off));
                    } else if (inSymRange(syms[m.rn].off + m.wb_off)) {
                        syms[m.rn].off += m.wb_off;
                    } else {
                        syms[m.rn] = .{ .root = next_root, .off = 0 };
                        next_root +%= 1;
                    }
                }
                if (!m.is_write and !m.is_vec) {
                    if (m.rt1 != 31) {
                        syms[m.rt1] = .{ .root = next_root, .off = 0 };
                        next_root +%= 1;
                    }
                    if (m.is_pair and m.rt2 != 31) {
                        syms[m.rt2] = .{ .root = next_root, .off = 0 };
                        next_root +%= 1;
                    }
                }
                i += 1;
                continue;
            }
            if ((insn & 0xffc0_0000) == 0xd500_0000) {
                if ((insn & 0xfff0_0000) == 0xd530_0000) { // MRS
                    const rd: u5 = @truncate(insn & 0x1f);
                    if (rd != 31) {
                        syms[rd] = .{ .root = next_root, .off = 0 };
                        next_root +%= 1;
                    }
                }
                i += 1;
                continue;
            }
            stepSymNonMem(&syms, &next_root, e.pc, insn);
            i += 1;
        }
    }

    var picked: u8 = 0;
    while (picked < compiler.max_hoists) {
        var best: ?usize = null;
        for (0..n_cand) |ci| {
            if (!cands[ci].valid) continue;
            if (best == null or cands[ci].hits > cands[best.?].hits) best = ci;
        }
        const bi = best orelse break;
        const c = cands[bi];
        cands[bi].valid = false;
        ctx.rg_hoists[picked] = .{
            .is_const = c.is_const,
            .is_write = c.is_write,
            .rn = c.rn,
            .min_off = c.min_off,
            .span = if (c.is_const) 1 else @intCast(c.max_end - c.min_off),
        };
        picked += 1;
    }
    return picked;
}

inline fn isNonMmuMsr(insn: u32, el: u2) bool {
    const m = insn & 0xffff_ffe0;
    if (m == 0xd51b_d040 or m == 0xd51b_d060 or m == 0xd51b_4200 or m == 0xd51b_4220 or m == 0xd51b_4400 or m == 0xd51b_4420) return true; // TPIDR_EL0, TPIDRRO_EL0, NZCV, DAIF, FPCR, FPSR
    if ((insn & 0xffff_f0ff) == 0xd503_40df or (insn & 0xffff_f0ff) == 0xd503_40ff) return true; // DAIFSet, DAIFClr
    if (el >= 1 and (m == 0xd518_4000 or m == 0xd518_4020 or m == 0xd518_4100 or m == 0xd518_5200 or m == 0xd518_6000 or m == 0xd518_d080 or m == 0xd510_0240)) return true; // SPSR_EL1, ELR_EL1, SP_EL0, ESR_EL1, FAR_EL1, TPIDR_EL1, MDSCR_EL1
    return false;
}

pub const PlanBlockResult = struct {
    active: bool = false,
    rg_uncond: u8 = 0,
};

const RegOffMemDesc = struct {
    rn: u5,
    rm: u5,
    option: u3,
    shift: u3,
    size: u16,
    is_write: bool,
    rt: u5,
};

fn decodeRegOffMemOp(insn: u32) ?RegOffMemDesc {
    if ((insn & 0x3b20_0c00) != 0x3820_0800) return null;
    const is_vec = ((insn >> 26) & 1) != 0;
    if (is_vec) return null;
    const size: u2 = @truncate((insn >> 30) & 3);
    const opc: u2 = @truncate((insn >> 22) & 3);
    const option: u3 = @truncate((insn >> 13) & 7);
    if (option != 2 and option != 3 and option != 6 and option != 7) return null;
    if ((size == 3 and opc >= 2) or (size == 2 and opc == 3)) return null;
    const s_bit = ((insn >> 12) & 1) != 0;
    const rm: u5 = @truncate((insn >> 16) & 0x1f);
    const rn: u5 = @truncate((insn >> 5) & 0x1f);
    const rt_reg: u5 = @truncate(insn & 0x1f);
    if (rm == 31) return null;
    return .{
        .rn = rn,
        .rm = rm,
        .option = option,
        .shift = if (s_bit) @as(u3, size) else 0,
        .size = @as(u16, 1) << size,
        .is_write = (opc == 0),
        .rt = rt_reg,
    };
}

/// Analyze a basic block's instructions for Shape C region-hoisted loop bases
/// (`l_rg_ptr0..3`) and intra-block symbolic/constant/reg-offset SoftTLB coalescing (`l_hoist_ptr0..3`).
pub fn planBlockMem(ctx: *EmitCtx, body: []const compiler.InsnEntry, dom_rg_mask: u8) PlanBlockResult {
    const n = @min(body.len, compiler.max_block_insns);
    if (n == 0 or (n < 2 and ctx.rg_hoist_count == 0)) return .{};

    const Node = struct {
        eligible: bool = false,
        is_write: bool = false,
        is_const: bool = false,
        is_reg: bool = false,
        epoch: u8 = 0,
        seg: u8 = 0,
        rn: u5 = 0,
        root: u16 = 0,
        rm_root: u16 = 0,
        reg_meta: u8 = 0,
        sym_off: i64 = 0,
        eff_off: i64 = 0,
        const_addr: u64 = 0,
        size: u16 = 0,
        cluster: u8 = 0xff,
    };
    const Cluster = struct {
        epoch: u8 = 0,
        seg: u8 = 0,
        is_write: bool = false,
        is_const: bool = false,
        is_reg: bool = false,
        root: u16 = 0,
        rm_root: u16 = 0,
        reg_meta: u8 = 0,
        const_page: u64 = 0,
        min_off: i64 = 0,
        max_end: i64 = 0,
        first_k: u8 = 0,
        last_k: u8 = 0,
        count: u8 = 0,
        slot: u8 = 0xff,
    };

    for (0..n) |k| ctx.mem_plan[k] = .{};

    var syms: [32]SymVal = undefined;
    for (0..32) |r| syms[r] = .{ .root = @intCast(r), .off = 0 };
    var next_root: u16 = 32;
    var epoch: u8 = 0;
    var seg: u8 = 0;

    var nodes: [compiler.max_block_insns]Node = @splat(.{});
    var mem_count: usize = 0;
    var rg_seen: u8 = dom_rg_mask;
    var rg_uncond: u8 = dom_rg_mask;
    var any_rg = false;

    var i: usize = 0;
    while (i < n) {
        const e = body[i];
        if (e.kind == .skip_if) {
            seg +|= 1;
            const skip_end = @min(i + 1 + e.extra, n);
            for (body[i + 1 .. skip_end]) |se| {
                if (decodeCoalescableMemOp(se.word, ctx.has_simd)) |sm| {
                    if (sm.wb_off != 0) {
                        syms[sm.rn] = .{ .root = next_root, .off = 0 };
                        next_root +%= 1;
                    }
                    if (!sm.is_write and !sm.is_vec) {
                        if (sm.rt1 != 31) {
                            syms[sm.rt1] = .{ .root = next_root, .off = 0 };
                            next_root +%= 1;
                        }
                        if (sm.is_pair and sm.rt2 != 31) {
                            syms[sm.rt2] = .{ .root = next_root, .off = 0 };
                            next_root +%= 1;
                        }
                    }
                } else {
                    var tmp_syms = syms;
                    stepSymNonMem(&tmp_syms, &next_root, se.pc, se.word);
                    for (0..32) |r| {
                        if (tmp_syms[r].root != syms[r].root or tmp_syms[r].off != syms[r].off or
                            tmp_syms[r].is_const != syms[r].is_const or tmp_syms[r].const_val != syms[r].const_val)
                        {
                            syms[r] = .{ .root = next_root, .off = 0 };
                            next_root +%= 1;
                        }
                    }
                }
            }
            i += 1 + e.extra;
            continue;
        }
        if (e.kind == .set_lr) {
            syms[30] = .{ .root = next_root, .off = 0 };
            next_root +%= 1;
            i += 1;
            continue;
        }

        const insn = e.word;
        if (decodeCoalescableMemOp(insn, ctx.has_simd)) |m| {
            const sv = syms[m.rn];
            var claimed_rg = false;
            // 1. Check Shape C region-hoisted loop bases first (skip flagged no-coal / straddle PCs)!
            if (ctx.rg_hoist_count > 0 and !ctx.isNoCoalPc(e.pc) and !ctx.isStraddlePc(e.pc) and !ctx.isTlbFillPc(e.pc)) {
                if (sv.is_const) {
                    const addr = sv.const_val +% @as(u64, @bitCast(m.acc_off));
                    if ((addr & 0xfff) + m.size <= 4096) {
                        const page_i64: i64 = @bitCast(addr & ~@as(u64, 0xfff));
                        for (0..ctx.rg_hoist_count) |s| {
                            const h = ctx.rg_hoists[s];
                            if (h.is_const and h.min_off == page_i64 and (h.is_write or !m.is_write)) {
                                const sbit = @as(u8, 1) << @intCast(s);
                                const is_first = (rg_seen & sbit) == 0;
                                rg_seen |= sbit;
                                rg_uncond |= sbit;
                                ctx.mem_plan[i] = .{
                                    .mode = if (is_first) .rg_hoist_head else .rg_hoist_use,
                                    .slot = @intCast(s),
                                    .delta = @intCast(addr & 0xfff),
                                };
                                any_rg = true;
                                claimed_rg = true;
                                break;
                            }
                        }
                    }
                } else if (sv.root < 32 and inSymRange(sv.off) and inSymRange(m.acc_off)) {
                    const eff = sv.off + m.acc_off;
                    if (inSymRange(eff)) {
                        for (0..ctx.rg_hoist_count) |s| {
                            const h = ctx.rg_hoists[s];
                            if (!h.is_const and h.rn == sv.root and (h.is_write or !m.is_write) and
                                eff >= h.min_off and eff + @as(i64, m.size) <= h.min_off + @as(i64, h.span))
                            {
                                const sbit = @as(u8, 1) << @intCast(s);
                                const is_first = (rg_seen & sbit) == 0;
                                rg_seen |= sbit;
                                rg_uncond |= sbit;
                                ctx.mem_plan[i] = .{
                                    .mode = if (is_first) .rg_hoist_head else .rg_hoist_use,
                                    .slot = @intCast(s),
                                    .delta = @intCast(eff - h.min_off),
                                };
                                any_rg = true;
                                claimed_rg = true;
                                break;
                            }
                        }
                    }
                }
            }
            // 2. Otherwise record for intra-block coalescing (symbolic or const page)!
            // Exclude individual PCs flagged in `ctx.no_coal_pcs` / `ctx.straddle_pcs` so only
            // peeled/straddling PCs opt out of coalescing while all other accesses stay coalesced!
            if (!claimed_rg and ctx.allow_coalesce and !ctx.isNoCoalPc(e.pc) and !ctx.isStraddlePc(e.pc)) {
                if (sv.is_const) {
                    const addr = sv.const_val +% @as(u64, @bitCast(m.acc_off));
                    if ((addr & 0xfff) + m.size <= 4096) {
                        nodes[i] = .{
                            .eligible = true,
                            .is_write = m.is_write,
                            .is_const = true,
                            .epoch = epoch,
                            .seg = seg,
                            .rn = m.rn,
                            .const_addr = addr,
                            .size = m.size,
                        };
                        mem_count += 1;
                    }
                } else if (inSymRange(sv.off) and inSymRange(m.acc_off)) {
                    const eff = sv.off + m.acc_off;
                    if (inSymRange(eff)) {
                        nodes[i] = .{
                            .eligible = true,
                            .is_write = m.is_write,
                            .is_const = false,
                            .epoch = epoch,
                            .seg = seg,
                            .rn = m.rn,
                            .root = sv.root,
                            .sym_off = sv.off,
                            .eff_off = eff,
                            .size = m.size,
                        };
                        mem_count += 1;
                    }
                }
            }
            if (m.wb_off != 0) {
                if (syms[m.rn].is_const) {
                    syms[m.rn].const_val +%= @as(u64, @bitCast(m.wb_off));
                } else if (inSymRange(syms[m.rn].off + m.wb_off)) {
                    syms[m.rn].off += m.wb_off;
                } else {
                    syms[m.rn] = .{ .root = next_root, .off = 0 };
                    next_root +%= 1;
                }
            }
            if (!m.is_write and !m.is_vec) {
                if (m.rt1 != 31) {
                    syms[m.rt1] = .{ .root = next_root, .off = 0 };
                    next_root +%= 1;
                }
                if (m.is_pair and m.rt2 != 31) {
                    syms[m.rt2] = .{ .root = next_root, .off = 0 };
                    next_root +%= 1;
                }
            }
            i += 1;
            continue;
        }

        // Same-address GPR reg-offset load/store coalescing (e.g. `ldrh [x6, x1]` + `strh [x6, x1]`!)
        if (ctx.allow_coalesce and !ctx.isNoCoalPc(e.pc) and !ctx.isStraddlePc(e.pc) and !ctx.isTlbFillPc(e.pc)) {
            if (decodeRegOffMemOp(insn)) |rmo| {
                const sv_n = syms[rmo.rn];
                const sv_m = syms[rmo.rm];
                if (!sv_n.is_const and !sv_m.is_const and sv_n.off == 0 and sv_m.off == 0) {
                    nodes[i] = .{
                        .eligible = true,
                        .is_write = rmo.is_write,
                        .is_reg = true,
                        .epoch = epoch,
                        .seg = seg,
                        .rn = rmo.rn,
                        .root = sv_n.root,
                        .rm_root = sv_m.root,
                        .reg_meta = (@as(u8, rmo.option) << 3) | rmo.shift,
                        .size = rmo.size,
                    };
                    mem_count += 1;
                }
                if (!rmo.is_write and rmo.rt != 31) {
                    syms[rmo.rt] = .{ .root = next_root, .off = 0 };
                    next_root +%= 1;
                }
                i += 1;
                continue;
            }
        }

        // System instructions: HINT / DMB / MRS keep epoch; anything else bumps epoch & resets syms.
        if ((insn & 0xffc0_0000) == 0xd500_0000) {
            if ((insn & 0xffff_f01f) == 0xd503_201f and insn != 0xd503_207f and (ctx.smp_active or insn != 0xd503_205f)) {
                i += 1;
                continue;
            }
            if ((insn & 0xffff_f0ff) == 0xd503_30bf) { // DMB
                i += 1;
                continue;
            }
            if ((insn & 0xfff0_0000) == 0xd530_0000) { // MRS
                const rd: u5 = @truncate(insn & 0x1f);
                if (rd != 31) {
                    syms[rd] = .{ .root = next_root, .off = 0 };
                    next_root +%= 1;
                }
                i += 1;
                continue;
            }
            if (isNonMmuMsr(insn, ctx.el)) {
                i += 1;
                continue;
            }
            epoch +|= 1;
            for (0..32) |r| {
                syms[r] = .{ .root = next_root, .off = 0 };
                next_root +%= 1;
            }
            i += 1;
            continue;
        }

        stepSymNonMem(&syms, &next_root, e.pc, insn);
        i += 1;
    }

    if (mem_count < 2) return .{ .active = any_rg, .rg_uncond = rg_uncond };

    // Form intra-block clusters greedily: allow same-RW or W->R sharing (unified SoftTLB: W => R!),
    // plus exact same-address reg-offset R->W promotion (`ldrh [x6, x1]` + `strh [x6, x1]`)!
    var clusters: [max_clusters]Cluster = @splat(.{});
    var n_cl: usize = 0;

    for (0..n) |k| {
        const nd = &nodes[k];
        if (!nd.eligible) continue;
        var matched: ?usize = null;
        for (0..n_cl) |ci| {
            const c = &clusters[ci];
            if (c.epoch != nd.epoch or c.is_const != nd.is_const or c.is_reg != nd.is_reg) continue;
            const need_rw_upgrade = (!c.is_write and nd.is_write);
            if (nd.is_reg) {
                if (c.seg != nd.seg) continue;
                if (c.root != nd.root or c.rm_root != nd.rm_root or c.reg_meta != nd.reg_meta) continue;
                if (nd.is_write) c.is_write = true;
                c.max_end = @max(c.max_end, @as(i64, nd.size));
                c.last_k = @intCast(k);
                c.count += 1;
                matched = ci;
                break;
            }
            if (need_rw_upgrade and nd.seg != c.seg) continue;
            if (nd.is_const) {
                if ((nd.const_addr >> 12) != c.const_page) continue;
                if (need_rw_upgrade) c.is_write = true;
                c.last_k = @intCast(k);
                c.count += 1;
                matched = ci;
                break;
            }
            if (c.root != nd.root) continue;
            // Allow same-segment R->W upgrade (unconditional write on same base!) and SP R->W upgrade;
            // across conditional `skip_if` segments (`nd.seg != c.seg`), ONLY reuse an already-covered
            // range (`inside`) without widening the page-straddle window or upgrading R->W!
            const lo = @min(c.min_off, nd.eff_off);
            const hi = @max(c.max_end, nd.eff_off + @as(i64, nd.size));
            const span = hi - lo;
            const span_limit: i64 = if (nd.rn == 31) max_cluster_span_sp else max_cluster_span;
            if (nd.seg == c.seg) {
                if (span > span_limit) continue;
            } else {
                const inside = (nd.eff_off >= c.min_off and nd.eff_off + @as(i64, nd.size) <= c.max_end);
                if (!inside) continue;
            }
            if (need_rw_upgrade) c.is_write = true;
            c.min_off = lo;
            c.max_end = hi;
            c.last_k = @intCast(k);
            c.count += 1;
            matched = ci;
            break;
        }
        if (matched) |ci| {
            nd.cluster = @intCast(ci);
        } else if (n_cl < max_clusters) {
            const ci = n_cl;
            n_cl += 1;
            clusters[ci] = .{
                .epoch = nd.epoch,
                .seg = nd.seg,
                .is_write = nd.is_write,
                .is_const = nd.is_const,
                .is_reg = nd.is_reg,
                .root = nd.root,
                .rm_root = nd.rm_root,
                .reg_meta = nd.reg_meta,
                .const_page = nd.const_addr >> 12,
                .min_off = nd.eff_off,
                .max_end = if (nd.is_reg) @as(i64, nd.size) else (nd.eff_off + @as(i64, nd.size)),
                .first_k = @intCast(k),
                .last_k = @intCast(k),
                .count = 1,
            };
            nd.cluster = @intCast(ci);
        }
    }

    // Linear-scan allocate up to 4 intra-block cache locals (`l_hoist_ptr0..3`).
    var slot_until: [compiler.max_hoists]i16 = @splat(-1);
    var any_assigned = false;
    for (0..n_cl) |ci| {
        const c = &clusters[ci];
        if (c.count < 2) continue;
        for (0..compiler.max_hoists) |s| {
            if (slot_until[s] < @as(i16, c.first_k)) {
                c.slot = @intCast(s);
                slot_until[s] = @intCast(c.last_k);
                any_assigned = true;
                break;
            }
        }
    }
    if (!any_assigned) return .{ .active = any_rg, .rg_uncond = rg_uncond };

    for (0..n) |k| {
        const nd = &nodes[k];
        if (nd.cluster == 0xff) continue;
        const c = &clusters[nd.cluster];
        if (c.slot == 0xff) continue;
        if (c.is_reg) {
            ctx.mem_plan[k] = .{
                .mode = if (k == c.first_k) .reg_head else .use,
                .slot = @intCast(c.slot),
                .is_write = c.is_write,
                .head_span = @intCast(c.max_end),
                .delta = 0,
            };
        } else {
            ctx.mem_plan[k] = .{
                .mode = if (k == c.first_k) .head else .use,
                .slot = @intCast(c.slot),
                .is_write = c.is_write,
                .is_const = c.is_const,
                .head_rn = nd.rn,
                .head_off = if (c.is_const) @bitCast(c.const_page << 12) else (c.min_off - nd.sym_off),
                .head_span = if (c.is_const) 1 else @intCast(c.max_end - c.min_off),
                .delta = if (c.is_const) @intCast(nd.const_addr & 0xfff) else @intCast(nd.eff_off - c.min_off),
            };
        }
    }
    return .{ .active = true, .rg_uncond = rg_uncond };
}

const CachedPtr = struct {
    ptr_loc: u32,
    off: u32,
};

/// Resolve an intra-block coalesced or Shape C region-hoisted host pointer!
fn resolveCoalescedPtr(ctx: *EmitCtx, pc: u64) ?CachedPtr {
    if (!ctx.mem_plan_active or ctx.cur_blk_idx >= compiler.max_block_insns) return null;
    const p = ctx.mem_plan[ctx.cur_blk_idx];
    switch (p.mode) {
        .normal => return null,
        .head => {
            const b = &ctx.buf;
            if (p.is_const) {
                b.u64Const(@bitCast(p.head_off));
            } else {
                ctx.getXOrSp(p.head_rn);
                if (p.head_off != 0) {
                    b.i64Const(p.head_off);
                    b.i64Add();
                }
            }
            b.localSet(EmitCtx.l_va);
            const ptr_loc = EmitCtx.l_hoist_ptr0 + @as(u32, p.slot);
            if (!ctx.useInlineSlowMem(pc)) {
                emitTlbProbeMiss(ctx, p.is_write, p.head_span);
                b.ifCold(.void);
                ctx.emitTlbMissExit(pc, p.is_write, true);
                b.end();
                emitComputeHptrOnStack(ctx, p.is_write);
                b.localSet(ptr_loc);
            } else {
                emitEnsureTlbAndHptrCoal(ctx, pc, p.is_write, p.head_span, true);
                b.localGet(EmitCtx.l_hptr);
                b.localSet(ptr_loc);
            }
            return .{ .ptr_loc = ptr_loc, .off = p.delta };
        },
        .use => return .{ .ptr_loc = EmitCtx.l_hoist_ptr0 + @as(u32, p.slot), .off = p.delta },
        .rg_hoist_head => {
            const b = &ctx.buf;
            const h = ctx.rg_hoists[p.slot];
            const bit: i32 = @as(i32, 1) << p.slot;
            const ptr_loc = EmitCtx.l_rg_ptr0 + @as(u32, p.slot);
            b.localGet(EmitCtx.l_hoist_mask);
            b.i32Const(bit);
            b.i32And();
            b.i32Eqz();
            b.if_(.void);
            if (h.is_const) {
                b.u64Const(@bitCast(h.min_off));
            } else {
                ctx.getXOrSp(h.rn);
                if (h.min_off != 0) {
                    b.i64Const(h.min_off);
                    b.i64Add();
                }
            }
            b.localSet(EmitCtx.l_va);
            if (!ctx.useInlineSlowMem(pc)) {
                emitTlbProbeMiss(ctx, h.is_write, h.span);
                b.ifCold(.void);
                ctx.emitTlbMissExit(pc, h.is_write, true);
                b.end();
                emitComputeHptrOnStack(ctx, h.is_write);
                b.localSet(ptr_loc);
            } else {
                emitEnsureTlbAndHptrCoal(ctx, pc, h.is_write, h.span, true);
                b.localGet(EmitCtx.l_hptr);
                b.localSet(ptr_loc);
            }
            b.localGet(EmitCtx.l_hoist_mask);
            b.i32Const(bit);
            b.i32Or();
            b.localSet(EmitCtx.l_hoist_mask);
            b.end();
            return .{ .ptr_loc = ptr_loc, .off = p.delta };
        },
        .rg_hoist_use => return .{ .ptr_loc = EmitCtx.l_rg_ptr0 + @as(u32, p.slot), .off = p.delta },
        .reg_head => return null,
    }
}

/// Emit direct-to-GPR scalar load (writing straight into `ctx.x_loc[rt_reg]` without `l_t64_0` copy!).
inline fn emitScalarLoadToReg(
    ctx: *EmitCtx,
    pc: u64,
    size_log2: u2,
    signed: bool,
    sx64: bool,
    ptr_loc: ?u32,
    hoist_off: u32,
    rt_reg: u5,
) void {
    if (ctx.mem_home and rt_reg != 31) {
        const b = &ctx.buf;
        const bit = @as(u32, 1) << rt_reg;
        if (b.nest == ctx.body_nest or (ctx.x_valid & bit) != 0) {
            emitScalarLoad(ctx, pc, size_log2, signed, sx64, ptr_loc, hoist_off, ctx.x_loc[rt_reg]);
            ctx.x_valid |= bit;
            ctx.x_dirty |= bit;
        } else {
            emitScalarLoad(ctx, pc, size_log2, signed, sx64, ptr_loc, hoist_off, EmitCtx.l_t64_0);
            b.localGet(EmitCtx.l_t64_0);
            ctx.setX(rt_reg);
        }
        return;
    }
    const dst_loc: u32 = if (rt_reg != 31 and ctx.x_loc[rt_reg] != 0xffff_ffff) ctx.x_loc[rt_reg] else EmitCtx.l_t64_0;
    emitScalarLoad(ctx, pc, size_log2, signed, sx64, ptr_loc, hoist_off, dst_loc);
}

/// Emit direct-from-GPR scalar store (pushing `ctx.getX(rt_reg)` directly onto Wasm stack without `l_t64_0` copy!).
fn emitScalarStoreReg(
    ctx: *EmitCtx,
    pc: u64,
    size_log2: u2,
    ptr_loc: ?u32,
    hoist_off: u32,
    rt_reg: u5,
) void {
    const b = &ctx.buf;
    const bytes: u32 = @as(u32, 1) << size_log2;

    if (ptr_loc) |pl| {
        b.localGet(pl);
        ctx.getX(rt_reg);
        emitDirectStoreOp(b, size_log2, hoist_off);
        return;
    }

    if (!ctx.inline_slow_mem and size_log2 >= 1 and ctx.isStraddlePc(pc)) {
        emitScalarStoreLeafStraddle(ctx, pc, size_log2, rt_reg);
        return;
    }
    if (!ctx.useInlineSlowMem(pc)) {
        emitTlbProbeMiss(ctx, true, bytes);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, true, false);
        b.end();
        emitComputeHptrOnStack(ctx, true);
        ctx.getX(rt_reg);
        emitDirectStoreOp(b, size_log2, 0);
        return;
    }

    ctx.getX(rt_reg);
    b.localSet(EmitCtx.l_t64_0);
    emitScalarStore(ctx, pc, size_log2, null, 0, EmitCtx.l_t64_0);
}

/// 100% pure-leaf, SMP-race-free scalar store with inline 2-page SoftTLB straddle
/// handling (ZERO `call_indirect`, keeping `zstd` `ZSTD_wildcopy` / `MEM_write64`
/// loops 100% leaf with zero Wasm exits across 4 KiB page boundaries!).
fn emitScalarStoreLeafStraddle(
    ctx: *EmitCtx,
    pc: u64,
    size_log2: u2,
    rt_reg: u5,
) void {
    const b = &ctx.buf;
    const bytes: u32 = @as(u32, 1) << size_log2;

    emitTlbProbe(ctx, true, bytes);
    b.ifHot(.void);
    emitComputeHptrOnStack(ctx, true);
    ctx.getX(rt_reg);
    emitDirectStoreOp(b, size_log2, 0);
    b.else_();
    // Save l_va in l_t64_3; check if this is a true non-wrapping page crossing.
    b.localGet(EmitCtx.l_va);
    b.localSet(EmitCtx.l_t64_3);

    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.localTee(EmitCtx.l_t32_1); // off = va & 0xfff
    b.u32Const(4096 - bytes);
    b.i32GtU();
    b.localGet(EmitCtx.l_va);
    b.u64Const(bytes - 1);
    b.i64Add();
    b.localTee(EmitCtx.l_t64_2); // va2 = va + bytes - 1
    b.localGet(EmitCtx.l_va);
    b.i64GeU();
    b.i32And();
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, true, false);
    b.end();

    // Probe page 1 in tlb_w (bytes=1) -> host_page_1 in l_hptr.
    emitTlbProbeMiss(ctx, true, 1);
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, true, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, off_tlb_w + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr); // host_page_1

    // Probe page 2 in tlb_w (va2 in l_va, bytes=1) -> host_page_2 in l_t32_2.
    b.localGet(EmitCtx.l_t64_2);
    b.localSet(EmitCtx.l_va);
    emitTlbProbeMiss(ctx, true, 1);
    b.ifCold(.void);
    // Leaves l_va = va2 so runChunk fills page 2 into tlb_w!
    ctx.emitTlbMissExit(pc, true, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, off_tlb_w + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_t32_2); // host_page_2

    // Restore original l_va in case caller uses it for writeback.
    b.localGet(EmitCtx.l_t64_3);
    b.localSet(EmitCtx.l_va);

    // Store exact bytes into page 1 tail and page 2 head (zero out-of-range RMW!).
    ctx.getX(rt_reg);
    b.localSet(EmitCtx.l_t64_0);
    if (size_log2 == 1) {
        // 2-byte straddle: off == 4095 always
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Store8(4095);
        b.localGet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Const(8);
        b.i64ShrU();
        b.i64Store8(0);
    } else {
        // 4- or 8-byte straddle: write n1 = 4096 - off bytes at p1+off, then n2 = bytes - n1 at p2+0.
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_t32_1);
        b.i32Add();
        b.localSet(EmitCtx.l_hptr); // ptr1 = host_page_1 + off

        b.i32Const(4096);
        b.localGet(EmitCtx.l_t32_1);
        b.i32Sub();
        b.localTee(EmitCtx.l_t32_3); // n1 = 4096 - off (1..bytes-1)
        b.u32Const(bytes);
        b.localGet(EmitCtx.l_t32_3);
        b.i32Sub();
        b.localSet(EmitCtx.l_t32_1); // n2 = bytes - n1 (1..bytes-1)
        b.drop();

        b.loop(.void);
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Store8(0);
        b.localGet(EmitCtx.l_hptr);
        b.i32Const(1);
        b.i32Add();
        b.localSet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Const(8);
        b.i64ShrU();
        b.localSet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_t32_3);
        b.i32Const(1);
        b.i32Sub();
        b.localTee(EmitCtx.l_t32_3);
        b.brIf(0);
        b.end();

        b.loop(.void);
        b.localGet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Store8(0);
        b.localGet(EmitCtx.l_t32_2);
        b.i32Const(1);
        b.i32Add();
        b.localSet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Const(8);
        b.i64ShrU();
        b.localSet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_t32_1);
        b.i32Const(1);
        b.i32Sub();
        b.localTee(EmitCtx.l_t32_1);
        b.brIf(0);
        b.end();
    }
    b.end();
}

/// Emit SP 16-byte alignment check when `ctx.sa_enabled` and `rn == 31` (deduplicated!).
fn emitSpAlignCheck(ctx: *EmitCtx, pc: u64, rn: u5) void {
    if (!ctx.sa_enabled or rn != 31 or ctx.sp_aligned_known) return;
    const b = &ctx.buf;
    ctx.getXOrSp(31);
    b.i32WrapI64();
    b.i32Const(15);
    b.i32And();
    b.ifCold(.void);
    ctx.emitFaultExit(pc);
    b.end();
    ctx.sp_aligned_known = true;
}

/// Emit split SoftTLB lookup for `l_va` (already set!) for `bytes` width.
/// Leaves `1` on stack if fast-path HIT (`l_tlbe` points to entry), or `0` on miss.
pub fn emitTlbProbe(ctx: *EmitCtx, is_write: bool, bytes: u32) void {
    emitTlbProbeEl(ctx, is_write, bytes, ctx.el);
}

fn emitTlbProbeCore(ctx: *EmitCtx, is_write: bool, bytes: u32, probe_el: u2, invert_to_miss: bool) void {
    const b = &ctx.buf;
    const tlb_off: u32 = if (is_write) off_tlb_w else off_tlb_r;

    // l_tlbe = jit + ((i32(va) >> 8) & (tlb_mask << 4))
    // Direct-mapped 64K SoftTLB (256 MiB span): 9 Wasm ops total (zero XOR-fold overhead!).
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(8);
    b.i32ShrU();
    b.u32Const(@intCast(rt.tlb_mask << 4));
    b.i32And();
    b.i32Add();
    b.localTee(EmitCtx.l_tlbe);

    // Zero-mask EL0 tag check: entry.tag == (el << 52) | ((va + bytes - 1) >> 12)
    b.i64Load(3, tlb_off);
    if (ctx.fast_chain) b.localTee(EmitCtx.l_tag);
    b.localGet(EmitCtx.l_va);
    if (bytes > 1) {
        b.u64Const(bytes - 1);
        b.i64Add();
    }
    b.i64Const(12);
    b.i64ShrU();
    if (probe_el != 0) {
        b.u64Const(@as(u64, probe_el) << 52);
        b.i64Or();
    }
    if (invert_to_miss) b.i64Ne() else b.i64Eq();
}

pub fn emitTlbProbeEl(ctx: *EmitCtx, is_write: bool, bytes: u32, probe_el: u2) void {
    emitTlbProbeCore(ctx, is_write, bytes, probe_el, false);
}

/// Leaves `1` on stack on MISS/page-crossing (directly uses `i64.ne`, zero `i32.eqz`!).
inline fn emitTlbProbeMiss(ctx: *EmitCtx, is_write: bool, bytes: u32) void {
    emitTlbProbeCore(ctx, is_write, bytes, ctx.el, true);
}

/// Push `hptr = i32(va) + entry.delta` directly onto the Wasm stack!
inline fn emitComputeHptrOnStack(ctx: *EmitCtx, is_write: bool) void {
    const b = &ctx.buf;
    const tlb_off: u32 = if (is_write) off_tlb_w else off_tlb_r;
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
}

/// After `emitTlbProbe` returned true (or `helperFillTlb` returned 1), compute
/// `l_hptr = i32(va) + entry.delta` (exact on Wasm32!).
inline fn emitComputeHptr(ctx: *EmitCtx, is_write: bool) void {
    emitComputeHptrOnStack(ctx, is_write);
    ctx.buf.localSet(EmitCtx.l_hptr);
}

/// Ensure `l_va .. l_va + bytes - 1` is mapped in SoftTLB (`is_write`) and compute `l_hptr`.
/// On miss, populates SoftTLB via `helperFillTlb` if in-page; otherwise calls `emitFaultExit(pc)`.
fn emitEnsureTlbAndHptr(ctx: *EmitCtx, pc: u64, is_write: bool, bytes: u32) void {
    emitEnsureTlbAndHptrFull(ctx, pc, is_write, bytes, false, false);
}

fn emitEnsureTlbAndHptrCoal(ctx: *EmitCtx, pc: u64, is_write: bool, bytes: u32, is_coal: bool) void {
    emitEnsureTlbAndHptrFull(ctx, pc, is_write, bytes, false, is_coal);
}

fn emitEnsureTlbAndHptrEl(ctx: *EmitCtx, pc: u64, is_write: bool, bytes: u32, force_el0: bool) void {
    emitEnsureTlbAndHptrFull(ctx, pc, is_write, bytes, force_el0, false);
}

fn emitEnsureTlbAndHptrFull(ctx: *EmitCtx, pc: u64, is_write: bool, bytes: u32, force_el0: bool, is_coal: bool) void {
    const b = &ctx.buf;
    if (!force_el0 and !ctx.useInlineSlowMem(pc)) {
        emitTlbProbeMiss(ctx, is_write, bytes);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, is_write, is_coal);
        b.end();
        emitComputeHptr(ctx, is_write);
        return;
    }
    const probe_el: u2 = if (force_el0) 0 else ctx.el;
    emitTlbProbeEl(ctx, is_write, bytes, probe_el);
    b.i32Eqz();
    b.ifCold(.void);
    if (bytes > 1) {
        b.localGet(EmitCtx.l_va);
        b.i32WrapI64();
        b.i32Const(0xfff);
        b.i32And();
        b.u32Const(4096 - bytes);
        b.i32LeU();
        b.if_(.void);
    }
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.i32Const((if (is_write) @as(i32, 1) else 0) | (if (force_el0) @as(i32, 2) else 0));
    b.u32Const(ctx.helpers.fill_tlb);
    b.callIndirect(W.TypeIdx.fill_tlb);
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitFaultExit(pc);
    b.end();
    if (bytes > 1) {
        b.else_();
        if (is_coal) ctx.emitTlbMissExit(pc, is_write, true) else ctx.emitFaultExit(pc);
        b.end();
    }
    b.end();
    emitComputeHptr(ctx, is_write);
}

/// Emit scalar load from `l_va` (already computed) of size `size_log2` (`0..3`),
/// optional sign-extend (`signed`, with `sx64` = extend to 64 vs 32).
/// Leaves loaded i64 value in `dst_local` (or branches to fault exit on fault).
fn emitScalarLoad(
    ctx: *EmitCtx,
    pc: u64,
    size_log2: u2,
    signed: bool,
    sx64: bool,
    ptr_loc: ?u32,
    hoist_off: u32,
    dst_local: u32,
) void {
    const b = &ctx.buf;
    const bytes: u32 = @as(u32, 1) << size_log2;

    if (ptr_loc) |pl| {
        b.localGet(pl);
        emitDirectLoadOp(b, size_log2, signed, sx64, hoist_off);
        b.localSet(dst_local);
        return;
    }

    if (!ctx.inline_slow_mem and size_log2 >= 1 and ctx.isStraddlePc(pc)) {
        emitScalarLoadLeafStraddle(ctx, pc, size_log2, signed, sx64, dst_local);
        return;
    }
    if (!ctx.useInlineSlowMem(pc)) {
        emitTlbProbeMiss(ctx, false, bytes);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, false, false);
        b.end();
        emitComputeHptrOnStack(ctx, false);
        emitDirectLoadOp(b, size_log2, signed, sx64, 0);
        b.localSet(dst_local);
        return;
    }

    emitTlbProbe(ctx, false, bytes);
    b.ifHot(.i64);
    emitComputeHptr(ctx, false);
    b.localGet(EmitCtx.l_hptr);
    emitDirectLoadOp(b, size_log2, signed, sx64, 0);
    b.else_();
    // Slow path: record pc in jit.exit_pc, call helperLoadSlow, check faulted ONLY here!
    b.localGet(EmitCtx.p_jit);
    b.u64Const(pc);
    b.i64Store(3, off_exit_pc);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.u32Const(@as(u32, size_log2) | (if (signed) @as(u32, 4) else 0));
    b.u32Const(ctx.helpers.load_slow);
    b.callIndirect(W.TypeIdx.load_slow);
    if (signed and !sx64) {
        b.u64Const(0xffff_ffff);
        b.i64And();
    }
    b.localSet(EmitCtx.l_t64_0);
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, off_faulted);
    b.ifCold(.void);
    ctx.emitFaultExitFromHelper(pc);
    b.end();
    b.localGet(EmitCtx.l_t64_0);
    b.end();
    b.localSet(dst_local);
}

/// 100% pure-leaf scalar load with inline 2-page SoftTLB straddle handling
/// (ZERO `call_indirect`, preserving V8/JSC leaf-function register allocation
/// on unaligned scanner loops like `zstd` and `sqlite`!).
fn emitScalarLoadLeafStraddle(
    ctx: *EmitCtx,
    pc: u64,
    size_log2: u2,
    signed: bool,
    sx64: bool,
    dst_local: u32,
) void {
    const b = &ctx.buf;
    const bytes: u32 = @as(u32, 1) << size_log2;

    emitTlbProbe(ctx, false, bytes);
    b.ifHot(.i64);
    emitComputeHptrOnStack(ctx, false);
    emitDirectLoadOp(b, size_log2, signed, sx64, 0);
    b.else_();
    // Save l_va in l_t64_3; check if this is a true non-wrapping page crossing.
    b.localGet(EmitCtx.l_va);
    b.localSet(EmitCtx.l_t64_3);

    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.localTee(EmitCtx.l_t32_1); // off = va & 0xfff
    b.u32Const(4096 - bytes);
    b.i32GtU();
    b.localGet(EmitCtx.l_va);
    b.u64Const(bytes - 1);
    b.i64Add();
    b.localTee(EmitCtx.l_t64_2); // va2 = va + bytes - 1
    b.localGet(EmitCtx.l_va);
    b.i64GeU();
    b.i32And();
    b.i32Eqz();
    b.ifCold(.void);
    // Not a crossing (or wraps 2^64): normal TLB miss exit on page 1.
    ctx.emitTlbMissExit(pc, false, false);
    b.end();

    // Probe page 1 (bytes=1) -> host_page_1 in l_hptr.
    emitTlbProbeMiss(ctx, false, 1);
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, false, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, off_tlb_r + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr); // host_page_1

    // Probe page 2 (va2 in l_va, bytes=1) -> host_page_2 in l_t32_2.
    b.localGet(EmitCtx.l_t64_2);
    b.localSet(EmitCtx.l_va);
    emitTlbProbeMiss(ctx, false, 1);
    b.ifCold(.void);
    // Leaves l_va = va2 so runChunk fills page 2 into tlb_r!
    ctx.emitTlbMissExit(pc, false, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, off_tlb_r + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_t32_2); // host_page_2

    // Restore original l_va in case caller uses it for writeback.
    b.localGet(EmitCtx.l_t64_3);
    b.localSet(EmitCtx.l_va);

    // Combine tail of page 1 (l_hptr) + head of page 2 (l_t32_2), off in l_t32_1.
    switch (size_log2) {
        3 => {
            // w1 = i64.load(p1 + 4088) >>u ((off - 4088) * 8)
            b.localGet(EmitCtx.l_hptr);
            b.i64Load(0, 4088);
            b.localGet(EmitCtx.l_t32_1);
            b.i32Const(4088);
            b.i32Sub();
            b.i32Const(3);
            b.i32Shl();
            b.i64ExtendI32U();
            b.i64ShrU();
            // w2 = i64.load(p2 + 0) << ((4096 - off) * 8)
            b.localGet(EmitCtx.l_t32_2);
            b.i64Load(0, 0);
            b.i32Const(4096);
            b.localGet(EmitCtx.l_t32_1);
            b.i32Sub();
            b.i32Const(3);
            b.i32Shl();
            b.i64ExtendI32U();
            b.i64Shl();
            b.i64Or();
        },
        2 => {
            // w1 = i32.load(p1 + 4092) >>u ((off - 4092) * 8)
            b.localGet(EmitCtx.l_hptr);
            b.i32Load(0, 4092);
            b.localGet(EmitCtx.l_t32_1);
            b.i32Const(4092);
            b.i32Sub();
            b.i32Const(3);
            b.i32Shl();
            b.i32ShrU();
            // w2 = i32.load(p2 + 0) << ((4096 - off) * 8)
            b.localGet(EmitCtx.l_t32_2);
            b.i32Load(0, 0);
            b.i32Const(4096);
            b.localGet(EmitCtx.l_t32_1);
            b.i32Sub();
            b.i32Const(3);
            b.i32Shl();
            b.i32Shl();
            b.i32Or();
            if (signed) {
                b.i64ExtendI32S();
            } else {
                b.i64ExtendI32U();
            }
        },
        1 => {
            // off == 4095 always for 2-byte straddle
            b.localGet(EmitCtx.l_hptr);
            b.i32Load8U(4095);
            b.localGet(EmitCtx.l_t32_2);
            b.i32Load8U(0);
            b.i32Const(8);
            b.i32Shl();
            b.i32Or();
            if (signed) {
                b.i32Const(16);
                b.i32Shl();
                b.i32Const(16);
                b.i32ShrS();
                b.i64ExtendI32S();
                if (!sx64) {
                    b.u64Const(0xffff_ffff);
                    b.i64And();
                }
            } else {
                b.i64ExtendI32U();
            }
        },
        0 => unreachable,
    }
    b.end();
    b.localSet(dst_local);
}

fn emitDirectLoadOp(b: *W.Buf, size_log2: u2, signed: bool, sx64: bool, offset: u32) void {
    switch (size_log2) {
        0 => if (signed) {
            b.i64Load8S(offset);
            if (!sx64) {
                b.u64Const(0xffff_ffff);
                b.i64And();
            }
        } else b.i64Load8U(offset),
        1 => if (signed) {
            b.i64Load16S(0, offset);
            if (!sx64) {
                b.u64Const(0xffff_ffff);
                b.i64And();
            }
        } else b.i64Load16U(0, offset),
        2 => if (signed) b.i64Load32S(0, offset) else b.i64Load32U(0, offset),
        3 => b.i64Load(0, offset),
    }
}

/// Emit scalar store of `val_local` (i64) to `l_va` (already computed).
fn emitScalarStore(
    ctx: *EmitCtx,
    pc: u64,
    size_log2: u2,
    ptr_loc: ?u32,
    hoist_off: u32,
    val_local: u32,
) void {
    const b = &ctx.buf;
    const bytes: u32 = @as(u32, 1) << size_log2;

    if (ptr_loc) |pl| {
        b.localGet(pl);
        b.localGet(val_local);
        emitDirectStoreOp(b, size_log2, hoist_off);
        return;
    }

    if (!ctx.useInlineSlowMem(pc)) {
        emitTlbProbeMiss(ctx, true, bytes);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, true, false);
        b.end();
        emitComputeHptrOnStack(ctx, true);
        b.localGet(val_local);
        emitDirectStoreOp(b, size_log2, 0);
        return;
    }

    emitTlbProbe(ctx, true, bytes);
    b.ifHot(.void);
    emitComputeHptr(ctx, true);
    b.localGet(EmitCtx.l_hptr);
    b.localGet(val_local);
    emitDirectStoreOp(b, size_log2, 0);
    b.else_();
    b.localGet(EmitCtx.p_jit);
    b.u64Const(pc);
    b.i64Store(3, off_exit_pc);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.localGet(val_local);
    b.u32Const(@as(u32, size_log2));
    b.u32Const(ctx.helpers.store_slow);
    b.callIndirect(W.TypeIdx.store_slow);
    b.ifCold(.void);
    ctx.emitFaultExitFromHelper(pc);
    b.end();
    b.end();
}

fn emitDirectStoreOp(b: *W.Buf, size_log2: u2, offset: u32) void {
    switch (size_log2) {
        0 => b.i64Store8(offset),
        1 => b.i64Store16(0, offset),
        2 => b.i64Store32(0, offset),
        3 => b.i64Store(0, offset),
    }
}

/// 100% pure-leaf, SMP-race-free 8B/16B scalar pair load/store (`LDP`/`STP`/`LDPSW`)
/// with inline 2-page SoftTLB straddle handling via Wasm `memory.copy` + `jit.temp_v128`!
/// Eliminates interpreter exits & `no_coalesce` fallback on unaligned heap structs (e.g. Fibonacci heaps).
fn emitScalarPairLeafStraddle(
    ctx: *EmitCtx,
    pc: u64,
    is_write: bool,
    sz: u2,
    signed: bool,
    rt1: u5,
    rt2: u5,
) void {
    const b = &ctx.buf;
    const elem_bytes: u32 = @as(u32, 1) << sz;
    const bytes: u32 = elem_bytes * 2;
    const tlb_off: u32 = if (is_write) off_tlb_w else off_tlb_r;

    emitTlbProbe(ctx, is_write, bytes);
    b.ifHot(.void);
    emitComputeHptr(ctx, is_write);
    if (is_write) {
        b.localGet(EmitCtx.l_hptr);
        ctx.getX(rt1);
        emitDirectStoreOp(b, sz, 0);
        b.localGet(EmitCtx.l_hptr);
        ctx.getX(rt2);
        emitDirectStoreOp(b, sz, elem_bytes);
    } else {
        b.localGet(EmitCtx.l_hptr);
        emitDirectLoadOp(b, sz, signed, true, 0);
        b.localSet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_hptr);
        emitDirectLoadOp(b, sz, signed, true, elem_bytes);
        b.localSet(EmitCtx.l_t64_1);
        if (rt1 != 31) {
            b.localGet(EmitCtx.l_t64_0);
            ctx.setX(rt1);
        }
        if (rt2 != 31) {
            b.localGet(EmitCtx.l_t64_1);
            ctx.setX(rt2);
        }
    }
    b.else_();
    // Save l_va in l_t64_3; check if this is a true non-wrapping 4 KiB page crossing.
    b.localGet(EmitCtx.l_va);
    b.localSet(EmitCtx.l_t64_3);

    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.localTee(EmitCtx.l_t32_1); // off = va & 0xfff
    b.u32Const(4096 - bytes);
    b.i32GtU();
    b.localGet(EmitCtx.l_va);
    b.u64Const(bytes - 1);
    b.i64Add();
    b.localTee(EmitCtx.l_t64_2); // va2 = va + bytes - 1
    b.localGet(EmitCtx.l_va);
    b.i64GeU();
    b.i32And();
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();

    // Probe page 1 (bytes=1) -> host_page_1 in l_hptr.
    emitTlbProbeMiss(ctx, is_write, 1);
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr); // host_page_1

    // Probe page 2 (va2 in l_va, bytes=1) -> host_page_2 in l_t32_2.
    b.localGet(EmitCtx.l_t64_2);
    b.localSet(EmitCtx.l_va);
    emitTlbProbeMiss(ctx, is_write, 1);
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_t32_2); // host_page_2

    // Restore l_va in case caller uses it.
    b.localGet(EmitCtx.l_t64_3);
    b.localSet(EmitCtx.l_va);

    // n1 = 4096 - off -> l_t32_3; ptr1 = host_page_1 + off -> l_hptr; tmp = p_jit + off_temp_v128 -> l_tlbe
    b.localGet(EmitCtx.l_hptr);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr);

    b.i32Const(4096);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Sub();
    b.localTee(EmitCtx.l_t32_3); // n1
    b.u32Const(bytes);
    b.localGet(EmitCtx.l_t32_3);
    b.i32Sub();
    b.localSet(EmitCtx.l_t32_1); // n2 = bytes - n1
    b.drop();

    b.localGet(EmitCtx.p_jit);
    b.u32Const(off_temp_v128);
    b.i32Add();
    b.localSet(EmitCtx.l_tlbe); // tmp_ptr

    if (is_write) {
        b.localGet(EmitCtx.p_jit);
        ctx.getX(rt1);
        emitDirectStoreOp(b, sz, off_temp_v128);
        b.localGet(EmitCtx.p_jit);
        ctx.getX(rt2);
        emitDirectStoreOp(b, sz, off_temp_v128 + elem_bytes);
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_t32_3);
        b.memoryCopy();
        b.localGet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_t32_3);
        b.i32Add();
        b.localGet(EmitCtx.l_t32_1);
        b.memoryCopy();
    } else {
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_t32_3);
        b.memoryCopy();
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_t32_3);
        b.i32Add();
        b.localGet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_t32_1);
        b.memoryCopy();
        b.localGet(EmitCtx.p_jit);
        emitDirectLoadOp(b, sz, signed, true, off_temp_v128);
        b.localSet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.p_jit);
        emitDirectLoadOp(b, sz, signed, true, off_temp_v128 + elem_bytes);
        b.localSet(EmitCtx.l_t64_1);
        if (rt1 != 31) {
            b.localGet(EmitCtx.l_t64_0);
            ctx.setX(rt1);
        }
        if (rt2 != 31) {
            b.localGet(EmitCtx.l_t64_1);
            ctx.setX(rt2);
        }
    }
    b.end();
}

/// 100% pure-leaf, SMP-race-free vector/FP load/store (`LDR/STR H/S/D/Q`, `LDP/STP S/D/Q`)
/// with inline 2-page SoftTLB straddle handling via Wasm `memory.copy` + `jit.temp_v128`!
fn emitVecLeafStraddle(
    ctx: *EmitCtx,
    pc: u64,
    is_write: bool,
    is_pair: bool,
    elem_log2: u3, // 1=H(2B), 2=S(4B), 3=D(8B), 4=Q(16B)
    rt1: u5,
    rt2: u5,
) void {
    const b = &ctx.buf;
    const elem_bytes: u32 = @as(u32, 1) << elem_log2;
    const bytes: u32 = if (is_pair) elem_bytes * 2 else elem_bytes;
    const tlb_off: u32 = if (is_write) off_tlb_w else off_tlb_r;

    const emitDirectVecLoad = struct {
        fn go(c: *EmitCtx, base_loc: u32, off: u32, elog2: u3, reg: u5) void {
            c.buf.localGet(base_loc);
            switch (elog2) {
                2 => c.buf.v128Load32Zero(0, off),
                3 => c.buf.v128Load64Zero(0, off),
                else => c.buf.v128Load(0, off),
            }
            c.setV(reg);
        }
    }.go;

    const emitDirectVecStore = struct {
        fn go(c: *EmitCtx, base_loc: u32, off: u32, elog2: u3, reg: u5) void {
            c.buf.localGet(base_loc);
            c.getV(reg);
            if (elog2 == 4) {
                c.buf.v128Store(0, off);
            } else {
                c.buf.v128StoreLane(@intCast(elog2), 0, off, 0);
            }
        }
    }.go;

    emitTlbProbe(ctx, is_write, bytes);
    b.ifHot(.void);
    emitComputeHptr(ctx, is_write);
    if (is_write) {
        emitDirectVecStore(ctx, EmitCtx.l_hptr, 0, elem_log2, rt1);
        if (is_pair) emitDirectVecStore(ctx, EmitCtx.l_hptr, elem_bytes, elem_log2, rt2);
    } else {
        emitDirectVecLoad(ctx, EmitCtx.l_hptr, 0, elem_log2, rt1);
        if (is_pair) emitDirectVecLoad(ctx, EmitCtx.l_hptr, elem_bytes, elem_log2, rt2);
    }
    b.else_();
    // Save l_va in l_t64_3; check if this is a true non-wrapping 4 KiB page crossing.
    b.localGet(EmitCtx.l_va);
    b.localSet(EmitCtx.l_t64_3);

    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.localTee(EmitCtx.l_t32_1); // off = va & 0xfff
    b.u32Const(4096 - bytes);
    b.i32GtU();
    b.localGet(EmitCtx.l_va);
    b.u64Const(bytes - 1);
    b.i64Add();
    b.localTee(EmitCtx.l_t64_2); // va2 = va + bytes - 1
    b.localGet(EmitCtx.l_va);
    b.i64GeU();
    b.i32And();
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();

    // Probe page 1 (bytes=1) -> host_page_1 in l_hptr.
    emitTlbProbeMiss(ctx, is_write, 1);
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr); // host_page_1

    // Probe page 2 (va2 in l_va, bytes=1) -> host_page_2 in l_t32_2.
    b.localGet(EmitCtx.l_t64_2);
    b.localSet(EmitCtx.l_va);
    emitTlbProbeMiss(ctx, is_write, 1);
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_t32_2); // host_page_2

    // Restore l_va in case caller uses it for writeback.
    b.localGet(EmitCtx.l_t64_3);
    b.localSet(EmitCtx.l_va);

    // n1 = 4096 - off -> l_t32_3; ptr1 = host_page_1 + off -> l_hptr; tmp = p_jit + off_temp_v128 -> l_tlbe
    b.localGet(EmitCtx.l_hptr);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr);

    b.i32Const(4096);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Sub();
    b.localTee(EmitCtx.l_t32_3); // n1
    b.u32Const(bytes);
    b.localGet(EmitCtx.l_t32_3);
    b.i32Sub();
    b.localSet(EmitCtx.l_t32_1); // n2 = bytes - n1
    b.drop();

    b.localGet(EmitCtx.p_jit);
    b.u32Const(off_temp_v128);
    b.i32Add();
    b.localSet(EmitCtx.l_tlbe); // tmp_ptr

    if (is_write) {
        emitDirectVecStore(ctx, EmitCtx.p_jit, off_temp_v128, elem_log2, rt1);
        if (is_pair) emitDirectVecStore(ctx, EmitCtx.p_jit, off_temp_v128 + elem_bytes, elem_log2, rt2);
        // memory.copy(ptr1, tmp, n1)
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_t32_3);
        b.memoryCopy();
        // memory.copy(host_page_2, tmp + n1, n2)
        b.localGet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_t32_3);
        b.i32Add();
        b.localGet(EmitCtx.l_t32_1);
        b.memoryCopy();
    } else {
        // memory.copy(tmp, ptr1, n1)
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_t32_3);
        b.memoryCopy();
        // memory.copy(tmp + n1, host_page_2, n2)
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_t32_3);
        b.i32Add();
        b.localGet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_t32_1);
        b.memoryCopy();
        emitDirectVecLoad(ctx, EmitCtx.p_jit, off_temp_v128, elem_log2, rt1);
        if (is_pair) emitDirectVecLoad(ctx, EmitCtx.p_jit, off_temp_v128 + elem_bytes, elem_log2, rt2);
    }
    b.end();
}

/// Resolves `l_hptr` for a multi-structure load or store (`LD1`..`LD4`, `ST1`..`ST4`,
/// 8..64 bytes) at an address that has crossed a 4 KiB page before (`isStraddlePc`). In one
/// page it is the host address. Across two, a load finds its bytes collected in
/// `jit.temp_v128`; a store is written there, and `emitStructStraddleStoreEnd` takes it to
/// the two pages. Both pages are looked up before anything is read or written, and where
/// misses are frequent (`useInlineSlowMem`) also filled in here.
fn emitStructStraddleHptr(ctx: *EmitCtx, pc: u64, is_write: bool, bytes: u32) void {
    const b = &ctx.buf;
    const tlb_off: u32 = if (is_write) off_tlb_w else off_tlb_r;
    std.debug.assert(bytes <= @sizeOf(@FieldType(rt.WasmJit, "temp_v128")));
    emitTlbProbe(ctx, is_write, bytes);
    b.ifHot(.void);
    emitComputeHptr(ctx, is_write);
    b.else_();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.localTee(EmitCtx.l_t32_1); // off = va & 0xfff
    b.u32Const(4096 - bytes);
    b.i32GtU();
    b.localGet(EmitCtx.l_va);
    b.u64Const(bytes - 1);
    b.i64Add();
    b.localTee(EmitCtx.l_t64_2); // va2 = va + bytes - 1
    b.localGet(EmitCtx.l_va);
    b.i64GeU();
    b.i32And();
    b.i32Eqz();
    b.ifCold(.void);
    // One page, or the last and the first of all.
    emitFillOrMissExit(ctx, pc, is_write);
    emitTlbProbeMiss(ctx, is_write, bytes);
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();
    emitComputeHptr(ctx, is_write);
    b.else_();

    // Probe page 1 -> host_page_1 in l_hptr
    emitTlbProbeMiss(ctx, is_write, 1);
    b.ifCold(.void);
    emitFillOrMissExit(ctx, pc, is_write);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr);

    // Probe page 2 -> host_page_2 in l_t32_2
    b.localGet(EmitCtx.l_t64_2);
    b.localSet(EmitCtx.l_va);
    emitTlbProbeMiss(ctx, is_write, 1);
    b.ifCold(.void);
    emitFillOrMissExit(ctx, pc, is_write);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.u32Const(0xffff_f000);
    b.i32And();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
    b.localSet(EmitCtx.l_t32_2);

    // ptr1 = host_page_1 + off -> l_tlbe; n1 = 4096 - off -> l_t32_3; n2 = bytes - n1 -> l_t32_1
    b.localGet(EmitCtx.l_hptr);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Add();
    b.localSet(EmitCtx.l_tlbe);

    b.i32Const(4096);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Sub();
    b.localSet(EmitCtx.l_t32_3);
    b.u32Const(bytes);
    b.localGet(EmitCtx.l_t32_3);
    b.i32Sub();
    b.localSet(EmitCtx.l_t32_1);

    b.localGet(EmitCtx.p_jit);
    b.u32Const(off_temp_v128);
    b.i32Add();
    b.localSet(EmitCtx.l_hptr);
    if (!is_write) {
        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_tlbe);
        b.localGet(EmitCtx.l_t32_3);
        b.memoryCopy();

        b.localGet(EmitCtx.l_hptr);
        b.localGet(EmitCtx.l_t32_3);
        b.i32Add();
        b.localGet(EmitCtx.l_t32_2);
        b.localGet(EmitCtx.l_t32_1);
        b.memoryCopy();
    }
    b.end();
    b.end();
}

/// After a probe that missed: the entry of `l_va`'s page is filled in here if `pc` misses
/// often, and `l_tlbe` stays its address. Else, and if there is none, this leaves.
fn emitFillOrMissExit(ctx: *EmitCtx, pc: u64, is_write: bool) void {
    if (!ctx.useInlineSlowMem(pc)) return ctx.emitTlbMissExit(pc, is_write, false);
    const b = &ctx.buf;
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.i32Const(@intFromBool(is_write));
    b.u32Const(ctx.helpers.fill_tlb);
    b.callIndirect(W.TypeIdx.fill_tlb);
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitTlbMissExit(pc, is_write, false);
    b.end();
}

/// After a store through `emitStructStraddleHptr`: when it went to `jit.temp_v128`, its bytes
/// go to the two pages. The store itself leaves `l_tlbe` and `l_t32_1..3` alone.
fn emitStructStraddleStoreEnd(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    b.localGet(EmitCtx.l_hptr);
    b.localGet(EmitCtx.p_jit);
    b.u32Const(off_temp_v128);
    b.i32Add();
    b.i32Eq();
    b.if_(.void);
    b.localGet(EmitCtx.l_tlbe);
    b.localGet(EmitCtx.l_hptr);
    b.localGet(EmitCtx.l_t32_3);
    b.memoryCopy();
    b.localGet(EmitCtx.l_t32_2);
    b.localGet(EmitCtx.l_hptr);
    b.localGet(EmitCtx.l_t32_3);
    b.i32Add();
    b.localGet(EmitCtx.l_t32_1);
    b.memoryCopy();
    b.end();
}

/// Emit 128-bit SIMD load from `l_va` into `v_loc[vt]`.
fn emitLoad128(ctx: *EmitCtx, pc: u64, vt: u5, ptr_loc: ?u32, hoist_off: u32) void {
    const b = &ctx.buf;
    if (ptr_loc) |pl| {
        b.localGet(pl);
        b.v128Load(0, hoist_off);
        ctx.setV(vt);
        return;
    }
    if (!ctx.inline_slow_mem and ctx.isStraddlePc(pc)) {
        emitVecLeafStraddle(ctx, pc, false, false, 4, vt, 0);
        return;
    }
    if (!ctx.inline_slow_mem and !ctx.isTlbFillPc(pc)) {
        emitTlbProbeMiss(ctx, false, 16);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, false, false);
        b.end();
        emitComputeHptrOnStack(ctx, false);
        b.v128Load(0, 0);
        ctx.setV(vt);
        return;
    }
    emitTlbProbe(ctx, false, 16);
    b.ifHot(.void);
    emitComputeHptr(ctx, false);
    b.localGet(EmitCtx.l_hptr);
    b.v128Load(0, 0);
    ctx.setV(vt);
    b.else_();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.u32Const(4096 - 16);
    b.i32LeU();
    b.if_(.void);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.i32Const(0);
    b.u32Const(ctx.helpers.fill_tlb);
    b.callIndirect(W.TypeIdx.fill_tlb);
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitFaultExit(pc);
    b.end();
    emitComputeHptrOnStack(ctx, false);
    b.v128Load(0, 0);
    ctx.setV(vt);
    b.else_();
    b.localGet(EmitCtx.p_jit);
    b.u64Const(pc);
    b.i64Store(3, off_exit_pc);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.localGet(EmitCtx.p_jit);
    b.u32Const(off_temp_v128);
    b.i32Add();
    b.i32Const(0);
    b.u32Const(ctx.helpers.ld128_slow);
    b.callIndirect(W.TypeIdx.mem128_slow);
    b.ifCold(.void);
    ctx.emitFaultExitFromHelper(pc);
    b.end();
    b.localGet(EmitCtx.p_jit);
    b.v128Load(4, off_temp_v128);
    ctx.setV(vt);
    b.end();
    b.end();
}

/// Emit scalar FP load (S=4B / D=8B) directly into `v_loc[vt]` via `v128.load{32,64}_zero`!
fn emitLoadVecScalar(ctx: *EmitCtx, pc: u64, size: u2, vt: u5, ptr_loc: ?u32, hoist_off: u32) void {
    const b = &ctx.buf;
    if (size <= 1) {
        emitScalarLoad(ctx, pc, size, false, false, ptr_loc, hoist_off, EmitCtx.l_t64_0);
        b.v128Const(0, 0);
        b.localGet(EmitCtx.l_t64_0);
        b.i64x2ReplaceLane(0);
        ctx.setV(vt);
        return;
    }
    if (ptr_loc) |pl| {
        b.localGet(pl);
        if (size == 2) b.v128Load32Zero(0, hoist_off) else b.v128Load64Zero(0, hoist_off);
        ctx.setV(vt);
        return;
    }
    const bytes: u32 = @as(u32, 1) << size;
    if (!ctx.inline_slow_mem and ctx.isStraddlePc(pc)) {
        emitVecLeafStraddle(ctx, pc, false, false, size, vt, 0);
        return;
    }
    if (!ctx.inline_slow_mem and !ctx.isTlbFillPc(pc)) {
        emitTlbProbeMiss(ctx, false, bytes);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, false, false);
        b.end();
        emitComputeHptrOnStack(ctx, false);
        if (size == 2) b.v128Load32Zero(0, 0) else b.v128Load64Zero(0, 0);
        ctx.setV(vt);
        return;
    }
    emitTlbProbe(ctx, false, bytes);
    b.ifHot(.void);
    emitComputeHptr(ctx, false);
    b.localGet(EmitCtx.l_hptr);
    if (size == 2) b.v128Load32Zero(0, 0) else b.v128Load64Zero(0, 0);
    ctx.setV(vt);
    b.else_();
    b.localGet(EmitCtx.p_jit);
    b.u64Const(pc);
    b.i64Store(3, off_exit_pc);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.u32Const(@as(u32, size));
    b.u32Const(ctx.helpers.load_slow);
    b.callIndirect(W.TypeIdx.load_slow);
    b.localSet(EmitCtx.l_t64_0);
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, off_faulted);
    b.ifCold(.void);
    ctx.emitFaultExitFromHelper(pc);
    b.end();
    b.v128Const(0, 0);
    b.localGet(EmitCtx.l_t64_0);
    b.i64x2ReplaceLane(0);
    ctx.setV(vt);
    b.end();
}

/// Emit scalar FP store (B/H/S/D) directly from `v_loc[vt]` via `v128.store{8,16,32,64}_lane`!
fn emitStoreVecScalar(ctx: *EmitCtx, pc: u64, size: u2, vt: u5, ptr_loc: ?u32, hoist_off: u32) void {
    const b = &ctx.buf;
    if (ptr_loc) |pl| {
        b.localGet(pl);
        ctx.getV(vt);
        b.v128StoreLane(size, 0, hoist_off, 0);
        return;
    }
    const bytes: u32 = @as(u32, 1) << size;
    if (!ctx.inline_slow_mem and size >= 1 and ctx.isStraddlePc(pc)) {
        emitVecLeafStraddle(ctx, pc, true, false, size, vt, 0);
        return;
    }
    if (!ctx.inline_slow_mem and !ctx.isTlbFillPc(pc)) {
        emitTlbProbeMiss(ctx, true, bytes);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, true, false);
        b.end();
        emitComputeHptrOnStack(ctx, true);
        ctx.getV(vt);
        b.v128StoreLane(size, 0, 0, 0);
        return;
    }
    emitTlbProbe(ctx, true, bytes);
    b.ifHot(.void);
    emitComputeHptr(ctx, true);
    b.localGet(EmitCtx.l_hptr);
    ctx.getV(vt);
    b.v128StoreLane(size, 0, 0, 0);
    b.else_();
    b.localGet(EmitCtx.p_jit);
    b.u64Const(pc);
    b.i64Store(3, off_exit_pc);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    ctx.getV(vt);
    b.i64x2ExtractLane(0);
    b.u32Const(@as(u32, size));
    b.u32Const(ctx.helpers.store_slow);
    b.callIndirect(W.TypeIdx.store_slow);
    b.ifCold(.void);
    ctx.emitFaultExitFromHelper(pc);
    b.end();
    b.end();
}

/// Emit 128-bit SIMD store from `v_loc[vt]` to `l_va`.
fn emitStore128(ctx: *EmitCtx, pc: u64, vt: u5, ptr_loc: ?u32, hoist_off: u32) void {
    const b = &ctx.buf;
    if (ptr_loc) |pl| {
        b.localGet(pl);
        ctx.getV(vt);
        b.v128Store(0, hoist_off);
        return;
    }
    if (!ctx.inline_slow_mem and ctx.isStraddlePc(pc)) {
        emitVecLeafStraddle(ctx, pc, true, false, 4, vt, 0);
        return;
    }
    if (!ctx.inline_slow_mem and !ctx.isTlbFillPc(pc)) {
        emitTlbProbeMiss(ctx, true, 16);
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, true, false);
        b.end();
        emitComputeHptrOnStack(ctx, true);
        ctx.getV(vt);
        b.v128Store(0, 0);
        return;
    }
    emitTlbProbe(ctx, true, 16);
    b.ifHot(.void);
    emitComputeHptr(ctx, true);
    b.localGet(EmitCtx.l_hptr);
    ctx.getV(vt);
    b.v128Store(0, 0);
    b.else_();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.u32Const(4096 - 16);
    b.i32LeU();
    b.if_(.void);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.i32Const(1);
    b.u32Const(ctx.helpers.fill_tlb);
    b.callIndirect(W.TypeIdx.fill_tlb);
    b.i32Eqz();
    b.ifCold(.void);
    ctx.emitFaultExit(pc);
    b.end();
    emitComputeHptrOnStack(ctx, true);
    ctx.getV(vt);
    b.v128Store(0, 0);
    b.else_();
    b.localGet(EmitCtx.p_jit);
    ctx.getV(vt);
    b.v128Store(4, off_temp_v128);
    b.localGet(EmitCtx.p_jit);
    b.u64Const(pc);
    b.i64Store(3, off_exit_pc);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.localGet(EmitCtx.p_jit);
    b.u32Const(off_temp_v128);
    b.i32Add();
    b.i32Const(0);
    b.u32Const(ctx.helpers.st128_slow);
    b.callIndirect(W.TypeIdx.mem128_slow);
    b.ifCold(.void);
    ctx.emitFaultExitFromHelper(pc);
    b.end();
    b.end();
    b.end();
}

/// Try to emit any AArch64 load/store, pair, acquire/release, LSE atomic, or cache op.
pub fn tryEmit(ctx: *EmitCtx, pc: u64, insn: u32) bool {
    @setEvalBranchQuota(10000);
    const b = &ctx.buf;

    // ---- Cache maintenance: DC CVAU / DC CVAC / DC CIVAC / IC IVAU / DC ZVA -
    if (ctx.uci_enabled and (insn & 0xffff_ffe0) == 0xd50b_7b20) {
        // DC CVAU, Xt -> architectural NOP when CTR_EL0.IDC == 1!
        return true;
    }
    if (ctx.uci_enabled and
        ((insn & 0xffff_ffe0) == 0xd50b_7a20 or // DC CVAC
            (insn & 0xffff_ffe0) == 0xd50b_7c20 or // DC CVAP
            (insn & 0xffff_ffe0) == 0xd50b_7d20 or // DC CVADP
            (insn & 0xffff_ffe0) == 0xd50b_7e20 or // DC CIVAC
            (!ctx.smp_active and (insn & 0xffff_ffe0) == 0xd50b_7520))) // IC IVAU (single-core!)
    {
        // Only requires read translation check (no cache to flush in coherent Wasm RAM).
        const rt_reg: u5 = @truncate(insn & 0x1f);
        ctx.getX(rt_reg);
        b.localSet(EmitCtx.l_va);
        if (!ctx.inline_slow_mem) {
            emitTlbProbeMiss(ctx, false, 1);
            b.ifCold(.void);
            ctx.emitTlbMissExit(pc, false, false);
            b.end();
            return true;
        }
        emitTlbProbe(ctx, false, 1);
        b.i32Eqz();
        b.ifCold(.void);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_mem);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_va);
        b.i32Const(0);
        b.u32Const(ctx.helpers.fill_tlb);
        b.callIndirect(W.TypeIdx.fill_tlb);
        b.i32Eqz();
        b.ifCold(.void);
        ctx.emitFaultExit(pc);
        b.end();
        b.end();
        return true;
    }
    // Fast inline SMP `IC IVAU, Xt`: 63/64 cache lines per 4 KiB page match `last_ic_vpage`
    // + `tlb_r` hit -> zero helper call, zero spill! New pages invoke lightweight `helperIcIvau`.
    if (ctx.uci_enabled and ctx.smp_active and (insn & 0xffff_ffe0) == 0xd50b_7520) {
        const rt_reg: u5 = @truncate(insn & 0x1f);
        ctx.getX(rt_reg);
        b.localTee(EmitCtx.l_va);
        b.u64Const(~@as(u64, 0xfff));
        b.i64And();
        b.localGet(EmitCtx.p_jit);
        b.i64Load(3, off_last_ic_vpage);
        b.i64Eq();
        emitTlbProbe(ctx, false, 1);
        b.i32And();
        b.i32Eqz();
        b.if_(.void);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_mem);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_va);
        b.u32Const(ctx.helpers.ic_ivau);
        b.callIndirect(W.TypeIdx.dc_zva);
        b.ifCold(.void);
        ctx.emitFaultExit(pc);
        b.end();
        b.end();
        return true;
    }
    if ((insn & 0xffff_ffe0) == 0xd50b_7420) {
        // DC ZVA, Xt (64-byte zero): `l_va` is 64-byte aligned so it NEVER straddles
        // a 4 KiB page. Fill `tlb_w` inline on miss so Linux `clear_page` zeroes every
        // newly-allocated 4 KiB page inside JIT without exiting to the interpreter!
        const rt_reg: u5 = @truncate(insn & 0x1f);
        if (ctx.el == 0) {
            // Trapped at EL0 while SCTLR_EL1.DZE is clear.
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_sctlr);
            b.u64Const(1 << 14);
            b.i64And();
            b.i64Eqz();
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
        }
        ctx.getX(rt_reg);
        b.u64Const(~@as(u64, 63));
        b.i64And();
        b.localSet(EmitCtx.l_va);
        emitTlbProbeMiss(ctx, true, 64);
        b.ifCold(.void);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_mem);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_va);
        b.i32Const(1); // is_write = 1
        b.u32Const(ctx.helpers.fill_tlb);
        b.callIndirect(W.TypeIdx.fill_tlb);
        b.i32Eqz();
        b.ifCold(.void);
        ctx.emitTlbMissExit(pc, true, false);
        b.end();
        b.end();
        emitComputeHptrOnStack(ctx, true);
        b.i32Const(0);
        b.i32Const(64);
        b.memoryFill();
        return true;
    }

    // ---- DMB (memory barrier) -----------------------------------------------
    if ((insn & 0xffff_f0ff) == 0xd503_30bf) {
        if (ctx.smp_active) b.atomicFence();
        return true;
    }

    // ---- Load/Store Unprivileged (LDTR/STTR, used by Linux copy_to/from_user)
    // Encoding: size[31:30] 111 0(V) 00 opc[23:22] 0 imm9[20:12] 10 Rn Rt
    if ((insn & 0x3f20_0c00) == 0x3800_0800) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const opc: u2 = @truncate((insn >> 22) & 3);
        if ((opc == 2 and size == 3) or (opc == 3 and size >= 2)) return false;
        const imm9_u: u64 = (insn >> 12) & 0x1ff;
        const imm9_s: i64 = @as(i64, @bitCast(imm9_u << 55)) >> 55;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const is_load = (opc != 0);
        const signed = (opc >= 2);
        const sx64 = (opc == 2);
        const bytes: u32 = @as(u32, 1) << size;

        emitSpAlignCheck(ctx, pc, rn);
        ctx.getXOrSp(rn);
        if (imm9_s != 0) {
            b.i64Const(imm9_s);
            b.i64Add();
        }
        b.localSet(EmitCtx.l_va);

        // Always probe/fill EL0 SoftTLB (LDTR/STTR always use unprivileged EL0 translation!).
        emitEnsureTlbAndHptrEl(ctx, pc, !is_load, bytes, true);
        if (is_load) {
            if (rt_reg != 31) {
                b.localGet(EmitCtx.l_hptr);
                emitDirectLoadOp(b, size, signed, sx64, 0);
                ctx.setX(rt_reg);
            }
        } else {
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rt_reg);
            emitDirectStoreOp(b, size, 0);
        }
        return true;
    }

    // ---- Load/Store Register (unsigned immediate): [Xn, #uimm * scale] ------
    if ((insn & 0x3b00_0000) == 0x3900_0000) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const imm12: u64 = (insn >> 10) & 0xfff;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);

        if (is_vec) {
            if (!ctx.has_simd) return false;
            if (size != 0 and (opc & 2) != 0) return false;
            const is_128 = (size == 0 and (opc & 2) != 0);
            const is_load = (opc & 1) != 0;
            const shift: u3 = if (is_128) 4 else size;
            const byte_off: u64 = imm12 << shift;
            emitSpAlignCheck(ctx, pc, rn);

            const hoist: ?CachedPtr = if (ctx.findHoisted(rn, !is_load, byte_off, @as(u32, 1) << shift)) |h|
                .{ .ptr_loc = EmitCtx.l_hoist_ptr0 + h.slot, .off = h.off }
            else
                resolveCoalescedPtr(ctx, pc);
            if (hoist == null) {
                ctx.getXOrSp(rn);
                if (byte_off != 0) {
                    b.u64Const(byte_off);
                    b.i64Add();
                }
                b.localSet(EmitCtx.l_va);
            }
            if (is_128) {
                if (is_load) {
                    emitLoad128(ctx, pc, rt_reg, if (hoist) |h| h.ptr_loc else null, if (hoist) |h| h.off else 0);
                } else {
                    emitStore128(ctx, pc, rt_reg, if (hoist) |h| h.ptr_loc else null, if (hoist) |h| h.off else 0);
                }
                return true;
            }
            if (is_load) {
                emitLoadVecScalar(ctx, pc, size, rt_reg, if (hoist) |h| h.ptr_loc else null, if (hoist) |h| h.off else 0);
            } else {
                emitStoreVecScalar(ctx, pc, size, rt_reg, if (hoist) |h| h.ptr_loc else null, if (hoist) |h| h.off else 0);
            }
            return true;
        }

        // GPR unsigned offset load/store
        // opc: 0=STR, 1=LDR, 2=LDRSx64, 3=LDRSx32 (for size==3, opc>=2 is PRFM/unallocated!)
        if (size == 3 and opc == 2) return true; // PRFM -> NOP!
        if (size == 3 and opc == 3) return false;
        if (size == 2 and opc == 3) return false; // unallocated
        const is_load = (opc != 0);
        const signed = (opc >= 2);
        const sx64 = (opc == 2);
        const byte_off: u64 = imm12 << size;
        emitSpAlignCheck(ctx, pc, rn);

        const hoist: ?CachedPtr = if (ctx.findHoisted(rn, !is_load, byte_off, @as(u32, 1) << size)) |h|
            .{ .ptr_loc = EmitCtx.l_hoist_ptr0 + h.slot, .off = h.off }
        else
            resolveCoalescedPtr(ctx, pc);
        if (hoist == null) {
            ctx.getXOrSp(rn);
            if (byte_off != 0) {
                b.u64Const(byte_off);
                b.i64Add();
            }
            b.localSet(EmitCtx.l_va);
        }

        if (is_load) {
            emitScalarLoadToReg(ctx, pc, size, signed, sx64, if (hoist) |h| h.ptr_loc else null, if (hoist) |h| h.off else 0, rt_reg);
        } else {
            emitScalarStoreReg(ctx, pc, size, if (hoist) |h| h.ptr_loc else null, if (hoist) |h| h.off else 0, rt_reg);
        }
        return true;
    }

    // ---- Load/Store Register (unscaled / post-index / pre-index) ------------
    if ((insn & 0x3b20_0000) == 0x3800_0000) {
        const mode: u2 = @truncate((insn >> 10) & 3);
        if (mode == 2) return false; // LDTR/STTR unprivileged -> fallback
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const simm9_raw: u64 = (insn >> 12) & 0x1ff;
        const simm9: i64 = @as(i64, @bitCast(simm9_raw << 55)) >> 55;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);

        if (is_vec) {
            if (!ctx.has_simd) return false;
            if (size != 0 and (opc & 2) != 0) return false;
            const is_128 = (size == 0 and (opc & 2) != 0);
            const is_load = (opc & 1) != 0;
            emitSpAlignCheck(ctx, pc, rn);
            const coal = resolveCoalescedPtr(ctx, pc);
            if (coal == null) {
                ctx.getXOrSp(rn);
                if (mode == 0 or mode == 3) {
                    if (simm9 != 0) {
                        b.i64Const(simm9);
                        b.i64Add();
                    }
                }
                b.localSet(EmitCtx.l_va);
            }
            if (is_128) {
                if (is_load) emitLoad128(ctx, pc, rt_reg, if (coal) |c| c.ptr_loc else null, if (coal) |c| c.off else 0) else emitStore128(ctx, pc, rt_reg, if (coal) |c| c.ptr_loc else null, if (coal) |c| c.off else 0);
            } else if (is_load) {
                emitLoadVecScalar(ctx, pc, size, rt_reg, if (coal) |c| c.ptr_loc else null, if (coal) |c| c.off else 0);
            } else {
                emitStoreVecScalar(ctx, pc, size, rt_reg, if (coal) |c| c.ptr_loc else null, if (coal) |c| c.off else 0);
            }
            if (mode == 1 or mode == 3) {
                ctx.getXOrSp(rn);
                b.i64Const(simm9);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        if (size == 3 and opc == 2 and mode == 0) return true; // PRFUM -> NOP
        if (size == 3 and opc >= 2) return false;
        if (size == 2 and opc == 3) return false;
        // Constrained unpredictable: writeback with rt == rn & rn != 31 -> let fallback handle
        if ((mode == 1 or mode == 3) and rn != 31 and rt_reg == rn) return false;

        const is_load = (opc != 0);
        const signed = (opc >= 2);
        const sx64 = (opc == 2);
        emitSpAlignCheck(ctx, pc, rn);

        const coal = resolveCoalescedPtr(ctx, pc);
        if (coal == null) {
            ctx.getXOrSp(rn);
            if (mode == 0 or mode == 3) {
                if (simm9 != 0) {
                    b.i64Const(simm9);
                    b.i64Add();
                }
            }
            b.localSet(EmitCtx.l_va);
        }

        if (is_load) {
            emitScalarLoadToReg(ctx, pc, size, signed, sx64, if (coal) |c| c.ptr_loc else null, if (coal) |c| c.off else 0, rt_reg);
        } else {
            emitScalarStoreReg(ctx, pc, size, if (coal) |c| c.ptr_loc else null, if (coal) |c| c.off else 0, rt_reg);
        }
        if (mode == 1 or mode == 3) {
            ctx.getXOrSp(rn);
            b.i64Const(simm9);
            b.i64Add();
            ctx.setXOrSp(rn);
        }
        return true;
    }

    // ---- Load/Store Register (register offset): [Xn, Xm/Wm, ext/shift] ------
    if ((insn & 0x3b20_0c00) == 0x3820_0800) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const option: u3 = @truncate((insn >> 13) & 7);
        const s_bit = ((insn >> 12) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        if (option != 2 and option != 3 and option != 6 and option != 7) return false;

        const is_128 = is_vec and size == 0 and (opc & 2) != 0;
        if (is_vec and (!ctx.has_simd or (size != 0 and (opc & 2) != 0))) return false;
        if (!is_vec and size == 3 and opc == 2) return true; // PRFM reg -> NOP
        if (!is_vec and ((size == 3 and opc == 3) or (size == 2 and opc == 3))) return false;

        const shift: u3 = if (s_bit) (if (is_128) @as(u3, 4) else @as(u3, size)) else 0;
        emitSpAlignCheck(ctx, pc, rn);

        // Check intra-block same-address reg-offset coalescing (e.g. `ldrh [x6, x1]` + `strh [x6, x1]`)!
        var reg_coal_ptr: ?u32 = null;
        if (!is_vec and ctx.mem_plan_active and ctx.cur_blk_idx < compiler.max_block_insns) {
            const p = ctx.mem_plan[ctx.cur_blk_idx];
            if (p.mode == .use) {
                reg_coal_ptr = EmitCtx.l_hoist_ptr0 + @as(u32, p.slot);
            } else if (p.mode == .reg_head) {
                ctx.getXOrSp(rn);
                ctx.getX(rm);
                switch (option) {
                    2 => {
                        b.u64Const(0xffff_ffff);
                        b.i64And();
                    },
                    3, 7 => {},
                    6 => b.i64Extend32S(),
                    else => unreachable,
                }
                if (shift != 0) {
                    b.i64Const(shift);
                    b.i64Shl();
                }
                b.i64Add();
                b.localSet(EmitCtx.l_va);
                const ptr_loc = EmitCtx.l_hoist_ptr0 + @as(u32, p.slot);
                if (!ctx.useInlineSlowMem(pc)) {
                    emitTlbProbeMiss(ctx, p.is_write, p.head_span);
                    b.ifCold(.void);
                    ctx.emitTlbMissExit(pc, p.is_write, true);
                    b.end();
                    emitComputeHptrOnStack(ctx, p.is_write);
                    b.localSet(ptr_loc);
                } else {
                    emitEnsureTlbAndHptr(ctx, pc, p.is_write, p.head_span);
                    b.localGet(EmitCtx.l_hptr);
                    b.localSet(ptr_loc);
                }
                reg_coal_ptr = ptr_loc;
            }
        }

        if (reg_coal_ptr == null) {
            ctx.getXOrSp(rn);
            if (rm == 31) {
                // offset is 0
            } else {
                ctx.getX(rm);
                switch (option) {
                    2 => { // UXTW
                        b.u64Const(0xffff_ffff);
                        b.i64And();
                    },
                    3, 7 => {}, // LSL / SXTX
                    6 => b.i64Extend32S(), // SXTW
                    else => unreachable,
                }
                if (shift != 0) {
                    b.i64Const(shift);
                    b.i64Shl();
                }
                b.i64Add();
            }
            b.localSet(EmitCtx.l_va);
        }

        if (is_vec) {
            const is_load = (opc & 1) != 0;
            if (is_128) {
                if (is_load) emitLoad128(ctx, pc, rt_reg, null, 0) else emitStore128(ctx, pc, rt_reg, null, 0);
            } else if (is_load) {
                emitLoadVecScalar(ctx, pc, size, rt_reg, null, 0);
            } else {
                emitStoreVecScalar(ctx, pc, size, rt_reg, null, 0);
            }
            return true;
        }

        const is_load = (opc != 0);
        const signed = (opc >= 2);
        const sx64 = (opc == 2);
        if (is_load) {
            emitScalarLoadToReg(ctx, pc, size, signed, sx64, reg_coal_ptr, 0, rt_reg);
        } else {
            emitScalarStoreReg(ctx, pc, size, reg_coal_ptr, 0, rt_reg);
        }
        return true;
    }

    // ---- Load Register (literal): LDR Wt/Xt/SWt/St/Dt/Qt, label -------------
    if ((insn & 0x3b00_0000) == 0x1800_0000) {
        const opc: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const imm19_raw: u64 = (insn >> 5) & 0x7_ffff;
        const imm19: i64 = @as(i64, @bitCast(imm19_raw << 45)) >> 45;
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const target = pc +% @as(u64, @bitCast(imm19 << 2));
        if (!is_vec and opc == 3) return true; // PRFM literal -> NOP
        if (is_vec and opc == 3) return false;
        if (is_vec and !ctx.has_simd) return false;

        b.u64Const(target);
        b.localSet(EmitCtx.l_va);

        if (is_vec) {
            if (opc == 2) {
                emitLoad128(ctx, pc, rt_reg, null, 0);
            } else {
                const sz: u2 = if (opc == 0) 2 else 3;
                emitLoadVecScalar(ctx, pc, sz, rt_reg, null, 0);
            }
            return true;
        }
        const sz: u2 = if (opc == 1) 3 else 2;
        const signed = (opc == 2);
        emitScalarLoad(ctx, pc, sz, signed, true, null, 0, EmitCtx.l_t64_0);
        if (rt_reg != 31) {
            b.localGet(EmitCtx.l_t64_0);
            ctx.setX(rt_reg);
        }
        return true;
    }

    // ---- Load/Store Pair: LDP / STP / LDPSW / LDNP / STNP -------------------
    if ((insn & 0x3a00_0000) == 0x2800_0000) {
        const opc: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const mode: u3 = @truncate((insn >> 23) & 7);
        // modes: 0=non-temporal (LDNP/STNP), 1=post-index, 2=signed-offset, 3=pre-index
        if (mode > 3) return false;
        const is_load = ((insn >> 22) & 1) != 0;
        const imm7_raw: u64 = (insn >> 15) & 0x7f;
        const imm7: i64 = @as(i64, @bitCast(imm7_raw << 57)) >> 57;
        const rt2: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt1: u5 = @truncate(insn & 0x1f);

        if (is_vec) {
            if (!ctx.has_simd or opc == 3) return false;
            const shift: u3 = @as(u3, opc) + 2; // 0->4B(S), 1->8B(D), 2->16B(Q)
            const elem_bytes: u32 = @as(u32, 1) << shift;
            const total_bytes: u32 = elem_bytes * 2;
            const byte_off: i64 = imm7 << shift;
            emitSpAlignCheck(ctx, pc, rn);

            if (resolveCoalescedPtr(ctx, pc)) |coal| {
                const ptr_loc = coal.ptr_loc;
                if (opc == 2) {
                    if (is_load) {
                        b.localGet(ptr_loc);
                        b.v128Load(0, coal.off);
                        ctx.setV(rt1);
                        b.localGet(ptr_loc);
                        b.v128Load(0, coal.off + 16);
                        ctx.setV(rt2);
                    } else {
                        b.localGet(ptr_loc);
                        ctx.getV(rt1);
                        b.v128Store(0, coal.off);
                        b.localGet(ptr_loc);
                        ctx.getV(rt2);
                        b.v128Store(0, coal.off + 16);
                    }
                } else {
                    const sz: u2 = if (opc == 0) 2 else 3;
                    if (is_load) {
                        b.localGet(ptr_loc);
                        if (opc == 0) b.v128Load32Zero(0, coal.off) else b.v128Load64Zero(0, coal.off);
                        ctx.setV(rt1);
                        b.localGet(ptr_loc);
                        if (opc == 0) b.v128Load32Zero(0, coal.off + elem_bytes) else b.v128Load64Zero(0, coal.off + elem_bytes);
                        ctx.setV(rt2);
                    } else {
                        b.localGet(ptr_loc);
                        ctx.getV(rt1);
                        b.v128StoreLane(sz, 0, coal.off, 0);
                        b.localGet(ptr_loc);
                        ctx.getV(rt2);
                        b.v128StoreLane(sz, 0, coal.off + elem_bytes, 0);
                    }
                }
                if (mode == 1 or mode == 3) {
                    ctx.getXOrSp(rn);
                    b.i64Const(byte_off);
                    b.i64Add();
                    ctx.setXOrSp(rn);
                }
                return true;
            }

            ctx.getXOrSp(rn);
            if (mode != 1 and byte_off != 0) {
                b.i64Const(byte_off);
                b.i64Add();
            }
            b.localSet(EmitCtx.l_va);

            if (!ctx.inline_slow_mem and ctx.isStraddlePc(pc)) {
                emitVecLeafStraddle(ctx, pc, !is_load, true, @as(u3, opc) + 2, rt1, rt2);
            } else if (!ctx.useInlineSlowMem(pc)) {
                emitTlbProbeMiss(ctx, !is_load, total_bytes);
                b.ifCold(.void);
                ctx.emitTlbMissExit(pc, !is_load, false);
                b.end();
                emitComputeHptr(ctx, !is_load);
                if (opc == 2) {
                    if (is_load) {
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 0);
                        ctx.setV(rt1);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 16);
                        ctx.setV(rt2);
                    } else {
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(rt1);
                        b.v128Store(0, 0);
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(rt2);
                        b.v128Store(0, 16);
                    }
                } else {
                    const sz: u2 = if (opc == 0) 2 else 3;
                    if (is_load) {
                        b.localGet(EmitCtx.l_hptr);
                        if (opc == 0) b.v128Load32Zero(0, 0) else b.v128Load64Zero(0, 0);
                        ctx.setV(rt1);
                        b.localGet(EmitCtx.l_hptr);
                        if (opc == 0) b.v128Load32Zero(0, elem_bytes) else b.v128Load64Zero(0, elem_bytes);
                        ctx.setV(rt2);
                    } else {
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(rt1);
                        b.v128StoreLane(sz, 0, 0, 0);
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(rt2);
                        b.v128StoreLane(sz, 0, elem_bytes, 0);
                    }
                }
            } else if (opc == 2) {
                // LDP/STP Q (32 bytes total!) with SoftTLB fill + page-crossing LDP Q support!
                emitTlbProbe(ctx, !is_load, 32);
                b.ifHot(.void);
                emitComputeHptr(ctx, !is_load);
                if (is_load) {
                    b.localGet(EmitCtx.l_hptr);
                    b.v128Load(0, 0);
                    ctx.setV(rt1);
                    b.localGet(EmitCtx.l_hptr);
                    b.v128Load(0, 16);
                    ctx.setV(rt2);
                } else {
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt1);
                    b.v128Store(0, 0);
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt2);
                    b.v128Store(0, 16);
                }
                b.else_();
                // Check in-page first: fill SoftTLB and execute natively!
                b.localGet(EmitCtx.l_va);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.u32Const(4096 - 32);
                b.i32LeU();
                b.if_(.void);
                b.localGet(EmitCtx.p_cpu);
                b.localGet(EmitCtx.p_mem);
                b.localGet(EmitCtx.p_jit);
                b.localGet(EmitCtx.l_va);
                b.i32Const(if (is_load) 0 else 1);
                b.u32Const(ctx.helpers.fill_tlb);
                b.callIndirect(W.TypeIdx.fill_tlb);
                b.i32Eqz();
                b.ifCold(.void);
                ctx.emitFaultExit(pc);
                b.end();
                emitComputeHptr(ctx, !is_load);
                if (is_load) {
                    b.localGet(EmitCtx.l_hptr);
                    b.v128Load(0, 0);
                    ctx.setV(rt1);
                    b.localGet(EmitCtx.l_hptr);
                    b.v128Load(0, 16);
                    ctx.setV(rt2);
                } else {
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt1);
                    b.v128Store(0, 0);
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt2);
                    b.v128Store(0, 16);
                }
                b.else_();
                if (is_load) {
                    // Page-crossing LDP Q: read both halves via ld128_slow before committing rt1/rt2!
                    b.localGet(EmitCtx.p_jit);
                    b.u64Const(pc);
                    b.i64Store(3, off_exit_pc);
                    b.localGet(EmitCtx.p_cpu);
                    b.localGet(EmitCtx.p_mem);
                    b.localGet(EmitCtx.p_jit);
                    b.localGet(EmitCtx.l_va);
                    b.localGet(EmitCtx.p_jit);
                    b.u32Const(off_temp_v128);
                    b.i32Add();
                    b.i32Const(0);
                    b.u32Const(ctx.helpers.ld128_slow);
                    b.callIndirect(W.TypeIdx.mem128_slow);
                    b.ifCold(.void);
                    ctx.emitFaultExit(pc);
                    b.end();
                    b.localGet(EmitCtx.p_jit);
                    b.v128Load(4, off_temp_v128);
                    b.localSet(ctx.v_tmp0);

                    b.localGet(EmitCtx.p_cpu);
                    b.localGet(EmitCtx.p_mem);
                    b.localGet(EmitCtx.p_jit);
                    b.localGet(EmitCtx.l_va);
                    b.u64Const(16);
                    b.i64Add();
                    b.localGet(EmitCtx.p_jit);
                    b.u32Const(off_temp_v128);
                    b.i32Add();
                    b.i32Const(0);
                    b.u32Const(ctx.helpers.ld128_slow);
                    b.callIndirect(W.TypeIdx.mem128_slow);
                    b.ifCold(.void);
                    ctx.emitFaultExit(pc);
                    b.end();
                    b.localGet(ctx.v_tmp0);
                    ctx.setV(rt1);
                    b.localGet(EmitCtx.p_jit);
                    b.v128Load(4, off_temp_v128);
                    ctx.setV(rt2);
                } else {
                    // Page-crossing STP Q: write 32 bytes atomically via st128_slow (meta=1)!
                    b.localGet(EmitCtx.p_jit);
                    ctx.getV(rt1);
                    b.v128Store(4, off_temp_v128);
                    b.localGet(EmitCtx.p_jit);
                    ctx.getV(rt2);
                    b.v128Store(4, off_temp_v128 + 16);
                    b.localGet(EmitCtx.p_jit);
                    b.u64Const(pc);
                    b.i64Store(3, off_exit_pc);
                    b.localGet(EmitCtx.p_cpu);
                    b.localGet(EmitCtx.p_mem);
                    b.localGet(EmitCtx.p_jit);
                    b.localGet(EmitCtx.l_va);
                    b.localGet(EmitCtx.p_jit);
                    b.u32Const(off_temp_v128);
                    b.i32Add();
                    b.i32Const(1); // meta=1 -> 32-byte atomic pair store!
                    b.u32Const(ctx.helpers.st128_slow);
                    b.callIndirect(W.TypeIdx.mem128_slow);
                    b.ifCold(.void);
                    ctx.emitFaultExit(pc);
                    b.end();
                }
                b.end();
                b.end();
            } else {
                const sz: u2 = if (opc == 0) 2 else 3;
                emitTlbProbe(ctx, !is_load, total_bytes);
                b.ifHot(.void);
                emitComputeHptr(ctx, !is_load);
                if (is_load) {
                    b.localGet(EmitCtx.l_hptr);
                    if (opc == 0) b.v128Load32Zero(0, 0) else b.v128Load64Zero(0, 0);
                    ctx.setV(rt1);
                    b.localGet(EmitCtx.l_hptr);
                    if (opc == 0) b.v128Load32Zero(0, elem_bytes) else b.v128Load64Zero(0, elem_bytes);
                    ctx.setV(rt2);
                } else {
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt1);
                    b.i64x2ExtractLane(0);
                    emitDirectStoreOp(b, sz, 0);
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt2);
                    b.i64x2ExtractLane(0);
                    emitDirectStoreOp(b, sz, elem_bytes);
                }
                b.else_();
                b.localGet(EmitCtx.l_va);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.u32Const(4096 - total_bytes);
                b.i32LeU();
                b.if_(.void);
                b.localGet(EmitCtx.p_cpu);
                b.localGet(EmitCtx.p_mem);
                b.localGet(EmitCtx.p_jit);
                b.localGet(EmitCtx.l_va);
                b.i32Const(if (is_load) 0 else 1);
                b.u32Const(ctx.helpers.fill_tlb);
                b.callIndirect(W.TypeIdx.fill_tlb);
                b.i32Eqz();
                b.ifCold(.void);
                ctx.emitFaultExit(pc);
                b.end();
                emitComputeHptr(ctx, !is_load);
                if (is_load) {
                    b.localGet(EmitCtx.l_hptr);
                    if (opc == 0) b.v128Load32Zero(0, 0) else b.v128Load64Zero(0, 0);
                    ctx.setV(rt1);
                    b.localGet(EmitCtx.l_hptr);
                    if (opc == 0) b.v128Load32Zero(0, elem_bytes) else b.v128Load64Zero(0, elem_bytes);
                    ctx.setV(rt2);
                } else {
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt1);
                    b.i64x2ExtractLane(0);
                    emitDirectStoreOp(b, sz, 0);
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(rt2);
                    b.i64x2ExtractLane(0);
                    emitDirectStoreOp(b, sz, elem_bytes);
                }
                b.else_();
                if (is_load) {
                    // Page-crossing LDP S/D: load both lanes via load_slow before committing rt1/rt2!
                    b.localGet(EmitCtx.p_jit);
                    b.u64Const(pc);
                    b.i64Store(3, off_exit_pc);
                    b.localGet(EmitCtx.p_cpu);
                    b.localGet(EmitCtx.p_mem);
                    b.localGet(EmitCtx.p_jit);
                    b.localGet(EmitCtx.l_va);
                    b.u32Const(@as(u32, sz));
                    b.u32Const(ctx.helpers.load_slow);
                    b.callIndirect(W.TypeIdx.load_slow);
                    b.localSet(EmitCtx.l_t64_0);
                    b.localGet(EmitCtx.p_jit);
                    b.i32Load(2, off_faulted);
                    b.ifCold(.void);
                    ctx.emitFaultExit(pc);
                    b.end();
                    b.localGet(EmitCtx.p_cpu);
                    b.localGet(EmitCtx.p_mem);
                    b.localGet(EmitCtx.p_jit);
                    b.localGet(EmitCtx.l_va);
                    b.u64Const(elem_bytes);
                    b.i64Add();
                    b.u32Const(@as(u32, sz));
                    b.u32Const(ctx.helpers.load_slow);
                    b.callIndirect(W.TypeIdx.load_slow);
                    b.localSet(EmitCtx.l_t64_1);
                    b.localGet(EmitCtx.p_jit);
                    b.i32Load(2, off_faulted);
                    b.ifCold(.void);
                    ctx.emitFaultExit(pc);
                    b.end();
                    b.v128Const(0, 0);
                    b.localGet(EmitCtx.l_t64_0);
                    b.i64x2ReplaceLane(0);
                    ctx.setV(rt1);
                    b.v128Const(0, 0);
                    b.localGet(EmitCtx.l_t64_1);
                    b.i64x2ReplaceLane(0);
                    ctx.setV(rt2);
                } else {
                    // Page-crossing STP S/D: atomic 8B/16B store via st128_slow!
                    b.localGet(EmitCtx.p_jit);
                    ctx.getV(rt1);
                    b.i64x2ExtractLane(0);
                    emitDirectStoreOp(b, sz, off_temp_v128);
                    b.localGet(EmitCtx.p_jit);
                    ctx.getV(rt2);
                    b.i64x2ExtractLane(0);
                    emitDirectStoreOp(b, sz, off_temp_v128 + elem_bytes);
                    b.localGet(EmitCtx.p_jit);
                    b.u64Const(pc);
                    b.i64Store(3, off_exit_pc);
                    b.localGet(EmitCtx.p_cpu);
                    b.localGet(EmitCtx.p_mem);
                    b.localGet(EmitCtx.p_jit);
                    b.localGet(EmitCtx.l_va);
                    b.localGet(EmitCtx.p_jit);
                    b.u32Const(off_temp_v128);
                    b.i32Add();
                    b.i32Const(if (opc == 0) 2 else 0);
                    b.u32Const(ctx.helpers.st128_slow);
                    b.callIndirect(W.TypeIdx.mem128_slow);
                    b.ifCold(.void);
                    ctx.emitFaultExit(pc);
                    b.end();
                }
                b.end();
                b.end();
            }
            if (mode == 1 or mode == 3) {
                ctx.getXOrSp(rn);
                b.i64Const(byte_off);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        // GPR LDP/STP/LDPSW (no non-temporal LDPSW: mode == 0 with opc == 1 is unallocated!)
        if (opc == 3 or (opc == 1 and (!is_load or mode == 0))) return false;
        // Constrained unpredictable cases -> let reference handle
        if (is_load and rt1 == rt2) return false;
        if ((mode == 1 or mode == 3) and rn != 31 and (rt1 == rn or rt2 == rn)) return false;

        const is64 = (opc == 2);
        const signed = (opc == 1);
        const sz: u2 = if (is64) 3 else 2;
        const elem_bytes: u32 = if (is64) 8 else 4;
        const total_bytes: u32 = elem_bytes * 2;
        const byte_off: i64 = imm7 << sz;
        emitSpAlignCheck(ctx, pc, rn);

        if (resolveCoalescedPtr(ctx, pc)) |coal| {
            const ptr_loc = coal.ptr_loc;
            if (is_load) {
                b.localGet(ptr_loc);
                emitDirectLoadOp(b, sz, signed, true, coal.off);
                b.localSet(EmitCtx.l_t64_0);
                b.localGet(ptr_loc);
                emitDirectLoadOp(b, sz, signed, true, coal.off + elem_bytes);
                b.localSet(EmitCtx.l_t64_1);
                if (rt1 != 31) {
                    b.localGet(EmitCtx.l_t64_0);
                    ctx.setX(rt1);
                }
                if (rt2 != 31) {
                    b.localGet(EmitCtx.l_t64_1);
                    ctx.setX(rt2);
                }
            } else {
                b.localGet(ptr_loc);
                ctx.getX(rt1);
                emitDirectStoreOp(b, sz, coal.off);
                b.localGet(ptr_loc);
                ctx.getX(rt2);
                emitDirectStoreOp(b, sz, coal.off + elem_bytes);
            }
            if (mode == 1 or mode == 3) {
                ctx.getXOrSp(rn);
                b.i64Const(byte_off);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        // Single SoftTLB fast path covering BOTH words atomically (zero partial fault!).
        // On miss/page-crossing, call slow helper for word 0 (to fill SoftTLB) OR
        // re-exec exact instruction on page-cross/fault!
        ctx.getXOrSp(rn);
        if (mode != 1 and byte_off != 0) {
            b.i64Const(byte_off);
            b.i64Add();
        }
        b.localSet(EmitCtx.l_va);

        if (!ctx.inline_slow_mem and ctx.isStraddlePc(pc)) {
            emitScalarPairLeafStraddle(ctx, pc, !is_load, sz, signed, rt1, rt2);
            if (mode == 1 or mode == 3) {
                ctx.getXOrSp(rn);
                b.i64Const(byte_off);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        if (!ctx.useInlineSlowMem(pc)) {
            emitTlbProbeMiss(ctx, !is_load, total_bytes);
            b.ifCold(.void);
            ctx.emitTlbMissExit(pc, !is_load, false);
            b.end();
            emitComputeHptr(ctx, !is_load);
            if (is_load) {
                b.localGet(EmitCtx.l_hptr);
                emitDirectLoadOp(b, sz, signed, true, 0);
                b.localSet(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_hptr);
                emitDirectLoadOp(b, sz, signed, true, elem_bytes);
                b.localSet(EmitCtx.l_t64_1);
                if (rt1 != 31) {
                    b.localGet(EmitCtx.l_t64_0);
                    ctx.setX(rt1);
                }
                if (rt2 != 31) {
                    b.localGet(EmitCtx.l_t64_1);
                    ctx.setX(rt2);
                }
            } else {
                b.localGet(EmitCtx.l_hptr);
                ctx.getX(rt1);
                emitDirectStoreOp(b, sz, 0);
                b.localGet(EmitCtx.l_hptr);
                ctx.getX(rt2);
                emitDirectStoreOp(b, sz, elem_bytes);
            }
            if (mode == 1 or mode == 3) {
                ctx.getXOrSp(rn);
                b.i64Const(byte_off);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        emitTlbProbe(ctx, !is_load, total_bytes);
        b.ifHot(.void);
        emitComputeHptr(ctx, !is_load);
        if (is_load) {
            b.localGet(EmitCtx.l_hptr);
            emitDirectLoadOp(b, sz, signed, true, 0);
            b.localSet(EmitCtx.l_t64_0);
            b.localGet(EmitCtx.l_hptr);
            emitDirectLoadOp(b, sz, signed, true, elem_bytes);
            b.localSet(EmitCtx.l_t64_1);
        } else {
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rt1);
            emitDirectStoreOp(b, sz, 0);
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rt2);
            emitDirectStoreOp(b, sz, elem_bytes);
        }
        b.else_();
        if (is_load) {
            // Load both words via load_slow (handles single-page SoftTLB fill AND page-crossing cleanly!).
            // Neither rt1, rt2, nor rn is modified until BOTH words succeed with faulted == 0.
            b.localGet(EmitCtx.p_jit);
            b.u64Const(pc);
            b.i64Store(3, off_exit_pc);
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.p_mem);
            b.localGet(EmitCtx.p_jit);
            b.localGet(EmitCtx.l_va);
            b.u32Const(@as(u32, sz) | (if (signed) @as(u32, 4) else 0));
            b.u32Const(ctx.helpers.load_slow);
            b.callIndirect(W.TypeIdx.load_slow);
            b.localSet(EmitCtx.l_t64_0);
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_faulted);
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.p_mem);
            b.localGet(EmitCtx.p_jit);
            b.localGet(EmitCtx.l_va);
            b.u64Const(elem_bytes);
            b.i64Add();
            b.u32Const(@as(u32, sz) | (if (signed) @as(u32, 4) else 0));
            b.u32Const(ctx.helpers.load_slow);
            b.callIndirect(W.TypeIdx.load_slow);
            b.localSet(EmitCtx.l_t64_1);
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_faulted);
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
        } else {
            // For STP miss: if in-page -> fill SoftTLB once & store directly;
            // if page-crossing -> atomic 8B/16B store via st128_slow (zero fault exits when mapped!).
            b.localGet(EmitCtx.l_va);
            b.i32WrapI64();
            b.i32Const(0xfff);
            b.i32And();
            b.u32Const(4096 - total_bytes);
            b.i32LeU();
            b.if_(.void);
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.p_mem);
            b.localGet(EmitCtx.p_jit);
            b.localGet(EmitCtx.l_va);
            b.i32Const(1);
            b.u32Const(ctx.helpers.fill_tlb);
            b.callIndirect(W.TypeIdx.fill_tlb);
            b.i32Eqz();
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
            emitComputeHptr(ctx, true);
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rt1);
            emitDirectStoreOp(b, sz, 0);
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rt2);
            emitDirectStoreOp(b, sz, elem_bytes);
            b.else_();
            b.localGet(EmitCtx.p_jit);
            ctx.getX(rt1);
            emitDirectStoreOp(b, sz, off_temp_v128);
            b.localGet(EmitCtx.p_jit);
            ctx.getX(rt2);
            emitDirectStoreOp(b, sz, off_temp_v128 + elem_bytes);
            b.localGet(EmitCtx.p_jit);
            b.u64Const(pc);
            b.i64Store(3, off_exit_pc);
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.p_mem);
            b.localGet(EmitCtx.p_jit);
            b.localGet(EmitCtx.l_va);
            b.localGet(EmitCtx.p_jit);
            b.u32Const(off_temp_v128);
            b.i32Add();
            b.i32Const(if (is64) 0 else 2);
            b.u32Const(ctx.helpers.st128_slow);
            b.callIndirect(W.TypeIdx.mem128_slow);
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
            b.end();
        }
        b.end();

        if (is_load) {
            if (rt1 != 31) {
                b.localGet(EmitCtx.l_t64_0);
                ctx.setX(rt1);
            }
            if (rt2 != 31) {
                b.localGet(EmitCtx.l_t64_1);
                ctx.setX(rt2);
            }
        }
        if (mode == 1 or mode == 3) {
            ctx.getXOrSp(rn);
            b.i64Const(byte_off);
            b.i64Add();
            ctx.setXOrSp(rn);
        }
        return true;
    }

    // ---- AdvSIMD Structure Load/Store: LD1..LD4/ST1..ST4 (multiple, single-lane & replicate)
    if (ctx.has_simd and (insn & 0xbe00_0000) == 0x0c00_0000) {
        const q = ((insn >> 30) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt0: u5 = @truncate(insn & 0x1f);

        if ((insn & 0xbf00_0000) == 0x0d00_0000) {
            // Single-element LD1..LD4 / ST1..ST4 and LD1R..LD4R (exact match to aarch64_cpu.execVectorSingleStructure)
            const post = ((insn >> 23) & 1) != 0;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            if (!post and rm != 0) return false;
            const is_load = ((insn >> 22) & 1) != 0;
            const opcode: u3 = @truncate((insn >> 13) & 0x7);
            const s_bit: u8 = @truncate((insn >> 12) & 1);
            const sz_bits: u2 = @truncate((insn >> 10) & 3);
            const selem: u32 = (((@as(u32, opcode & 1) << 1) | ((insn >> 21) & 1)) + 1);
            const q_u8: u8 = if (q) 1 else 0;

            var scale: u2 = @truncate(opcode >> 1);
            var replicate = false;
            var lane_idx: u8 = 0;
            switch (scale) {
                0 => lane_idx = (q_u8 << 3) | (s_bit << 2) | sz_bits,
                1 => {
                    if ((sz_bits & 1) != 0) return false;
                    lane_idx = (q_u8 << 2) | (s_bit << 1) | (sz_bits >> 1);
                },
                2 => {
                    if ((sz_bits & 2) != 0) return false;
                    if ((sz_bits & 1) == 0) {
                        lane_idx = (q_u8 << 1) | s_bit;
                    } else {
                        if (s_bit != 0) return false;
                        lane_idx = q_u8;
                        scale = 3;
                    }
                },
                3 => {
                    if (!is_load or s_bit != 0) return false;
                    scale = sz_bits;
                    replicate = true;
                },
            }
            const elem_bytes: u32 = @as(u32, 1) << scale;
            const total_bytes: u32 = selem * elem_bytes;
            emitSpAlignCheck(ctx, pc, rn);
            ctx.getXOrSp(rn);
            b.localSet(EmitCtx.l_va);
            emitEnsureTlbAndHptr(ctx, pc, !is_load, total_bytes);

            var reg = rt0;
            for (0..selem) |elem| {
                const off: u32 = @intCast(elem * elem_bytes);
                if (replicate) {
                    b.localGet(EmitCtx.l_hptr);
                    if (scale == 3 and !q) {
                        b.v128Load64Zero(0, off);
                    } else {
                        b.v128LoadSplat(scale, 0, off);
                        if (!q) {
                            b.i64Const(0);
                            b.i64x2ReplaceLane(1);
                        }
                    }
                    ctx.setV(reg);
                } else if (is_load) {
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(reg);
                    b.v128LoadLane(scale, 0, off, lane_idx);
                    ctx.setV(reg);
                } else {
                    b.localGet(EmitCtx.l_hptr);
                    ctx.getV(reg);
                    b.v128StoreLane(scale, 0, off, lane_idx);
                }
                reg +%= 1;
            }
            if (post) {
                ctx.getXOrSp(rn);
                if (rm == 31) b.u64Const(total_bytes) else ctx.getX(rm);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        // LD1/ST1..LD4/ST4 multiple structures
        const post = ((insn >> 23) & 1) != 0;
        const is_load = ((insn >> 22) & 1) != 0;
        if (post and ((insn >> 21) & 1) != 0) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        if (!post and ((insn >> 16) & 0x3f) != 0) return false;
        const opcode: u4 = @truncate((insn >> 12) & 0xf);
        const esize_log2: u2 = @truncate((insn >> 10) & 3);
        const StructKind = enum { ld1, ld2, ld3, ld4 };
        const skind: StructKind = switch (opcode) {
            0b0111, 0b1010, 0b0110, 0b0010 => .ld1,
            0b1000 => .ld2,
            0b0100 => .ld3,
            0b0000 => .ld4,
            else => return false,
        };
        if (skind != .ld1 and esize_log2 == 3 and !q) return false;
        const nregs: u32 = switch (opcode) {
            0b0111 => 1,
            0b1010, 0b1000 => 2,
            0b0110, 0b0100 => 3,
            0b0010, 0b0000 => 4,
            else => unreachable,
        };
        const reg_bytes: u32 = if (q) 16 else 8;
        const total_bytes: u32 = nregs * reg_bytes;
        emitSpAlignCheck(ctx, pc, rn);
        ctx.getXOrSp(rn);
        b.localSet(EmitCtx.l_va);
        const straddles = ctx.useInlineSlowMem(pc) or ctx.isStraddlePc(pc);
        if (straddles) {
            emitStructStraddleHptr(ctx, pc, !is_load, total_bytes);
        } else {
            emitEnsureTlbAndHptr(ctx, pc, !is_load, total_bytes);
        }

        const esz: usize = @as(usize, 1) << esize_log2;
        const uzpMask = struct {
            fn make(elem_sz: usize, odd: bool) [16]u8 {
                var m: [16]u8 = undefined;
                const count = 16 / elem_sz;
                for (0..count) |e| {
                    const src_elem = 2 * e + @as(usize, if (odd) 1 else 0);
                    for (0..elem_sz) |bi| m[e * elem_sz + bi] = @intCast(src_elem * elem_sz + bi);
                }
                return m;
            }
        }.make;
        const zipMask = struct {
            fn make(elem_sz: usize, high: bool) [16]u8 {
                var m: [16]u8 = undefined;
                const half_elems = 8 / elem_sz;
                const base = if (high) half_elems else 0;
                for (0..half_elems) |e| {
                    for (0..elem_sz) |bi| {
                        m[(2 * e) * elem_sz + bi] = @intCast((base + e) * elem_sz + bi);
                        m[(2 * e + 1) * elem_sz + bi] = @intCast(16 + (base + e) * elem_sz + bi);
                    }
                }
                return m;
            }
        }.make;

        const r0_reg: u5 = rt0;
        const r1_reg: u5 = @truncate((@as(u32, rt0) + 1) & 31);
        const r2_reg: u5 = @truncate((@as(u32, rt0) + 2) & 31);
        const r3_reg: u5 = @truncate((@as(u32, rt0) + 3) & 31);

        switch (skind) {
            .ld1 => {
                var ri: u32 = 0;
                while (ri < nregs) : (ri += 1) {
                    const vreg: u5 = @truncate((@as(u32, rt0) + ri) & 31);
                    const off: u32 = ri * reg_bytes;
                    if (is_load) {
                        b.localGet(EmitCtx.l_hptr);
                        if (q) b.v128Load(0, off) else b.v128Load64Zero(0, off);
                        ctx.setV(vreg);
                    } else {
                        b.localGet(EmitCtx.l_hptr);
                        if (q) {
                            ctx.getV(vreg);
                            b.v128Store(0, off);
                        } else {
                            ctx.getV(vreg);
                            b.i64x2ExtractLane(0);
                            b.i64Store(0, off);
                        }
                    }
                }
            },
            .ld2 => {
                if (is_load) {
                    if (q) {
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 0);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 16);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzpMask(esz, false));
                        ctx.setV(r0_reg);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzpMask(esz, true));
                        ctx.setV(r1_reg);
                    } else {
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 0);
                        b.localSet(ctx.v_tmp0);
                        b.v128Const(0, 0);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzpMask(esz, false));
                        ctx.setV(r0_reg);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzpMask(esz, true));
                        ctx.setV(r1_reg);
                    }
                } else {
                    if (q) {
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(r0_reg);
                        ctx.getV(r1_reg);
                        b.i8x16Shuffle(zipMask(esz, false));
                        b.v128Store(0, 0);
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(r0_reg);
                        ctx.getV(r1_reg);
                        b.i8x16Shuffle(zipMask(esz, true));
                        b.v128Store(0, 16);
                    } else {
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(r0_reg);
                        ctx.getV(r1_reg);
                        b.i8x16Shuffle(zipMask(esz, false));
                        b.v128Store(0, 0);
                    }
                }
            },
            .ld3 => {
                if (is_load) {
                    if (q) {
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 0);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 16);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 32);
                        ctx.setV(r2_reg); // hold raw2 temporarily in r2_reg (distinct from r0_reg/r1_reg!)
                        const dst_regs = [3]u5{ r0_reg, r1_reg, r2_reg };
                        const elems = 16 / esz;
                        for (0..3) |k| {
                            var m01: [16]u8 = @splat(0);
                            var m2: [16]u8 = undefined;
                            for (0..elems) |e| {
                                const src_base = (3 * e + k) * esz;
                                for (0..esz) |bi| {
                                    const d = e * esz + bi;
                                    const s = src_base + bi;
                                    if (s < 32) {
                                        m01[d] = @intCast(s);
                                        m2[d] = @intCast(d);
                                    } else {
                                        m2[d] = @intCast(16 + (s - 32));
                                    }
                                }
                            }
                            b.localGet(ctx.v_tmp0);
                            b.localGet(ctx.v_tmp1);
                            b.i8x16Shuffle(m01);
                            ctx.getV(r2_reg);
                            b.i8x16Shuffle(m2);
                            ctx.setV(dst_regs[k]);
                        }
                    } else {
                        // q == 0: 24 bytes -> 16B in v_tmp0, 8B+zero in v_tmp1
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 0);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load64Zero(0, 16);
                        b.localSet(ctx.v_tmp1);
                        const dst_regs = [3]u5{ r0_reg, r1_reg, r2_reg };
                        const elems = 8 / esz;
                        for (0..3) |k| {
                            var m: [16]u8 = @splat(24); // lane 24 in v_tmp1 is guaranteed 0!
                            for (0..elems) |e| {
                                const src_base = (3 * e + k) * esz;
                                for (0..esz) |bi| m[e * esz + bi] = @intCast(src_base + bi);
                            }
                            b.localGet(ctx.v_tmp0);
                            b.localGet(ctx.v_tmp1);
                            b.i8x16Shuffle(m);
                            ctx.setV(dst_regs[k]);
                        }
                    }
                } else {
                    const n_chunks: usize = if (q) 3 else 2;
                    for (0..n_chunks) |c| {
                        var m01: [16]u8 = @splat(0);
                        var m2: [16]u8 = @splat(0);
                        const chunk_bytes: usize = if (!q and c == 1) 8 else 16;
                        for (0..chunk_bytes) |i| {
                            const pos = c * 16 + i;
                            const elem_idx = pos / esz;
                            const bi = pos % esz;
                            const src_reg = elem_idx % 3;
                            const e = elem_idx / 3;
                            const sb = e * esz + bi;
                            if (src_reg == 0) {
                                m01[i] = @intCast(sb);
                                m2[i] = @intCast(i);
                            } else if (src_reg == 1) {
                                m01[i] = @intCast(16 + sb);
                                m2[i] = @intCast(i);
                            } else {
                                m2[i] = @intCast(16 + sb);
                            }
                        }
                        b.localGet(EmitCtx.l_hptr);
                        ctx.getV(r0_reg);
                        ctx.getV(r1_reg);
                        b.i8x16Shuffle(m01);
                        ctx.getV(r2_reg);
                        b.i8x16Shuffle(m2);
                        if (!q and c == 1) {
                            b.i64x2ExtractLane(0);
                            b.i64Store(0, 16);
                        } else {
                            b.v128Store(0, @intCast(c * 16));
                        }
                    }
                }
            },
            .ld4 => {
                const uzp0 = uzpMask(esz, false);
                const uzp1 = uzpMask(esz, true);
                const zip0 = zipMask(esz, false);
                const zip1 = zipMask(esz, true);
                if (is_load) {
                    if (q) {
                        // Radix-2 2-stage transpose using r0..r3 as intermediate storage!
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 0);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 16);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp0);
                        ctx.setV(r0_reg); // a02
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp1);
                        ctx.setV(r1_reg); // a13

                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 32);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 48);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp0);
                        ctx.setV(r2_reg); // b02
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp1);
                        ctx.setV(r3_reg); // b13

                        // Stage 2: (a02, b02) -> (v0, v2) and (a13, b13) -> (v1, v3)
                        ctx.getV(r0_reg);
                        b.localSet(ctx.v_tmp0);
                        ctx.getV(r2_reg);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp0);
                        ctx.setV(r0_reg);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp1);
                        ctx.setV(r2_reg);

                        ctx.getV(r1_reg);
                        b.localSet(ctx.v_tmp0);
                        ctx.getV(r3_reg);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp0);
                        ctx.setV(r1_reg);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp1);
                        ctx.setV(r3_reg);
                    } else {
                        // q == 0: 32 bytes -> 2 loads + 2-stage transpose with zero upper 64 bits!
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 0);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(EmitCtx.l_hptr);
                        b.v128Load(0, 16);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp0);
                        ctx.setV(r0_reg); // a02
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp1);
                        ctx.setV(r1_reg); // a13

                        b.v128Const(0, 0);
                        b.localSet(ctx.v_tmp1);
                        ctx.getV(r0_reg);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp0);
                        ctx.setV(r0_reg);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp1);
                        ctx.setV(r2_reg);

                        ctx.getV(r1_reg);
                        b.localSet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp0);
                        ctx.setV(r1_reg);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(uzp1);
                        ctx.setV(r3_reg);
                    }
                } else {
                    // ST4: inverse radix-2 transpose via zip1/zip2
                    ctx.getV(r0_reg);
                    ctx.getV(r2_reg);
                    b.i8x16Shuffle(zip0);
                    b.localSet(ctx.v_tmp0);
                    ctx.getV(r1_reg);
                    ctx.getV(r3_reg);
                    b.i8x16Shuffle(zip0);
                    b.localSet(ctx.v_tmp1);
                    b.localGet(EmitCtx.l_hptr);
                    b.localGet(ctx.v_tmp0);
                    b.localGet(ctx.v_tmp1);
                    b.i8x16Shuffle(zip0);
                    b.v128Store(0, 0);
                    b.localGet(EmitCtx.l_hptr);
                    b.localGet(ctx.v_tmp0);
                    b.localGet(ctx.v_tmp1);
                    b.i8x16Shuffle(zip1);
                    b.v128Store(0, 16);
                    if (q) {
                        ctx.getV(r0_reg);
                        ctx.getV(r2_reg);
                        b.i8x16Shuffle(zip1);
                        b.localSet(ctx.v_tmp0);
                        ctx.getV(r1_reg);
                        ctx.getV(r3_reg);
                        b.i8x16Shuffle(zip1);
                        b.localSet(ctx.v_tmp1);
                        b.localGet(EmitCtx.l_hptr);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(zip0);
                        b.v128Store(0, 32);
                        b.localGet(EmitCtx.l_hptr);
                        b.localGet(ctx.v_tmp0);
                        b.localGet(ctx.v_tmp1);
                        b.i8x16Shuffle(zip1);
                        b.v128Store(0, 48);
                    }
                }
            },
        }
        if (straddles and !is_load) emitStructStraddleStoreEnd(ctx);
        if (post) {
            ctx.getXOrSp(rn);
            if (rm == 31) b.u64Const(total_bytes) else ctx.getX(rm);
            b.i64Add();
            ctx.setXOrSp(rn);
        }
        return true;
    }

    // ---- Load/Store Exclusive: LDXR/LDAXR/STXR/STLXR (8/16/32/64-bit) -------
    if ((insn & 0x3fff_7c00) == 0x085f_7c00 or (insn & 0x3fe0_7c00) == 0x0800_7c00) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_load = ((insn >> 22) & 1) != 0;
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;
        emitSpAlignCheck(ctx, pc, rn);

        ctx.getXOrSp(rn);
        b.localSet(EmitCtx.l_va);

        // Require natural alignment for fast path (else exact reference fault/LSE2 handling)
        if (bytes > 1) {
            b.localGet(EmitCtx.l_va);
            b.i32WrapI64();
            b.u32Const(bytes - 1);
            b.i32And();
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
        }
        emitEnsureTlbAndHptr(ctx, pc, !is_load, bytes);

        if (is_load) {
            b.localGet(EmitCtx.l_hptr);
            if (ctx.smp_active) {
                switch (size) {
                    0 => b.i64AtomicLoad8U(0),
                    1 => b.i64AtomicLoad16U(1, 0),
                    2 => b.i64AtomicLoad32U(2, 0),
                    3 => b.i64AtomicLoad(3, 0),
                }
            } else {
                emitDirectLoadOp(b, size, false, false, 0);
            }
            b.localSet(EmitCtx.l_t64_0);
            // Set local exclusive monitor
            b.localGet(EmitCtx.p_cpu);
            b.i32Const(1);
            b.i32Store8(off_cpu_excl_valid);
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.l_va);
            b.i64Store(3, off_cpu_excl_addr);
            if (ctx.smp_active) {
                b.localGet(EmitCtx.p_cpu);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Store(3, off_cpu_excl_val);
            }
            if (rt_reg != 31) {
                b.localGet(EmitCtx.l_t64_0);
                ctx.setX(rt_reg);
            }
        } else {
            // Read Rt BEFORE writing Rs (in case rs == rt)!
            ctx.getX(rt_reg);
            b.localSet(EmitCtx.l_t64_0);
            // Check monitor match: exclusive_valid != 0 && (exclusive_addr >> 6) == (l_va >> 6)
            b.localGet(EmitCtx.p_cpu);
            b.i32Load8U(off_cpu_excl_valid);
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_excl_addr);
            b.i64Const(6);
            b.i64ShrU();
            b.localGet(EmitCtx.l_va);
            b.i64Const(6);
            b.i64ShrU();
            b.i64Eq();
            b.i32And();
            // Always clear exclusive monitor!
            b.localGet(EmitCtx.p_cpu);
            b.i32Const(0);
            b.i32Store8(off_cpu_excl_valid);

            b.if_(.i64);
            if (!ctx.smp_active) {
                b.localGet(EmitCtx.l_hptr);
                b.localGet(EmitCtx.l_t64_0);
                emitDirectStoreOp(b, size, 0);
                b.i64Const(0); // success = 0
            } else {
                // SMP: cmpxchg against exclusive_value!
                if (size == 3) {
                    b.localGet(EmitCtx.p_cpu);
                    b.i64Load(3, off_cpu_excl_val);
                    b.localSet(EmitCtx.l_t64_1);
                    b.localGet(EmitCtx.l_hptr);
                    b.localGet(EmitCtx.l_t64_1);
                    b.localGet(EmitCtx.l_t64_0);
                    b.atomicRmw(0x49, 3, 0); // i64.atomic.rmw.cmpxchg
                    b.localGet(EmitCtx.l_t64_1);
                    b.i64Ne(); // 0 if equal (success), 1 if mismatch (fail)!
                    b.i64ExtendI32U();
                } else {
                    b.localGet(EmitCtx.p_cpu);
                    b.i32Load(2, off_cpu_excl_val);
                    if (size == 0) {
                        b.u32Const(0xff);
                        b.i32And();
                    } else if (size == 1) {
                        b.u32Const(0xffff);
                        b.i32And();
                    }
                    b.localSet(EmitCtx.l_t32_0);
                    b.localGet(EmitCtx.l_hptr);
                    b.localGet(EmitCtx.l_t32_0);
                    b.localGet(EmitCtx.l_t64_0);
                    b.i32WrapI64();
                    switch (size) {
                        0 => b.atomicRmw(0x4a, 0, 0), // i32.atomic.rmw8.cmpxchg_u
                        1 => b.atomicRmw(0x4b, 1, 0), // i32.atomic.rmw16.cmpxchg_u
                        2 => b.atomicRmw(0x48, 2, 0), // i32.atomic.rmw.cmpxchg
                        else => unreachable,
                    }
                    b.localGet(EmitCtx.l_t32_0);
                    b.i32Ne();
                    b.i64ExtendI32U();
                }
            }
            b.else_();
            b.i64Const(1); // monitor mismatch -> fail (1)
            b.end();
            if (rs != 31) ctx.setX(rs) else b.drop();
        }
        return true;
    }

    // ---- Load-Acquire / Store-Release: LDAR / LDARH / LDARB / STLR / STLRH / STLRB / LDAPR
    if ((insn & 0x3fff_fc00) == 0x08df_fc00 or
        (insn & 0x3fff_fc00) == 0x089f_fc00 or
        (insn & 0x3fff_fc00) == 0x38bf_c000)
    {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_store = (insn & 0x3fff_fc00) == 0x089f_fc00;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;
        emitSpAlignCheck(ctx, pc, rn);

        ctx.getXOrSp(rn);
        b.localSet(EmitCtx.l_va);

        if (bytes > 1) {
            b.localGet(EmitCtx.l_va);
            b.i32WrapI64();
            b.u32Const(bytes - 1);
            b.i32And();
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
        }
        emitEnsureTlbAndHptr(ctx, pc, is_store, bytes);

        if (is_store) {
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rt_reg);
            if (ctx.smp_active) {
                switch (size) {
                    0 => b.i64AtomicStore8(0),
                    1 => b.i64AtomicStore16(1, 0),
                    2 => b.i64AtomicStore32(2, 0),
                    3 => b.i64AtomicStore(3, 0),
                }
            } else {
                emitDirectStoreOp(b, size, 0);
            }
        } else {
            b.localGet(EmitCtx.l_hptr);
            if (ctx.smp_active) {
                switch (size) {
                    0 => b.i64AtomicLoad8U(0),
                    1 => b.i64AtomicLoad16U(1, 0),
                    2 => b.i64AtomicLoad32U(2, 0),
                    3 => b.i64AtomicLoad(3, 0),
                }
            } else {
                emitDirectLoadOp(b, size, false, false, 0);
            }
            if (rt_reg != 31) ctx.setX(rt_reg) else b.drop();
        }
        return true;
    }

    // ---- LSE Atomics: LDADD/LDCLR/LDEOR/LDSET/SWP (8/16/32/64-bit) ----------
    if ((insn & 0x3f20_0c00) == 0x3820_0000 and ((insn >> 10) & 3) == 0) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const opc: u3 = @truncate((insn >> 12) & 7);
        const is_swp = ((insn >> 15) & 1) != 0 and opc == 0;
        const is_rmw = ((insn >> 15) & 1) == 0 and (opc <= 3); // ADD=0, CLR=1, EOR=2, SET=3
        if (!is_swp and !is_rmw) return false;
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;
        emitSpAlignCheck(ctx, pc, rn);

        ctx.getXOrSp(rn);
        b.localSet(EmitCtx.l_va);

        if (bytes > 1) {
            b.localGet(EmitCtx.l_va);
            b.i32WrapI64();
            b.u32Const(bytes - 1);
            b.i32And();
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
        }
        emitEnsureTlbAndHptr(ctx, pc, true, bytes);

        if (size == 3) {
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rs);
            if (is_rmw and opc == 1) { // LDCLR = atomic AND with ~Rs
                b.i64Const(-1);
                b.i64Xor();
            }
            const subop: u8 = if (is_swp) 0x42 else switch (opc) {
                0 => 0x1f, // i64.atomic.rmw.add
                1 => 0x2d, // i64.atomic.rmw.and
                2 => 0x3b, // i64.atomic.rmw.xor
                3 => 0x34, // i64.atomic.rmw.or
                else => unreachable,
            };
            b.atomicRmw(subop, 3, 0);
            if (rt_reg != 31) ctx.setX(rt_reg) else b.drop();
        } else {
            b.localGet(EmitCtx.l_hptr);
            ctx.getW(rs);
            if (is_rmw and opc == 1) {
                b.i32Const(-1);
                b.i32Xor();
            }
            const subop: u8 = switch (size) {
                0 => if (is_swp) 0x43 else switch (opc) {
                    0 => 0x20, // i32.atomic.rmw8.add_u
                    1 => 0x2e, // i32.atomic.rmw8.and_u
                    2 => 0x3c, // i32.atomic.rmw8.xor_u
                    3 => 0x35, // i32.atomic.rmw8.or_u
                    else => unreachable,
                },
                1 => if (is_swp) 0x44 else switch (opc) {
                    0 => 0x21, // i32.atomic.rmw16.add_u
                    1 => 0x2f, // i32.atomic.rmw16.and_u
                    2 => 0x3d, // i32.atomic.rmw16.xor_u
                    3 => 0x36, // i32.atomic.rmw16.or_u
                    else => unreachable,
                },
                2 => if (is_swp) 0x41 else switch (opc) {
                    0 => 0x1e, // i32.atomic.rmw.add
                    1 => 0x2c, // i32.atomic.rmw.and
                    2 => 0x3a, // i32.atomic.rmw.xor
                    3 => 0x33, // i32.atomic.rmw.or
                    else => unreachable,
                },
                else => unreachable,
            };
            b.atomicRmw(subop, size, 0);
            b.i64ExtendI32U();
            if (rt_reg != 31) ctx.setX(rt_reg) else b.drop();
        }
        return true;
    }

    // ---- LSE CAS / CASA / CASL / CASAL (8/16/32/64-bit) ---------------------
    if ((insn & 0x3fa0_7c00) == 0x08a0_7c00) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;
        emitSpAlignCheck(ctx, pc, rn);

        ctx.getXOrSp(rn);
        b.localSet(EmitCtx.l_va);

        if (bytes > 1) {
            b.localGet(EmitCtx.l_va);
            b.i32WrapI64();
            b.u32Const(bytes - 1);
            b.i32And();
            b.ifCold(.void);
            ctx.emitFaultExit(pc);
            b.end();
        }
        emitEnsureTlbAndHptr(ctx, pc, true, bytes);

        if (size == 3) {
            b.localGet(EmitCtx.l_hptr);
            ctx.getX(rs);
            ctx.getX(rt_reg);
            b.atomicRmw(0x49, 3, 0); // i64.atomic.rmw.cmpxchg
            if (rs != 31) ctx.setX(rs) else b.drop();
        } else {
            b.localGet(EmitCtx.l_hptr);
            ctx.getW(rs);
            if (size == 0) {
                b.u32Const(0xff);
                b.i32And();
            } else if (size == 1) {
                b.u32Const(0xffff);
                b.i32And();
            }
            ctx.getW(rt_reg);
            switch (size) {
                0 => b.atomicRmw(0x4a, 0, 0), // i32.atomic.rmw8.cmpxchg_u
                1 => b.atomicRmw(0x4b, 1, 0), // i32.atomic.rmw16.cmpxchg_u
                2 => b.atomicRmw(0x48, 2, 0), // i32.atomic.rmw.cmpxchg
                else => unreachable,
            }
            b.i64ExtendI32U();
            if (rs != 31) ctx.setX(rs) else b.drop();
        }
        return true;
    }

    return false;
}
