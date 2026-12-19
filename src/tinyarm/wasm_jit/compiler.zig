//! Multi-block AArch64-to-Wasm32 JIT region compiler.
//!
//! Compiles hot AArch64 regions (1..16 basic blocks, up to 192 instructions,
//! crossing 4 KiB pages safely) into standalone Wasm32 modules with:
//! - Dynamic per-region local allocation (only touched GPRs/V regs live in locals).
//! - Lazy NZCV flag evaluation (CMP/SUBS/TST + B.cond/CSEL fold directly to
//!   native Wasm comparisons with zero NZCV bit materialization!).
//! - Three structured Wasm code shapes:
//!   1. Straight-line single basic block (zero dispatch overhead).
//!   2. Single-block self-loop with pre-loop SoftTLB base hoisting (up to 4
//!      loop-invariant base pointers -> single Wasm load/store per access!).
//!   3. Multi-block RPO region (`loop` + `br_table` dispatch across up to 16 blocks).
//! - Inter-module `return_call_indirect` chaining via the 2-way `Xfer` cache.
//! - Exact SMP polling on loop back-edges (tlb_request, decoded_epoch, stop, irq)
//!   and exact `helperStepOne` inline fallback for rare/exotic instructions.
const std = @import("std");
const W = @import("wasm_emit.zig");
const rt = @import("runtime.zig");
const emit_alu = @import("emit_alu.zig");
const emit_mem = @import("emit_mem.zig");
const emit_fp = @import("emit_fp_simd.zig");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const memory = @import("../memory.zig");
const boot = @import("../boot.zig");

pub const max_blocks: usize = 16;
pub const max_block_insns: usize = 48;
pub const max_region_insns: usize = 192;
pub const max_code_pages: usize = 8;
pub const max_hoists: usize = 4;

const off_cpu_pc: u32 = @offsetOf(aarch64_cpu.Cpu, "pc");
const off_cpu_regs: u32 = @offsetOf(aarch64_cpu.Cpu, "regs");
const off_cpu_sp: u32 = @offsetOf(aarch64_cpu.Cpu, "sp");
const off_cpu_nzcv: u32 = @offsetOf(aarch64_cpu.Cpu, "nzcv");
const off_cpu_daif: u32 = @offsetOf(aarch64_cpu.Cpu, "daif");
const off_cpu_dit: u32 = @offsetOf(aarch64_cpu.Cpu, "dit");
const off_cpu_sp_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "sp_el0");
const off_cpu_elr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "elr_el1");
const off_cpu_spsr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "spsr_el1");
const off_cpu_esr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "esr_el1");
const off_cpu_far_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "far_el1");
const off_cpu_icc_pmr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "icc_pmr_el1");
const off_cpu_cntv_cval_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "cntv_cval_el0");
const off_cpu_cntv_ctl_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "cntv_ctl_el0");
const off_cpu_tpidr_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidr_el0");
const off_cpu_tpidrro_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidrro_el0");
const off_cpu_tpidr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidr_el1");
const off_cpu_fpcr: u32 = @offsetOf(aarch64_cpu.Cpu, "fpcr");
const off_cpu_fpsr: u32 = @offsetOf(aarch64_cpu.Cpu, "fpsr");
const off_cpu_vregs: u32 = @offsetOf(aarch64_cpu.Cpu, "vregs");
const off_cpu_smp_tlbi_targets: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_tlbi_targets");
const off_cpu_smp_ic_targets: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_ic_targets");
const off_cpu_smp_ic_last_page: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_ic_last_page");

const off_jit_exit_pc: u32 = @offsetOf(rt.WasmJit, "exit_pc");
const off_jit_fault_entry_pc: u32 = @offsetOf(rt.WasmJit, "fault_entry_pc");
const off_jit_exit_reason: u32 = @offsetOf(rt.WasmJit, "exit_reason");
const off_jit_faulted: u32 = @offsetOf(rt.WasmJit, "faulted");
const off_jit_xfer_gen: u32 = @offsetOf(rt.WasmJit, "xfer_gen");
const off_jit_xfer: u32 = @offsetOf(rt.WasmJit, "xfer");
const off_jit_smp_epoch_ptr: u32 = @offsetOf(rt.WasmJit, "smp_epoch_ptr");
const off_jit_smp_tlb_req_ptr: u32 = @offsetOf(rt.WasmJit, "smp_tlb_req_ptr");
const off_jit_smp_irq_sig_ptr: u32 = @offsetOf(rt.WasmJit, "smp_irq_sig_ptr");
const off_jit_smp_stop_ptr: u32 = @offsetOf(rt.WasmJit, "smp_stop_ptr");
const off_jit_smp_poll_ptr: u32 = @offsetOf(rt.WasmJit, "smp_poll_ptr");
const off_jit_seen_epoch: u32 = @offsetOf(rt.WasmJit, "seen_epoch");
const off_jit_seen_tlb_req: u32 = @offsetOf(rt.WasmJit, "seen_tlb_req");
const off_jit_last_ic_vpage: u32 = @offsetOf(rt.WasmJit, "last_ic_vpage");

pub const FlagState = enum(u8) {
    materialized,
    sub64,
    sub32,
    add64,
    add32,
    logic64,
    logic32,
};

pub const CompileResult = struct {
    wasm_len: usize,
    block_count: u16,
    insn_count: u16,
    paddr_count: u8,
    paddrs: [max_code_pages]u64,
    vpages: [max_code_pages]u64,
    start_decoded_epoch: u64,
    entry_count: u8,
    entry_pcs: [max_blocks]u64,
    entry_pos: [max_blocks]u8,
};

const TermKind = enum(u8) {
    fallthrough,
    branch_uncond,
    branch_link,
    branch_cond,
    cbz,
    cbnz,
    tbz,
    tbnz,
    branch_reg,
    exit_step, // terminator executes via step_one and exits
};

pub const InsnKind = enum(u8) {
    normal,
    set_lr,
    skip_if,
};

pub const InsnEntry = struct {
    pc: u64 = 0,
    word: u32 = 0,
    kind: InsnKind = .normal,
    extra: u8 = 0,
};

const Block = struct {
    pc: u64 = 0,
    insn_start: u16 = 0,
    insn_len: u16 = 0,
    exec_len: u16 = 0, // architectural insns always executed when block runs (excludes skipped-if body!)
    term: TermKind = .fallthrough,
    cond: u4 = 0,
    reg: u5 = 0,
    bit_pos: u6 = 0,
    is64: bool = true,
    taken_pc: u64 = 0,
    fall_pc: u64 = 0,
    taken_bb: i16 = -1,
    fall_bb: i16 = -1,
};

pub const HoistInfo = struct {
    rn: u5 = 0,
    is_write: bool = false,
    min_off: u64 = 0,
    max_end: u64 = 0,
    slot: u8 = 0,
};

pub const MemPlanMode = enum(u2) {
    normal,
    head,
    use,
};

pub const MemPlan = struct {
    mode: MemPlanMode = .normal,
    slot: u2 = 0,
    is_write: bool = false,
    head_rn: u5 = 0,
    head_off: i64 = 0,
    head_span: u16 = 0,
    delta: u16 = 0,
};

pub const EmitCtx = struct {
    // Parameter locals (0..3)
    pub const p_cpu: u32 = 0;
    pub const p_mem: u32 = 1;
    pub const p_jit: u32 = 2;
    pub const p_budget: u32 = 3;

    // Fixed i32 locals (4..16, count = 13)
    pub const l_nzcv: u32 = 4;
    pub const l_bb: u32 = 5;
    pub const l_hptr: u32 = 6;
    pub const l_tlbe: u32 = 7;
    pub const l_t32_0: u32 = 8;
    pub const l_t32_1: u32 = 9;
    pub const l_t32_2: u32 = 10;
    pub const l_t32_3: u32 = 11;
    pub const l_hoist_ptr0: u32 = 12;
    pub const l_fl_pending: u32 = 16;
    pub const n_fixed_i32: u32 = 13;

    // Fixed i64 locals (17..28, count = 12)
    pub const l_npc: u32 = 17;
    pub const l_fl_a: u32 = 18;
    pub const l_fl_b: u32 = 19;
    pub const l_fl_r: u32 = 20;
    pub const l_t64_0: u32 = 21;
    pub const l_t64_1: u32 = 22;
    pub const l_t64_2: u32 = 23;
    pub const l_t64_3: u32 = 24;
    pub const l_va: u32 = 25;
    pub const l_vpage: u32 = 26;
    pub const l_hoist_tag0: u32 = 27;
    pub const l_hoist_tag1: u32 = 28;
    pub const first_dyn_i64: u32 = 29;
    pub const n_fixed_i64: u32 = 12;

    buf: W.Buf,
    entry_pc: u64 = 0,
    el: u2,
    mode_bits: u8 = 0,
    sa_enabled: bool,
    uci_enabled: bool = true,
    uct_enabled: bool = true,
    fpcr_rn: bool = true,
    fpcr_fz: bool = false,
    has_simd: bool,
    has_tail_call: bool,
    has_relaxed_fma: bool,
    has_wide_mul: bool,
    smp_active: bool,
    helpers: rt.HelperIndices,

    // Dynamic register local maps (0xffff_ffff = not allocated)
    x_loc: [32]u32 = @splat(0xffff_ffff),
    x_read_mask: u32 = 0,
    x_write_mask: u32 = 0,
    tpidr_loc: u32 = 0xffff_ffff,
    uses_nzcv_in: bool = false,
    writes_nzcv: bool = false,
    f32_loc0: u32 = 0xffff_ffff,
    f32_loc1: u32 = 0xffff_ffff,
    f64_loc0: u32 = 0xffff_ffff,
    f64_loc1: u32 = 0xffff_ffff,
    v_tmp0: u32 = 0xffff_ffff,
    v_tmp1: u32 = 0xffff_ffff,
    v_loc: [32]u32 = @splat(0xffff_ffff),
    v_mask: u32 = 0,
    v_write_mask: u32 = 0,

    // Compile-time lazy flag state
    flag_state: FlagState = .materialized,
    flag_imm: ?u64 = null,
    deferred_loop_state: FlagState = .materialized,
    deferred_loop_imm: ?u64 = null,
    flags_dirty: bool = false,

    // Nesting depth of the outermost `$exit` block (always 1 inside a function)
    exit_base: u32 = 1,

    // Active loop-invariant hoists (only set while emitting fast hoisted self-loop)
    hoists: [max_hoists]HoistInfo = undefined,
    hoist_count: u8 = 0,
    hoists_active: bool = false,

    // Intra-block symbolic SoftTLB coalescing plan & SP alignment tracking
    mem_plan: [max_block_insns]MemPlan = @splat(.{}),
    mem_plan_active: bool = false,
    allow_coalesce: bool = true,
    cur_blk_idx: u8 = 0xff,
    sp_aligned_known: bool = false,

    // ---- Register accessors -------------------------------------------------

    pub inline fn getX(self: *EmitCtx, reg: u5) void {
        if (reg == 31) {
            self.buf.i64Const(0);
            return;
        }
        const loc = self.x_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localGet(loc);
        } else {
            self.buf.localGet(p_cpu);
            self.buf.i64Load(3, off_cpu_regs + @as(u32, reg) * 8);
        }
    }

    pub inline fn getW(self: *EmitCtx, reg: u5) void {
        if (reg == 31) {
            self.buf.i32Const(0);
            return;
        }
        self.getX(reg);
        self.buf.i32WrapI64();
    }

    inline fn spOffset(self: *const EmitCtx) u32 {
        return if (self.el == 0) off_cpu_sp_el0 else off_cpu_sp;
    }

    pub inline fn getXOrSp(self: *EmitCtx, reg: u5) void {
        const loc = self.x_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localGet(loc);
        } else if (reg == 31) {
            self.buf.localGet(p_cpu);
            self.buf.i64Load(3, self.spOffset());
        } else {
            self.buf.localGet(p_cpu);
            self.buf.i64Load(3, off_cpu_regs + @as(u32, reg) * 8);
        }
    }

    pub inline fn getWOrSp(self: *EmitCtx, reg: u5) void {
        self.getXOrSp(reg);
        self.buf.i32WrapI64();
    }

    pub inline fn setX(self: *EmitCtx, reg: u5) void {
        if (reg == 31) {
            self.buf.drop();
            return;
        }
        const loc = self.x_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localSet(loc);
        } else {
            self.buf.localSet(l_t64_3);
            self.buf.localGet(p_cpu);
            self.buf.localGet(l_t64_3);
            self.buf.i64Store(3, off_cpu_regs + @as(u32, reg) * 8);
        }
    }

    pub inline fn setXOrSp(self: *EmitCtx, reg: u5) void {
        const loc = self.x_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localSet(loc);
        } else if (reg == 31) {
            self.buf.localSet(l_t64_3);
            self.buf.localGet(p_cpu);
            self.buf.localGet(l_t64_3);
            self.buf.i64Store(3, self.spOffset());
        } else {
            self.buf.localSet(l_t64_3);
            self.buf.localGet(p_cpu);
            self.buf.localGet(l_t64_3);
            self.buf.i64Store(3, off_cpu_regs + @as(u32, reg) * 8);
        }
    }

    pub inline fn getV(self: *EmitCtx, reg: u5) void {
        const loc = self.v_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localGet(loc);
        } else {
            self.buf.localGet(p_cpu);
            self.buf.v128Load(4, off_cpu_vregs + @as(u32, reg) * 16);
        }
    }

    pub inline fn setV(self: *EmitCtx, reg: u5) void {
        const loc = self.v_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localSet(loc);
        } else {
            // Spill directly to cpu.vregs[reg] via scratch? Better: always allocate v_loc when v_mask bit set.
            self.buf.drop();
        }
    }

    pub fn findHoisted(self: *const EmitCtx, rn: u5, is_write: bool, off: u64, size: u32) ?struct { slot: u8, off: u32 } {
        if (!self.hoists_active) return null;
        for (self.hoists[0..self.hoist_count]) |h| {
            if (h.rn == rn and h.is_write == is_write and off >= h.min_off and off + size <= h.max_end) {
                return .{ .slot = h.slot, .off = @intCast(off - h.min_off) };
            }
        }
        return null;
    }

    // ---- Lazy NZCV materialization & condition testing ----------------------

    inline fn pushFlagA64(b: *W.Buf, is_sub: bool, imm: ?u64) void {
        if (imm) |k| {
            b.localGet(l_fl_r);
            if (k != 0) {
                b.u64Const(k);
                if (is_sub) b.i64Add() else b.i64Sub();
            }
        } else {
            b.localGet(l_fl_a);
        }
    }

    inline fn pushFlagB64(b: *W.Buf, imm: ?u64) void {
        if (imm) |k| b.u64Const(k) else b.localGet(l_fl_b);
    }

    inline fn pushFlagA32(b: *W.Buf, is_sub: bool, imm: ?u64) void {
        if (imm) |k| {
            b.localGet(l_fl_r);
            b.i32WrapI64();
            if ((k & 0xffff_ffff) != 0) {
                b.u32Const(@truncate(k));
                if (is_sub) b.i32Add() else b.i32Sub();
            }
        } else {
            b.localGet(l_fl_a);
            b.i32WrapI64();
        }
    }

    inline fn pushFlagB32(b: *W.Buf, imm: ?u64) void {
        if (imm) |k| b.u32Const(@truncate(k)) else {
            b.localGet(l_fl_b);
            b.i32WrapI64();
        }
    }

    pub fn emitMaterializeExplicit(self: *EmitCtx, state: FlagState, imm: ?u64) void {
        const b = &self.buf;
        switch (state) {
            .materialized => return,
            .logic64 => {
                // N = (res >> 63) << 31, Z = (res == 0) << 30, C = 0, V = 0
                b.localGet(l_fl_r);
                b.i64Const(63);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(31);
                b.i32Shl();
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .logic32 => {
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.u32Const(0x8000_0000);
                b.i32And();
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .sub64 => {
                // N
                b.localGet(l_fl_r);
                b.i64Const(63);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(31);
                b.i32Shl();
                // Z
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                // C = (a >=u b)
                pushFlagA64(b, true, imm);
                pushFlagB64(b, imm);
                b.i64GeU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = (((a ^ b) & (a ^ r)) >> 63) << 28
                pushFlagA64(b, true, imm);
                pushFlagB64(b, imm);
                b.i64Xor();
                pushFlagA64(b, true, imm);
                b.localGet(l_fl_r);
                b.i64Xor();
                b.i64And();
                b.i64Const(63);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(28);
                b.i32Shl();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .sub32 => {
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.u32Const(0x8000_0000);
                b.i32And();
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                pushFlagA32(b, true, imm);
                pushFlagB32(b, imm);
                b.i32GeU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                pushFlagA32(b, true, imm);
                pushFlagB32(b, imm);
                b.i32Xor();
                pushFlagA32(b, true, imm);
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.i32Xor();
                b.i32And();
                b.i32Const(31);
                b.i32ShrU();
                b.i32Const(28);
                b.i32Shl();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .add64 => {
                b.localGet(l_fl_r);
                b.i64Const(63);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(31);
                b.i32Shl();
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                // C = (r <u a)
                b.localGet(l_fl_r);
                pushFlagA64(b, false, imm);
                b.i64LtU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = ((~(a ^ b) & (a ^ r)) >> 63) << 28
                pushFlagA64(b, false, imm);
                pushFlagB64(b, imm);
                b.i64Xor();
                b.i64Const(-1);
                b.i64Xor();
                pushFlagA64(b, false, imm);
                b.localGet(l_fl_r);
                b.i64Xor();
                b.i64And();
                b.i64Const(63);
                b.i64ShrU();
                b.i32WrapI64();
                b.i32Const(28);
                b.i32Shl();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .add32 => {
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.u32Const(0x8000_0000);
                b.i32And();
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                b.localGet(l_fl_r);
                b.i32WrapI64();
                pushFlagA32(b, false, imm);
                b.i32LtU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                pushFlagA32(b, false, imm);
                pushFlagB32(b, imm);
                b.i32Xor();
                b.i32Const(-1);
                b.i32Xor();
                pushFlagA32(b, false, imm);
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.i32Xor();
                b.i32And();
                b.i32Const(31);
                b.i32ShrU();
                b.i32Const(28);
                b.i32Shl();
                b.i32Or();
                b.localSet(l_nzcv);
            },
        }
    }

    pub fn materializeFlags(self: *EmitCtx) void {
        if (self.flag_state != .materialized) {
            self.emitMaterializeExplicit(self.flag_state, self.flag_imm);
            self.flag_state = .materialized;
            self.flag_imm = null;
            self.deferred_loop_state = .materialized;
            self.deferred_loop_imm = null;
        } else if (self.deferred_loop_state != .materialized) {
            const b = &self.buf;
            b.localGet(l_fl_pending);
            b.if_(.void);
            self.emitMaterializeExplicit(self.deferred_loop_state, self.deferred_loop_imm);
            b.i32Const(0);
            b.localSet(l_fl_pending);
            b.end();
            self.deferred_loop_state = .materialized;
            self.deferred_loop_imm = null;
        }
    }

    /// Materialize lazy or deferred-loop flags on a cold/branch exit path
    /// WITHOUT mutating compile-time `flag_state` for the enclosing straight-line code!
    pub fn emitEnsureFlagsMaterializedCold(self: *EmitCtx) void {
        if (self.flag_state != .materialized) {
            self.emitMaterializeExplicit(self.flag_state, self.flag_imm);
        } else if (self.deferred_loop_state != .materialized) {
            const b = &self.buf;
            b.localGet(l_fl_pending);
            b.if_(.void);
            self.emitMaterializeExplicit(self.deferred_loop_state, self.deferred_loop_imm);
            b.end();
        }
    }

    /// Push i32 (0 or 1) onto Wasm stack for ARM64 condition `cond` (0..15).
    /// Folds directly to native Wasm comparisons whenever lazy flags are active!
    pub fn emitCondTest(self: *EmitCtx, cond: u4) void {
        const b = &self.buf;
        if (cond == 14 or cond == 15) {
            b.i32Const(1);
            return;
        }
        // Fast lazy-flag folding for CMP / SUBS!
        if (self.flag_state == .sub64) {
            const imm = self.flag_imm;
            switch (cond) {
                0 => { b.localGet(l_fl_r); b.i64Eqz(); return; }, // EQ
                1 => { b.localGet(l_fl_r); b.i64Const(0); b.i64Ne(); return; }, // NE
                2 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64GeU(); return; }, // HS/CS
                3 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64LtU(); return; }, // LO/CC
                4 => { b.localGet(l_fl_r); b.i64Const(0); b.i64LtS(); return; }, // MI
                5 => { b.localGet(l_fl_r); b.i64Const(0); b.i64GeS(); return; }, // PL
                8 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64GtU(); return; }, // HI
                9 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64LeU(); return; }, // LS
                10 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64GeS(); return; }, // GE
                11 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64LtS(); return; }, // LT
                12 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64GtS(); return; }, // GT
                13 => { pushFlagA64(b, true, imm); pushFlagB64(b, imm); b.i64LeS(); return; }, // LE
                else => {},
            }
        } else if (self.flag_state == .sub32) {
            const imm = self.flag_imm;
            switch (cond) {
                0 => { b.localGet(l_fl_r); b.i64Eqz(); return; },
                1 => { b.localGet(l_fl_r); b.i64Const(0); b.i64Ne(); return; },
                2 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32GeU(); return; },
                3 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32LtU(); return; },
                4 => { b.localGet(l_fl_r); b.i32WrapI64(); b.i32Const(0); b.i32LtS(); return; },
                5 => { b.localGet(l_fl_r); b.i32WrapI64(); b.i32Const(0); b.i32GeS(); return; },
                8 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32GtU(); return; },
                9 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32LeU(); return; },
                10 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32GeS(); return; },
                11 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32LtS(); return; },
                12 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32GtS(); return; },
                13 => { pushFlagA32(b, true, imm); pushFlagB32(b, imm); b.i32LeS(); return; },
                else => {},
            }
        } else if (self.flag_state == .logic64) {
            switch (cond) {
                0 => { b.localGet(l_fl_r); b.i64Eqz(); return; },
                1 => { b.localGet(l_fl_r); b.i64Const(0); b.i64Ne(); return; },
                4 => { b.localGet(l_fl_r); b.i64Const(0); b.i64LtS(); return; },
                5 => { b.localGet(l_fl_r); b.i64Const(0); b.i64GeS(); return; },
                else => {},
            }
        } else if (self.flag_state == .logic32) {
            switch (cond) {
                0 => { b.localGet(l_fl_r); b.i64Eqz(); return; },
                1 => { b.localGet(l_fl_r); b.i64Const(0); b.i64Ne(); return; },
                4 => { b.localGet(l_fl_r); b.i32WrapI64(); b.i32Const(0); b.i32LtS(); return; },
                5 => { b.localGet(l_fl_r); b.i32WrapI64(); b.i32Const(0); b.i32GeS(); return; },
                else => {},
            }
        } else if (self.flag_state == .add64 or self.flag_state == .add32) {
            switch (cond) {
                0 => { b.localGet(l_fl_r); b.i64Eqz(); return; },
                1 => { b.localGet(l_fl_r); b.i64Const(0); b.i64Ne(); return; },
                else => {},
            }
        }

        // Materialize and test bits 31..28 of l_nzcv.
        self.materializeFlags();
        switch (cond) {
            0 => { // EQ: Z == 1
                b.localGet(l_nzcv);
                b.u32Const(0x4000_0000);
                b.i32And();
                b.i32Const(0);
                b.i32Ne();
            },
            1 => { // NE: Z == 0
                b.localGet(l_nzcv);
                b.u32Const(0x4000_0000);
                b.i32And();
                b.i32Eqz();
            },
            2 => { // HS/CS: C == 1
                b.localGet(l_nzcv);
                b.u32Const(0x2000_0000);
                b.i32And();
                b.i32Const(0);
                b.i32Ne();
            },
            3 => { // LO/CC: C == 0
                b.localGet(l_nzcv);
                b.u32Const(0x2000_0000);
                b.i32And();
                b.i32Eqz();
            },
            4 => { // MI: N == 1
                b.localGet(l_nzcv);
                b.i32Const(0);
                b.i32LtS();
            },
            5 => { // PL: N == 0
                b.localGet(l_nzcv);
                b.i32Const(0);
                b.i32GeS();
            },
            6 => { // VS: V == 1
                b.localGet(l_nzcv);
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Const(0);
                b.i32Ne();
            },
            7 => { // VC: V == 0
                b.localGet(l_nzcv);
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Eqz();
            },
            8 => { // HI: C == 1 && Z == 0 -> (nzcv & 0x60000000) == 0x20000000
                b.localGet(l_nzcv);
                b.u32Const(0x6000_0000);
                b.i32And();
                b.u32Const(0x2000_0000);
                b.i32Eq();
            },
            9 => { // LS: C == 0 || Z == 1 -> (nzcv & 0x60000000) != 0x20000000
                b.localGet(l_nzcv);
                b.u32Const(0x6000_0000);
                b.i32And();
                b.u32Const(0x2000_0000);
                b.i32Ne();
            },
            10 => { // GE: N == V -> ((nzcv >> 3) ^ nzcv) & 0x10000000 == 0
                b.localGet(l_nzcv);
                b.i32Const(3);
                b.i32ShrU();
                b.localGet(l_nzcv);
                b.i32Xor();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Eqz();
            },
            11 => { // LT: N != V
                b.localGet(l_nzcv);
                b.i32Const(3);
                b.i32ShrU();
                b.localGet(l_nzcv);
                b.i32Xor();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Const(0);
                b.i32Ne();
            },
            12 => { // GT: Z == 0 && N == V
                b.localGet(l_nzcv);
                b.u32Const(0x4000_0000);
                b.i32And();
                b.i32Eqz();
                b.localGet(l_nzcv);
                b.i32Const(3);
                b.i32ShrU();
                b.localGet(l_nzcv);
                b.i32Xor();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Eqz();
                b.i32And();
            },
            13 => { // LE: Z == 1 || N != V
                b.localGet(l_nzcv);
                b.u32Const(0x4000_0000);
                b.i32And();
                b.i32Const(0);
                b.i32Ne();
                b.localGet(l_nzcv);
                b.i32Const(3);
                b.i32ShrU();
                b.localGet(l_nzcv);
                b.i32Xor();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Const(0);
                b.i32Ne();
                b.i32Or();
            },
            else => b.i32Const(1),
        }
    }

    // ---- Register spill / reload & exact exits ------------------------------

    pub fn emitSpillRegsOnly(self: *EmitCtx) void {
        const b = &self.buf;
        for (0..31) |r| {
            if (self.x_loc[r] != 0xffff_ffff and ((self.x_write_mask >> @intCast(r)) & 1) != 0) {
                b.localGet(p_cpu);
                b.localGet(self.x_loc[r]);
                b.i64Store(3, off_cpu_regs + @as(u32, @intCast(r)) * 8);
            }
        }
        if (self.x_loc[31] != 0xffff_ffff and ((self.x_write_mask >> 31) & 1) != 0) {
            b.localGet(p_cpu);
            b.localGet(self.x_loc[31]);
            b.i64Store(3, self.spOffset());
        }
        if (self.writes_nzcv or self.flags_dirty) {
            b.localGet(p_cpu);
            b.localGet(l_nzcv);
            b.i32Store(2, off_cpu_nzcv);
        }
        if (self.has_simd and self.v_write_mask != 0) {
            for (0..32) |v| {
                if (self.v_loc[v] != 0xffff_ffff and ((self.v_write_mask >> @intCast(v)) & 1) != 0) {
                    b.localGet(p_cpu);
                    b.localGet(self.v_loc[v]);
                    b.v128Store(4, off_cpu_vregs + @as(u32, @intCast(v)) * 16);
                }
            }
        }
    }

    pub fn emitSpillAll(self: *EmitCtx) void {
        self.materializeFlags();
        self.emitSpillRegsOnly();
    }

    pub fn emitReloadAll(self: *EmitCtx) void {
        const b = &self.buf;
        for (0..31) |r| {
            if (self.x_loc[r] != 0xffff_ffff) {
                b.localGet(p_cpu);
                b.i64Load(3, off_cpu_regs + @as(u32, @intCast(r)) * 8);
                b.localSet(self.x_loc[r]);
            }
        }
        if (self.x_loc[31] != 0xffff_ffff) {
            b.localGet(p_cpu);
            b.i64Load(3, self.spOffset());
            b.localSet(self.x_loc[31]);
        }
        if (self.uses_nzcv_in or self.writes_nzcv) {
            b.localGet(p_cpu);
            b.i32Load(2, off_cpu_nzcv);
            b.localSet(l_nzcv);
        }
        if (self.tpidr_loc != 0xffff_ffff) {
            b.localGet(p_cpu);
            b.i64Load(3, off_cpu_tpidr_el0);
            b.localSet(self.tpidr_loc);
        }
        if (self.has_simd and self.v_mask != 0) {
            for (0..32) |v| {
                if (self.v_loc[v] != 0xffff_ffff) {
                    b.localGet(p_cpu);
                    b.v128Load(4, off_cpu_vregs + @as(u32, @intCast(v)) * 16);
                    b.localSet(self.v_loc[v]);
                }
            }
        }
        self.flag_state = .materialized;
        self.flag_imm = null;
        self.deferred_loop_state = .materialized;
        self.deferred_loop_imm = null;
    }

    /// Branch cleanly to the function's ONE shared `$exit` epilogue with
    /// `ExitReason.fault` at `pc` (shrinks Wasm code size by 5-8x!).
    pub fn emitFaultExit(self: *EmitCtx, pc: u64) void {
        const b = &self.buf;
        self.emitEnsureFlagsMaterializedCold();
        b.u64Const(pc);
        b.localSet(l_npc);
        b.localGet(p_jit);
        b.u64Const(self.entry_pc);
        b.i64Store(3, off_jit_fault_entry_pc);
        b.localGet(p_jit);
        b.u32Const(rt.ExitReason.fault);
        b.i32Store(2, off_jit_exit_reason);
        b.localGet(p_jit);
        b.i32Const(1);
        b.i32Store(2, off_jit_faulted);
        b.br(b.nest - self.exit_base);
    }

    /// Compact fault exit when `helperLoadSlow`/`helperStoreSlow`/`helper*Slow`
    /// already populated `jit.exit_reason = fault` and `jit.faulted = 1`.
    pub fn emitFaultExitFromHelper(self: *EmitCtx, pc: u64) void {
        const b = &self.buf;
        self.emitEnsureFlagsMaterializedCold();
        b.u64Const(pc);
        b.localSet(l_npc);
        b.localGet(p_jit);
        b.u64Const(self.entry_pc);
        b.i64Store(3, off_jit_fault_entry_pc);
        b.br(b.nest - self.exit_base);
    }

    /// Branch cleanly to the function's ONE shared `$exit` epilogue with
    /// `ExitReason.smp_event` at `next_pc` so `runForWithHooks` services SMP sync.
    pub fn emitSmpSyncExit(self: *EmitCtx, next_pc: u64) void {
        const b = &self.buf;
        self.emitEnsureFlagsMaterializedCold();
        b.u64Const(next_pc);
        b.localSet(l_npc);
        b.localGet(p_jit);
        b.u32Const(rt.ExitReason.smp_event);
        b.i32Store(2, off_jit_exit_reason);
        b.localGet(p_budget);
        b.i32Const(1);
        b.i32Sub();
        b.localSet(p_budget);
        b.br(b.nest - self.exit_base);
    }

    pub const FlagSnapshot = struct {
        state: FlagState,
        imm: ?u64,
        def_state: FlagState,
        def_imm: ?u64,
    };

    pub inline fn saveFlags(self: *const EmitCtx) FlagSnapshot {
        return .{
            .state = self.flag_state,
            .imm = self.flag_imm,
            .def_state = self.deferred_loop_state,
            .def_imm = self.deferred_loop_imm,
        };
    }

    pub inline fn restoreFlags(self: *EmitCtx, snap: FlagSnapshot) void {
        self.flag_state = snap.state;
        self.flag_imm = snap.imm;
        self.deferred_loop_state = snap.def_state;
        self.deferred_loop_imm = snap.def_imm;
    }

    /// Inline fallback to `helperStepOne(cpu, mem, pc, insn)` for any instruction
    /// not emitted natively. Keeps running inside the compiled region if helper returns 0!
    pub fn emitFallbackStep(self: *EmitCtx, pc: u64, insn: u32) void {
        const b = &self.buf;
        self.emitEnsureFlagsMaterializedCold();
        self.emitSpillRegsOnly();
        b.localGet(p_cpu);
        b.localGet(p_mem);
        b.u64Const(pc);
        b.u32Const(insn);
        b.u32Const(self.helpers.step_one);
        b.callIndirect(W.TypeIdx.step_one);
        b.if_(.void);
        // Helper signaled exit (exception, PC changed, sysreg/epoch change, WFI, power_down)
        b.localGet(p_budget);
        b.i32Const(1);
        b.i32Sub();
        b.return_();
        b.end();
        self.emitReloadAll();
    }
};

// ---- Instruction classification & CFG discovery -----------------------------

fn decodeTerm(pc: u64, insn: u32, el: u2, uci_enabled: bool, smp_active: bool) struct { is_term: bool, kind: TermKind, cond: u4, reg: u5, bit_pos: u6, is64: bool, taken_pc: u64 } {
    // B / BL: 000101 imm26 (B) / 100101 imm26 (BL)
    if ((insn & 0x7c00_0000) == 0x1400_0000) {
        const is_link = (insn & 0x8000_0000) != 0;
        const imm26_raw: u64 = insn & 0x03ff_ffff;
        const imm26: i64 = @as(i64, @bitCast(imm26_raw << 38)) >> 38;
        const target = pc +% @as(u64, @bitCast(imm26 << 2));
        return .{
            .is_term = true,
            .kind = if (is_link) .branch_link else .branch_uncond,
            .cond = 14,
            .reg = 0,
            .bit_pos = 0,
            .is64 = true,
            .taken_pc = target,
        };
    }
    // B.cond: 01010100 imm19 0 cond
    if ((insn & 0xff00_0010) == 0x5400_0000) {
        const imm19_raw: u64 = (insn >> 5) & 0x7_ffff;
        const imm19: i64 = @as(i64, @bitCast(imm19_raw << 45)) >> 45;
        const target = pc +% @as(u64, @bitCast(imm19 << 2));
        return .{
            .is_term = true,
            .kind = .branch_cond,
            .cond = @truncate(insn & 0xf),
            .reg = 0,
            .bit_pos = 0,
            .is64 = true,
            .taken_pc = target,
        };
    }
    // CBZ / CBNZ: sf 011010 op imm19 rt
    if ((insn & 0x7e00_0000) == 0x3400_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const is_nz = (insn & 0x0100_0000) != 0;
        const imm19_raw: u64 = (insn >> 5) & 0x7_ffff;
        const imm19: i64 = @as(i64, @bitCast(imm19_raw << 45)) >> 45;
        const target = pc +% @as(u64, @bitCast(imm19 << 2));
        return .{
            .is_term = true,
            .kind = if (is_nz) .cbnz else .cbz,
            .cond = 0,
            .reg = @truncate(insn & 0x1f),
            .bit_pos = 0,
            .is64 = is64,
            .taken_pc = target,
        };
    }
    // TBZ / TBNZ: b5 011011 op b40 imm14 rt
    if ((insn & 0x7e00_0000) == 0x3600_0000) {
        const b5: u6 = @intCast((insn >> 31) & 1);
        const is_nz = (insn & 0x0100_0000) != 0;
        const b40: u6 = @intCast((insn >> 19) & 0x1f);
        const imm14_raw: u64 = (insn >> 5) & 0x3fff;
        const imm14: i64 = @as(i64, @bitCast(imm14_raw << 50)) >> 50;
        const target = pc +% @as(u64, @bitCast(imm14 << 2));
        return .{
            .is_term = true,
            .kind = if (is_nz) .tbnz else .tbz,
            .cond = 0,
            .reg = @truncate(insn & 0x1f),
            .bit_pos = (b5 << 5) | b40,
            .is64 = true,
            .taken_pc = target,
        };
    }
    // BR / BLR / RET (unauthenticated): 1101011 00 op 11111 000000 rn 00000
    if (insn == 0xd65f_03c0 or
        (insn & 0xffff_fc1f) == 0xd61f_0000 or
        (insn & 0xffff_fc1f) == 0xd63f_0000 or
        (insn & 0xffff_fc1f) == 0xd65f_0000)
    {
        const op2: u2 = @truncate((insn >> 21) & 3); // 0=BR, 1=BLR, 2=RET
        return .{
            .is_term = true,
            .kind = .branch_reg,
            .cond = op2,
            .reg = @truncate((insn >> 5) & 0x1f),
            .bit_pos = 0,
            .is64 = true,
            .taken_pc = 0,
        };
    }
    // Exception / Privilege / Barrier-that-may-wait / MSR (except inline ones) -> terminate block after step_one!
    // Note: DSB and ISB are pure architectural barriers (never fault) and execute inline!
    if ((insn & 0xff00_0000) == 0xd400_0000 or // SVC/HVC/SMC/BRK/HLT
        insn == 0xd69f_03e0 or // ERET
        insn == 0xd503_207f or // WFI
        (!smp_active and insn == 0xd503_205f) or // WFE (single-core waits; SMP spins inline as NOP!)
        ((insn & 0xfff8_0000) == 0xd508_0000) or // SYS (IC/TLBI/AT/DC)
        ((insn & 0xfff0_0000) == 0xd510_0000)) // MSR
    {
        // Inline cache/sys ops (never change PC or control flow on fast path):
        if ((insn & 0xffff_ffe0) == 0xd50b_7420 or // DC ZVA
            (insn & 0xffff_ffe0) == 0xd51b_4200 or // MSR NZCV, Xt
            (insn & 0xffff_f0ff) == 0xd503_405f or // MSR DIT, #imm (EL0 & EL1)
            (insn & 0xffff_ffe0) == 0xd51b_42a0 or // MSR DIT, Xt (EL0 & EL1)
            (insn & 0xffff_ffe0) == 0xd51b_d040 or // MSR TPIDR_EL0, Xt (EL0 & EL1)
            (el >= 1 and ((insn & 0xffff_f0ff) == 0xd503_40df or // MSR DAIFSet, #imm
                (insn & 0xffff_f0ff) == 0xd503_40ff or // MSR DAIFClr, #imm
                (insn & 0xffff_ffe0) == 0xd51b_4220 or // MSR DAIF, Xt
                (insn & 0xffff_ffe0) == 0xd518_4020 or // MSR ELR_EL1, Xt
                (insn & 0xffff_ffe0) == 0xd518_4000 or // MSR SPSR_EL1, Xt
                (insn & 0xffff_ffe0) == 0xd518_5200 or // MSR ESR_EL1, Xt
                (insn & 0xffff_ffe0) == 0xd518_6000 or // MSR FAR_EL1, Xt
                (insn & 0xffff_ffe0) == 0xd518_4100 or // MSR SP_EL0, Xt
                (insn & 0xffff_ffe0) == 0xd518_d080 or // MSR TPIDR_EL1, Xt
                (insn & 0xffff_ffe0) == 0xd51b_e340 or // MSR CNTV_CVAL_EL0, Xt
                (insn & 0xffff_ffe0) == 0xd51b_e320))) // MSR CNTV_CTL_EL0, Xt
        {
            return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
        }
        if (uci_enabled) {
            if ((insn & 0xffff_ffe0) == 0xd50b_7b20 or // DC CVAU (NOP)
                (insn & 0xffff_ffe0) == 0xd50b_7a20 or // DC CVAC
                (insn & 0xffff_ffe0) == 0xd50b_7c20 or // DC CVAP
                (insn & 0xffff_ffe0) == 0xd50b_7d20 or // DC CVADP
                (insn & 0xffff_ffe0) == 0xd50b_7e20 or // DC CIVAC
                (insn & 0xffff_ffe0) == 0xd50b_7520) // IC IVAU (both single-core & fast inline SMP!)
            {
                return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
            }
        }
        return .{
            .is_term = true,
            .kind = .exit_step,
            .cond = 0,
            .reg = 0,
            .bit_pos = 0,
            .is64 = true,
            .taken_pc = pc +% 4,
        };
    }
    return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
}

fn recordCodePage(vpages: *[max_code_pages]u64, paddrs: *[max_code_pages]u64, count: *u8, vpage: u64, pa_page: u64) bool {
    for (0..count.*) |i| {
        if (vpages[i] == vpage and paddrs[i] == pa_page) return true;
    }
    if (count.* >= max_code_pages) return false;
    vpages[count.*] = vpage;
    paddrs[count.*] = pa_page;
    count.* += 1;
    return true;
}

fn findBlock(blocks: []const Block, pc: u64) i16 {
    for (blocks, 0..) |b, i| {
        if (b.pc == pc) return @intCast(i);
    }
    return -1;
}

fn absDiff(a: u64, b: u64) u64 {
    return if (a >= b) a - b else b - a;
}

const LocalCounts = struct {
    n_dyn_i64: u32 = 0,
    n_f32: u32 = 0,
    n_f64: u32 = 0,
    n_v128: u32 = 0,
};

/// Reset dynamic locals & scan register usage ONLY for the blocks in `blk_indices`.
fn scanUsageCluster(
    ctx: *EmitCtx,
    entries: []const InsnEntry,
    blocks: []const Block,
    blk_indices: []const usize,
) LocalCounts {
    ctx.x_loc = @splat(0xffff_ffff);
    ctx.v_loc = @splat(0xffff_ffff);
    ctx.tpidr_loc = 0xffff_ffff;
    ctx.f32_loc0 = 0xffff_ffff;
    ctx.f32_loc1 = 0xffff_ffff;
    ctx.f64_loc0 = 0xffff_ffff;
    ctx.f64_loc1 = 0xffff_ffff;
    ctx.v_tmp0 = 0xffff_ffff;
    ctx.v_tmp1 = 0xffff_ffff;
    ctx.flag_state = .materialized;
    ctx.flag_imm = null;
    ctx.deferred_loop_state = .materialized;
    ctx.deferred_loop_imm = null;
    ctx.flags_dirty = false;
    ctx.hoists_active = false;
    ctx.hoist_count = 0;

    var x_mask: u32 = 0;
    var x_write: u32 = 0;
    var v_mask: u32 = 0;
    var v_write: u32 = 0;
    var uses_nzcv = false;
    var writes_nzcv = false;
    var uses_tpidr = false;

    for (blk_indices) |bi| {
        const blk = &blocks[bi];
        for (entries[blk.insn_start .. blk.insn_start + blk.insn_len]) |entry| {
            if (entry.kind == .set_lr) {
                x_mask |= @as(u32, 1) << 30;
                x_write |= @as(u32, 1) << 30;
                continue;
            }
            const insn = entry.word;
            const r0: u5 = @truncate(insn & 0x1f);
            const r5: u5 = @truncate((insn >> 5) & 0x1f);
            const r10: u5 = @truncate((insn >> 10) & 0x1f);
            const r16: u5 = @truncate((insn >> 16) & 0x1f);
            const op0 = (insn >> 25) & 0xf;

            // Check FP/SIMD op0 classes: 0b0111, 0b1111, or vector load/store (bit 26=1 on load/store)
            const is_ls = (op0 & 0x5) == 0x4;
            const is_vec_ls = is_ls and ((insn >> 26) & 1) != 0;
            const is_fp_simd = (op0 & 0x7) == 0x7;

            if (is_fp_simd) {
                if (ctx.has_simd) {
                    v_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r5) | (@as(u32, 1) << r16);
                    v_write |= @as(u32, 1) << r0;
                    // 4-register FP (FMADD/FMSUB/FNMADD/FNMSUB) and SHA3/SHA512 also read Ra (r10)
                    if ((insn & 0x5f00_0000) == 0x1f00_0000 or (insn & 0xff00_0000) == 0xce00_0000) {
                        v_mask |= @as(u32, 1) << r10;
                    }
                    // AdvSIMD by-element H-size ops encode Rm in bits [19:16] with bit 20 as index bit!
                    if ((insn & 0x9f00_0400) == 0x0f00_0000) {
                        v_mask |= @as(u32, 1) << (r16 & 0xf);
                    }
                    // Multi-register TBL/TBX reads up to 4 consecutive V regs starting at r5 (Rn)!
                    if ((insn & 0xbf20_8c00) == 0x0e00_0000) {
                        v_mask |= (@as(u32, 1) << @as(u5, @truncate(r5 +% 1))) |
                            (@as(u32, 1) << @as(u5, @truncate(r5 +% 2))) |
                            (@as(u32, 1) << @as(u5, @truncate(r5 +% 3)));
                    }
                }
                // Only mark GPRs / NZCV for FP/SIMD encodings that actually read/write GPRs or NZCV!
                const may_touch_gpr =
                    ((insn & 0x5f20_fc00) == 0x1e20_0000) or // FMOV/SCVTF/FCVTZ GPR<->FP
                    ((insn & 0x7f20_0000) == 0x1e00_0000) or // Fixed-point SCVTF/UCVTF/FCVTZS/FCVTZU
                    ((insn & 0x9f20_8400) == 0x0e00_0400); // AdvSIMD copy (DUP gen, UMOV, SMOV, INS gen)
                if (may_touch_gpr) {
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    if (r5 != 31) x_mask |= @as(u32, 1) << r5;
                }
                // FCMP/FCMPE (0x1e20_2000), FCCMP (0x1e20_0400), FCSEL (0x1e20_0c00)
                if ((insn & 0x5f20_0400) == 0x1e20_0400 or (insn & 0x5f20_fc00) == 0x1e20_2000) {
                    uses_nzcv = true;
                    writes_nzcv = true;
                }
                continue;
            }
            if (is_vec_ls) {
                if (ctx.has_simd) {
                    v_mask |= (@as(u32, 1) << r0);
                    if ((insn & 0x3b00_0000) == 0x1800_0000) {
                        // Literal V load: no GPRs touched at all!
                        v_write |= @as(u32, 1) << r0;
                        continue;
                    }
                    if ((insn & 0x3b00_0000) == 0x3900_0000) {
                        // Unsigned-offset V load/store: reads rn only!
                        if (((insn >> 22) & 1) != 0) v_write |= @as(u32, 1) << r0;
                        x_mask |= @as(u32, 1) << r5;
                        continue;
                    }
                    if ((insn & 0x3b20_0000) == 0x3800_0000) {
                        // Unscaled / pre / post V load/store
                        const m: u2 = @truncate((insn >> 10) & 3);
                        if (((insn >> 22) & 1) != 0) v_write |= @as(u32, 1) << r0;
                        x_mask |= @as(u32, 1) << r5;
                        if (m == 1 or m == 3) x_write |= @as(u32, 1) << r5;
                        continue;
                    }
                    if ((insn & 0x3b20_0c00) == 0x3820_0800) {
                        // Register-offset V load/store
                        if (((insn >> 22) & 1) != 0) v_write |= @as(u32, 1) << r0;
                        x_mask |= @as(u32, 1) << r5;
                        if (r16 != 31) x_mask |= @as(u32, 1) << r16;
                        continue;
                    }
                    if ((insn & 0x3a00_0000) == 0x2800_0000) {
                        // LDP/STP V
                        const m: u3 = @truncate((insn >> 23) & 7);
                        v_mask |= (@as(u32, 1) << r10);
                        if (((insn >> 22) & 1) != 0) {
                            v_write |= (@as(u32, 1) << r0) | (@as(u32, 1) << r10);
                        }
                        x_mask |= @as(u32, 1) << r5;
                        if (m == 1 or m == 3) x_write |= @as(u32, 1) << r5;
                        continue;
                    }
                    // AdvSIMD structure LD1..LD4 / ST1..ST4
                    if ((insn & 0xbe00_0000) == 0x0c00_0000) {
                        const m4 = (@as(u32, 1) << r0) |
                            (@as(u32, 1) << @as(u5, @truncate(r0 +% 1))) |
                            (@as(u32, 1) << @as(u5, @truncate(r0 +% 2))) |
                            (@as(u32, 1) << @as(u5, @truncate(r0 +% 3)));
                        v_mask |= m4;
                        if (((insn >> 22) & 1) != 0) v_write |= m4;
                    } else {
                        v_write |= @as(u32, 1) << r0;
                    }
                }
                x_mask |= @as(u32, 1) << r5;
                x_write |= @as(u32, 1) << r5;
                if (r16 != 31) x_mask |= @as(u32, 1) << r16;
                continue;
            }

            // System instructions
            if ((insn & 0xffc0_0000) == 0xd500_0000) {
                if ((insn & 0xffff_ffe0) == 0xd53b_d040 or (insn & 0xffff_ffe0) == 0xd51b_d040) {
                    uses_tpidr = true;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        if ((insn & 0xffff_ffe0) == 0xd53b_d040) x_write |= @as(u32, 1) << r0;
                    }
                } else if ((insn & 0xffff_ffe0) == 0xd53b_4200) {
                    uses_nzcv = true;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                } else if ((insn & 0xffff_ffe0) == 0xd51b_4200) {
                    writes_nzcv = true;
                    if (r0 != 31) x_mask |= @as(u32, 1) << r0;
                } else if ((insn & 0xffff_f01f) == 0xd503_201f or (insn & 0xffff_f09f) == 0xd503_309f) {
                    // HINT / DMB / DSB / ISB touch no GPRs
                } else if ((insn & 0xfff0_0000) == 0xd510_0000 or (insn & 0xfff8_0000) == 0xd508_0000) {
                    // MSR / SYS (IC/DC/TLBI) only READ r0
                    if (r0 != 31) x_mask |= @as(u32, 1) << r0;
                } else if (r0 != 31) {
                    x_mask |= @as(u32, 1) << r0;
                    x_write |= @as(u32, 1) << r0;
                }
                continue;
            }

            // Branches
            if ((insn & 0x7c00_0000) == 0x1400_0000) {
                if ((insn & 0x8000_0000) != 0) { // BL writes X30
                    x_mask |= @as(u32, 1) << 30;
                    x_write |= @as(u32, 1) << 30;
                }
                continue;
            }
            if ((insn & 0xff00_0010) == 0x5400_0000) {
                uses_nzcv = true;
                continue;
            }
            if ((insn & 0x7c00_0000) == 0x3400_0000) { // CBZ/CBNZ/TBZ/TBNZ
                if (r0 != 31) x_mask |= @as(u32, 1) << r0;
                continue;
            }
            if ((insn & 0xffff_fc1f) == 0xd61f_0000 or (insn & 0xffff_fc1f) == 0xd63f_0000 or (insn & 0xffff_fc1f) == 0xd65f_0000) {
                if (r5 != 31) x_mask |= @as(u32, 1) << r5;
                if (((insn >> 21) & 3) == 1) { // BLR writes X30
                    x_mask |= @as(u32, 1) << 30;
                    x_write |= @as(u32, 1) << 30;
                }
                continue;
            }

            // Exact GPR Load/Store register masks (eliminates phantom imm12/imm9/imm7 GPR locals!)
            if (is_ls) {
                if ((insn & 0x3b00_0000) == 0x3900_0000) { // Unsigned-offset LDR/STR
                    const opc = (insn >> 22) & 3;
                    x_mask |= @as(u32, 1) << r5;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        if (opc != 0) x_write |= @as(u32, 1) << r0;
                    }
                    continue;
                }
                if ((insn & 0x3b20_0000) == 0x3800_0000) { // Unscaled / Pre / Post / Unpriv LDR/STR
                    const m: u2 = @truncate((insn >> 10) & 3);
                    const opc = (insn >> 22) & 3;
                    x_mask |= @as(u32, 1) << r5;
                    if (m == 1 or m == 3) x_write |= @as(u32, 1) << r5;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        if (opc != 0) x_write |= @as(u32, 1) << r0;
                    }
                    continue;
                }
                if ((insn & 0x3b20_0c00) == 0x3820_0800) { // Register-offset LDR/STR
                    const opc = (insn >> 22) & 3;
                    x_mask |= @as(u32, 1) << r5;
                    if (r16 != 31) x_mask |= @as(u32, 1) << r16;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        if (opc != 0) x_write |= @as(u32, 1) << r0;
                    }
                    continue;
                }
                if ((insn & 0x3b00_0000) == 0x1800_0000) { // Literal LDR
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    continue;
                }
                if ((insn & 0x3a00_0000) == 0x2800_0000) { // LDP / STP / LDPSW / LDNP / STNP
                    const m: u3 = @truncate((insn >> 23) & 7);
                    const is_load = ((insn >> 22) & 1) != 0;
                    x_mask |= @as(u32, 1) << r5;
                    if (m == 1 or m == 3) x_write |= @as(u32, 1) << r5;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        if (is_load) x_write |= @as(u32, 1) << r0;
                    }
                    if (r10 != 31) {
                        x_mask |= @as(u32, 1) << r10;
                        if (is_load) x_write |= @as(u32, 1) << r10;
                    }
                    continue;
                }
                // Exclusives / LSE atomics: conservative
                if (r0 != 31) {
                    x_mask |= @as(u32, 1) << r0;
                    x_write |= @as(u32, 1) << r0;
                }
                x_mask |= @as(u32, 1) << r5;
                if (r16 != 31) {
                    x_mask |= @as(u32, 1) << r16;
                    x_write |= @as(u32, 1) << r16;
                }
                if (r10 != 31) {
                    x_mask |= @as(u32, 1) << r10;
                    x_write |= @as(u32, 1) << r10;
                }
                continue;
            }

            // Exact Data Processing - Immediate (op0 == 0b100x)
            if ((op0 & 0xe) == 0x8) {
                if ((insn & 0x1f00_0000) == 0x1000_0000 or (insn & 0x1f80_0000) == 0x1280_0000) {
                    // ADR / ADRP / MOVZ / MOVN / MOVK: only r0!
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    continue;
                }
                if ((insn & 0x1f80_0000) == 0x1100_0000) { // ADD/SUB imm
                    const sets_flags = (insn & 0x2000_0000) != 0;
                    x_mask |= @as(u32, 1) << r5; // Rn may be SP!
                    if (r0 != 31 or !sets_flags) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    if (sets_flags) writes_nzcv = true;
                    continue;
                }
                if ((insn & 0x1f80_0000) == 0x1200_0000) { // Logical imm
                    const is_ands = ((insn >> 29) & 3) == 3;
                    if (r5 != 31) x_mask |= @as(u32, 1) << r5;
                    if (r0 != 31 or !is_ands) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    if (is_ands) writes_nzcv = true;
                    continue;
                }
                if ((insn & 0x1f80_0000) == 0x1300_0000) { // Bitfield SBFM/BFM/UBFM
                    if (r5 != 31) x_mask |= @as(u32, 1) << r5;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    continue;
                }
                if ((insn & 0x1f80_0000) == 0x1380_0000) { // Extract EXTR
                    if (r5 != 31) x_mask |= @as(u32, 1) << r5;
                    if (r16 != 31) x_mask |= @as(u32, 1) << r16;
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    continue;
                }
            }

            // General Data Processing - Register & fallback: exact operand bits
            const touches_sp_rn = (insn & 0x1f20_0000) == 0x0b20_0000; // ADD/SUB ext
            const touches_sp_rd = (insn & 0x3f20_0000) == 0x0b20_0000; // ADD/SUB ext (S=0)
            const is_ccmp = (insn & 0x1fe0_0410) == 0x1a40_0000;

            if (!is_ccmp and (r0 != 31 or touches_sp_rd)) {
                x_mask |= @as(u32, 1) << r0;
                x_write |= @as(u32, 1) << r0;
            }
            if (r5 != 31 or touches_sp_rn) {
                x_mask |= @as(u32, 1) << r5;
            }
            if (r16 != 31 and !(is_ccmp and ((insn >> 11) & 1) != 0)) {
                x_mask |= @as(u32, 1) << r16;
            }
            if (r10 != 31 and (insn & 0x1f00_0000) == 0x1b00_0000) {
                x_mask |= @as(u32, 1) << r10; // MADD/MSUB/SMADDL/UMADDL Ra
            }

            // Flag readers/writers
            if ((insn & 0x1f00_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0) writes_nzcv = true; // ADDS/SUBS reg
            if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) == 3) writes_nzcv = true; // ANDS/BICS reg
            if ((insn & 0x1fe0_fc00) == 0x1a00_0000) { // ADC/SBC
                uses_nzcv = true;
                if ((insn & 0x2000_0000) != 0) writes_nzcv = true;
            }
            if (is_ccmp) {
                uses_nzcv = true;
                writes_nzcv = true;
            }
            if ((insn & 0x1fe0_0800) == 0x1a80_0000) uses_nzcv = true; // CSEL/CSINC/CSINV/CSNEG
        }
    }

    ctx.x_read_mask = x_mask;
    ctx.x_write_mask = x_write;
    ctx.uses_nzcv_in = uses_nzcv;
    ctx.writes_nzcv = writes_nzcv;
    ctx.v_mask = v_mask;
    ctx.v_write_mask = v_write;

    var next_loc: u32 = EmitCtx.first_dyn_i64;
    var counts: LocalCounts = .{};
    for (0..32) |r| {
        if (((x_mask >> @intCast(r)) & 1) != 0) {
            ctx.x_loc[r] = next_loc;
            next_loc += 1;
            counts.n_dyn_i64 += 1;
        }
    }
    if (uses_tpidr) {
        ctx.tpidr_loc = next_loc;
        next_loc += 1;
        counts.n_dyn_i64 += 1;
    }
    if (ctx.has_simd and v_mask != 0) {
        ctx.f32_loc0 = next_loc;
        ctx.f32_loc1 = next_loc + 1;
        next_loc += 2;
        counts.n_f32 = 2;

        ctx.f64_loc0 = next_loc;
        ctx.f64_loc1 = next_loc + 1;
        next_loc += 2;
        counts.n_f64 = 2;

        ctx.v_tmp0 = next_loc;
        ctx.v_tmp1 = next_loc + 1;
        next_loc += 2;
        counts.n_v128 = 2;

        for (0..32) |v| {
            if (((v_mask >> @intCast(v)) & 1) != 0) {
                ctx.v_loc[v] = next_loc;
                next_loc += 1;
                counts.n_v128 += 1;
            }
        }
    }
    return counts;
}

/// Identify loop-invariant base registers for a single-block self-loop!
/// Any unsigned-offset load/store `[rn + uimm]` where `rn` is NEVER written
/// inside the loop body can have its SoftTLB lookup hoisted BEFORE the loop!
fn findLoopHoists(entries: []const InsnEntry, x_write_mask: u32, has_simd: bool, out: *[max_hoists]HoistInfo) u8 {
    // Recompute exact write mask inside the loop body (excluding loads that only READ rn).
    var loop_written: u32 = 0;
    for (entries) |entry| {
        if (entry.kind == .set_lr) {
            loop_written |= @as(u32, 1) << 30;
            continue;
        }
        if (entry.kind == .skip_if) continue;
        const insn = entry.word;
        const r0: u5 = @truncate(insn & 0x1f);
        const r5: u5 = @truncate((insn >> 5) & 0x1f);
        const r10: u5 = @truncate((insn >> 10) & 0x1f);
        const r16: u5 = @truncate((insn >> 16) & 0x1f);
        const op0 = (insn >> 25) & 0xf;
        // Unsigned-offset load/store: NEVER modifies rn!
        if ((insn & 0x3b00_0000) == 0x3900_0000) {
            const is_vec = ((insn >> 26) & 1) != 0;
            const opc = (insn >> 22) & 3;
            if (!is_vec and opc != 0 and r0 != 31) {
                loop_written |= @as(u32, 1) << r0;
            }
            continue;
        }
        // Branches without link don't write GPRs
        if ((insn & 0x7c00_0000) == 0x1400_0000) {
            if ((insn & 0x8000_0000) != 0) loop_written |= @as(u32, 1) << 30;
            continue;
        }
        if ((insn & 0xff00_0010) == 0x5400_0000 or (insn & 0x7c00_0000) == 0x3400_0000) continue;
        // Conservative for everything else
        // Do not hoist if loop contains system instructions (may flush TLB/mappings).
        if ((insn & 0xffc0_0000) == 0xd500_0000) return 0;
        const is_ls = (op0 & 0x5) == 0x4;
        if (is_ls) {
            if (r0 != 31) loop_written |= @as(u32, 1) << r0;
            loop_written |= @as(u32, 1) << r5;
            if (r10 != 31) loop_written |= @as(u32, 1) << r10;
            if (r16 != 31) loop_written |= @as(u32, 1) << r16;
        } else {
            const writes_sp = ((insn & 0x3f80_0000) == 0x1100_0000) or ((insn & 0x3f20_0000) == 0x0b20_0000);
            if (r0 != 31 or writes_sp) loop_written |= @as(u32, 1) << r0;
        }
    }
    _ = x_write_mask;

    var count: u8 = 0;
    var skip_rem: usize = 0;
    for (entries) |entry| {
        if (entry.kind == .skip_if) {
            skip_rem = entry.extra;
            continue;
        }
        if (skip_rem > 0) {
            skip_rem -= 1;
            continue; // Do not hoist conditional loads/stores (might fault when skipped!)
        }
        if (entry.kind != .normal) continue;
        const insn = entry.word;
        if ((insn & 0x3b00_0000) != 0x3900_0000) continue;
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        if (is_vec and !has_simd) continue;
        const opc: u2 = @truncate((insn >> 22) & 3);
        if (!is_vec and size == 3 and opc >= 2) continue;
        if (!is_vec and size == 2 and opc == 3) continue;
        const is_write = if (is_vec) ((opc & 1) == 0) else (opc == 0);
        const is_128 = is_vec and size == 0 and (opc & 2) != 0;
        const shift: u3 = if (is_128) 4 else size;
        const bytes: u64 = @as(u64, 1) << shift;
        const imm12: u64 = (insn >> 10) & 0xfff;
        const off: u64 = imm12 << shift;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        if (((loop_written >> rn) & 1) != 0) continue;
        // Look for existing hoist entry for (rn, is_write) within a 2 KiB span
        var merged = false;
        for (out[0..count]) |*h| {
            if (h.rn == rn and h.is_write == is_write) {
                const new_min = @min(h.min_off, off);
                const new_end = @max(h.max_end, off + bytes);
                if (new_end - new_min <= 2048) {
                    h.min_off = new_min;
                    h.max_end = new_end;
                    merged = true;
                    break;
                }
            }
        }
        if (!merged and count < max_hoists) {
            out[count] = .{
                .rn = rn,
                .is_write = is_write,
                .min_off = off,
                .max_end = off + bytes,
                .slot = count,
            };
            count += 1;
        }
    }
    return count;
}

/// Emit one non-terminator instruction (ALU, Mem, FP/SIMD, hot Sysreg, or fallback).
fn emitInsn(ctx: *EmitCtx, pc: u64, insn: u32) void {
    const b = &ctx.buf;

    // All architectural HINT NOPs (NOP, YIELD, SEV, SEVL, BTI, CSDB, XPACLRI, PACIASP, etc.; WFE in SMP too!)
    if ((insn & 0xffff_f01f) == 0xd503_201f and insn != 0xd503_207f and (ctx.smp_active or insn != 0xd503_205f)) {
        return;
    }
    // DMB barrier: pure memory fence in SMP, NOP on single-core!
    if ((insn & 0xffff_f0ff) == 0xd503_30bf) {
        if (ctx.smp_active) b.atomicFence();
        return;
    }
    // DSB barrier: when SMP active, clear last_ic_vpage and wait via helperStepOne ONLY if
    // any broadcast TLBI/IC shootdown is pending; otherwise pure inline atomicFence!
    if ((insn & 0xffff_f0ff) == 0xd503_309f) {
        if (ctx.smp_active) {
            ctx.materializeFlags();
            b.localGet(EmitCtx.p_jit);
            b.u64Const(rt.tlb_invalid_tag);
            b.i64Store(3, off_jit_last_ic_vpage);
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_smp_tlbi_targets);
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_smp_ic_targets);
            b.i64Or();
            b.u64Const(0);
            b.i64Ne();
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_smp_ic_last_page);
            b.u64Const(std.math.maxInt(u64));
            b.i64Ne();
            b.i32Or();
            b.if_(.void);
            ctx.emitFallbackStep(pc, insn);
            b.else_();
            b.atomicFence();
            b.end();
        }
        return;
    }
    // ISB barrier: when SMP active, check per-CPU poll_flags (tlb | code bits)
    // on this core's own isolated cache line; if set, exit at pc+4 to sync!
    if ((insn & 0xffff_f0ff) == 0xd503_30df) {
        if (ctx.smp_active) {
            b.atomicFence();
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_smp_poll_ptr);
            b.i32AtomicLoad(2, 0);
            b.i32Const(6); // poll_tlb | poll_code
            b.i32And();
            b.if_(.void);
            ctx.emitSmpSyncExit(pc +% 4);
            b.end();
        }
        return;
    }

    // Hot MRS / MSR fast-paths
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_4100) { // MRS Xt, SP_EL0 (Linux current!)
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_sp_el0);
            ctx.setX(rd);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_d080) { // MRS Xt, TPIDR_EL1 (Linux per-cpu!)
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_tpidr_el1);
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_d040) { // MRS Xt, TPIDR_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(ctx.tpidr_loc);
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_d060) { // MRS Xt, TPIDRRO_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_tpidrro_el0);
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_4200) { // MRS Xt, NZCV
        const rd: u5 = @truncate(insn & 0x1f);
        ctx.materializeFlags();
        if (rd != 31) {
            b.localGet(EmitCtx.l_nzcv);
            b.i64ExtendI32U();
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_4200) { // MSR NZCV, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        ctx.getW(rt_reg);
        b.u32Const(0xf000_0000);
        b.i32And();
        b.localSet(EmitCtx.l_nzcv);
        ctx.flag_state = .materialized;
        ctx.flag_imm = null;
        ctx.deferred_loop_state = .materialized;
        ctx.flags_dirty = true;
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_f0ff) == 0xd503_40df) { // MSR DAIFSet, #crm
        const crm: u64 = (insn >> 8) & 0xf;
        const mask: u64 = (crm << 6) & 0x3c0;
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_daif);
        b.u64Const(mask);
        b.i64Or();
        b.i64Store(3, off_cpu_daif);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_f0ff) == 0xd503_40ff) { // MSR DAIFClr, #crm
        const crm: u64 = (insn >> 8) & 0xf;
        const mask: u64 = (crm << 6) & 0x3c0;
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_daif);
        b.localTee(EmitCtx.l_t64_0); // old daif
        b.u64Const(~mask);
        b.i64And();
        b.localSet(EmitCtx.l_t64_1); // new daif
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_1);
        b.i64Store(3, off_cpu_daif);
        if ((mask & 0x80) != 0) {
            // If I bit transitioned 1 -> 0 and an IRQ is pending, exit to deliver it!
            b.localGet(EmitCtx.l_t64_0);
            b.u64Const(0x80);
            b.i64And();
            b.i64Const(0);
            b.i64Ne();
            if (ctx.smp_active) {
                b.localGet(EmitCtx.p_jit);
                b.i32Load(2, off_jit_smp_irq_sig_ptr);
                b.i32AtomicLoad(2, 0);
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_icc_pmr_el1);
                b.i32WrapI64();
                b.i32LtU();
                b.i32And();
            }
            b.if_(.void);
            ctx.emitSmpSyncExit(pc +% 4);
            b.end();
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd51b_4220) { // MSR DAIF, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_daif);
        b.localSet(EmitCtx.l_t64_0); // old daif
        ctx.getX(rt_reg);
        b.u64Const(0x3c0);
        b.i64And();
        b.localSet(EmitCtx.l_t64_1); // new daif
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_1);
        b.i64Store(3, off_cpu_daif);
        // Check if I bit transitioned 1 -> 0: ((old & ~new) & 0x80) != 0
        b.localGet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_t64_1);
        b.u64Const(~@as(u64, 0));
        b.i64Xor();
        b.i64And();
        b.u64Const(0x80);
        b.i64And();
        b.i64Const(0);
        b.i64Ne();
        if (ctx.smp_active) {
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_smp_irq_sig_ptr);
            b.i32AtomicLoad(2, 0);
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_icc_pmr_el1);
            b.i32WrapI64();
            b.i32LtU();
            b.i32And();
        }
        b.if_(.void);
        ctx.emitSmpSyncExit(pc +% 4);
        b.end();
        return;
    }
    if ((insn & 0xffff_f0ff) == 0xd503_405f) { // MSR DIT, #imm
        const dit_bit: i32 = @intCast((insn >> 8) & 1);
        b.localGet(EmitCtx.p_cpu);
        b.i32Const(dit_bit);
        b.i32Store8(off_cpu_dit);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_42a0) { // MRS Xt, DIT
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(EmitCtx.p_cpu);
            b.i32Load8U(off_cpu_dit);
            b.i64ExtendI32U();
            b.i64Const(24);
            b.i64Shl();
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_42a0) { // MSR DIT, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        b.localGet(EmitCtx.p_cpu);
        ctx.getX(rt_reg);
        b.i64Const(24);
        b.i64ShrU();
        b.i32WrapI64();
        b.i32Const(1);
        b.i32And();
        b.i32Store8(off_cpu_dit);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_d040) { // MSR TPIDR_EL0, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        ctx.getX(rt_reg);
        b.localTee(EmitCtx.l_t64_0);
        if (ctx.tpidr_loc != 0xffff_ffff) {
            b.localSet(ctx.tpidr_loc);
        } else {
            b.drop();
        }
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Store(3, off_cpu_tpidr_el0);
        return;
    }
    if (ctx.el >= 1) {
        if ((insn & 0xffff_ffe0) == 0xd538_4020) { // MRS Xt, ELR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) { b.localGet(EmitCtx.p_cpu); b.i64Load(3, off_cpu_elr_el1); ctx.setX(rd); }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4020) { // MSR ELR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getX(rt_reg); b.i64Store(3, off_cpu_elr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_4000) { // MRS Xt, SPSR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) { b.localGet(EmitCtx.p_cpu); b.i64Load(3, off_cpu_spsr_el1); ctx.setX(rd); }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4000) { // MSR SPSR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getX(rt_reg); b.i64Store(3, off_cpu_spsr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_5200) { // MRS Xt, ESR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) { b.localGet(EmitCtx.p_cpu); b.i64Load(3, off_cpu_esr_el1); ctx.setX(rd); }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_5200) { // MSR ESR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getX(rt_reg); b.i64Store(3, off_cpu_esr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_6000) { // MRS Xt, FAR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) { b.localGet(EmitCtx.p_cpu); b.i64Load(3, off_cpu_far_el1); ctx.setX(rd); }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_6000) { // MSR FAR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getX(rt_reg); b.i64Store(3, off_cpu_far_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4100) { // MSR SP_EL0, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getX(rt_reg); b.i64Store(3, off_cpu_sp_el0);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_d080) { // MSR TPIDR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getX(rt_reg); b.i64Store(3, off_cpu_tpidr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd51b_e340) { // MSR CNTV_CVAL_EL0, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getX(rt_reg); b.i64Store(3, off_cpu_cntv_cval_el0);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd51b_e320) { // MSR CNTV_CTL_EL0, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu); ctx.getW(rt_reg); b.i32Const(3); b.i32And(); b.i32Store(2, off_cpu_cntv_ctl_el0);
            return;
        }
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_e040 or (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd53b_e020)) { // MRS Xt, CNTVCT_EL0 / CNTPCT_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        b.localGet(EmitCtx.p_cpu);
        b.u32Const(ctx.helpers.read_cntvct);
        b.callIndirect(W.TypeIdx.read_u64);
        if (rd != 31) ctx.setX(rd) else b.drop();
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd53b_4220) { // MRS Xt, DAIF
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_daif);
            ctx.setX(rd);
        }
        return;
    }
    if (ctx.uct_enabled and (insn & 0xffff_ffe0) == 0xd53b_0020) { // MRS Xt, CTR_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.u64Const(0x9444_c004);
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_4400) { // MRS Xt, FPCR
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_fpcr);
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_4420) { // MRS Xt, FPSR
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_fpsr);
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_00e0) { // MRS Xt, DCZID_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.u64Const(4);
            ctx.setX(rd);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_e000) { // MRS Xt, CNTFRQ_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            b.u64Const(boot.arch_timer_freq);
            ctx.setX(rd);
        }
        return;
    }

    if (emit_alu.tryEmit(ctx, pc, insn)) return;
    if (emit_mem.tryEmit(ctx, pc, insn)) return;
    if (emit_fp.tryEmit(ctx, pc, insn)) return;

    // Fallback to exact reference step_one (keeps running inside compiled region if PC == pc+4!)
    ctx.emitFallbackStep(pc, insn);
}

/// Emit SMP poll check on loop back-edges: returns non-zero on stack if an SMP
/// event (stop, TLB request, or decoded_epoch change) requires returning to the run loop.
/// Reads a SINGLE cache-line-isolated per-CPU `poll_flags` word every 64 back-edges!
fn emitSmpBackedgeCheck(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    b.localGet(EmitCtx.l_t32_3);
    b.i32Const(1);
    b.i32Add();
    b.localTee(EmitCtx.l_t32_3);
    b.i32Const(63);
    b.i32And();
    b.i32Eqz();
    b.if_(.i32);
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, off_jit_smp_poll_ptr);
    b.i32AtomicLoad(2, 0);
    b.else_();
    b.i32Const(0);
    b.end();
}

/// Emit the single shared epilogue + inter-module `return_call_indirect` Xfer chain!
fn emitEpilogue(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    ctx.emitSpillAll();

    // Store next PC to both cpu.pc and jit.exit_pc
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.l_npc);
    b.i64Store(3, off_cpu_pc);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_npc);
    b.i64Store(3, off_jit_exit_pc);

    // Inter-module tail-call chain via 2-way 1024-set Xfer cache!
    if (ctx.has_tail_call) {
        // Only chain when budget > 0 and exit_reason == branch_miss
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        b.localGet(EmitCtx.p_jit);
        b.i32Load(2, off_jit_exit_reason);
        b.u32Const(rt.ExitReason.branch_miss);
        b.i32Eq();
        b.i32And();
        b.if_(.void);

        // l_t32_0 = jit + off_xfer + ((((l_npc >> 2) ^ (l_npc >> 14)) & xfer_mask) << 5)
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_npc);
        b.i64Const(2);
        b.i64ShrU();
        b.localGet(EmitCtx.l_npc);
        b.i64Const(14);
        b.i64ShrU();
        b.i64Xor();
        b.i32WrapI64();
        b.u32Const(@intCast(rt.xfer_mask));
        b.i32And();
        b.i32Const(5);
        b.i32Shl();
        b.i32Add();
        b.localSet(EmitCtx.l_t32_0);

        // l_t32_1 = jit.xfer_gen | mode_bits
        b.localGet(EmitCtx.p_jit);
        b.i32Load(2, off_jit_xfer_gen);
        if (ctx.mode_bits != 0) {
            b.u32Const(ctx.mode_bits);
            b.i32Or();
        }
        b.localSet(EmitCtx.l_t32_1);

        // Way 0 check: tag_pc == l_npc && el_gen == want
        b.localGet(EmitCtx.l_t32_0);
        b.i64Load(3, off_jit_xfer);
        b.localGet(EmitCtx.l_npc);
        b.i64Eq();
        b.localGet(EmitCtx.l_t32_0);
        b.i32Load(2, off_jit_xfer + 12);
        b.localGet(EmitCtx.l_t32_1);
        b.i32Eq();
        b.i32And();
        b.if_(.void);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_mem);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.p_budget);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Load(2, off_jit_xfer + 8);
        b.localTee(EmitCtx.l_t32_2);
        b.u32Const(0x7f00_0000);
        b.i32And();
        b.i32Or();
        b.localGet(EmitCtx.l_t32_2);
        b.u32Const(0x00ff_ffff);
        b.i32And();
        b.returnCallIndirect(W.TypeIdx.region);
        b.end();

        // Way 1 check: +16 bytes
        b.localGet(EmitCtx.l_t32_0);
        b.i64Load(3, off_jit_xfer + 16);
        b.localGet(EmitCtx.l_npc);
        b.i64Eq();
        b.localGet(EmitCtx.l_t32_0);
        b.i32Load(2, off_jit_xfer + 28);
        b.localGet(EmitCtx.l_t32_1);
        b.i32Eq();
        b.i32And();
        b.if_(.void);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_mem);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.p_budget);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Load(2, off_jit_xfer + 24);
        b.localTee(EmitCtx.l_t32_2);
        b.u32Const(0x7f00_0000);
        b.i32And();
        b.i32Or();
        b.localGet(EmitCtx.l_t32_2);
        b.u32Const(0x00ff_ffff);
        b.i32And();
        b.returnCallIndirect(W.TypeIdx.region);
        b.end();

        b.end(); // if (budget > 0 && branch_miss)
    }

    b.localGet(EmitCtx.p_budget);
}

fn emitCondFor(ctx: *EmitCtx, kind: TermKind, cond: u4, reg: u5, bit_pos: u6, is64: bool) void {
    const b = &ctx.buf;
    switch (kind) {
        .branch_cond => ctx.emitCondTest(cond),
        .cbz => {
            if (is64) {
                ctx.getX(reg);
                b.i64Eqz();
            } else {
                ctx.getW(reg);
                b.i32Eqz();
            }
        },
        .cbnz => {
            if (is64) {
                ctx.getX(reg);
                b.i64Const(0);
                b.i64Ne();
            } else {
                ctx.getW(reg);
                b.i32Const(0);
                b.i32Ne();
            }
        },
        .tbz => {
            ctx.getX(reg);
            b.u64Const(@as(u64, 1) << bit_pos);
            b.i64And();
            b.i64Eqz();
        },
        .tbnz => {
            ctx.getX(reg);
            b.u64Const(@as(u64, 1) << bit_pos);
            b.i64And();
            b.i64Const(0);
            b.i64Ne();
        },
        else => b.i32Const(1),
    }
}

/// Emit terminator condition test (pushes i32 0/1 for branch_cond/cbz/cbnz/tbz/tbnz).
fn emitTermCond(ctx: *EmitCtx, blk: *const Block) void {
    emitCondFor(ctx, blk.term, blk.cond, blk.reg, blk.bit_pos, blk.is64);
}

fn insnWritesFlags(insn: u32) bool {
    const op0 = (insn >> 25) & 0xf;
    if ((op0 & 0x7) == 0x7) return true; // FP/SIMD (conservative)
    if ((insn & 0xffc0_0000) == 0xd500_0000) return true; // sys
    if ((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS imm
    if ((insn & 0x1f00_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS reg
    if ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS imm
    if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS/BICS reg
    if ((insn & 0x1fe0_fc00) == 0x1a00_0000 and (insn & 0x2000_0000) != 0) return true; // ADCS/SBCS
    if ((insn & 0x1fe0_0410) == 0x1a40_0000) return true; // CCMP/CCMN
    return false;
}

fn insnMayWriteX30(insn: u32) bool {
    const r0: u5 = @truncate(insn & 0x1f);
    const r5: u5 = @truncate((insn >> 5) & 0x1f);
    const r10: u5 = @truncate((insn >> 10) & 0x1f);
    const r16: u5 = @truncate((insn >> 16) & 0x1f);
    const op0 = (insn >> 25) & 0xf;
    const is_ls = (op0 & 0x5) == 0x4;
    if (r0 == 30) return true;
    if (is_ls and (r5 == 30 or r10 == 30 or r16 == 30)) return true;
    return false;
}

fn inPcQueue(queue: []const u64, pc: u64) bool {
    for (queue) |q| if (q == pc) return true;
    return false;
}

const ClusterInfo = struct {
    multi: bool = false,
    nc: usize = 1,
    cl_of: [max_blocks]u8 = @splat(0),
    pos_of: [max_blocks]u8 = @splat(0),
    cl_size: [max_blocks]u8 = @splat(0),
};

/// Emit a block's exit to `target_pc` (with `exit_reason = branch_miss`) and branch to `$exit`.
fn emitExternalExit(ctx: *EmitCtx, target_pc: u64) void {
    const b = &ctx.buf;
    ctx.emitEnsureFlagsMaterializedCold();
    b.u64Const(target_pc);
    b.localSet(EmitCtx.l_npc);
    b.localGet(EmitCtx.p_jit);
    b.u32Const(rt.ExitReason.branch_miss);
    b.i32Store(2, off_jit_exit_reason);
    b.br(b.nest - ctx.exit_base);
}

/// Emit an intra-module direct `return_call` (`0x12`) from the current cluster
/// function to cluster `cl_info.cl_of[target_global_bb]`, or exit on budget <= 0!
fn emitClusterTransfer(ctx: *EmitCtx, target_global_bb: usize, target_pc: u64, cl_info: *const ClusterInfo) void {
    const b = &ctx.buf;
    const c2: u32 = cl_info.cl_of[target_global_bb];
    const pos2: u32 = cl_info.pos_of[target_global_bb];

    b.localGet(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32GtS();
    b.if_(.void);
    ctx.emitEnsureFlagsMaterializedCold();
    ctx.emitSpillRegsOnly();
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.p_budget);
    if (cl_info.cl_size[c2] >= 2 and pos2 != 0) {
        b.u32Const(pos2 << 24);
        b.i32Or();
    }
    b.returnCall(c2);
    b.else_();
    ctx.emitEnsureFlagsMaterializedCold();
    b.u64Const(target_pc);
    b.localSet(EmitCtx.l_npc);
    b.localGet(EmitCtx.p_jit);
    b.u32Const(rt.ExitReason.budget);
    b.i32Store(2, off_jit_exit_reason);
    b.br(b.nest - ctx.exit_base);
    b.end();
}

/// Emit a single basic block's body instructions (excluding terminator if terminator is a branch).
fn updateSpAlignedState(ctx: *EmitCtx, insn: u32) void {
    if (!ctx.sp_aligned_known) return;
    const r0: u5 = @truncate(insn & 0x1f);
    const r5: u5 = @truncate((insn >> 5) & 0x1f);
    const op0 = (insn >> 25) & 0xf;
    if ((op0 & 0x7) == 0x7) return; // FP/SIMD never writes SP
    if ((insn & 0xffc0_0000) == 0xd500_0000) {
        ctx.sp_aligned_known = false;
        return;
    }
    // 64-bit ADD/SUB SP, SP, #imm12 (S=0): keeps 16-byte alignment iff (imm & 15) == 0!
    if ((insn & 0xbf80_0000) == 0x9100_0000) {
        if (r0 == 31) {
            const sh = (insn >> 22) & 1;
            const imm12 = (insn >> 10) & 0xfff;
            const imm: u64 = if (sh != 0) imm12 << 12 else imm12;
            if (r5 != 31 or (imm & 15) != 0) ctx.sp_aligned_known = false;
        }
        return;
    }
    // Load/Store pair pre/post-index on SP: keeps alignment iff (byte_off & 15) == 0!
    if ((insn & 0x3a00_0000) == 0x2800_0000) {
        const mode: u3 = @truncate((insn >> 23) & 7);
        if ((mode == 1 or mode == 3) and r5 == 31) {
            const opc: u2 = @truncate((insn >> 30) & 3);
            const is_vec = ((insn >> 26) & 1) != 0;
            const shift: u3 = if (is_vec) (@as(u3, opc) + 2) else (if ((opc & 2) != 0) @as(u3, 3) else @as(u3, 2));
            const imm7_raw: u64 = (insn >> 15) & 0x7f;
            const imm7: i64 = @as(i64, @bitCast(imm7_raw << 57)) >> 57;
            const byte_off: i64 = imm7 << shift;
            if ((@as(u64, @bitCast(byte_off)) & 15) != 0) ctx.sp_aligned_known = false;
        }
        return;
    }
    // Load/Store unscaled/pre/post on SP
    if ((insn & 0x3b20_0000) == 0x3800_0000) {
        const mode: u2 = @truncate((insn >> 10) & 3);
        if ((mode == 1 or mode == 3) and r5 == 31) {
            const simm9_raw: u64 = (insn >> 12) & 0x1ff;
            const simm9: i64 = @as(i64, @bitCast(simm9_raw << 55)) >> 55;
            if ((@as(u64, @bitCast(simm9)) & 15) != 0) ctx.sp_aligned_known = false;
        }
        return;
    }
    // Any other instruction that could write SP (e.g. ADD/SUB ext, logical imm with r0==31)
    if (r0 == 31 and (((insn & 0x3f80_0000) == 0x1100_0000) or
        ((insn & 0x3f20_0000) == 0x0b20_0000) or
        ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) != 3)))
    {
        ctx.sp_aligned_known = false;
    }
}

fn emitBlockBody(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry) void {
    const b = &ctx.buf;
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    ctx.sp_aligned_known = false;
    const body_slice = entries[blk.insn_start .. blk.insn_start + body_len];
    if (ctx.allow_coalesce and !ctx.hoists_active and body_len >= 2) {
        ctx.mem_plan_active = emit_mem.planBlockMem(ctx, body_slice);
    } else {
        ctx.mem_plan_active = false;
    }
    var i: usize = 0;
    while (i < body_len) {
        const e = body_slice[i];
        switch (e.kind) {
            .normal => {
                ctx.cur_blk_idx = @intCast(i);
                emitInsn(ctx, e.pc, e.word);
                updateSpAlignedState(ctx, e.word);
                i += 1;
            },
            .set_lr => {
                b.u64Const(e.pc);
                ctx.setX(30);
                i += 1;
            },
            .skip_if => {
                const t = decodeTerm(e.pc, e.word, ctx.el, ctx.uci_enabled, ctx.smp_active);
                const skip_n: usize = e.extra;
                const saved_fl = ctx.saveFlags();
                const saved_sp_aligned = ctx.sp_aligned_known;
                emitCondFor(ctx, t.kind, t.cond, t.reg, t.bit_pos, t.is64);
                b.i32Eqz(); // Execute skipped body when branch is NOT taken!
                b.if_(.void);
                ctx.cur_blk_idx = 0xff;
                for (0..skip_n) |k| {
                    const se = body_slice[i + 1 + k];
                    emitInsn(ctx, se.pc, se.word);
                    updateSpAlignedState(ctx, se.word);
                }
                // Account for the conditionally executed instructions!
                b.localGet(EmitCtx.p_budget);
                b.i32Const(@intCast(skip_n));
                b.i32Sub();
                b.localSet(EmitCtx.p_budget);
                b.end();
                ctx.restoreFlags(saved_fl);
                if (!ctx.sp_aligned_known) {
                    ctx.sp_aligned_known = false;
                } else {
                    ctx.sp_aligned_known = saved_sp_aligned;
                }
                i += 1 + skip_n;
            },
        }
    }
    ctx.mem_plan_active = false;
    ctx.cur_blk_idx = 0xff;
}

/// Compile a multi-block region starting at `entry_pc` into `jit.emit_buf`.
/// Uses Shape B for standalone self-loops and multi-function SCC clusters with
/// direct intra-module `return_call` (`0x12`) for multi-block regions!
pub fn compileRegion(
    jit: *rt.WasmJit,
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    entry_pc: u64,
    el: u2,
    sa_enabled: bool,
    uci_enabled: bool,
    uct_enabled: bool,
    fpcr_rn: bool,
    fpcr_fz: bool,
    allow_coalesce: bool,
) ?CompileResult {
    const start_epoch = cpu.decoded_epoch;
    const smp_active = jit.smp_active != 0;

    // 1. Discover CFG blocks via BFS starting at `entry_pc`.
    var blocks: [max_blocks]Block = undefined;
    var num_blocks: usize = 0;
    var entries: [max_region_insns]InsnEntry = undefined;
    var num_insns: usize = 0;
    var paddrs: [max_code_pages]u64 = @splat(0);
    var vpages: [max_code_pages]u64 = @splat(0);
    var paddr_count: u8 = 0;

    var queue: [max_blocks]u64 = undefined;
    var q_head: usize = 0;
    var q_tail: usize = 0;
    queue[0] = entry_pc;
    q_tail = 1;

    while (q_head < q_tail and num_blocks < max_blocks and num_insns < max_region_insns) {
        const bpc = queue[q_head];
        q_head += 1;
        if (findBlock(blocks[0..num_blocks], bpc) >= 0) continue;

        const start_idx: u16 = @intCast(num_insns);
        var cur_pc = bpc;
        var b_len: u16 = 0;
        var b_exec_len: u16 = 0;
        var term_kind: TermKind = .fallthrough;
        var cond: u4 = 0;
        var reg: u5 = 0;
        var bit_pos: u6 = 0;
        var is64 = true;
        var taken_pc: u64 = 0;

        while (b_len < max_block_insns and num_insns < max_region_insns) {
            // Stop before crossing into an existing block header (except on insn 0)
            if (b_len > 0 and findBlock(blocks[0..num_blocks], cur_pc) >= 0) break;
            const fetched = cpu.fetchCodeWordNoFault(mem, cur_pc) orelse break;
            if (!recordCodePage(&vpages, &paddrs, &paddr_count, cur_pc & ~@as(u64, 0xfff), fetched.paddr_base)) break;
            const word = fetched.insn;

            const t = decodeTerm(cur_pc, word, el, uci_enabled, smp_active);
            if (t.is_term) {
                // Optimization A: Inline pure leaf `BL` callees (<= 12 insns ending in `RET X30`)!
                if (t.kind == .branch_link and b_len + 14 <= max_block_insns and num_insns + 14 <= max_region_insns) {
                    var leaf_words: [12]u32 = undefined;
                    var leaf_pcs: [12]u64 = undefined;
                    var leaf_paddrs: [4]u64 = undefined;
                    var leaf_vpages: [4]u64 = undefined;
                    var leaf_paddr_cnt: usize = 0;
                    var leaf_len: usize = 0;
                    var leaf_ok = false;
                    var lpc = t.taken_pc;
                    while (leaf_len < 12) {
                        const lf = cpu.fetchCodeWordNoFault(mem, lpc) orelse break;
                        const lvpage = lpc & ~@as(u64, 0xfff);
                        var seen_pa = false;
                        for (0..leaf_paddr_cnt) |pi| {
                            if (leaf_vpages[pi] == lvpage and leaf_paddrs[pi] == lf.paddr_base) {
                                seen_pa = true;
                                break;
                            }
                        }
                        if (!seen_pa) {
                            if (leaf_paddr_cnt >= leaf_paddrs.len) break;
                            leaf_vpages[leaf_paddr_cnt] = lvpage;
                            leaf_paddrs[leaf_paddr_cnt] = lf.paddr_base;
                            leaf_paddr_cnt += 1;
                        }
                        if (lf.insn == 0xd65f_03c0) { // RET X30!
                            leaf_ok = true;
                            break;
                        }
                        const lt = decodeTerm(lpc, lf.insn, el, uci_enabled, smp_active);
                        if (lt.is_term or insnMayWriteX30(lf.insn)) break;
                        leaf_words[leaf_len] = lf.insn;
                        leaf_pcs[leaf_len] = lpc;
                        leaf_len += 1;
                        lpc +%= 4;
                    }
                    if (leaf_ok) {
                        var pages_fit = true;
                        for (0..leaf_paddr_cnt) |pi| {
                            if (!recordCodePage(&vpages, &paddrs, &paddr_count, leaf_vpages[pi], leaf_paddrs[pi])) {
                                pages_fit = false;
                                break;
                            }
                        }
                        if (pages_fit) {
                            entries[num_insns] = .{ .pc = cur_pc +% 4, .word = word, .kind = .set_lr };
                            num_insns += 1;
                            b_len += 1;
                            for (0..leaf_len) |k| {
                                entries[num_insns] = .{ .pc = leaf_pcs[k], .word = leaf_words[k], .kind = .normal };
                                num_insns += 1;
                                b_len += 1;
                            }
                            b_exec_len += @intCast(leaf_len + 2); // BL + body + RET
                            cur_pc +%= 4;
                            continue;
                        }
                    }
                }

                // Optimization B: Fold short forward `if`-skips (1..6 non-flag-setting pure ALU/mem insns)
                if ((t.kind == .branch_cond or t.kind == .cbz or t.kind == .cbnz or t.kind == .tbz or t.kind == .tbnz) and
                    t.taken_pc > cur_pc +% 4 and t.taken_pc - (cur_pc +% 4) <= 24)
                {
                    const skip_n: usize = @intCast((t.taken_pc - (cur_pc +% 4)) >> 2);
                    if (skip_n >= 1 and skip_n <= 6 and b_len + 1 + skip_n < max_block_insns and num_insns + 1 + skip_n < max_region_insns) {
                        var sk_words: [6]u32 = undefined;
                        var sk_pcs: [6]u64 = undefined;
                        var sk_paddrs: [2]u64 = undefined;
                        var sk_vpages: [2]u64 = undefined;
                        var sk_paddr_cnt: usize = 0;
                        var sk_ok = true;
                        var spc = cur_pc +% 4;
                        for (0..skip_n) |k| {
                            if (findBlock(blocks[0..num_blocks], spc) >= 0 or inPcQueue(queue[0..q_tail], spc)) {
                                sk_ok = false;
                                break;
                            }
                            const sf = cpu.fetchCodeWordNoFault(mem, spc) orelse {
                                sk_ok = false;
                                break;
                            };
                            const st = decodeTerm(spc, sf.insn, el, uci_enabled, smp_active);
                            if (st.is_term or insnWritesFlags(sf.insn)) {
                                sk_ok = false;
                                break;
                            }
                            const svpage = spc & ~@as(u64, 0xfff);
                            var seen_pa = false;
                            for (0..sk_paddr_cnt) |pi| {
                                if (sk_vpages[pi] == svpage and sk_paddrs[pi] == sf.paddr_base) {
                                    seen_pa = true;
                                    break;
                                }
                            }
                            if (!seen_pa) {
                                if (sk_paddr_cnt >= sk_paddrs.len) {
                                    sk_ok = false;
                                    break;
                                }
                                sk_vpages[sk_paddr_cnt] = svpage;
                                sk_paddrs[sk_paddr_cnt] = sf.paddr_base;
                                sk_paddr_cnt += 1;
                            }
                            sk_words[k] = sf.insn;
                            sk_pcs[k] = spc;
                            spc +%= 4;
                        }
                        if (sk_ok) {
                            var pages_fit = true;
                            for (0..sk_paddr_cnt) |pi| {
                                if (!recordCodePage(&vpages, &paddrs, &paddr_count, sk_vpages[pi], sk_paddrs[pi])) {
                                    pages_fit = false;
                                    break;
                                }
                            }
                            if (pages_fit) {
                                entries[num_insns] = .{ .pc = cur_pc, .word = word, .kind = .skip_if, .extra = @intCast(skip_n) };
                                num_insns += 1;
                                b_len += 1;
                                for (0..skip_n) |k| {
                                    entries[num_insns] = .{ .pc = sk_pcs[k], .word = sk_words[k], .kind = .normal };
                                    num_insns += 1;
                                    b_len += 1;
                                }
                                b_exec_len += 1;
                                cur_pc = t.taken_pc;
                                continue;
                            }
                        }
                    }
                }

                // Regular block terminator
                entries[num_insns] = .{ .pc = cur_pc, .word = word, .kind = .normal };
                num_insns += 1;
                b_len += 1;
                b_exec_len += 1;
                term_kind = t.kind;
                cond = t.cond;
                reg = t.reg;
                bit_pos = t.bit_pos;
                is64 = t.is64;
                taken_pc = t.taken_pc;
                cur_pc +%= 4;
                break;
            }

            entries[num_insns] = .{ .pc = cur_pc, .word = word, .kind = .normal };
            num_insns += 1;
            b_len += 1;
            b_exec_len += 1;
            cur_pc +%= 4;
        }
        if (b_len == 0) {
            if (num_blocks == 0) return null;
            continue;
        }

        const idx = num_blocks;
        num_blocks += 1;
        blocks[idx] = .{
            .pc = bpc,
            .insn_start = start_idx,
            .insn_len = b_len,
            .exec_len = b_exec_len,
            .term = term_kind,
            .cond = cond,
            .reg = reg,
            .bit_pos = bit_pos,
            .is64 = is64,
            .taken_pc = taken_pc,
            .fall_pc = cur_pc,
        };

        // KEY OPTIMIZATION: If Block 0 (`entry_pc`) is a self-loop, STOP BFS immediately!
        // Compiling a hot self-loop as its own dedicated Shape B function allocates
        // ONLY the loop's own registers, enables pre-loop SoftTLB base hoisting,
        // and eliminates br_table / cross-block register pressure in V8 TurboFan!
        if (idx == 0 and
            (term_kind == .branch_cond or term_kind == .cbz or term_kind == .cbnz or term_kind == .tbz or term_kind == .tbnz or term_kind == .branch_uncond) and
            taken_pc == entry_pc)
        {
            break;
        }

        // Enqueue nearby intra-function branch targets (not BL/RET/BR/exit_step).
        switch (term_kind) {
            .branch_uncond => {
                if (absDiff(taken_pc, entry_pc) <= 2048 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], taken_pc) < 0) {
                    queue[q_tail] = taken_pc;
                    q_tail += 1;
                }
            },
            .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
                if (absDiff(cur_pc, entry_pc) <= 2048 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], cur_pc) < 0) {
                    queue[q_tail] = cur_pc;
                    q_tail += 1;
                }
                if (absDiff(taken_pc, entry_pc) <= 2048 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], taken_pc) < 0) {
                    queue[q_tail] = taken_pc;
                    q_tail += 1;
                }
            },
            .fallthrough, .branch_link => {
                if (absDiff(cur_pc, entry_pc) <= 2048 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], cur_pc) < 0) {
                    queue[q_tail] = cur_pc;
                    q_tail += 1;
                }
            },
            else => {},
        }
    }

    if (num_blocks == 0 or num_insns == 0) return null;

    // Resolve internal block edge indices
    for (blocks[0..num_blocks]) |*blk| {
        switch (blk.term) {
            .fallthrough => blk.fall_bb = findBlock(blocks[0..num_blocks], blk.fall_pc),
            .branch_uncond => blk.taken_bb = findBlock(blocks[0..num_blocks], blk.taken_pc),
            .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
                blk.taken_bb = findBlock(blocks[0..num_blocks], blk.taken_pc);
                blk.fall_bb = findBlock(blocks[0..num_blocks], blk.fall_pc);
            },
            else => {},
        }
    }

    // 2. Decompose CFG into loop-isolating SCC clusters for WASM JIT v2:
    //    - Pure acyclic DAGs (0 cyclic SCCs) stay in ONE function (zero spills
    //      between blocks, direct forward `br`, 1 shared epilogue!).
    //    - When a multi-block region contains a cyclic loop SCC + surrounding
    //      blocks (or 2+ loops), isolate each cyclic SCC in its own Wasm function
    //      (minimal locals + Shape B base hoisting!) and keep acyclic blocks
    //      grouped together, transferring via direct `return_call` (`0x12`)!
    var cl_info: ClusterInfo = .{};
    const has_tail_call = (jit.caps & rt.cap_tail_call) != 0;
    if (num_blocks >= 2 and has_tail_call) {
        var reach: [max_blocks]u16 = @splat(0);
        for (0..num_blocks) |i| {
            const blk = &blocks[i];
            if (blk.taken_bb >= 0) reach[i] |= @as(u16, 1) << @intCast(blk.taken_bb);
            if (blk.fall_bb >= 0) reach[i] |= @as(u16, 1) << @intCast(blk.fall_bb);
        }
        for (0..num_blocks) |k| {
            const kbit = @as(u16, 1) << @intCast(k);
            for (0..num_blocks) |i| {
                if ((reach[i] & kbit) != 0) reach[i] |= reach[k];
            }
        }
        var raw_cl: [max_blocks]u8 = @splat(0);
        var raw_size: [max_blocks]u8 = @splat(0);
        var raw_nc: usize = 0;
        for (0..num_blocks) |m| {
            const mbit = @as(u16, 1) << @intCast(m);
            var found: ?u8 = null;
            for (0..m) |j| {
                const jbit = @as(u16, 1) << @intCast(j);
                if ((reach[m] & jbit) != 0 and (reach[j] & mbit) != 0) {
                    found = raw_cl[j];
                    break;
                }
            }
            if (found) |c| {
                raw_cl[m] = c;
                raw_size[c] += 1;
            } else {
                const c: u8 = @intCast(raw_nc);
                raw_cl[m] = c;
                raw_size[c] = 1;
                raw_nc += 1;
            }
        }
        var raw_cyclic: [max_blocks]bool = @splat(false);
        var n_cyclic: usize = 0;
        for (0..raw_nc) |s| {
            if (raw_size[s] >= 2) {
                raw_cyclic[s] = true;
                n_cyclic += 1;
            } else {
                // Single-block SCC is cyclic iff it is a self-loop!
                for (0..num_blocks) |m| {
                    if (raw_cl[m] == s) {
                        const m_i16: i16 = @intCast(m);
                        if (blocks[m].taken_bb == m_i16 or blocks[m].fall_bb == m_i16) {
                            raw_cyclic[s] = true;
                            n_cyclic += 1;
                        }
                        break;
                    }
                }
            }
        }
        if (n_cyclic >= 1 and raw_nc >= 2) {
            // Map each cyclic SCC to its own cluster, and merge all acyclic blocks
            // into one shared cluster. Block 0's cluster ALWAYS gets index 0!
            var scc_to_cl: [max_blocks]u8 = @splat(0xff);
            var acyclic_cl: u8 = 0xff;
            var next_cl: u8 = 0;

            // Block 0's group gets cluster 0 first.
            if (raw_cyclic[raw_cl[0]]) {
                scc_to_cl[raw_cl[0]] = 0;
                next_cl = 1;
            } else {
                acyclic_cl = 0;
                next_cl = 1;
            }
            for (0..num_blocks) |m| {
                const s = raw_cl[m];
                const assigned: u8 = if (raw_cyclic[s]) blk: {
                    if (scc_to_cl[s] == 0xff) {
                        scc_to_cl[s] = next_cl;
                        next_cl += 1;
                    }
                    break :blk scc_to_cl[s];
                } else blk: {
                    if (acyclic_cl == 0xff) {
                        acyclic_cl = next_cl;
                        next_cl += 1;
                    }
                    break :blk acyclic_cl;
                };
                cl_info.cl_of[m] = assigned;
                cl_info.pos_of[m] = cl_info.cl_size[assigned];
                cl_info.cl_size[assigned] += 1;
            }
            cl_info.nc = next_cl;
            cl_info.multi = next_cl >= 2;
        } else {
            cl_info.nc = 1;
            cl_info.cl_size[0] = @intCast(num_blocks);
            for (0..num_blocks) |m| {
                cl_info.cl_of[m] = 0;
                cl_info.pos_of[m] = @intCast(m);
            }
        }
    } else {
        cl_info.nc = 1;
        cl_info.cl_size[0] = @intCast(num_blocks);
        for (0..num_blocks) |m| {
            cl_info.cl_of[m] = 0;
            cl_info.pos_of[m] = @intCast(m);
        }
    }

    // 3. Emit Wasm module (1 function if single cluster, `cl_info.nc` functions with
    //    direct `return_call` (`0x12`) between SCC clusters otherwise)!
    const mode_bits: u8 = @as(u8, el) |
        (@as(u8, @intFromBool(sa_enabled)) << 2) |
        (@as(u8, @intFromBool(uci_enabled)) << 3) |
        (@as(u8, @intFromBool(uct_enabled)) << 4) |
        (@as(u8, @intFromBool(fpcr_rn)) << 5) |
        (@as(u8, @intFromBool(fpcr_fz)) << 6);
    var ctx = EmitCtx{
        .buf = W.Buf.init(&jit.emit_buf),
        .entry_pc = entry_pc,
        .el = el,
        .mode_bits = mode_bits,
        .sa_enabled = sa_enabled,
        .uci_enabled = uci_enabled,
        .uct_enabled = uct_enabled,
        .fpcr_rn = fpcr_rn,
        .fpcr_fz = fpcr_fz,
        .has_simd = (jit.caps & rt.cap_simd128) != 0,
        .has_tail_call = has_tail_call,
        .has_relaxed_fma = (jit.caps & rt.cap_relaxed_fma) != 0,
        .has_wide_mul = (jit.caps & rt.cap_wide_mul) != 0,
        .smp_active = smp_active,
        .helpers = jit.helpers,
        .allow_coalesce = allow_coalesce,
    };

    const shared_mem = (jit.caps & rt.cap_shared_mem) != 0;
    const code_sec_pos = ctx.buf.beginMultiModule(shared_mem, 512, 57344, 1, @intCast(cl_info.nc));

    var cl_blocks: [max_blocks]usize = undefined;
    for (0..cl_info.nc) |c| {
        var k: usize = 0;
        for (0..num_blocks) |bi| {
            if (cl_info.cl_of[bi] == c) {
                cl_blocks[k] = bi;
                k += 1;
            }
        }
        emitClusterFunc(&ctx, c, cl_blocks[0..k], blocks[0..num_blocks], entries[0..num_insns], &cl_info);
    }

    ctx.buf.finishMultiModule(code_sec_pos);

    if (ctx.buf.overflow) return null;
    var entry_pcs: [max_blocks]u64 = @splat(0);
    var entry_pos: [max_blocks]u8 = @splat(0);
    var entry_count: u8 = 0;
    for (0..num_blocks) |bi| {
        if (cl_info.cl_of[bi] == 0) {
            entry_pcs[entry_count] = blocks[bi].pc;
            entry_pos[entry_count] = cl_info.pos_of[bi];
            entry_count += 1;
        }
    }
    return .{
        .wasm_len = ctx.buf.len,
        .block_count = @intCast(num_blocks),
        .insn_count = @intCast(num_insns),
        .paddr_count = paddr_count,
        .paddrs = paddrs,
        .vpages = vpages,
        .start_decoded_epoch = start_epoch,
        .entry_count = entry_count,
        .entry_pcs = entry_pcs,
        .entry_pos = entry_pos,
    };
}

fn emitClusterFunc(
    ctx: *EmitCtx,
    cur_cluster: usize,
    cl_blocks: []const usize,
    all_blocks: []const Block,
    entries: []const InsnEntry,
    cl_info: *const ClusterInfo,
) void {
    const k = cl_blocks.len;
    const counts = scanUsageCluster(ctx, entries, all_blocks, cl_blocks);

    const body_pos = ctx.buf.beginFuncBody(
        EmitCtx.n_fixed_i32,
        EmitCtx.n_fixed_i64 + counts.n_dyn_i64,
        counts.n_f32,
        counts.n_f64,
        counts.n_v128,
    );
    const b = &ctx.buf;

    // Prologue: instant return on budget <= 0 (used by JS host warmup f(0,0,0,0)!).
    // For multi-function cluster modules, func 0 warms up funcs 1..nc-1 inside the
    // SMP compile window when p_cpu == 0 so V8 initializes every cluster eagerly!
    b.localGet(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32LeS();
    b.if_(.void);
    if (cur_cluster == 0 and cl_info.nc > 1) {
        b.localGet(EmitCtx.p_cpu);
        b.i32Eqz();
        b.if_(.void);
        for (1..cl_info.nc) |ci| {
            b.i32Const(0);
            b.i32Const(0);
            b.i32Const(0);
            b.i32Const(0);
            b.call(@intCast(ci));
            b.drop();
        }
        b.end();
    }
    b.i32Const(0);
    b.return_();
    b.end();

    // Multi-block clusters unpack entry block pos from bits 30..24 of p_budget!
    if (k >= 2) {
        b.localGet(EmitCtx.p_budget);
        b.i32Const(24);
        b.i32ShrU();
        b.localSet(EmitCtx.l_bb);
        b.localGet(EmitCtx.p_budget);
        b.u32Const(0x00ff_ffff);
        b.i32And();
        b.localSet(EmitCtx.p_budget);
    }

    // Load touched guest state for THIS cluster into minimal Wasm locals.
    ctx.emitReloadAll();

    // Outermost shared `$exit` block: every fault, SMP sync, and external exit
    // branches here via `b.br(b.nest - ctx.exit_base)` -> ONE spill epilogue!
    b.block(.void);
    ctx.exit_base = b.nest;

    const b0_idx = cl_blocks[0];
    const b0 = &all_blocks[b0_idx];
    const is_self_loop = (k == 1) and
        (b0.term == .branch_cond or b0.term == .cbz or b0.term == .cbnz or b0.term == .tbz or b0.term == .tbnz or b0.term == .branch_uncond) and
        (b0.taken_bb == @as(i16, @intCast(b0_idx)));

    if (is_self_loop) {
        // ---- SHAPE B: Ultra-fast Single-Block Self-Loop with Base Hoisting! ---
        const blk_entries = entries[b0.insn_start .. b0.insn_start + b0.insn_len];
        const n_hoists = findLoopHoists(blk_entries, ctx.x_write_mask, ctx.has_simd, &ctx.hoists);
        ctx.hoist_count = n_hoists;

        if (n_hoists > 0) {
            b.i32Const(1);
            b.localSet(EmitCtx.l_t32_2); // all_ok = 1
            for (ctx.hoists[0..n_hoists]) |h| {
                if (ctx.sa_enabled and h.rn == 31) {
                    ctx.getXOrSp(31);
                    b.i32WrapI64();
                    b.i32Const(15);
                    b.i32And();
                    b.i32Eqz();
                    b.localGet(EmitCtx.l_t32_2);
                    b.i32And();
                    b.localSet(EmitCtx.l_t32_2);
                }
                ctx.getXOrSp(h.rn);
                if (h.min_off != 0) {
                    b.u64Const(h.min_off);
                    b.i64Add();
                }
                b.localSet(EmitCtx.l_va);
                const span: u32 = @intCast(h.max_end - h.min_off);
                emit_mem.emitTlbProbe(ctx, h.is_write, span);
                b.localGet(EmitCtx.l_t32_2);
                b.i32And();
                b.localTee(EmitCtx.l_t32_2);
                b.if_(.void);
                const tlb_off: u32 = @offsetOf(rt.WasmJit, "tlb");
                b.localGet(EmitCtx.l_va);
                b.i32WrapI64();
                b.localGet(EmitCtx.l_tlbe);
                b.i32Load(2, tlb_off + 8);
                b.i32Add();
                b.localSet(EmitCtx.l_hoist_ptr0 + h.slot);
                b.end();
            }
            b.localGet(EmitCtx.l_t32_2);
            b.if_(.void);
            ctx.hoists_active = true;
            emitSelfLoopBody(ctx, b0, entries, cl_info, cur_cluster);
            ctx.hoists_active = false;
            b.else_();
            emitSelfLoopBody(ctx, b0, entries, cl_info, cur_cluster);
            b.end();
        } else {
            emitSelfLoopBody(ctx, b0, entries, cl_info, cur_cluster);
        }
    } else if (k == 1) {
        // ---- SHAPE A: Straight-line single basic block! ----------------------
        emitBlockBody(ctx, b0, entries);
        b.localGet(EmitCtx.p_budget);
        b.i32Const(@intCast(b0.exec_len));
        b.i32Sub();
        b.localSet(EmitCtx.p_budget);
        emitBlockTerminatorSingle(ctx, b0, entries, cl_info, cur_cluster);
    } else {
        // ---- SHAPE C: Compact SCC loop (`loop $dispatch` + direct forward `br`)
        b.loop(.void);
        const dispatch_nest = b.nest;

        var bb_nest: [max_blocks]u32 = @splat(0);
        for (0..k) |i| {
            b.block(.void);
            bb_nest[k - 1 - i] = b.nest;
        }

        var targets: [max_blocks]u32 = undefined;
        for (0..k) |i| targets[i] = @intCast(i);
        b.localGet(EmitCtx.l_bb);
        b.brTable(targets[0..k], 0);

        for (0..k) |pos| {
            b.end(); // close $b_pos -> land here for local block `pos`!
            const gbi = cl_blocks[pos];
            const blk = &all_blocks[gbi];

            ctx.flag_state = .materialized;
            ctx.flag_imm = null;
            ctx.deferred_loop_state = .materialized;
            ctx.deferred_loop_imm = null;
            emitBlockBody(ctx, blk, entries);

            b.localGet(EmitCtx.p_budget);
            b.i32Const(@intCast(blk.exec_len));
            b.i32Sub();
            b.localSet(EmitCtx.p_budget);

            emitBlockTerminatorMulti(ctx, blk, pos, entries, cl_info, cur_cluster, dispatch_nest, &bb_nest);
        }

        b.end(); // $dispatch
    }

    b.end(); // $exit

    // Shared epilogue + inter-module `return_call_indirect` Xfer chain!
    ctx.flag_state = .materialized;
    ctx.flag_imm = null;
    ctx.deferred_loop_state = .materialized;
    ctx.deferred_loop_imm = null;
    emitEpilogue(ctx);
    ctx.buf.endFuncBody(body_pos);
}

fn insnUnconditionallyWritesFlags(insn: u32) bool {
    if ((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS imm
    if ((insn & 0x1f00_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS reg
    if ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS imm
    if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS/BICS reg
    return false;
}

fn insnReadsFlags(insn: u32) bool {
    return (insn & 0x1fe0_fc00) == 0x1a00_0000 or // ADC/SBC
        (insn & 0x1fe0_0410) == 0x1a40_0000 or // CCMP/CCMN
        (insn & 0x1fe0_0800) == 0x1a80_0000 or // CSEL/CSINC/CSINV/CSNEG
        (insn & 0xffff_ffe0) == 0xd53b_4200 or // MRS NZCV
        (insn & 0xff20_0c00) == 0x1e20_0c00; // FCSEL
}

fn bodyReadsFlagsBeforeWrite(body: []const InsnEntry) bool {
    var skip_rem: usize = 0;
    for (body) |e| {
        if (e.kind == .set_lr) continue;
        if (e.kind == .skip_if) {
            skip_rem = e.extra;
            if ((e.word & 0xff00_0010) == 0x5400_0000) return true;
            continue;
        }
        const inside_skip = skip_rem > 0;
        if (inside_skip) skip_rem -= 1;
        if (insnReadsFlags(e.word)) return true;
        if (!inside_skip and insnUnconditionallyWritesFlags(e.word)) return false;
    }
    return false;
}

fn bodyMayNeedFlagsOrExit(body: []const InsnEntry, hoists_active: bool) bool {
    var skip_rem: usize = 0;
    for (body) |e| {
        if (e.kind == .set_lr) continue;
        if (e.kind == .skip_if) {
            skip_rem = e.extra;
            if ((e.word & 0xff00_0010) == 0x5400_0000) return true;
            continue;
        }
        const inside_skip = skip_rem > 0;
        if (inside_skip) skip_rem -= 1;
        const insn = e.word;
        const op0 = (insn >> 25) & 0xf;
        if (insnReadsFlags(insn)) return true;
        if ((insn & 0xffc0_0000) == 0xd500_0000) return true;
        if ((op0 & 0x5) == 0x4) {
            if (inside_skip or !hoists_active or (insn & 0x3b00_0000) != 0x3900_0000) return true;
        }
        if ((op0 & 0x7) == 0x7) return true;
        if (!inside_skip and insnUnconditionallyWritesFlags(insn)) return false;
    }
    return false;
}

const DeferredLoopPlan = struct {
    use_deferred: bool = false,
    state: FlagState = .materialized,
    imm: ?u64 = null,
};

/// Predict the exact lazy FlagState at the end of a self-loop body when the loop
/// writes flags unconditionally and only executes non-flag-touching inline ALU/mem
/// ops afterwards (e.g. `strb [x12]; subs x16, x16, #2; strb [x12, x11]; add x12, x12, x10; b.ne`).
/// Allows eliding `materializeFlags()` on the hot back-edge while staying 100% exact on fault!
fn predictDeferredLoopFlags(body: []const InsnEntry, hoists_active: bool) DeferredLoopPlan {
    if (bodyReadsFlagsBeforeWrite(body)) return .{};
    if (!bodyMayNeedFlagsOrExit(body, hoists_active)) return .{};
    // Require no `skip_if` in body and identify the exact last flag writer.
    var last_state: FlagState = .materialized;
    var last_imm: ?u64 = null;
    for (body) |e| {
        if (e.kind == .skip_if) return .{};
        if (e.kind == .set_lr) continue;
        const insn = e.word;
        const op0 = (insn >> 25) & 0xf;
        if ((insn & 0xffc0_0000) == 0xd500_0000) return .{};
        if ((op0 & 0x7) == 0x7) return .{}; // FP/SIMD may call fallback
        if (insnReadsFlags(insn)) {
            if (last_state != .materialized) return .{};
        }
        // Check ADDS/SUBS imm
        if ((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) != 0) {
            const sh = (insn >> 22) & 3;
            if (sh > 1) return .{};
            const is64 = (insn & 0x8000_0000) != 0;
            const is_sub = (insn & 0x4000_0000) != 0;
            const imm12: u64 = (insn >> 10) & 0xfff;
            last_state = if (is_sub) (if (is64) .sub64 else .sub32) else (if (is64) .add64 else .add32);
            last_imm = if (sh == 1) imm12 << 12 else imm12;
            continue;
        }
        // Check ADDS/SUBS reg
        if ((insn & 0x1f00_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0) {
            const is64 = (insn & 0x8000_0000) != 0;
            const is_sub = (insn & 0x4000_0000) != 0;
            last_state = if (is_sub) (if (is64) .sub64 else .sub32) else (if (is64) .add64 else .add32);
            last_imm = null;
            continue;
        }
        // Check ANDS imm / ANDS/BICS reg
        if (((insn & 0x1f80_0000) == 0x1200_0000 or (insn & 0x1f00_0000) == 0x0a00_0000) and ((insn >> 29) & 3) == 3) {
            const is64 = (insn & 0x8000_0000) != 0;
            last_state = if (is64) .logic64 else .logic32;
            last_imm = null;
            continue;
        }
        // If any other op after the last flag writer could fall back to step_one, bail!
        if (last_state != .materialized) {
            const is_safe_post =
                (insn & 0x1f80_0000) == 0x1100_0000 or // ADD/SUB imm
                (insn & 0x1f00_0000) == 0x0b00_0000 or // ADD/SUB reg
                (insn & 0x1f00_0000) == 0x0a00_0000 or // logical reg
                (insn & 0x1f80_0000) == 0x1200_0000 or // logical imm
                (insn & 0x3b00_0000) == 0x3900_0000 or // LDR/STR uimm
                (insn & 0x3b20_0c00) == 0x3820_0800 or // LDR/STR reg-offset (sieve strb [x12, x11]!)
                (insn & 0x3b20_0400) == 0x3800_0400; // LDR/STR pre/post
            if (!is_safe_post) return .{};
        }
    }
    if (last_state == .materialized) return .{};
    return .{ .use_deferred = true, .state = last_state, .imm = last_imm };
}

fn emitSelfLoopBody(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry, cl_info: *const ClusterInfo, cur_cluster: usize) void {
    const b = &ctx.buf;
    const body = entries[blk.insn_start .. blk.insn_start + blk.insn_len - 1];
    const defer_plan = predictDeferredLoopFlags(body, ctx.hoists_active);

    ctx.materializeFlags();
    if (defer_plan.use_deferred) {
        b.i32Const(0);
        b.localSet(EmitCtx.l_fl_pending);
    }

    b.loop(.void); // $L
    const loop_nest = b.nest;
    ctx.flag_state = .materialized;
    ctx.flag_imm = null;
    if (defer_plan.use_deferred) {
        ctx.deferred_loop_state = defer_plan.state;
        ctx.deferred_loop_imm = defer_plan.imm;
    } else {
        ctx.deferred_loop_state = .materialized;
        ctx.deferred_loop_imm = null;
    }

    emitBlockBody(ctx, blk, entries);

    // Budget decrement
    b.localGet(EmitCtx.p_budget);
    b.i32Const(@intCast(blk.exec_len));
    b.i32Sub();
    b.localSet(EmitCtx.p_budget);

    const use_defer_backedge = defer_plan.use_deferred and
        ctx.flag_state == defer_plan.state and
        ctx.flag_imm == defer_plan.imm;

    if (blk.term == .branch_uncond) {
        if (use_defer_backedge) {
            b.i32Const(1);
            b.localSet(EmitCtx.l_fl_pending);
        } else if (ctx.flag_state != .materialized and bodyMayNeedFlagsOrExit(body, ctx.hoists_active)) {
            ctx.emitEnsureFlagsMaterializedCold();
        }
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        if (ctx.smp_active) {
            emitSmpBackedgeCheck(ctx);
            b.i32Eqz();
            b.i32And();
        }
        b.brIf(b.nest - loop_nest);
        ctx.emitEnsureFlagsMaterializedCold();
        b.u64Const(blk.taken_pc);
        b.localSet(EmitCtx.l_npc);
        b.localGet(EmitCtx.p_jit);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.i32Store(2, off_jit_exit_reason);
        b.br(b.nest - ctx.exit_base);
    } else {
        // Canonical single-latch conditional self-loop: combine `taken && budget > 0`
        // into ONE `br_if $L` at the bottom of the loop and push the cold exit outside `$L`!
        if (use_defer_backedge) {
            b.i32Const(1);
            b.localSet(EmitCtx.l_fl_pending);
        } else if (ctx.flag_state != .materialized and bodyMayNeedFlagsOrExit(body, ctx.hoists_active)) {
            ctx.emitEnsureFlagsMaterializedCold();
        }
        emitTermCond(ctx, blk);
        b.localTee(EmitCtx.l_t32_0);
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        b.i32And();
        if (ctx.smp_active) {
            emitSmpBackedgeCheck(ctx);
            b.i32Eqz();
            b.i32And();
        }
        b.brIf(b.nest - loop_nest);
    }
    b.end(); // $L

    if (blk.term != .branch_uncond) {
        // Cold loop exit (outside `$L` -> V8 TurboFan keeps `$L` a clean single-latch loop!)
        b.localGet(EmitCtx.l_t32_0);
        b.if_(.void);
        // Budget or SMP event hit while staying at loop header
        ctx.emitEnsureFlagsMaterializedCold();
        b.u64Const(blk.taken_pc);
        b.localSet(EmitCtx.l_npc);
        b.localGet(EmitCtx.p_jit);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.i32Store(2, off_jit_exit_reason);
        b.br(b.nest - ctx.exit_base);
        b.else_();
        // Not taken -> transfer to fall_bb cluster via direct `return_call` or exit via Xfer!
        if (blk.fall_bb >= 0 and cl_info.multi and cl_info.cl_of[@intCast(blk.fall_bb)] != cur_cluster) {
            emitClusterTransfer(ctx, @intCast(blk.fall_bb), blk.fall_pc, cl_info);
        } else {
            emitExternalExit(ctx, blk.fall_pc);
        }
        b.end();
    }
    ctx.deferred_loop_state = .materialized;
    ctx.deferred_loop_imm = null;
}

fn emitSingleTargetEdge(ctx: *EmitCtx, target_bb: i16, target_pc: u64, cl_info: *const ClusterInfo, cur_cluster: usize) void {
    if (target_bb >= 0 and cl_info.multi and cl_info.cl_of[@intCast(target_bb)] != cur_cluster) {
        emitClusterTransfer(ctx, @intCast(target_bb), target_pc, cl_info);
    } else {
        emitExternalExit(ctx, target_pc);
    }
}

fn emitBlockTerminatorSingle(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry, cl_info: *const ClusterInfo, cur_cluster: usize) void {
    const b = &ctx.buf;
    switch (blk.term) {
        .fallthrough => emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster),
        .branch_uncond => emitSingleTargetEdge(ctx, blk.taken_bb, blk.taken_pc, cl_info, cur_cluster),
        .branch_link => {
            b.u64Const(blk.fall_pc);
            ctx.setX(30);
            emitExternalExit(ctx, blk.taken_pc);
        },
        .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
            emitTermCond(ctx, blk);
            b.if_(.void);
            emitSingleTargetEdge(ctx, blk.taken_bb, blk.taken_pc, cl_info, cur_cluster);
            b.else_();
            emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster);
            b.end();
        },
        .branch_reg => {
            ctx.getX(blk.reg);
            b.localSet(EmitCtx.l_npc);
            if (blk.cond == 1) { // BLR writes X30 AFTER reading Xn
                b.u64Const(blk.fall_pc);
                ctx.setX(30);
            }
            ctx.emitEnsureFlagsMaterializedCold();
            b.localGet(EmitCtx.p_jit);
            b.u32Const(rt.ExitReason.branch_miss);
            b.i32Store(2, off_jit_exit_reason);
            b.br(b.nest - ctx.exit_base);
        },
        .exit_step => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            ctx.emitFallbackStep(term_e.pc, term_e.word);
            emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster);
        },
    }
}

fn emitInternalEdge(
    ctx: *EmitCtx,
    target_bb: i16,
    target_pc: u64,
    cur_pos: usize,
    cl_info: *const ClusterInfo,
    cur_cluster: usize,
    dispatch_nest: u32,
    bb_nest: *const [max_blocks]u32,
) void {
    const b = &ctx.buf;
    if (target_bb < 0) {
        emitExternalExit(ctx, target_pc);
        return;
    }
    const gbi: usize = @intCast(target_bb);
    if (cl_info.multi and cl_info.cl_of[gbi] != cur_cluster) {
        emitClusterTransfer(ctx, gbi, target_pc, cl_info);
        return;
    }

    const target_pos: usize = cl_info.pos_of[gbi];
    const is_backedge = target_pos <= cur_pos;

    // Materialize lazy flags across block boundary so target block sees exact l_nzcv!
    ctx.emitEnsureFlagsMaterializedCold();

    if (is_backedge) {
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        if (ctx.smp_active) {
            emitSmpBackedgeCheck(ctx);
            b.i32Eqz();
            b.i32And();
        }
        b.if_(.void);
        b.i32Const(@intCast(target_pos));
        b.localSet(EmitCtx.l_bb);
        b.br(b.nest - dispatch_nest);
        b.else_();
        b.u64Const(target_pc);
        b.localSet(EmitCtx.l_npc);
        b.localGet(EmitCtx.p_jit);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.i32Store(2, off_jit_exit_reason);
        b.br(b.nest - ctx.exit_base);
        b.end();
    } else {
        // Direct structured forward branch straight to `$b_{target_pos}` (bypasses br_table!)
        b.br(b.nest - bb_nest[target_pos]);
    }
}

fn emitBlockTerminatorMulti(
    ctx: *EmitCtx,
    blk: *const Block,
    cur_pos: usize,
    entries: []const InsnEntry,
    cl_info: *const ClusterInfo,
    cur_cluster: usize,
    dispatch_nest: u32,
    bb_nest: *const [max_blocks]u32,
) void {
    const b = &ctx.buf;
    switch (blk.term) {
        .fallthrough => emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest),
        .branch_uncond => emitInternalEdge(ctx, blk.taken_bb, blk.taken_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest),
        .branch_link => {
            b.u64Const(blk.fall_pc);
            ctx.setX(30);
            emitExternalExit(ctx, blk.taken_pc);
        },
        .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
            emitTermCond(ctx, blk);
            b.if_(.void);
            emitInternalEdge(ctx, blk.taken_bb, blk.taken_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest);
            b.else_();
            emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest);
            b.end();
            ctx.flag_state = .materialized;
            ctx.flag_imm = null;
        },
        .branch_reg => {
            ctx.getX(blk.reg);
            b.localSet(EmitCtx.l_npc);
            if (blk.cond == 1) {
                b.u64Const(blk.fall_pc);
                ctx.setX(30);
            }
            ctx.emitEnsureFlagsMaterializedCold();
            b.localGet(EmitCtx.p_jit);
            b.u32Const(rt.ExitReason.branch_miss);
            b.i32Store(2, off_jit_exit_reason);
            b.br(b.nest - ctx.exit_base);
        },
        .exit_step => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            ctx.emitFallbackStep(term_e.pc, term_e.word);
            emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest);
        },
    }
}
