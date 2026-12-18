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
const off_cpu_excl_valid: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_valid");
const off_cpu_excl_addr: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_addr");
const off_cpu_excl_val: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_value");

/// Emit SP 16-byte alignment check when `ctx.sa_enabled` and `rn == 31`.
fn emitSpAlignCheck(ctx: *EmitCtx, pc: u64, rn: u5) void {
    if (!ctx.sa_enabled or rn != 31) return;
    const b = &ctx.buf;
    ctx.getXOrSp(31);
    b.i32WrapI64();
    b.i32Const(15);
    b.i32And();
    b.if_(.void);
    ctx.emitFaultExit(pc);
    b.end();
}

/// Emit SoftTLB lookup for `l_va` (already set!) for `bytes` width (`1,2,4,8,16,32,64`).
/// Leaves `1` on stack if fast-path hit (`l_tlbe` points to entry), or `0` on miss/page-crossing.
pub fn emitTlbProbe(ctx: *EmitCtx, is_write: bool, bytes: u32) void {
    const b = &ctx.buf;
    const tlb_off = if (is_write) off_tlb_w else off_tlb_r;

    // Compact 32-bit index: l_tlbe = jit + (((i32(va) >> 8) & (tlb_mask << 4)))
    // Since tlb_bits = 14, bits 25..12 of va all lie inside the low 32 bits!
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.i32Const(8);
    b.i32ShrU();
    b.u32Const(@intCast(rt.tlb_mask << 4));
    b.i32And();
    b.i32Add();
    b.localTee(EmitCtx.l_tlbe);

    // Single-comparison check: tag == (((va + (bytes - 1)) >> 12) | (el << 52))
    // Simultaneously validates entry, VA page match, EL match, AND non-page-crossing!
    b.i64Load(3, tlb_off);
    b.localGet(EmitCtx.l_va);
    if (bytes > 1) {
        b.u64Const(bytes - 1);
        b.i64Add();
    }
    b.i64Const(12);
    b.i64ShrU();
    if (ctx.el != 0) {
        b.u64Const(@as(u64, ctx.el) << 52);
        b.i64Or();
    }
    b.i64Eq();
}

/// After `emitTlbProbe` returned true (or `helperFillTlb` returned 1), compute
/// `l_hptr = i32(va) + i32(delta)` using low 32 bits of `delta` (exact on Wasm32!).
inline fn emitComputeHptr(ctx: *EmitCtx, is_write: bool) void {
    const b = &ctx.buf;
    const tlb_off = if (is_write) off_tlb_w else off_tlb_r;
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8); // low 32 bits of delta
    b.i32Add();
    b.localSet(EmitCtx.l_hptr);
}

/// Ensure `l_va .. l_va + bytes - 1` is mapped in SoftTLB (`is_write`) and compute `l_hptr`.
/// On miss, populates SoftTLB via `helperFillTlb` if in-page; otherwise calls `emitFaultExit(pc)`.
fn emitEnsureTlbAndHptr(ctx: *EmitCtx, pc: u64, is_write: bool, bytes: u32) void {
    const b = &ctx.buf;
    emitTlbProbe(ctx, is_write, bytes);
    b.i32Eqz();
    b.if_(.void);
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
    b.i32Const(if (is_write) 1 else 0);
    b.u32Const(ctx.helpers.fill_tlb);
    b.callIndirect(W.TypeIdx.fill_tlb);
    b.i32Eqz();
    b.if_(.void);
    ctx.emitFaultExit(pc);
    b.end();
    if (bytes > 1) {
        b.else_();
        ctx.emitFaultExit(pc);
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
    hoist_slot: ?u8,
    hoist_off: u32,
    dst_local: u32,
) void {
    const b = &ctx.buf;
    const bytes: u32 = @as(u32, 1) << size_log2;

    if (hoist_slot) |hs| {
        b.localGet(EmitCtx.l_hoist_ptr0 + hs);
        emitDirectLoadOp(b, size_log2, signed, sx64, hoist_off);
        b.localSet(dst_local);
        return;
    }

    emitTlbProbe(ctx, false, bytes);
    b.if_(.i64);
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
    b.localSet(dst_local);
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, off_faulted);
    b.if_(.void);
    ctx.emitFaultExit(pc);
    b.end();
    b.localGet(dst_local);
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
    hoist_slot: ?u8,
    hoist_off: u32,
    val_local: u32,
) void {
    const b = &ctx.buf;
    const bytes: u32 = @as(u32, 1) << size_log2;

    if (hoist_slot) |hs| {
        b.localGet(EmitCtx.l_hoist_ptr0 + hs);
        b.localGet(val_local);
        emitDirectStoreOp(b, size_log2, hoist_off);
        return;
    }

    emitTlbProbe(ctx, true, bytes);
    b.if_(.void);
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
    b.if_(.void);
    ctx.emitFaultExit(pc);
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

/// Emit 128-bit SIMD load from `l_va` into `v_loc[vt]`.
fn emitLoad128(ctx: *EmitCtx, pc: u64, vt: u5, hoist_slot: ?u8, hoist_off: u32) void {
    const b = &ctx.buf;
    if (hoist_slot) |hs| {
        b.localGet(EmitCtx.l_hoist_ptr0 + hs);
        b.v128Load(0, hoist_off);
        ctx.setV(vt);
        return;
    }
    emitTlbProbe(ctx, false, 16);
    b.if_(.void);
    emitComputeHptr(ctx, false);
    b.localGet(EmitCtx.l_hptr);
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
    b.if_(.void);
    ctx.emitFaultExit(pc);
    b.end();
    b.localGet(EmitCtx.p_jit);
    b.v128Load(4, off_temp_v128);
    ctx.setV(vt);
    b.end();
}

/// Emit 128-bit SIMD store from `v_loc[vt]` to `l_va`.
fn emitStore128(ctx: *EmitCtx, pc: u64, vt: u5, hoist_slot: ?u8, hoist_off: u32) void {
    const b = &ctx.buf;
    if (hoist_slot) |hs| {
        b.localGet(EmitCtx.l_hoist_ptr0 + hs);
        ctx.getV(vt);
        b.v128Store(0, hoist_off);
        return;
    }
    emitTlbProbe(ctx, true, 16);
    b.if_(.void);
    emitComputeHptr(ctx, true);
    b.localGet(EmitCtx.l_hptr);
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
    b.if_(.void);
    ctx.emitFaultExit(pc);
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
        emitTlbProbe(ctx, false, 1);
        b.i32Eqz();
        b.if_(.void);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_mem);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_va);
        b.i32Const(0);
        b.u32Const(ctx.helpers.fill_tlb);
        b.callIndirect(W.TypeIdx.fill_tlb);
        b.i32Eqz();
        b.if_(.void);
        ctx.emitFaultExit(pc);
        b.end();
        b.end();
        return true;
    }
    if ((insn & 0xffff_ffe0) == 0xd50b_7420) {
        // DC ZVA, Xt (64-byte zero)
        const rt_reg: u5 = @truncate(insn & 0x1f);
        ctx.getX(rt_reg);
        b.u64Const(~@as(u64, 63));
        b.i64And();
        b.localSet(EmitCtx.l_va);
        emitTlbProbe(ctx, true, 64);
        b.if_(.void);
        emitComputeHptr(ctx, true);
        b.localGet(EmitCtx.l_hptr);
        b.i32Const(0);
        b.i32Const(64);
        b.memoryFill();
        b.else_();
        b.localGet(EmitCtx.p_jit);
        b.u64Const(pc);
        b.i64Store(3, off_exit_pc);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_mem);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_va);
        b.u32Const(ctx.helpers.dc_zva_slow);
        b.callIndirect(W.TypeIdx.dc_zva);
        b.if_(.void);
        ctx.emitFaultExit(pc);
        b.end();
        b.end();
        return true;
    }

    // ---- DMB (memory barrier) -----------------------------------------------
    if ((insn & 0xffff_f0ff) == 0xd503_30bf) {
        if (ctx.smp_active) b.atomicFence();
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

            const hoist = ctx.findHoisted(rn, !is_load, byte_off, @as(u32, 1) << shift);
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
                    emitLoad128(ctx, pc, rt_reg, if (hoist) |h| h.slot else null, if (hoist) |h| h.off else 0);
                } else {
                    emitStore128(ctx, pc, rt_reg, if (hoist) |h| h.slot else null, if (hoist) |h| h.off else 0);
                }
                return true;
            }
            // Scalar FP B/H/S/D load/store into V register (zeroing upper bits on load!)
            if (is_load) {
                emitScalarLoad(ctx, pc, size, false, false, if (hoist) |h| h.slot else null, if (hoist) |h| h.off else 0, EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                b.localGet(EmitCtx.l_t64_0);
                b.i64x2ReplaceLane(0);
                ctx.setV(rt_reg);
            } else {
                ctx.getV(rt_reg);
                b.i64x2ExtractLane(0);
                b.localSet(EmitCtx.l_t64_0);
                emitScalarStore(ctx, pc, size, if (hoist) |h| h.slot else null, if (hoist) |h| h.off else 0, EmitCtx.l_t64_0);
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

        const hoist = ctx.findHoisted(rn, !is_load, byte_off, @as(u32, 1) << size);
        if (hoist == null) {
            ctx.getXOrSp(rn);
            if (byte_off != 0) {
                b.u64Const(byte_off);
                b.i64Add();
            }
            b.localSet(EmitCtx.l_va);
        }

        if (is_load) {
            emitScalarLoad(ctx, pc, size, signed, sx64, if (hoist) |h| h.slot else null, if (hoist) |h| h.off else 0, EmitCtx.l_t64_0);
            if (rt_reg != 31) {
                b.localGet(EmitCtx.l_t64_0);
                ctx.setX(rt_reg);
            }
        } else {
            ctx.getX(rt_reg);
            b.localSet(EmitCtx.l_t64_0);
            emitScalarStore(ctx, pc, size, if (hoist) |h| h.slot else null, if (hoist) |h| h.off else 0, EmitCtx.l_t64_0);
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
            ctx.getXOrSp(rn);
            if (mode == 0 or mode == 3) {
                if (simm9 != 0) {
                    b.i64Const(simm9);
                    b.i64Add();
                }
            }
            b.localSet(EmitCtx.l_va);
            if (is_128) {
                if (is_load) emitLoad128(ctx, pc, rt_reg, null, 0) else emitStore128(ctx, pc, rt_reg, null, 0);
            } else if (is_load) {
                emitScalarLoad(ctx, pc, size, false, false, null, 0, EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                b.localGet(EmitCtx.l_t64_0);
                b.i64x2ReplaceLane(0);
                ctx.setV(rt_reg);
            } else {
                ctx.getV(rt_reg);
                b.i64x2ExtractLane(0);
                b.localSet(EmitCtx.l_t64_0);
                emitScalarStore(ctx, pc, size, null, 0, EmitCtx.l_t64_0);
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

        ctx.getXOrSp(rn);
        if (mode == 0 or mode == 3) {
            if (simm9 != 0) {
                b.i64Const(simm9);
                b.i64Add();
            }
        }
        b.localSet(EmitCtx.l_va);

        if (is_load) {
            emitScalarLoad(ctx, pc, size, signed, sx64, null, 0, EmitCtx.l_t64_0);
            if (rt_reg != 31) {
                b.localGet(EmitCtx.l_t64_0);
                ctx.setX(rt_reg);
            }
        } else {
            ctx.getX(rt_reg);
            b.localSet(EmitCtx.l_t64_0);
            emitScalarStore(ctx, pc, size, null, 0, EmitCtx.l_t64_0);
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

        if (is_vec) {
            const is_load = (opc & 1) != 0;
            if (is_128) {
                if (is_load) emitLoad128(ctx, pc, rt_reg, null, 0) else emitStore128(ctx, pc, rt_reg, null, 0);
            } else if (is_load) {
                emitScalarLoad(ctx, pc, size, false, false, null, 0, EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                b.localGet(EmitCtx.l_t64_0);
                b.i64x2ReplaceLane(0);
                ctx.setV(rt_reg);
            } else {
                ctx.getV(rt_reg);
                b.i64x2ExtractLane(0);
                b.localSet(EmitCtx.l_t64_0);
                emitScalarStore(ctx, pc, size, null, 0, EmitCtx.l_t64_0);
            }
            return true;
        }

        const is_load = (opc != 0);
        const signed = (opc >= 2);
        const sx64 = (opc == 2);
        if (is_load) {
            emitScalarLoad(ctx, pc, size, signed, sx64, null, 0, EmitCtx.l_t64_0);
            if (rt_reg != 31) {
                b.localGet(EmitCtx.l_t64_0);
                ctx.setX(rt_reg);
            }
        } else {
            ctx.getX(rt_reg);
            b.localSet(EmitCtx.l_t64_0);
            emitScalarStore(ctx, pc, size, null, 0, EmitCtx.l_t64_0);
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
                emitScalarLoad(ctx, pc, sz, false, false, null, 0, EmitCtx.l_t64_0);
                b.v128Const(0, 0);
                b.localGet(EmitCtx.l_t64_0);
                b.i64x2ReplaceLane(0);
                ctx.setV(rt_reg);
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

            ctx.getXOrSp(rn);
            if (mode != 1 and byte_off != 0) {
                b.i64Const(byte_off);
                b.i64Add();
            }
            b.localSet(EmitCtx.l_va);

            if (opc == 2) {
                // LDP/STP Q (32 bytes total!) with SoftTLB fill + page-crossing LDP Q support!
                emitTlbProbe(ctx, !is_load, 32);
                b.if_(.void);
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
                b.if_(.void);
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
                    b.if_(.void);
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
                    b.if_(.void);
                    ctx.emitFaultExit(pc);
                    b.end();
                    b.localGet(ctx.v_tmp0);
                    ctx.setV(rt1);
                    b.localGet(EmitCtx.p_jit);
                    b.v128Load(4, off_temp_v128);
                    ctx.setV(rt2);
                } else {
                    ctx.emitFaultExit(pc);
                }
                b.end();
                b.end();
            } else {
                const sz: u2 = if (opc == 0) 2 else 3;
                emitEnsureTlbAndHptr(ctx, pc, !is_load, total_bytes);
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
            }
            if (mode == 1 or mode == 3) {
                ctx.getXOrSp(rn);
                b.i64Const(byte_off);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        // GPR LDP/STP/LDPSW
        if (opc == 3 or (opc == 1 and !is_load)) return false;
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

        // Single SoftTLB fast path covering BOTH words atomically (zero partial fault!).
        // On miss/page-crossing, call slow helper for word 0 (to fill SoftTLB) OR
        // re-exec exact instruction on page-cross/fault!
        ctx.getXOrSp(rn);
        if (mode != 1 and byte_off != 0) {
            b.i64Const(byte_off);
            b.i64Add();
        }
        b.localSet(EmitCtx.l_va);

        emitTlbProbe(ctx, !is_load, total_bytes);
        b.if_(.void);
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
            // Fill SoftTLB on single-page miss by loading word 0 & word 1 via slow helper ONLY if in-page;
            // if page-crossing, fault-exit to exact reference so page-crossing pair faults are atomic!
            b.localGet(EmitCtx.l_va);
            b.i32WrapI64();
            b.i32Const(0xfff);
            b.i32And();
            b.u32Const(4096 - total_bytes);
            b.i32LeU();
            b.if_(.void);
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
            b.if_(.void);
            ctx.emitFaultExit(pc);
            b.end();
            // Now SoftTLB is filled for this page — load second word directly via helper too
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
            b.if_(.void);
            ctx.emitFaultExit(pc);
            b.end();
            b.else_();
            ctx.emitFaultExit(pc);
            b.end();
        } else {
            // For STP miss: check in-page -> fill SoftTLB via store_slow on word 0, then store word 1!
            b.localGet(EmitCtx.l_va);
            b.i32WrapI64();
            b.i32Const(0xfff);
            b.i32And();
            b.u32Const(4096 - total_bytes);
            b.i32LeU();
            b.if_(.void);
            b.localGet(EmitCtx.p_jit);
            b.u64Const(pc);
            b.i64Store(3, off_exit_pc);
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.p_mem);
            b.localGet(EmitCtx.p_jit);
            b.localGet(EmitCtx.l_va);
            ctx.getX(rt1);
            b.u32Const(@as(u32, sz));
            b.u32Const(ctx.helpers.store_slow);
            b.callIndirect(W.TypeIdx.store_slow);
            b.if_(.void);
            ctx.emitFaultExit(pc);
            b.end();
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.p_mem);
            b.localGet(EmitCtx.p_jit);
            b.localGet(EmitCtx.l_va);
            b.u64Const(elem_bytes);
            b.i64Add();
            ctx.getX(rt2);
            b.u32Const(@as(u32, sz));
            b.u32Const(ctx.helpers.store_slow);
            b.callIndirect(W.TypeIdx.store_slow);
            b.if_(.void);
            ctx.emitFaultExit(pc);
            b.end();
            b.else_();
            ctx.emitFaultExit(pc);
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

    // ---- AdvSIMD Structure Load/Store: LD1/ST1 (multiple, 1..4 regs) & LD1R -
    if (ctx.has_simd and
        ((insn & 0xbf00_0000) == 0x0c00_0000 or // LD1/ST1 multiple (no wb or post-index)
            (insn & 0xbf60_f000) == 0x0d40_c000)) // LD1R (no wb or post-index)
    {
        const q = ((insn >> 30) & 1) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt0: u5 = @truncate(insn & 0x1f);

        if ((insn & 0xbf60_f000) == 0x0d40_c000) {
            // LD1R {Vt.<T>}, [Xn]{, #imm / Xm}
            const post = ((insn >> 23) & 1) != 0;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            if (!post and rm != 0) return false;
            const size: u2 = @truncate((insn >> 10) & 3);
            const bytes: u32 = @as(u32, 1) << size;
            emitSpAlignCheck(ctx, pc, rn);
            ctx.getXOrSp(rn);
            b.localSet(EmitCtx.l_va);
            emitEnsureTlbAndHptr(ctx, pc, false, bytes);
            b.localGet(EmitCtx.l_hptr);
            b.v128LoadSplat(size, 0, 0);
            if (!q) {
                b.i64Const(0);
                b.i64x2ReplaceLane(1);
            }
            ctx.setV(rt0);
            if (post) {
                ctx.getXOrSp(rn);
                if (rm == 31) b.u64Const(bytes) else ctx.getX(rm);
                b.i64Add();
                ctx.setXOrSp(rn);
            }
            return true;
        }

        // LD1 / ST1 multiple structures
        const post = ((insn >> 23) & 1) != 0;
        const is_load = ((insn >> 22) & 1) != 0;
        if (post and ((insn >> 21) & 1) != 0) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        if (!post and ((insn >> 16) & 0x3f) != 0) return false;
        const opcode: u4 = @truncate((insn >> 12) & 0xf);
        const nregs: u32 = switch (opcode) {
            0b0111 => 1,
            0b1010 => 2,
            0b0110 => 3,
            0b0010 => 4,
            else => return false,
        };
        const reg_bytes: u32 = if (q) 16 else 8;
        const total_bytes: u32 = nregs * reg_bytes;
        emitSpAlignCheck(ctx, pc, rn);
        ctx.getXOrSp(rn);
        b.localSet(EmitCtx.l_va);
        emitEnsureTlbAndHptr(ctx, pc, !is_load, total_bytes);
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
            b.if_(.void);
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
            b.if_(.void);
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
            b.if_(.void);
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
            b.if_(.void);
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
