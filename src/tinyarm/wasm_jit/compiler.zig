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
const cpu_profile_options = @import("cpu_profile_options");
const W = @import("wasm_emit.zig");
const rt = @import("runtime.zig");
const emit_alu = @import("emit_alu.zig");
const emit_mem = @import("emit_mem.zig");
const emit_fp = @import("emit_fp_simd.zig");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const memory = @import("../memory.zig");
const boot = @import("../boot.zig");

/// Of a region built from samples (`WasmJit.buildHot`); of any other, `usual_blocks`.
pub const max_blocks: usize = 96;
pub const usual_blocks: usize = 32;
pub const max_block_insns: usize = 48;
pub const max_region_insns: usize = 1536;
pub const usual_region_insns: usize = 384;
/// Blocks that a region can be entered at from outside.
pub const max_members: usize = 48;
const BlockMask = @Int(.unsigned, max_blocks);
pub const max_code_pages: usize = 12;
pub const max_hoists: usize = 4;
pub const meta_has_br: u32 = 1 << 28;
pub const meta_has_blr: u32 = 1 << 29;

const off_cpu_pc: u32 = @offsetOf(aarch64_cpu.Cpu, "pc");
const off_cpu_regs: u32 = @offsetOf(aarch64_cpu.Cpu, "regs");
const off_cpu_sp: u32 = @offsetOf(aarch64_cpu.Cpu, "sp");
const off_cpu_nzcv: u32 = @offsetOf(aarch64_cpu.Cpu, "nzcv");
const off_cpu_daif: u32 = @offsetOf(aarch64_cpu.Cpu, "daif");
const off_cpu_dit: u32 = @offsetOf(aarch64_cpu.Cpu, "dit");
const off_cpu_current_el: u32 = @offsetOf(aarch64_cpu.Cpu, "current_el");
const off_cpu_sp_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "sp_el0");
const off_cpu_sctlr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "sctlr_el1");
const off_cpu_ttbr0_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "ttbr0_el1");
const off_cpu_ttbr1_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "ttbr1_el1");
const off_cpu_tcr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "tcr_el1");
const off_cpu_vbar_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "vbar_el1");
const off_cpu_elr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "elr_el1");
const off_cpu_spsr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "spsr_el1");
const off_cpu_esr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "esr_el1");
const off_cpu_far_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "far_el1");
const off_cpu_cpacr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "cpacr_el1");
const off_cpu_block_generation: u32 = @offsetOf(aarch64_cpu.Cpu, "block_generation");
const off_cpu_user_block_generation: u32 = @offsetOf(aarch64_cpu.Cpu, "user_block_generation");
const off_cpu_block_validity: u32 = @offsetOf(aarch64_cpu.Cpu, "block_validity");
const off_cpu_exclusive_valid: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_valid");
const off_cpu_exclusive_addr: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_addr");
const off_cpu_exclusive_size: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_size");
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
const off_jit_exit_va: u32 = @offsetOf(rt.WasmJit, "exit_va");
const off_jit_fault_entry_pc: u32 = @offsetOf(rt.WasmJit, "fault_entry_pc");
const off_jit_exit_reason: u32 = @offsetOf(rt.WasmJit, "exit_reason");
const off_jit_probe_sink: u32 = @offsetOf(rt.WasmJit, "probe_sink");
const off_jit_probe_sink_gen: u32 = @offsetOf(rt.WasmJit, "probe_sink_gen");
const off_jit_faulted: u32 = @offsetOf(rt.WasmJit, "faulted");
const off_jit_fl_a: u32 = @offsetOf(rt.WasmJit, "fl_a");
const off_jit_fl_b: u32 = @offsetOf(rt.WasmJit, "fl_b");
const off_jit_xfer_gen_el0: u32 = @offsetOf(rt.WasmJit, "xfer_gen_el0");
const off_jit_xfer_gen_el1: u32 = @offsetOf(rt.WasmJit, "xfer_gen_el1");
const off_jit_xfer: u32 = @offsetOf(rt.WasmJit, "xfer");
const off_jit_slot_ref: u32 = @offsetOf(rt.WasmJit, "slot_ref");
const off_jit_temp_v128: u32 = @offsetOf(rt.WasmJit, "temp_v128");
const off_jit_omg_promote_slot: u32 = @offsetOf(rt.WasmJit, "omg_promote_slot");
const off_jit_smp_epoch_ptr: u32 = @offsetOf(rt.WasmJit, "smp_epoch_ptr");
const off_jit_smp_tlb_req_ptr: u32 = @offsetOf(rt.WasmJit, "smp_tlb_req_ptr");
const off_jit_smp_irq_sig_ptr: u32 = @offsetOf(rt.WasmJit, "smp_irq_sig_ptr");
const off_jit_smp_stop_ptr: u32 = @offsetOf(rt.WasmJit, "smp_stop_ptr");
const off_jit_smp_poll_ptr: u32 = @offsetOf(rt.WasmJit, "smp_poll_ptr");
const off_jit_up_irq_pending: u32 = @offsetOf(rt.WasmJit, "up_irq_pending");
const off_jit_cur_el: u32 = @offsetOf(rt.WasmJit, "cur_el");
const off_jit_live_budget: u32 = @offsetOf(rt.WasmJit, "live_budget");
const off_jit_seen_epoch: u32 = @offsetOf(rt.WasmJit, "seen_epoch");
const off_jit_seen_tlb_req: u32 = @offsetOf(rt.WasmJit, "seen_tlb_req");
const off_jit_last_ic_vpage: u32 = @offsetOf(rt.WasmJit, "last_ic_vpage");

pub const FlagState = enum(u8) {
    /// In `cpu.nzcv`, as the flags or as parked operands (`rt.parked`): only with `mem_home`.
    parked,
    materialized,
    sub64,
    sub32,
    add64,
    add32,
    logic64,
    logic32,
    ccmp_sub64,
    ccmp_sub32,
    ccmp_add64,
    ccmp_add32,
    /// FCMP of the floats in `l_fc_a`, `l_fc_b` (`fc32_loc`, `fc64_loc`).
    fcmp32,
    fcmp64,
};

/// Where V registers are, on every way that leads to the code being emitted. One that is in
/// none of its locals is at home: in `cpu` if `v_in_cpu`, else in its v128 local (`vec` then
/// says whether that is up to date).
pub const VState = struct {
    /// In its v128 local.
    vec: u32 = 0,
    /// Its lane 0 is in its f32 or f64 local.
    s: u32 = 0,
    d: u32 = 0,
    /// That local is all of it: the rest is zero.
    s_all: u32 = 0,
    d_all: u32 = 0,
    /// Ahead of `cpu`: only with `v_in_cpu`.
    dirty: u32 = 0,

    /// Registers that only a scalar local holds.
    pub inline fn loose(self: VState) u32 {
        return (self.s_all | self.d_all) & ~self.vec;
    }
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
    entry_pcs: [max_members]u64,
    entry_pos: [max_members]u8,
    is_self_loop: bool = false,
    prof_meta: u32 = 0,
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

pub const Block = struct {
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

pub const RgHoist = struct {
    is_const: bool = false,
    is_write: bool = false,
    rn: u5 = 0,
    min_off: i64 = 0,
    span: u16 = 0,
};

pub const MemPlanMode = enum(u3) {
    normal,
    head,
    use,
    rg_hoist_head,
    rg_hoist_use,
    reg_head,
};

pub const MemPlan = struct {
    mode: MemPlanMode = .normal,
    slot: u2 = 0,
    is_write: bool = false,
    is_const: bool = false,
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

    // Fixed i32 locals (4..23, count = 20)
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
    pub const l_rg_ptr0: u32 = 17;
    pub const l_hoist_mask: u32 = 21;
    pub const l_fl_cc: u32 = 22;
    pub const l_exit_reason: u32 = 23;
    pub const l_entry_budget: u32 = 24;
    pub const n_fixed_i32: u32 = 21;

    // Fixed i64 locals (25..36, count = 12)
    pub const l_npc: u32 = 25;
    pub const l_fl_a: u32 = 26;
    pub const l_fl_b: u32 = 27;
    pub const l_fl_r: u32 = 28;
    pub const l_t64_0: u32 = 29;
    pub const l_t64_1: u32 = 30;
    pub const l_t64_2: u32 = 31;
    pub const l_t64_3: u32 = 32;
    pub const l_va: u32 = 33;
    pub const l_vpage: u32 = 34;
    pub const l_hoist_tag0: u32 = 35;
    pub const l_hoist_tag1: u32 = 36;
    /// The tag that the last SoftTLB probe read.
    pub const l_tag: u32 = 37;
    /// `l_va` and `l_tag` of the access that missed: set only on the way to `$tlb_miss`.
    pub const l_miss_va: u32 = 38;
    pub const l_miss_tag: u32 = 39;
    pub const first_dyn_i64: u32 = 40;
    pub const n_fixed_i64: u32 = 15;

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
    has_shared_mem: bool = false,
    has_tail_call: bool,
    has_relaxed_fma: bool,
    has_wide_mul: bool,
    smp_active: bool,
    helpers: rt.HelperIndices,
    slot_off: u16 = 0,
    /// Offset from the WasmJit to the reference mark of table index 0.
    slot_ref_off: u32 = 0,
    slot_hot_ptr: u32 = 0,
    track_webkit_omg: bool = false,
    webkit_omg_thresh: u32 = 16_777_216,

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
    /// Locals of `emitFma` in code with fused operations, where the browser has none.
    fma_loc: u32 = 0xffff_ffff,
    fma64_loc: u32 = 0xffff_ffff,
    v_loc: [32]u32 = @splat(0xffff_ffff),
    v_mask: u32 = 0,
    v_write_mask: u32 = 0,
    s_loc: [32]u32 = @splat(0xffff_ffff),
    d_loc: [32]u32 = @splat(0xffff_ffff),
    /// The operands of `FlagState.fcmp32` and `.fcmp64`: two locals each.
    fc32_loc: u32 = 0xffff_ffff,
    fc64_loc: u32 = 0xffff_ffff,
    vs: VState = .{ .vec = 0xffff_ffff },
    /// V registers are in `cpu` at every block boundary, like X registers with `mem_home`.
    v_in_cpu: bool = false,
    /// Scalars stay in f32 and f64 locals within a block.
    v_scalars: bool = false,
    want_scalars: bool = false,
    /// Code that runs only sometimes wrote a register that a scalar local holds on the other
    /// ways: what was emitted is wrong. `emitInsnSettled` then emits it differently.
    v_conflict: bool = false,
    sha256_i32_base: u32 = 0xffff_ffff,
    sha1_sc_base: u32 = 0xffff_ffff,
    pmull_i64_base: u32 = 0xffff_ffff,
    sha1_sc_reg: [4]u8 = @splat(0xff),
    sha1_sc_age: [4]u16 = @splat(0),
    sha1_sc_tick: u16 = 0,
    sha1_sc_dirty: u4 = 0,
    sha1_sc_lane0_only: u4 = 0,

    // Compile-time lazy flag state
    flag_state: FlagState = .materialized,
    flag_imm: ?u64 = null,
    ccmp_def: u4 = 0,
    deferred_loop_state: FlagState = .materialized,
    deferred_loop_imm: ?u64 = null,
    flags_dirty: bool = false,

    /// Guest state lives in `cpu` at every block boundary. A register's local holds
    /// its value where `x_valid` says so and is ahead of `cpu` where `x_dirty` says so
    /// (a subset). Both describe every way that leads to the code being emitted.
    mem_home: bool = false,
    want_home: bool = false,
    /// Regions with `mem_home` may have left parked flags for this one.
    others_park: bool = false,
    x_valid: u32 = 0,
    x_dirty: u32 = 0,
    /// Nesting depth of the block's straight code. Deeper code runs only sometimes.
    body_nest: u32 = 0,
    /// The registers that the inner loop around the code being emitted keeps in locals.
    loop_valid: u32 = 0,
    loop_dirty: u32 = 0,
    loop_v: u32 = 0,
    loop_v_dirty: u32 = 0,

    // Nesting depth of the outermost `$exit` block (always 1 inside a function)
    exit_base: u32 = 1,
    /// Ways out that go to another region have labels of their own: `$chain` for a target
    /// known now, whose place in `xfer` is then a constant, and `$chain_ind` for the one in
    /// `l_npc`. SoftTLB misses share `$tlb_miss`.
    fast_chain: bool = false,
    /// The host's warm-up call has the engine optimize the region at once (`emitTierUp`).
    want_tier_up: bool = false,
    chain_base: u32 = 0,
    chain_ind_base: u32 = 0,
    tlb_miss_base: u32 = 0,

    // Active loop-invariant hoists (Shape B self-loops & Shape C cyclic SCCs)
    hoists: [max_hoists]HoistInfo = undefined,
    hoist_count: u8 = 0,
    hoists_active: bool = false,
    rg_hoists: [max_hoists]RgHoist = @splat(.{}),
    rg_hoist_count: u8 = 0,

    // Intra-block symbolic SoftTLB coalescing plan, dead-flag mask & SP alignment tracking
    mem_plan: [max_block_insns]MemPlan = @splat(.{}),
    mem_plan_active: bool = false,
    allow_coalesce: bool = true,
    inline_slow_mem: bool = false,
    no_coal_pcs: []const u64 = &.{},
    straddle_pcs: []const u64 = &.{},
    tlb_fill_pcs: []const u64 = &.{},
    dead_flags_mask: u64 = 0,
    cur_blk_idx: u8 = 0xff,
    sp_aligned_known: bool = false,

    pub inline fn isNoCoalPc(self: *const EmitCtx, pc: u64) bool {
        for (self.no_coal_pcs) |npc| {
            if (npc == pc) return true;
        }
        return false;
    }

    pub inline fn isStraddlePc(self: *const EmitCtx, pc: u64) bool {
        for (self.straddle_pcs) |spc| {
            if (spc == pc) return true;
        }
        return false;
    }

    pub inline fn isTlbFillPc(self: *const EmitCtx, pc: u64) bool {
        for (self.tlb_fill_pcs) |tpc| {
            if (tpc == pc) return true;
        }
        return false;
    }

    pub inline fn useInlineSlowMem(self: *const EmitCtx, pc: u64) bool {
        if (self.inline_slow_mem) return true;
        return self.isTlbFillPc(pc);
    }

    pub inline fn isCurrentInsnFlagsDead(self: *const EmitCtx) bool {
        if (self.cur_blk_idx >= 64) return false;
        return ((self.dead_flags_mask >> @intCast(self.cur_blk_idx)) & 1) != 0;
    }

    // ---- Register accessors -------------------------------------------------

    pub inline fn getX(self: *EmitCtx, reg: u5) void {
        if (reg == 31) {
            self.buf.i64Const(0);
            return;
        }
        if (self.mem_home) return self.homeGet(reg);
        const loc = self.x_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localGet(loc);
        } else {
            self.buf.localGet(p_cpu);
            self.buf.i64Load(3, off_cpu_regs + @as(u32, reg) * 8);
        }
    }

    fn homeOffset(self: *const EmitCtx, reg: u5) u32 {
        return if (reg == 31) self.spOffset() else off_cpu_regs + @as(u32, reg) * 8;
    }

    /// Pushes register `reg` (31 = SP), from its local or from `cpu`.
    fn homeGet(self: *EmitCtx, reg: u5) void {
        const bit = @as(u32, 1) << reg;
        const loc = self.x_loc[reg];
        if ((self.x_valid & bit) != 0) return self.buf.localGet(loc);
        self.buf.localGet(p_cpu);
        self.buf.i64Load(3, self.homeOffset(reg));
        if (self.buf.nest == self.body_nest and loc != 0xffff_ffff) {
            self.buf.localTee(loc);
            self.x_valid |= bit;
        }
    }

    /// Pops into register `reg` (31 = SP).
    fn homeSet(self: *EmitCtx, reg: u5) void {
        const bit = @as(u32, 1) << reg;
        const loc = self.x_loc[reg];
        const b = &self.buf;
        if (loc != 0xffff_ffff and ((self.x_valid & bit) != 0 or b.nest == self.body_nest)) {
            b.localSet(loc);
            self.x_valid |= bit;
            self.x_dirty |= bit;
            return;
        }
        // Written on this way only: `cpu` gets it at once, and the local, which
        // holds nothing on the other ways either, serves as a scratch.
        const tmp = if (loc != 0xffff_ffff) loc else l_t64_3;
        b.localSet(tmp);
        b.localGet(p_cpu);
        b.localGet(tmp);
        b.i64Store(3, self.homeOffset(reg));
    }

    /// Stores the registers of `mask` from their locals. Leaves the masks alone.
    pub fn emitStoreX(self: *EmitCtx, mask: u32) void {
        var m = mask;
        while (m != 0) : (m &= m - 1) {
            const r: u5 = @intCast(@ctz(m));
            self.buf.localGet(p_cpu);
            self.buf.localGet(self.x_loc[r]);
            self.buf.i64Store(3, self.homeOffset(r));
        }
    }

    /// Loads the registers of `mask` into their locals. Leaves the masks alone.
    pub fn emitLoadX(self: *EmitCtx, mask: u32) void {
        var m = mask;
        while (m != 0) : (m &= m - 1) {
            const r: u5 = @intCast(@ctz(m));
            self.buf.localGet(p_cpu);
            self.buf.i64Load(3, self.homeOffset(r));
            self.buf.localSet(self.x_loc[r]);
        }
    }

    /// Leaves `cpu` as the only home of the registers of `mask`, on the block's straight code.
    fn flushX(self: *EmitCtx, mask: u32) void {
        self.emitStoreX(self.x_dirty & mask);
        self.x_dirty &= ~mask;
    }

    pub const HomeState = struct { len: usize, hints: usize, valid: u32, dirty: u32, v: VState, flags: FlagSnapshot };

    pub fn homeState(self: *const EmitCtx) HomeState {
        return .{ .len = self.buf.len, .hints = self.buf.hint_count, .valid = self.x_valid, .dirty = self.x_dirty, .v = self.vs, .flags = self.saveFlags() };
    }

    /// Takes back all that was emitted since `st`.
    pub fn restoreHomeState(self: *EmitCtx, st: HomeState) void {
        self.buf.len = st.len;
        self.buf.hint_count = @intCast(st.hints);
        self.x_valid = st.valid;
        self.x_dirty = st.dirty;
        self.vs = st.v;
        self.restoreFlags(st.flags);
    }

    /// Branches to `$exit`, with the guest state in `cpu`.
    pub fn emitBrExit(self: *EmitCtx) void {
        const b = &self.buf;
        if (self.mem_home) {
            self.emitStoreX(self.x_dirty);
            if (self.flag_state == .materialized) self.emitStoreNzcv();
        }
        self.emitHomeVCold();
        b.br(b.nest - self.exit_base);
    }

    /// Leaves for the region at `target`, or at the address in `l_npc` when it is null.
    pub fn emitBrChain(self: *EmitCtx, target: ?u64) void {
        const b = &self.buf;
        if (!self.fast_chain) {
            b.u32Const(rt.ExitReason.branch_miss);
            b.localSet(l_exit_reason);
            return self.emitBrExit();
        }
        self.emitStoreX(self.x_dirty);
        self.emitHomeVCold();
        if (self.flag_state == .materialized) self.emitStoreNzcv();
        if (target) |pc| {
            b.u32Const(rt.xferSetOffset(pc));
            b.localSet(l_t32_0);
            b.br(b.nest - self.chain_base);
        } else b.br(b.nest - self.chain_ind_base);
    }

    fn emitStoreNzcv(self: *EmitCtx) void {
        self.buf.localGet(p_cpu);
        self.buf.localGet(l_nzcv);
        self.buf.i32Store(2, off_cpu_nzcv);
    }

    /// Leaves the flags in `l_nzcv`, computed from parked operands where `cpu.nzcv` names some.
    fn emitLoadNzcv(self: *EmitCtx) void {
        const b = &self.buf;
        b.localGet(p_cpu);
        b.i32Load(2, off_cpu_nzcv);
        b.localTee(l_nzcv);
        b.i32Const(rt.parked.kind_mask);
        b.i32And();
        b.ifCold(.void);
        b.localGet(p_cpu);
        b.u32Const(self.helpers.unpark_flags);
        b.callIndirect(W.TypeIdx.read_u64);
        b.i32WrapI64();
        b.localSet(l_nzcv);
        b.end();
    }

    /// Leaves the flags in `cpu` without computing them: the operands of the
    /// instruction that sets them and its kind. Leaves `flag_state` alone.
    pub fn emitParkFlags(self: *EmitCtx) void {
        const b = &self.buf;
        switch (self.flag_state) {
            .parked => return,
            .materialized => return self.emitStoreNzcv(),
            .fcmp32, .fcmp64 => {
                self.emitMaterializeCore(self.flag_state, null);
                return self.emitStoreNzcv();
            },
            else => {},
        }
        const base = baseFlagState(self.flag_state);
        const is_logic = base == .logic64 or base == .logic32;
        const small = if (self.flag_imm) |k| k < (1 << rt.parked.imm_bits) else false;
        var word: u32 = switch (base) {
            .sub64 => rt.parked.sub64,
            .sub32 => rt.parked.sub32,
            .add64 => rt.parked.add64,
            .add32 => rt.parked.add32,
            .logic64 => rt.parked.logic64,
            .logic32 => rt.parked.logic32,
            else => unreachable,
        };
        if (small) word |= rt.parked.has_imm | (@as(u32, @intCast(self.flag_imm.?)) << rt.parked.imm_shift);
        b.localGet(p_jit);
        if (is_logic or small) {
            b.localGet(l_fl_r);
            b.i64Store(3, off_jit_fl_a);
        } else {
            pushFlagA64(b, base == .sub64 or base == .sub32, self.flag_imm);
            b.i64Store(3, off_jit_fl_a);
            b.localGet(p_jit);
            pushFlagB64(b, self.flag_imm);
            b.i64Store(3, off_jit_fl_b);
        }
        b.localGet(p_cpu);
        b.u32Const(word);
        if (isCcmpState(self.flag_state)) {
            b.u32Const(@as(u32, self.ccmp_def) << 28);
            b.localGet(l_fl_cc);
            b.select();
        }
        b.i32Store(2, off_cpu_nzcv);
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
        if (self.mem_home) return self.homeGet(reg);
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
        if (self.mem_home) return self.homeSet(reg);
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
        if (self.mem_home) return self.homeSet(reg);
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

    pub inline fn sha1SlotLocal(self: *const EmitCtx, s: u2, lane: usize) u32 {
        return self.sha1_sc_base + @as(u32, s) * 4 + @as(u32, @intCast(lane));
    }

    pub inline fn findSha1Slot(self: *const EmitCtx, reg: u5) ?u2 {
        if (self.sha1_sc_base == 0xffff_ffff) return null;
        inline for (0..4) |s| {
            if (self.sha1_sc_reg[s] == reg) return @intCast(s);
        }
        return null;
    }

    pub inline fn touchSha1Slot(self: *EmitCtx, s: u2) void {
        self.sha1_sc_tick +%= 1;
        self.sha1_sc_age[s] = self.sha1_sc_tick;
    }

    pub inline fn markSha1SlotWritten(self: *EmitCtx, s: u2, lane0_only: bool) void {
        const bit = @as(u4, 1) << s;
        self.sha1_sc_dirty |= bit;
        if (lane0_only) {
            self.sha1_sc_lane0_only |= bit;
        } else {
            self.sha1_sc_lane0_only &= ~bit;
        }
    }

    pub fn emitMaterializeSha1Slot(self: *EmitCtx, s: u2) void {
        const reg_u8 = self.sha1_sc_reg[s];
        if (reg_u8 >= 32) return;
        const vloc = self.v_loc[reg_u8];
        if (vloc == 0xffff_ffff) return;
        const bit = @as(u4, 1) << s;
        if ((self.sha1_sc_lane0_only & bit) != 0) {
            self.buf.v128Const(0, 0);
            self.buf.localGet(self.sha1SlotLocal(s, 0));
            self.buf.i32x4ReplaceLane(0);
        } else {
            self.buf.localGet(self.sha1SlotLocal(s, 0));
            self.buf.simdOp(0x11); // i32x4.splat
            self.buf.localGet(self.sha1SlotLocal(s, 1));
            self.buf.i32x4ReplaceLane(1);
            self.buf.localGet(self.sha1SlotLocal(s, 2));
            self.buf.i32x4ReplaceLane(2);
            self.buf.localGet(self.sha1SlotLocal(s, 3));
            self.buf.i32x4ReplaceLane(3);
        }
        self.buf.localSet(vloc);
    }

    pub fn allocSha1Slot(self: *EmitCtx, reg: u5) u2 {
        if (self.findSha1Slot(reg)) |existing| {
            self.touchSha1Slot(existing);
            return existing;
        }
        var pick: u2 = 0;
        var found_empty = false;
        inline for (0..4) |s| {
            if (!found_empty and self.sha1_sc_reg[s] == 0xff) {
                pick = @intCast(s);
                found_empty = true;
            }
        }
        if (!found_empty) {
            var best_age = self.sha1_sc_age[0];
            inline for (1..4) |s| {
                const d: u16 = self.sha1_sc_tick -% self.sha1_sc_age[s];
                const best_d: u16 = self.sha1_sc_tick -% best_age;
                if (d > best_d) {
                    best_age = self.sha1_sc_age[s];
                    pick = @intCast(s);
                }
            }
            const bit = @as(u4, 1) << pick;
            if ((self.sha1_sc_dirty & bit) != 0) {
                self.emitMaterializeSha1Slot(pick);
                self.sha1_sc_dirty &= ~bit;
            }
        }
        const pbit = @as(u4, 1) << pick;
        self.sha1_sc_reg[pick] = reg;
        self.sha1_sc_dirty &= ~pbit;
        self.sha1_sc_lane0_only &= ~pbit;
        self.touchSha1Slot(pick);
        return pick;
    }

    pub fn emitMaterializeDirtySha1ScalarCold(self: *EmitCtx) void {
        if (self.sha1_sc_dirty == 0) return;
        inline for (0..4) |s| {
            const bit = @as(u4, 1) << @intCast(s);
            if ((self.sha1_sc_dirty & bit) != 0) {
                self.emitMaterializeSha1Slot(@intCast(s));
            }
        }
    }

    pub fn flushAllSha1Scalar(self: *EmitCtx) void {
        if (self.sha1_sc_dirty != 0) {
            inline for (0..4) |s| {
                const bit = @as(u4, 1) << @intCast(s);
                if ((self.sha1_sc_dirty & bit) != 0) {
                    self.emitMaterializeSha1Slot(@intCast(s));
                }
            }
            self.sha1_sc_dirty = 0;
        }
    }

    pub fn resetAndFlushSha1Scalar(self: *EmitCtx) void {
        self.flushAllSha1Scalar();
        self.sha1_sc_reg = @splat(0xff);
        self.sha1_sc_lane0_only = 0;
    }

    /// Pushes the flags that FCMP sets for the operands in its two locals.
    pub fn pushFcmpNzcv(self: *EmitCtx, is_f64: bool) void {
        const b = &self.buf;
        const a = if (is_f64) self.fc64_loc else self.fc32_loc;
        const cmp = struct {
            fn cmp(buf: *W.Buf, first: u32, op: W.Buf.FloatCmp, f64s: bool) void {
                buf.localGet(first);
                buf.localGet(first + 1);
                buf.fcmp(op, f64s);
            }
        }.cmp;
        // N = a < b, Z = a == b, C = !(a < b), V = neither a < b nor a >= b. No scratch
        // local: the caller may have something in any of them.
        cmp(b, a, .lt, is_f64);
        b.i32Const(31);
        b.i32Shl();
        cmp(b, a, .eq, is_f64);
        b.i32Const(30);
        b.i32Shl();
        b.i32Or();
        cmp(b, a, .lt, is_f64);
        b.i32Eqz();
        b.i32Const(29);
        b.i32Shl();
        b.i32Or();
        cmp(b, a, .lt, is_f64);
        cmp(b, a, .ge, is_f64);
        b.i32Or();
        b.i32Eqz();
        b.i32Const(28);
        b.i32Shl();
        b.i32Or();
    }

    // ---- V registers ---------------------------------------------------------

    inline fn vOffset(reg: u5) u32 {
        return off_cpu_vregs + @as(u32, reg) * 16;
    }

    /// Whether `vs` counts at all. Regions with SHA code keep V registers in their v128
    /// locals throughout.
    inline fn tracksV(self: *const EmitCtx) bool {
        return self.v_in_cpu or self.v_scalars;
    }

    inline fn onStraightCode(self: *const EmitCtx) bool {
        return self.buf.nest == self.body_nest;
    }

    /// Every register is at home: so it is at each block's start, unless the block follows one
    /// other block only.
    pub fn resetV(self: *EmitCtx) void {
        self.vs = .{ .vec = if (self.v_in_cpu) 0 else 0xffff_ffff };
    }

    /// Pushes all of a register. Leaves `vs` alone.
    fn pushV(self: *EmitCtx, reg: u5) void {
        const b = &self.buf;
        const bit = @as(u32, 1) << reg;
        if ((self.vs.vec & bit) != 0 and self.v_loc[reg] != 0xffff_ffff) {
            b.localGet(self.v_loc[reg]);
        } else if ((self.vs.s_all & bit) != 0) {
            b.v128Const(0, 0);
            b.localGet(self.s_loc[reg]);
            b.f32x4ReplaceLane(0);
        } else if ((self.vs.d_all & bit) != 0) {
            b.v128Const(0, 0);
            b.localGet(self.d_loc[reg]);
            b.f64x2ReplaceLane(0);
        } else {
            b.localGet(p_cpu);
            b.v128Load(4, vOffset(reg));
        }
    }

    /// Stores the registers of `mask` in `cpu`. Leaves `vs` alone.
    pub fn emitStoreV(self: *EmitCtx, mask: u32) void {
        var m = mask;
        while (m != 0) : (m &= m - 1) {
            const r: u5 = @intCast(@ctz(m));
            self.buf.localGet(p_cpu);
            self.pushV(r);
            self.buf.v128Store(4, vOffset(r));
        }
    }

    /// Brings the registers of `mask` into their v128 locals. Leaves `vs` alone.
    pub fn emitLoadV(self: *EmitCtx, mask: u32) void {
        var m = mask & ~self.vs.vec;
        while (m != 0) : (m &= m - 1) {
            const r: u5 = @intCast(@ctz(m));
            self.pushV(r);
            self.buf.localSet(self.v_loc[r]);
        }
    }

    pub fn flushV(self: *EmitCtx, mask: u32) void {
        self.emitStoreV(self.vs.dirty & mask);
        self.vs.dirty &= ~mask;
    }

    /// Brings every register home on a way out. Leaves `vs` alone.
    pub fn emitHomeVCold(self: *EmitCtx) void {
        if (self.v_in_cpu) self.emitStoreV(self.vs.dirty) else self.emitLoadV(self.vs.loose());
    }

    /// On straight code: no register is in a scalar local only.
    pub fn settleV(self: *EmitCtx) void {
        const loose = self.vs.loose();
        self.emitLoadV(loose);
        self.vs.vec |= loose;
    }

    /// Ends a block whose registers are at home in locals.
    fn endBlockV(self: *EmitCtx) void {
        if (self.v_in_cpu or !self.v_scalars) return;
        self.settleV();
        self.resetV();
    }

    /// Forgets the scalar locals of `bit`'s register.
    inline fn dropScalars(self: *EmitCtx, bit: u32) void {
        self.vs.s &= ~bit;
        self.vs.d &= ~bit;
        self.vs.s_all &= ~bit;
        self.vs.d_all &= ~bit;
    }

    /// Pushes lane 0 as a float.
    pub fn getS(self: *EmitCtx, reg: u5) void {
        const b = &self.buf;
        const bit = @as(u32, 1) << reg;
        const loc = self.s_loc[reg];
        if (self.v_scalars and loc != 0xffff_ffff) {
            if ((self.vs.s & bit) != 0) return b.localGet(loc);
            if (((self.vs.vec | self.vs.d_all) & bit) == 0) {
                b.localGet(p_cpu);
                b.f32Load(2, vOffset(reg));
                if (self.onStraightCode()) {
                    b.localTee(loc);
                    self.vs.s |= bit;
                }
                return;
            }
        }
        self.getV(reg);
        b.f32x4ExtractLane(0);
    }

    /// Pushes lane 0 as a double.
    pub fn getD(self: *EmitCtx, reg: u5) void {
        const b = &self.buf;
        const bit = @as(u32, 1) << reg;
        const loc = self.d_loc[reg];
        if (self.v_scalars and loc != 0xffff_ffff) {
            if ((self.vs.d & bit) != 0) return b.localGet(loc);
            if (((self.vs.vec | self.vs.s_all) & bit) == 0) {
                b.localGet(p_cpu);
                b.f64Load(3, vOffset(reg));
                if (self.onStraightCode()) {
                    b.localTee(loc);
                    self.vs.d |= bit;
                }
                return;
            }
        }
        self.getV(reg);
        b.f64x2ExtractLane(0);
    }

    /// Can `emit_fp_simd.emitFma` be used here?
    pub fn canFuse(self: *const EmitCtx) bool {
        return self.has_relaxed_fma or self.fma_loc != 0xffff_ffff;
    }

    /// Pushes a vector of which only lane 0 counts.
    pub fn getLane0(self: *EmitCtx, reg: u5, is_f64: bool) void {
        const bit = @as(u32, 1) << reg;
        if (self.v_scalars and (self.vs.vec & bit) == 0) {
            if (is_f64 and (self.vs.d & bit) != 0) {
                self.buf.localGet(self.d_loc[reg]);
                self.buf.simdOp(0x14); // f64x2.splat
                return;
            }
            if (!is_f64 and (self.vs.s & bit) != 0) {
                self.buf.localGet(self.s_loc[reg]);
                self.buf.simdOp(0x13); // f32x4.splat
                return;
            }
        }
        self.getV(reg);
    }

    /// Pops a float into lane 0 and clears the rest.
    pub fn setS(self: *EmitCtx, reg: u5) void {
        const b = &self.buf;
        const bit = @as(u32, 1) << reg;
        const loc = self.s_loc[reg];
        if (self.v_scalars and loc != 0xffff_ffff and (self.onStraightCode() or (self.vs.s_all & bit) != 0)) {
            b.localSet(loc);
            self.dropScalars(bit);
            self.vs.vec &= ~bit;
            self.vs.s |= bit;
            self.vs.s_all |= bit;
            self.vs.dirty |= bit;
            return;
        }
        b.localSet(self.f32_loc1);
        b.v128Const(0, 0);
        b.localGet(self.f32_loc1);
        b.f32x4ReplaceLane(0);
        self.setV(reg);
    }

    /// Pops a double into lane 0 and clears the rest.
    pub fn setD(self: *EmitCtx, reg: u5) void {
        const b = &self.buf;
        const bit = @as(u32, 1) << reg;
        const loc = self.d_loc[reg];
        if (self.v_scalars and loc != 0xffff_ffff and (self.onStraightCode() or (self.vs.d_all & bit) != 0)) {
            b.localSet(loc);
            self.dropScalars(bit);
            self.vs.vec &= ~bit;
            self.vs.d |= bit;
            self.vs.d_all |= bit;
            self.vs.dirty |= bit;
            return;
        }
        b.localSet(self.f64_loc1);
        b.v128Const(0, 0);
        b.localGet(self.f64_loc1);
        b.f64x2ReplaceLane(0);
        self.setV(reg);
    }

    /// Pops an address, loads an S (`size_log2` 2) or D register from there.
    pub fn emitLoadLane0(self: *EmitCtx, size_log2: u2, off: u32, reg: u5) void {
        const b = &self.buf;
        if (size_log2 == 2 and self.v_scalars and self.s_loc[reg] != 0xffff_ffff) {
            b.f32Load(0, off);
            return self.setS(reg);
        }
        if (size_log2 == 2) b.v128Load32Zero(0, off) else b.v128Load64Zero(0, off);
        self.setV(reg);
    }

    /// Pops an address, stores the low `1 << size_log2` bytes of a register there.
    pub fn emitStoreLane0(self: *EmitCtx, size_log2: u2, off: u32, reg: u5) void {
        const b = &self.buf;
        const bit = @as(u32, 1) << reg;
        if (self.v_scalars and (self.vs.vec & bit) == 0) {
            if (size_log2 == 2 and self.s_loc[reg] != 0xffff_ffff and (self.vs.d_all & bit) == 0) {
                self.getS(reg);
                return b.f32Store(0, off);
            }
            if (size_log2 == 3 and self.d_loc[reg] != 0xffff_ffff and (self.vs.s_all & bit) == 0) {
                self.getD(reg);
                return b.f64Store(0, off);
            }
        }
        self.getV(reg);
        b.v128StoreLane(size_log2, 0, off, 0);
    }

    pub inline fn getV(self: *EmitCtx, reg: u5) void {
        if (self.tracksV()) {
            const bit = @as(u32, 1) << reg;
            self.pushV(reg);
            if ((self.vs.vec & bit) == 0 and self.onStraightCode() and self.v_loc[reg] != 0xffff_ffff) {
                self.buf.localTee(self.v_loc[reg]);
                self.vs.vec |= bit;
            }
            return;
        }
        if (self.sha1_sc_dirty != 0) {
            if (self.findSha1Slot(reg)) |s| {
                const bit = @as(u4, 1) << s;
                if ((self.sha1_sc_dirty & bit) != 0) {
                    self.emitMaterializeSha1Slot(s);
                    self.sha1_sc_dirty &= ~bit;
                }
            }
        }
        const loc = self.v_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localGet(loc);
        } else {
            self.buf.localGet(p_cpu);
            self.buf.v128Load(4, off_cpu_vregs + @as(u32, reg) * 16);
        }
    }

    pub inline fn setV(self: *EmitCtx, reg: u5) void {
        if (self.tracksV()) return self.setTrackedV(reg);
        if (self.sha1_sc_base != 0xffff_ffff) {
            if (self.findSha1Slot(reg)) |s| {
                const bit = @as(u4, 1) << s;
                self.sha1_sc_reg[s] = 0xff;
                self.sha1_sc_dirty &= ~bit;
                self.sha1_sc_lane0_only &= ~bit;
            }
        }
        const loc = self.v_loc[reg];
        if (loc != 0xffff_ffff) {
            self.buf.localSet(loc);
        } else {
            // Spill directly to cpu.vregs[reg] via scratch? Better: always allocate v_loc when v_mask bit set.
            self.buf.drop();
        }
    }

    fn setTrackedV(self: *EmitCtx, reg: u5) void {
        const b = &self.buf;
        const bit = @as(u32, 1) << reg;
        const loc = if (self.v_loc[reg] != 0xffff_ffff) self.v_loc[reg] else self.v_tmp1;
        b.localSet(loc);
        if (self.v_loc[reg] != 0xffff_ffff and (self.onStraightCode() or (self.vs.vec & bit) != 0)) {
            self.dropScalars(bit);
            self.vs.vec |= bit;
            self.vs.dirty |= bit;
            return;
        }
        if (((self.vs.s_all | self.vs.d_all) & bit) != 0) self.v_conflict = true;
        // Written on this way only: `cpu` gets it at once, and the local serves as a scratch.
        self.dropScalars(bit);
        b.localGet(p_cpu);
        b.localGet(loc);
        b.v128Store(4, vOffset(reg));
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

    inline fn baseFlagState(state: FlagState) FlagState {
        return switch (state) {
            .ccmp_sub64 => .sub64,
            .ccmp_sub32 => .sub32,
            .ccmp_add64 => .add64,
            .ccmp_add32 => .add32,
            else => state,
        };
    }

    inline fn isCcmpState(state: FlagState) bool {
        return switch (state) {
            .ccmp_sub64, .ccmp_sub32, .ccmp_add64, .ccmp_add32 => true,
            else => false,
        };
    }

    inline fn constCondHolds(cond: u4, nzcv: u4) bool {
        const n = (nzcv & 8) != 0;
        const z = (nzcv & 4) != 0;
        const c = (nzcv & 2) != 0;
        const v = (nzcv & 1) != 0;
        return switch (cond) {
            0 => z,
            1 => !z,
            2 => c,
            3 => !c,
            4 => n,
            5 => !n,
            6 => v,
            7 => !v,
            8 => c and !z,
            9 => !c or z,
            10 => n == v,
            11 => n != v,
            12 => !z and (n == v),
            13 => z or (n != v),
            14, 15 => true,
        };
    }

    pub fn emitMaterializeExplicit(self: *EmitCtx, state: FlagState, imm: ?u64) void {
        const b = &self.buf;
        if (state == .parked) return self.emitLoadNzcv();
        if (isCcmpState(state)) {
            b.localGet(l_fl_cc);
            b.if_(.void);
            self.emitMaterializeCore(baseFlagState(state), imm);
            b.else_();
            b.u32Const(@as(u32, self.ccmp_def) << 28);
            b.localSet(l_nzcv);
            b.end();
            return;
        }
        self.emitMaterializeCore(state, imm);
    }

    fn emitMaterializeCore(self: *EmitCtx, state: FlagState, imm: ?u64) void {
        const b = &self.buf;
        switch (state) {
            .parked, .materialized, .ccmp_sub64, .ccmp_sub32, .ccmp_add64, .ccmp_add32 => return,
            .fcmp32, .fcmp64 => {
                self.pushFcmpNzcv(state == .fcmp64);
                b.localSet(l_nzcv);
            },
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
                // Compute a once into l_t64_2 (saves 2x recomputation when imm != null!)
                pushFlagA64(b, true, imm);
                b.localSet(l_t64_2);
                // N
                b.localGet(l_fl_r);
                b.i64Const(32);
                b.i64ShrU();
                b.i32WrapI64();
                b.u32Const(0x8000_0000);
                b.i32And();
                // Z
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                // C = (a >=u b)
                b.localGet(l_t64_2);
                pushFlagB64(b, imm);
                b.i64GeU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = (((a ^ b) & (a ^ r)) >> 35) & 0x1000_0000
                b.localGet(l_t64_2);
                pushFlagB64(b, imm);
                b.i64Xor();
                b.localGet(l_t64_2);
                b.localGet(l_fl_r);
                b.i64Xor();
                b.i64And();
                b.i64Const(35);
                b.i64ShrU();
                b.i32WrapI64();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .sub32 => {
                pushFlagA32(b, true, imm);
                b.localSet(l_t32_1);
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.u32Const(0x8000_0000);
                b.i32And();
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                b.localGet(l_t32_1);
                pushFlagB32(b, imm);
                b.i32GeU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                b.localGet(l_t32_1);
                pushFlagB32(b, imm);
                b.i32Xor();
                b.localGet(l_t32_1);
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.i32Xor();
                b.i32And();
                b.i32Const(3);
                b.i32ShrU();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .add64 => {
                pushFlagA64(b, false, imm);
                b.localSet(l_t64_2);
                b.localGet(l_fl_r);
                b.i64Const(32);
                b.i64ShrU();
                b.i32WrapI64();
                b.u32Const(0x8000_0000);
                b.i32And();
                b.localGet(l_fl_r);
                b.i64Eqz();
                b.i32Const(30);
                b.i32Shl();
                b.i32Or();
                // C = (r <u a)
                b.localGet(l_fl_r);
                b.localGet(l_t64_2);
                b.i64LtU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = ((~(a ^ b) & (a ^ r)) >> 35) & 0x1000_0000
                b.localGet(l_t64_2);
                pushFlagB64(b, imm);
                b.i64Xor();
                b.i64Const(-1);
                b.i64Xor();
                b.localGet(l_t64_2);
                b.localGet(l_fl_r);
                b.i64Xor();
                b.i64And();
                b.i64Const(35);
                b.i64ShrU();
                b.i32WrapI64();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Or();
                b.localSet(l_nzcv);
            },
            .add32 => {
                pushFlagA32(b, false, imm);
                b.localSet(l_t32_1);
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
                b.localGet(l_t32_1);
                b.i32LtU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                b.localGet(l_t32_1);
                pushFlagB32(b, imm);
                b.i32Xor();
                b.i32Const(-1);
                b.i32Xor();
                b.localGet(l_t32_1);
                b.localGet(l_fl_r);
                b.i32WrapI64();
                b.i32Xor();
                b.i32And();
                b.i32Const(3);
                b.i32ShrU();
                b.u32Const(0x1000_0000);
                b.i32And();
                b.i32Or();
                b.localSet(l_nzcv);
            },
        }
    }

    pub fn materializeFlags(self: *EmitCtx) void {
        if (self.flag_state != .materialized) {
            self.emitMaterializeExplicit(self.flag_state, self.flag_imm);
            // Another way may not have loaded them, and `cpu` still holds them.
            if (self.flag_state == .parked and self.buf.nest != self.body_nest) return;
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
        if (self.mem_home) return self.emitParkFlags();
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

    /// When a `branch_cond` proves `a == b` (`SUBS` EQ-taken / NE-not-taken -> `0x6000_0000`,
    /// `ANDS` EQ-taken / NE-not-taken -> `0x4000_0000`), emit constant 2-op NZCV instead of 28 ops!
    pub fn emitKnownBranchFlagsIfAny(self: *EmitCtx, kind: TermKind, cond: u4, taken: bool) bool {
        if (kind != .branch_cond) return false;
        const is_eq = (cond == 0 and taken) or (cond == 1 and !taken);
        if (!is_eq) return false;
        if (self.flag_state == .sub64 or self.flag_state == .sub32 or self.flag_state == .fcmp64 or self.flag_state == .fcmp32) {
            self.buf.u32Const(0x6000_0000);
            self.buf.localSet(l_nzcv);
            self.flag_state = .materialized;
            self.flag_imm = null;
            self.deferred_loop_state = .materialized;
            self.deferred_loop_imm = null;
            return true;
        }
        if (self.flag_state == .logic64 or self.flag_state == .logic32) {
            self.buf.u32Const(0x4000_0000);
            self.buf.localSet(l_nzcv);
            self.flag_state = .materialized;
            self.flag_imm = null;
            self.deferred_loop_state = .materialized;
            self.deferred_loop_imm = null;
            return true;
        }
        return false;
    }

    /// Emit native Wasm comparison for a non-ccmp lazy FlagState; covers ALL 14 non-AL conditions!
    fn emitLazyCondCore(self: *EmitCtx, base: FlagState, imm: ?u64, cond: u4) void {
        const b = &self.buf;
        switch (base) {
            .fcmp32, .fcmp64 => {
                const f64s = base == .fcmp64;
                const a = if (f64s) self.fc64_loc else self.fc32_loc;
                if (cond == 6 or cond == 7) { // unordered: one of them is not itself
                    b.localGet(a);
                    b.localGet(a);
                    b.fcmp(.eq, f64s);
                    b.localGet(a + 1);
                    b.localGet(a + 1);
                    b.fcmp(.eq, f64s);
                    b.i32And();
                    if (cond == 6) b.i32Eqz();
                    return;
                }
                b.localGet(a);
                b.localGet(a + 1);
                // C is clear and N set only for "less", and N differs from V for "less" or unordered.
                b.fcmp(switch (cond) {
                    0 => .eq,
                    1 => .ne,
                    2, 3, 4, 5 => .lt,
                    8, 9 => .le,
                    10, 11 => .ge,
                    12, 13 => .gt,
                    else => unreachable,
                }, f64s);
                switch (cond) {
                    2, 5, 8, 11, 13 => b.i32Eqz(),
                    else => {},
                }
            },
            .sub64 => switch (cond) {
                0 => {
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                },
                1 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                },
                2 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64GeU();
                },
                3 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64LtU();
                },
                4 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64LtS();
                },
                5 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64GeS();
                },
                6, 7 => { // VS/VC: ((a ^ b) & (a ^ r)) <s 0 / >=s 0
                    pushFlagA64(b, true, imm);
                    b.localTee(l_t64_2);
                    pushFlagB64(b, imm);
                    b.i64Xor();
                    b.localGet(l_t64_2);
                    b.localGet(l_fl_r);
                    b.i64Xor();
                    b.i64And();
                    b.i64Const(0);
                    if (cond == 6) b.i64LtS() else b.i64GeS();
                },
                8 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64GtU();
                },
                9 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64LeU();
                },
                10 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64GeS();
                },
                11 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64LtS();
                },
                12 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64GtS();
                },
                13 => {
                    pushFlagA64(b, true, imm);
                    pushFlagB64(b, imm);
                    b.i64LeS();
                },
                else => b.i32Const(1),
            },
            .sub32 => switch (cond) {
                0 => {
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                },
                1 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                },
                2 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32GeU();
                },
                3 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32LtU();
                },
                4 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32LtS();
                },
                5 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32GeS();
                },
                6, 7 => {
                    pushFlagA32(b, true, imm);
                    b.localTee(l_t32_1);
                    pushFlagB32(b, imm);
                    b.i32Xor();
                    b.localGet(l_t32_1);
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Xor();
                    b.i32And();
                    b.i32Const(0);
                    if (cond == 6) b.i32LtS() else b.i32GeS();
                },
                8 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32GtU();
                },
                9 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32LeU();
                },
                10 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32GeS();
                },
                11 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32LtS();
                },
                12 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32GtS();
                },
                13 => {
                    pushFlagA32(b, true, imm);
                    pushFlagB32(b, imm);
                    b.i32LeS();
                },
                else => b.i32Const(1),
            },
            .add64 => switch (cond) {
                0 => {
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                },
                1 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                },
                2 => {
                    b.localGet(l_fl_r);
                    pushFlagA64(b, false, imm);
                    b.i64LtU();
                }, // CS: r <u a
                3 => {
                    b.localGet(l_fl_r);
                    pushFlagA64(b, false, imm);
                    b.i64GeU();
                }, // CC: r >=u a
                4 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64LtS();
                },
                5 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64GeS();
                },
                6, 7 => { // VS/VC: ((a ^ r) & (b ^ r)) <s 0 / >=s 0
                    pushFlagA64(b, false, imm);
                    b.localGet(l_fl_r);
                    b.i64Xor();
                    pushFlagB64(b, imm);
                    b.localGet(l_fl_r);
                    b.i64Xor();
                    b.i64And();
                    b.i64Const(0);
                    if (cond == 6) b.i64LtS() else b.i64GeS();
                },
                8 => { // HI: (r <u a) && (r != 0)
                    b.localGet(l_fl_r);
                    pushFlagA64(b, false, imm);
                    b.i64LtU();
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                    b.i32And();
                },
                9 => { // LS: (r >=u a) || (r == 0)
                    b.localGet(l_fl_r);
                    pushFlagA64(b, false, imm);
                    b.i64GeU();
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                    b.i32Or();
                },
                10, 11 => { // GE/LT: (r ^ ((a ^ r) & (b ^ r))) >=s 0 / <s 0
                    b.localGet(l_fl_r);
                    pushFlagA64(b, false, imm);
                    b.localGet(l_fl_r);
                    b.i64Xor();
                    pushFlagB64(b, imm);
                    b.localGet(l_fl_r);
                    b.i64Xor();
                    b.i64And();
                    b.i64Xor();
                    b.i64Const(0);
                    if (cond == 10) b.i64GeS() else b.i64LtS();
                },
                12 => { // GT: r != 0 && N == V
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                    self.emitLazyCondCore(.add64, imm, 10);
                    b.i32And();
                },
                13 => { // LE: r == 0 || N != V
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                    self.emitLazyCondCore(.add64, imm, 11);
                    b.i32Or();
                },
                else => b.i32Const(1),
            },
            .add32 => switch (cond) {
                0 => {
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                },
                1 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                },
                2 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    pushFlagA32(b, false, imm);
                    b.i32LtU();
                },
                3 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    pushFlagA32(b, false, imm);
                    b.i32GeU();
                },
                4 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32LtS();
                },
                5 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32GeS();
                },
                6, 7 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.localTee(l_t32_1);
                    pushFlagA32(b, false, imm);
                    b.i32Xor();
                    b.localGet(l_t32_1);
                    pushFlagB32(b, imm);
                    b.i32Xor();
                    b.i32And();
                    b.i32Const(0);
                    if (cond == 6) b.i32LtS() else b.i32GeS();
                },
                8 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    pushFlagA32(b, false, imm);
                    b.i32LtU();
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                    b.i32And();
                },
                9 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    pushFlagA32(b, false, imm);
                    b.i32GeU();
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                    b.i32Or();
                },
                10, 11 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.localTee(l_t32_1);
                    b.localGet(l_t32_1);
                    pushFlagA32(b, false, imm);
                    b.i32Xor();
                    b.localGet(l_t32_1);
                    pushFlagB32(b, imm);
                    b.i32Xor();
                    b.i32And();
                    b.i32Xor();
                    b.i32Const(0);
                    if (cond == 10) b.i32GeS() else b.i32LtS();
                },
                12 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                    self.emitLazyCondCore(.add32, imm, 10);
                    b.i32And();
                },
                13 => {
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                    self.emitLazyCondCore(.add32, imm, 11);
                    b.i32Or();
                },
                else => b.i32Const(1),
            },
            .logic64 => switch (cond) {
                0 => {
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                },
                1 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                },
                2, 6, 8 => b.i32Const(0), // C=0, V=0
                3, 7, 9 => b.i32Const(1),
                4, 11 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64LtS();
                },
                5, 10 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64GeS();
                },
                12 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64GtS();
                },
                13 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64LeS();
                },
                else => b.i32Const(1),
            },
            .logic32 => switch (cond) {
                0 => {
                    b.localGet(l_fl_r);
                    b.i64Eqz();
                },
                1 => {
                    b.localGet(l_fl_r);
                    b.i64Const(0);
                    b.i64Ne();
                },
                2, 6, 8 => b.i32Const(0),
                3, 7, 9 => b.i32Const(1),
                4, 11 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32LtS();
                },
                5, 10 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32GeS();
                },
                12 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32GtS();
                },
                13 => {
                    b.localGet(l_fl_r);
                    b.i32WrapI64();
                    b.i32Const(0);
                    b.i32LeS();
                },
                else => b.i32Const(1),
            },
            else => unreachable,
        }
    }

    /// Push i32 (0 or 1) onto Wasm stack for ARM64 condition `cond` (0..15).
    /// Folds directly to native Wasm comparisons whenever lazy flags (including CCMP!) are active!
    pub fn emitCondTest(self: *EmitCtx, cond: u4) void {
        const b = &self.buf;
        if (cond == 14 or cond == 15) {
            b.i32Const(1);
            return;
        }
        if (self.flag_state != .materialized and self.flag_state != .parked) {
            if (isCcmpState(self.flag_state)) {
                self.emitLazyCondCore(baseFlagState(self.flag_state), self.flag_imm, cond);
                if (!constCondHolds(cond, self.ccmp_def)) {
                    b.localGet(l_fl_cc);
                    b.i32And();
                } else {
                    b.i32Const(1);
                    b.localGet(l_fl_cc);
                    b.select();
                }
                return;
            }
            self.emitLazyCondCore(self.flag_state, self.flag_imm, cond);
            return;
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
        if (self.mem_home) {
            self.emitStoreX(self.x_dirty);
            if (self.flag_state == .materialized) self.emitStoreNzcv();
        } else for (0..31) |r| {
            if (self.x_loc[r] != 0xffff_ffff and ((self.x_write_mask >> @intCast(r)) & 1) != 0) {
                b.localGet(p_cpu);
                b.localGet(self.x_loc[r]);
                b.i64Store(3, off_cpu_regs + @as(u32, @intCast(r)) * 8);
            }
        }
        if (!self.mem_home and self.x_loc[31] != 0xffff_ffff and ((self.x_write_mask >> 31) & 1) != 0) {
            b.localGet(p_cpu);
            b.localGet(self.x_loc[31]);
            b.i64Store(3, self.spOffset());
        }
        if (!self.mem_home and (self.writes_nzcv or self.flags_dirty)) {
            b.localGet(p_cpu);
            b.localGet(l_nzcv);
            b.i32Store(2, off_cpu_nzcv);
        }
        self.emitHomeVCold();
        if (!self.v_in_cpu and self.has_simd and self.v_write_mask != 0) {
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
        if (!self.mem_home) self.materializeFlags();
        self.emitSpillRegsOnly();
    }

    pub fn emitReloadAll(self: *EmitCtx, kill_x: u32, kill_nzcv: bool) void {
        const b = &self.buf;
        if (!self.mem_home) for (0..31) |r| {
            if (self.x_loc[r] != 0xffff_ffff and ((kill_x >> @intCast(r)) & 1) == 0) {
                b.localGet(p_cpu);
                b.i64Load(3, off_cpu_regs + @as(u32, @intCast(r)) * 8);
                b.localSet(self.x_loc[r]);
            }
        };
        if (!self.mem_home and self.x_loc[31] != 0xffff_ffff and ((kill_x >> 31) & 1) == 0) {
            b.localGet(p_cpu);
            b.i64Load(3, self.spOffset());
            b.localSet(self.x_loc[31]);
        }
        if (!self.mem_home and (self.uses_nzcv_in or self.writes_nzcv) and !kill_nzcv) {
            if (self.others_park) {
                self.emitLoadNzcv();
            } else {
                b.localGet(p_cpu);
                b.i32Load(2, off_cpu_nzcv);
                b.localSet(l_nzcv);
            }
        }
        if (self.tpidr_loc != 0xffff_ffff) {
            b.localGet(p_cpu);
            b.i64Load(3, off_cpu_tpidr_el0);
            b.localSet(self.tpidr_loc);
        }
        if (self.v_in_cpu or self.v_scalars) {
            if (self.onStraightCode()) {
                self.resetV();
            } else {
                // The helper may have written any of them.
                if (self.vs.loose() != 0) self.v_conflict = true;
                self.vs = .{ .vec = self.vs.vec, .dirty = self.vs.dirty };
            }
        }
        if (self.has_simd and self.v_mask != 0) {
            for (0..32) |v| {
                if (self.v_loc[v] != 0xffff_ffff and (!self.v_in_cpu or ((self.vs.vec >> @intCast(v)) & 1) != 0)) {
                    b.localGet(p_cpu);
                    b.v128Load(4, off_cpu_vregs + @as(u32, @intCast(v)) * 16);
                    b.localSet(self.v_loc[v]);
                }
            }
        }
        if (self.mem_home) {
            if (b.nest == self.body_nest) {
                self.x_valid = 0;
                self.x_dirty = 0;
                self.flag_state = .parked;
            } else {
                self.emitLoadX(self.x_valid);
                if (self.flag_state != .parked) {
                    b.localGet(p_cpu);
                    b.i32Load(2, off_cpu_nzcv);
                    b.localSet(l_nzcv);
                    self.flag_state = .materialized;
                }
            }
        } else self.flag_state = .materialized;
        self.flag_imm = null;
        self.deferred_loop_state = .materialized;
        self.deferred_loop_imm = null;
    }

    /// Pure-leaf single-instruction hand-back exit (for rare FP NaN/FZ-min-normal or
    /// FJCVTZS out-of-range): keeps FP/V8 functions 100% leaf (ZERO `call_indirect`)!
    pub fn emitStepOneExit(self: *EmitCtx, pc: u64) void {
        const b = &self.buf;
        self.emitMaterializeDirtySha1ScalarCold();
        self.emitEnsureFlagsMaterializedCold();
        b.u64Const(pc);
        b.localSet(l_npc);
        b.u32Const(rt.ExitReason.step_one);
        b.localSet(l_exit_reason);
        self.emitBrExit();
    }

    /// Branch cleanly to the function's ONE shared `$exit` epilogue with
    /// `ExitReason.fault` at `pc` (`fault_entry_pc` is stamped once in `emitEpilogue`!).
    pub fn emitFaultExit(self: *EmitCtx, pc: u64) void {
        const b = &self.buf;
        self.emitMaterializeDirtySha1ScalarCold();
        self.emitEnsureFlagsMaterializedCold();
        b.u64Const(pc);
        b.localSet(l_npc);
        b.u32Const(rt.ExitReason.fault);
        b.localSet(l_exit_reason);
        b.localGet(p_jit);
        b.i32Const(1);
        b.i32Store(2, off_jit_faulted);
        self.emitBrExit();
    }

    /// Compact fault exit when `helperLoadSlow`/`helperStoreSlow`/`helper*Slow`
    /// already populated `jit.exit_reason = fault` and `jit.faulted = 1`.
    pub fn emitFaultExitFromHelper(self: *EmitCtx, pc: u64) void {
        const b = &self.buf;
        self.emitMaterializeDirtySha1ScalarCold();
        self.emitEnsureFlagsMaterializedCold();
        b.u64Const(pc);
        b.localSet(l_npc);
        b.u32Const(rt.ExitReason.fault);
        b.localSet(l_exit_reason);
        self.emitBrExit();
    }

    /// Ultra-compact leaf-function SoftTLB miss exit (~16 bytes, ZERO `call_indirect`!).
    /// `runChunk` warms `WasmJit.tlb` for `exit_va`, steps `pc`, finishes the block, and continues!
    pub fn emitTlbMissExit(self: *EmitCtx, pc: u64, is_write: bool, is_coal: bool) void {
        const b = &self.buf;
        self.emitMaterializeDirtySha1ScalarCold();
        self.emitEnsureFlagsMaterializedCold();
        const reason: u32 = if (is_coal)
            (if (is_write) rt.ExitReason.tlb_miss_coal_w else rt.ExitReason.tlb_miss_coal_r)
        else
            (if (is_write) rt.ExitReason.tlb_miss_w else rt.ExitReason.tlb_miss_r);
        const words = @as(i64, @bitCast(pc -% self.entry_pc)) >> 2;
        if (self.fast_chain and words >= -(1 << 23) and words < (1 << 23)) {
            self.emitStoreX(self.x_dirty);
            self.emitHomeVCold();
            if (self.flag_state == .materialized) self.emitStoreNzcv();
            b.localGet(l_va);
            b.localSet(l_miss_va);
            b.localGet(l_tag);
            b.localSet(l_miss_tag);
            b.i32Const((@as(i32, @intCast(words)) << 8) | @as(i32, @intCast(reason)));
            b.localSet(l_exit_reason);
            b.br(b.nest - self.tlb_miss_base);
            return;
        }
        b.u64Const(pc);
        b.localSet(l_npc);
        b.localGet(p_jit);
        b.localGet(l_va);
        b.i64Store(3, off_jit_exit_va);
        b.u32Const(reason);
        b.localSet(l_exit_reason);
        self.emitBrExit();
    }

    /// Branch cleanly to the function's ONE shared `$exit` epilogue with
    /// `ExitReason.smp_event` at `next_pc` so `runForWithHooks` services SMP sync.
    pub fn emitSmpSyncExit(self: *EmitCtx, next_pc: u64) void {
        const b = &self.buf;
        self.emitEnsureFlagsMaterializedCold();
        b.u64Const(next_pc);
        b.localSet(l_npc);
        b.u32Const(rt.ExitReason.smp_event);
        b.localSet(l_exit_reason);
        b.localGet(p_budget);
        b.i32Const(1);
        b.i32Sub();
        b.localSet(p_budget);
        self.emitBrExit();
    }

    pub const FlagSnapshot = struct {
        state: FlagState,
        imm: ?u64,
        ccmp_def: u4 = 0,
        def_state: FlagState,
        def_imm: ?u64,
    };

    pub const parked_flags: FlagSnapshot = .{ .state = .parked, .imm = null, .def_state = .materialized, .def_imm = null };

    pub inline fn saveFlags(self: *const EmitCtx) FlagSnapshot {
        return .{
            .state = self.flag_state,
            .imm = self.flag_imm,
            .ccmp_def = self.ccmp_def,
            .def_state = self.deferred_loop_state,
            .def_imm = self.deferred_loop_imm,
        };
    }

    pub inline fn restoreFlags(self: *EmitCtx, snap: FlagSnapshot) void {
        self.flag_state = snap.state;
        self.flag_imm = snap.imm;
        self.ccmp_def = snap.ccmp_def;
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
        self.emitReloadAll(0, false);
        if (self.rg_hoist_count > 0) {
            b.i32Const(0);
            b.localSet(l_hoist_mask);
        }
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
            (insn & 0xffff_ffe0) == 0xd51b_4400 or // MSR FPCR, Xt (EL0 & EL1)
            (insn & 0xffff_ffe0) == 0xd51b_4420 or // MSR FPSR, Xt (EL0 & EL1)
            (insn & 0xffff_f0ff) == 0xd503_405f or // MSR DIT, #imm (EL0 & EL1)
            (insn & 0xffff_ffe0) == 0xd51b_42a0 or // MSR DIT, Xt (EL0 & EL1)
            (insn & 0xffff_ffe0) == 0xd51b_d040 or // MSR TPIDR_EL0, Xt (EL0 & EL1)
            (el >= 1 and ((insn & 0xffff_f0ff) == 0xd503_40df or // MSR DAIFSet, #imm
                (insn & 0xffff_f0ff) == 0xd503_40ff or // MSR DAIFClr, #imm
                (insn & 0xffff_ffe0) == 0xd51b_4220 or // MSR DAIF, Xt
                (insn & 0xffff_ffe0) == 0xd51b_d060 or // MSR TPIDRRO_EL0, Xt
                (insn & 0xffff_ffe0) == 0xd518_2000 or // MSR TTBR0_EL1, Xt (SW_TTBR0_PAN)
                (insn & 0xffff_ffe0) == 0xd518_2020 or // MSR TTBR1_EL1, Xt (switch_mm ASID)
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
    n_extra_i32: u32 = 0,
    n_extra_i64: u32 = 0,
};

const Usage = struct {
    x: u32 = 0,
    x_write: u32 = 0,
    v: u32 = 0,
    v_write: u32 = 0,
    /// V registers that some instruction uses as a float or as a double.
    s: u32 = 0,
    d: u32 = 0,
    uses_nzcv: bool = false,
    writes_nzcv: bool = false,
    tpidr: bool = false,
    sha256: bool = false,
    pmull: bool = false,
    fused: bool = false,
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
    ctx.s_loc = @splat(0xffff_ffff);
    ctx.d_loc = @splat(0xffff_ffff);
    ctx.fc32_loc = 0xffff_ffff;
    ctx.fc64_loc = 0xffff_ffff;
    ctx.tpidr_loc = 0xffff_ffff;
    ctx.f32_loc0 = 0xffff_ffff;
    ctx.f32_loc1 = 0xffff_ffff;
    ctx.f64_loc0 = 0xffff_ffff;
    ctx.f64_loc1 = 0xffff_ffff;
    ctx.v_tmp0 = 0xffff_ffff;
    ctx.v_tmp1 = 0xffff_ffff;
    ctx.fma_loc = 0xffff_ffff;
    ctx.fma64_loc = 0xffff_ffff;
    ctx.sha256_i32_base = 0xffff_ffff;
    ctx.sha1_sc_base = 0xffff_ffff;
    ctx.pmull_i64_base = 0xffff_ffff;
    ctx.sha1_sc_reg = @splat(0xff);
    ctx.sha1_sc_age = @splat(0);
    ctx.sha1_sc_tick = 0;
    ctx.sha1_sc_dirty = 0;
    ctx.sha1_sc_lane0_only = 0;
    ctx.flag_state = .materialized;
    ctx.flag_imm = null;
    ctx.ccmp_def = 0;
    ctx.deferred_loop_state = .materialized;
    ctx.deferred_loop_imm = null;
    ctx.flags_dirty = false;
    ctx.hoists_active = false;
    ctx.hoist_count = 0;
    ctx.rg_hoist_count = 0;

    const usage = scanUsage(ctx.has_simd, entries, blocks, blk_indices);
    ctx.x_read_mask = usage.x;
    ctx.x_write_mask = usage.x_write;
    ctx.uses_nzcv_in = usage.uses_nzcv;
    ctx.writes_nzcv = usage.writes_nzcv;
    ctx.v_mask = usage.v;
    ctx.v_write_mask = usage.v_write;
    ctx.v_in_cpu = ctx.has_simd and ctx.mem_home and !usage.sha256;
    ctx.v_scalars = ctx.has_simd and ctx.want_scalars and !usage.sha256;
    ctx.v_conflict = false;
    ctx.resetV();

    var next_loc: u32 = EmitCtx.first_dyn_i64;
    var counts: LocalCounts = .{};
    for (0..32) |r| {
        if (((usage.x >> @intCast(r)) & 1) != 0) {
            ctx.x_loc[r] = next_loc;
            next_loc += 1;
            counts.n_dyn_i64 += 1;
        }
    }
    if (usage.tpidr and !ctx.mem_home) {
        ctx.tpidr_loc = next_loc;
        next_loc += 1;
        counts.n_dyn_i64 += 1;
    }
    if (ctx.has_simd and usage.v != 0) {
        ctx.f32_loc0 = next_loc;
        ctx.f32_loc1 = next_loc + 1;
        ctx.fc32_loc = next_loc + 2;
        next_loc += 4;
        counts.n_f32 = 4;
        if (ctx.v_scalars) for (0..32) |v| {
            if (((usage.s >> @intCast(v)) & 1) != 0) {
                ctx.s_loc[v] = next_loc;
                next_loc += 1;
                counts.n_f32 += 1;
            }
        };

        ctx.f64_loc0 = next_loc;
        ctx.f64_loc1 = next_loc + 1;
        ctx.fc64_loc = next_loc + 2;
        next_loc += 4;
        counts.n_f64 = 4;
        if (ctx.v_scalars) for (0..32) |v| {
            if (((usage.d >> @intCast(v)) & 1) != 0) {
                ctx.d_loc[v] = next_loc;
                next_loc += 1;
                counts.n_f64 += 1;
            }
        };

        const emulates_fma = usage.fused and !ctx.has_relaxed_fma;
        if (emulates_fma) {
            ctx.fma64_loc = next_loc;
            next_loc += emit_fp.fma_f64_locals;
            counts.n_f64 += emit_fp.fma_f64_locals;
        }

        ctx.v_tmp0 = next_loc;
        ctx.v_tmp1 = next_loc + 1;
        next_loc += 2;
        counts.n_v128 = 2;
        if (emulates_fma) {
            ctx.fma_loc = next_loc;
            next_loc += emit_fp.fma_locals;
            counts.n_v128 += emit_fp.fma_locals;
        }

        for (0..32) |v| {
            if (((usage.v >> @intCast(v)) & 1) != 0) {
                ctx.v_loc[v] = next_loc;
                next_loc += 1;
                counts.n_v128 += 1;
            }
        }
        if (usage.sha256) {
            ctx.sha256_i32_base = next_loc;
            ctx.sha1_sc_base = next_loc + 13;
            next_loc += 29;
            counts.n_extra_i32 = 29;
        }
        if (usage.pmull) {
            ctx.pmull_i64_base = next_loc;
            next_loc += 15;
            counts.n_extra_i64 = 15;
        }
    }
    return counts;
}

/// The registers that the blocks in `blk_indices` name: no more than their locals and hoists depend on it.
fn scanUsage(has_simd: bool, entries: []const InsnEntry, blocks: []const Block, blk_indices: []const usize) Usage {
    var x_mask: u32 = 0;
    var x_write: u32 = 0;
    var v_mask: u32 = 0;
    var v_write: u32 = 0;
    var s_mask: u32 = 0;
    var d_mask: u32 = 0;
    var uses_nzcv = false;
    var writes_nzcv = false;
    var uses_tpidr = false;
    var needs_sha256 = false;
    var needs_pmull = false;
    var fused = false;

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
                if (has_simd) {
                    if (emit_fp.isFused(insn)) fused = true;
                    if ((insn & 0x5e00_0000) == 0x1e00_0000 or (insn & 0xdf00_0000) == 0x5e00_0000 or (insn & 0xdf00_0000) == 0x5f00_0000) {
                        const named = (@as(u32, 1) << r0) | (@as(u32, 1) << r5) | (@as(u32, 1) << r10) | (@as(u32, 1) << r16);
                        const is_cvt = (insn & 0xff3e_7c00) == 0x1e22_4000; // FCVT between the two
                        if (is_cvt or ((insn >> 22) & 1) == 0) s_mask |= named;
                        if (is_cvt or ((insn >> 22) & 1) != 0) d_mask |= named;
                    }
                    const is_scalar_1src = (insn & 0x5f20_7c00) == 0x1e20_4000; // FMOV/FABS/FNEG/FSQRT/FCVT/FRINT*
                    const is_fp_imm = (insn & 0x5f20_1fe0) == 0x1e20_1000; // FMOV #imm
                    const is_fcmp_zero = (insn & 0x5f20_fc07) == 0x1e20_2000 and ((insn >> 3) & 1) != 0; // FCMP Vn, #0.0
                    const is_simd_imm = (insn & 0x9f00_0400) == 0x0f00_0400; // MOVI/MVNI/FMOV vec imm
                    const is_int_fp_cvt = (insn & 0x5f20_fc00) == 0x1e20_0000; // FMOV/SCVTF/UCVTF/FCVTZ*/FJCVTZS
                    const is_fix_fp_cvt = (insn & 0x7f20_0000) == 0x1e00_0000; // Fixed-point SCVTF/FCVTZ
                    if (is_fp_imm or is_simd_imm) {
                        v_mask |= @as(u32, 1) << r0;
                        v_write |= @as(u32, 1) << r0;
                    } else if (is_fcmp_zero) {
                        v_mask |= @as(u32, 1) << r5;
                    } else if (is_scalar_1src or is_int_fp_cvt or is_fix_fp_cvt) {
                        v_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r5);
                        v_write |= @as(u32, 1) << r0;
                    } else {
                        v_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r5) | (@as(u32, 1) << r16);
                        v_write |= @as(u32, 1) << r0;
                    }
                    // 4-register FP (FMADD/FMSUB/FNMADD/FNMSUB) and SHA3/SHA512 also read Ra (r10)
                    if ((insn & 0x5f00_0000) == 0x1f00_0000 or (insn & 0xff00_0000) == 0xce00_0000) {
                        v_mask |= @as(u32, 1) << r10;
                    }
                    // AdvSIMD by-element H-size ops encode Rm in bits [19:16] with bit 20 as index bit!
                    if ((insn & 0x9f00_0400) == 0x0f00_0000) {
                        v_mask |= @as(u32, 1) << (r16 & 0xf);
                    }
                    // Multi-register TBL/TBX reads up to 4 consecutive V regs starting at r5 (Rn)!
                    if ((insn & 0xbfe0_8c00) == 0x0e00_0000) {
                        v_mask |= (@as(u32, 1) << @as(u5, @truncate(r5 +% 1))) |
                            (@as(u32, 1) << @as(u5, @truncate(r5 +% 2))) |
                            (@as(u32, 1) << @as(u5, @truncate(r5 +% 3)));
                    }
                    // SHA1C/P/M & SHA256H/H2 inline pure-leaf locals (13 trailing i32 locals)
                    if ((insn & 0xffe0_8c00) == 0x5e00_0000) {
                        const sha_op: u3 = @truncate((insn >> 12) & 0x7);
                        if (sha_op <= 2 or sha_op == 4 or sha_op == 5) needs_sha256 = true;
                    }
                    // PMULL / PMULL2 .1Q inline Karatsuba locals (15 trailing i64 locals)
                    if ((insn & 0xbfe0_fc00) == 0x0ee0_e000) {
                        needs_pmull = true;
                    }
                }
                // Only mark GPRs / NZCV for FP/SIMD encodings that actually read/write GPRs or NZCV!
                const may_touch_gpr =
                    ((insn & 0x5f20_fc00) == 0x1e20_0000) or // FMOV/SCVTF/FCVTZ/FJCVTZS GPR<->FP
                    ((insn & 0x7f20_0000) == 0x1e00_0000) or // Fixed-point SCVTF/UCVTF/FCVTZS/FCVTZU
                    ((insn & 0x9f20_8400) == 0x0e00_0400); // AdvSIMD copy (DUP gen, UMOV, SMOV, INS gen)
                if (may_touch_gpr) {
                    if (r0 != 31) {
                        x_mask |= @as(u32, 1) << r0;
                        x_write |= @as(u32, 1) << r0;
                    }
                    if (r5 != 31) x_mask |= @as(u32, 1) << r5;
                }
                // FCMP/FCMPE (0x1e20_2000), FCCMP (0x1e20_0400), FCSEL (0x1e20_0c00), FJCVTZS (0x1e7e_0000)
                if ((insn & 0x5f20_0400) == 0x1e20_0400 or (insn & 0x5f20_fc00) == 0x1e20_2000 or (insn & 0xffff_fc00) == 0x1e7e_0000) {
                    uses_nzcv = true;
                    writes_nzcv = true;
                }
                continue;
            }
            if (is_vec_ls) {
                if (has_simd) {
                    v_mask |= (@as(u32, 1) << r0);
                    if ((insn & 0x3a00_0000) == 0x2800_0000) { // pair
                        if ((insn >> 30) == 0) s_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r10);
                    } else if ((insn >> 30) == 2 or ((insn & 0x3b00_0000) == 0x1800_0000 and (insn >> 30) == 0)) {
                        s_mask |= @as(u32, 1) << r0;
                    }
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
                } else if ((insn & 0xffff_f01f) == 0xd500_401f) {
                    // MSR (immediate) PSTATE ops (CFINV / XAFLAG / AXFLAG) read & write NZCV
                    uses_nzcv = true;
                    writes_nzcv = true;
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
                // Exclusives / LSE atomics / PAC load writeback: conservative
                if (r0 != 31) {
                    x_mask |= @as(u32, 1) << r0;
                    x_write |= @as(u32, 1) << r0;
                }
                x_mask |= @as(u32, 1) << r5;
                if ((insn & 0x3b20_0400) == 0x3820_0400 and ((insn >> 11) & 1) != 0) {
                    x_write |= @as(u32, 1) << r5; // LDRAA/LDRAB pre-index writeback
                }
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
            const is_rmif = (insn & 0xffe0_7c10) == 0xba00_0400;
            const is_setf = (insn & 0xffff_bc1f) == 0x3a00_080d;

            if (!is_ccmp and !is_rmif and !is_setf and (r0 != 31 or touches_sp_rd)) {
                x_mask |= @as(u32, 1) << r0;
                x_write |= @as(u32, 1) << r0;
            }
            if (r5 != 31 or touches_sp_rn) {
                x_mask |= @as(u32, 1) << r5;
            }
            if (r16 != 31 and !is_rmif and !is_setf and !(is_ccmp and ((insn >> 11) & 1) != 0)) {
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
            if (is_ccmp or is_rmif) {
                uses_nzcv = true;
                writes_nzcv = true;
            }
            if (is_setf) writes_nzcv = true;
            if ((insn & 0x1fe0_0800) == 0x1a80_0000) uses_nzcv = true; // CSEL/CSINC/CSINV/CSNEG
        }
    }

    return .{
        .x = x_mask,
        .x_write = x_write,
        .v = v_mask,
        .v_write = v_write,
        .s = s_mask & v_mask,
        .d = d_mask & v_mask,
        .uses_nzcv = uses_nzcv,
        .writes_nzcv = writes_nzcv,
        .tpidr = uses_tpidr,
        .sha256 = needs_sha256,
        .pmull = needs_pmull,
        .fused = fused,
    };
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
        // Non-writeback load/store forms do NOT modify rn (only Rt/Rt2 on loads)!
        // 1. Unsigned-offset LDR/STR/LDRB/etc.
        if ((insn & 0x3b00_0000) == 0x3900_0000) {
            const is_vec = ((insn >> 26) & 1) != 0;
            const opc = (insn >> 22) & 3;
            if (!is_vec and opc != 0 and r0 != 31) loop_written |= @as(u32, 1) << r0;
            continue;
        }
        // 2. Unscaled/pre/post LDUR/STUR/LDR/STR: only mode 1 (post) & 3 (pre) write rn!
        if ((insn & 0x3b20_0000) == 0x3800_0000) {
            const is_vec = ((insn >> 26) & 1) != 0;
            const opc = (insn >> 22) & 3;
            const mode = (insn >> 10) & 3;
            if (!is_vec and opc != 0 and r0 != 31) loop_written |= @as(u32, 1) << r0;
            if (mode == 1 or mode == 3) loop_written |= @as(u32, 1) << r5;
            continue;
        }
        // 3. Register-offset LDR/STR [rn, xm]: NEVER writes rn or rm!
        if ((insn & 0x3b20_0c00) == 0x3820_0800) {
            const is_vec = ((insn >> 26) & 1) != 0;
            const opc = (insn >> 22) & 3;
            if (!is_vec and opc != 0 and r0 != 31) loop_written |= @as(u32, 1) << r0;
            continue;
        }
        // 4. LDP/STP/LDNP/STNP: only mode 1 (post) & 3 (pre) write rn!
        if ((insn & 0x3a00_0000) == 0x2800_0000) {
            const is_vec = ((insn >> 26) & 1) != 0;
            const is_load = ((insn >> 22) & 1) != 0;
            const mode = (insn >> 23) & 7;
            if (!is_vec and is_load) {
                if (r0 != 31) loop_written |= @as(u32, 1) << r0;
                if (r10 != 31) loop_written |= @as(u32, 1) << r10;
            }
            if (mode == 1 or mode == 3) loop_written |= @as(u32, 1) << r5;
            continue;
        }
        // 5. Literal LDR: writes only r0 (never rn).
        if ((insn & 0x3b00_0000) == 0x1800_0000) {
            const is_vec = ((insn >> 26) & 1) != 0;
            if (!is_vec and r0 != 31) loop_written |= @as(u32, 1) << r0;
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

    if ((insn & 0xffc0_0000) == 0xd500_0000 and ctx.sha1_sc_dirty != 0) {
        ctx.flushAllSha1Scalar();
    }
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
    // CLREX: clear local exclusive monitor inline (zero fallback!).
    if ((insn & 0xffff_f0ff) == 0xd503_305f) {
        b.localGet(EmitCtx.p_cpu);
        b.i32Const(0);
        b.i32Store8(off_cpu_exclusive_valid);
        b.localGet(EmitCtx.p_cpu);
        b.u64Const(0);
        b.i64Store(3, off_cpu_exclusive_addr);
        b.localGet(EmitCtx.p_cpu);
        b.i32Const(0);
        b.i32Store8(off_cpu_exclusive_size);
        return;
    }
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
            b.ifCold(.void);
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
            if (ctx.tpidr_loc != 0xffff_ffff) {
                b.localGet(ctx.tpidr_loc);
            } else {
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_tpidr_el0);
            }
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
            } else {
                b.localGet(EmitCtx.p_jit);
                b.i32Load(2, off_jit_up_irq_pending);
                b.i32And();
            }
            b.ifCold(.void);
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
        } else {
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_up_irq_pending);
            b.i32And();
        }
        b.ifCold(.void);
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
            if (rd != 31) {
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_elr_el1);
                ctx.setX(rd);
            }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4020) { // MSR ELR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getX(rt_reg);
            b.i64Store(3, off_cpu_elr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_4000) { // MRS Xt, SPSR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_spsr_el1);
                ctx.setX(rd);
            }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4000) { // MSR SPSR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getX(rt_reg);
            b.i64Store(3, off_cpu_spsr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_5200) { // MRS Xt, ESR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_esr_el1);
                ctx.setX(rd);
            }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_5200) { // MSR ESR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getX(rt_reg);
            b.i64Store(3, off_cpu_esr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_6000) { // MRS Xt, FAR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_far_el1);
                ctx.setX(rd);
            }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_6000) { // MSR FAR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getX(rt_reg);
            b.i64Store(3, off_cpu_far_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4100) { // MSR SP_EL0, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getX(rt_reg);
            b.i64Store(3, off_cpu_sp_el0);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_d080) { // MSR TPIDR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getX(rt_reg);
            b.i64Store(3, off_cpu_tpidr_el1);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_2000) { // MRS Xt, TTBR0_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_ttbr0_el1);
                ctx.setX(rd);
            }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_2020) { // MRS Xt, TTBR1_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_ttbr1_el1);
                ctx.setX(rd);
            }
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_2000 or (insn & 0xffff_ffe0) == 0xd518_2020) { // MSR TTBR0_EL1 / TTBR1_EL1, Xt
            const is_ttbr1 = (insn & 0x20) != 0;
            const rt_reg: u5 = @truncate(insn & 0x1f);
            ctx.getX(rt_reg);
            b.localTee(EmitCtx.l_t64_0);
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, if (is_ttbr1) off_cpu_ttbr1_el1 else off_cpu_ttbr0_el1);
            b.i64Ne();
            b.if_(.void);
            // How long the space that is left ran decides how much is kept of it.
            b.localGet(EmitCtx.p_jit);
            b.localGet(EmitCtx.p_budget);
            b.i32Store(2, off_jit_live_budget);
            b.localGet(EmitCtx.p_cpu);
            b.localGet(EmitCtx.p_mem);
            b.localGet(EmitCtx.l_t64_0);
            b.i32Const(@intFromBool(is_ttbr1));
            b.u32Const(ctx.helpers.write_ttbr0);
            b.callIndirect(W.TypeIdx.step_one);
            b.if_(.void);
            // Full TLB flushed (TTBR1 BADDR change or early boot `el1_user_code_decoded`): exit cleanly at pc + 4.
            ctx.emitEnsureFlagsMaterializedCold();
            ctx.emitSpillRegsOnly();
            b.localGet(EmitCtx.p_cpu);
            b.u64Const(pc +% 4);
            b.i64Store(3, off_cpu_pc);
            b.localGet(EmitCtx.p_jit);
            b.i32Const(rt.ExitReason.fallback_exit);
            b.i32Store(2, off_jit_exit_reason);
            b.localGet(EmitCtx.p_budget);
            b.i32Const(1);
            b.i32Sub();
            b.return_();
            b.end();
            b.end();
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd51b_e340) { // MSR CNTV_CVAL_EL0, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getX(rt_reg);
            b.i64Store(3, off_cpu_cntv_cval_el0);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd51b_e320) { // MSR CNTV_CTL_EL0, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            b.localGet(EmitCtx.p_cpu);
            ctx.getW(rt_reg);
            b.i32Const(3);
            b.i32And();
            b.i32Store(2, off_cpu_cntv_ctl_el0);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0xd53b_e320) { // MRS Xt, CNTV_CTL_EL0
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                // timerCtlValue: (ctl & 3) | (if ((ctl & 3) == 1 and cntvct >= cval) 4 else 0)
                b.localGet(EmitCtx.p_cpu);
                b.i32Load(2, off_cpu_cntv_ctl_el0);
                b.i32Const(3);
                b.i32And();
                b.localTee(EmitCtx.l_t32_0);
                b.i32Const(1);
                b.i32Eq();
                b.if_(.void);
                b.localGet(EmitCtx.p_jit);
                b.localGet(EmitCtx.p_budget);
                b.i32Store(2, off_jit_live_budget);
                b.localGet(EmitCtx.p_cpu);
                b.u32Const(ctx.helpers.read_cntvct);
                b.callIndirect(W.TypeIdx.read_u64);
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_cntv_cval_el0);
                b.i64GeU();
                b.if_(.void);
                b.i32Const(5); // (ctl & 3) == 1 | (1 << 2)
                b.localSet(EmitCtx.l_t32_0);
                b.end();
                b.end();
                b.localGet(EmitCtx.l_t32_0);
                b.i64ExtendI32U();
                ctx.setX(rd);
            }
            return;
        }
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_e040 or (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd53b_e020)) { // MRS Xt, CNTVCT_EL0 / CNTPCT_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.p_budget);
        b.i32Store(2, off_jit_live_budget);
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
    if ((insn & 0xffff_ffe0) == 0xd51b_4400) { // MSR FPCR, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        // Only one of the two ways through writes the pending flags to `l_nzcv`.
        const saved_fl = ctx.saveFlags();
        ctx.getX(rt_reg);
        b.u64Const(0x07c0_0000);
        b.i64And();
        b.localTee(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_fpcr);
        b.i64Xor();
        b.u64Const((3 << 22) | (1 << 24)); // RMode | FZ (baked into mode_bits)
        b.i64And();
        b.i64Eqz();
        b.if_(.void);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Store(3, off_cpu_fpcr);
        b.else_();
        ctx.emitFallbackStep(pc, insn);
        b.end();
        ctx.restoreFlags(saved_fl);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_4420) { // MSR FPSR, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        b.localGet(EmitCtx.p_cpu);
        ctx.getX(rt_reg);
        b.u64Const(0x0800_009f);
        b.i64And();
        b.i64Store(3, off_cpu_fpsr);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd51b_d060) { // MSR TPIDRRO_EL0, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        b.localGet(EmitCtx.p_cpu);
        ctx.getX(rt_reg);
        b.i64Store(3, off_cpu_tpidrro_el0);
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
            if (ctx.el == 0) {
                // DZP (bit 4) = !SCTLR_EL1.DZE (bit 14).
                b.localGet(EmitCtx.p_cpu);
                b.i64Load(3, off_cpu_sctlr_el1);
                b.u64Const(10);
                b.i64ShrU();
                b.u64Const(0x10);
                b.i64And();
                b.u64Const(0x14);
                b.i64Xor();
            } else {
                b.u64Const(4);
            }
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
    if (ctx.sha1_sc_dirty != 0 and (((insn >> 25) & 0x5) == 0x4)) ctx.flushAllSha1Scalar();
    if (emit_mem.tryEmit(ctx, pc, insn)) return;
    if (emit_fp.tryEmit(ctx, pc, insn)) return;
    if (ctx.sha1_sc_dirty != 0) ctx.flushAllSha1Scalar();

    // Fallback to exact reference step_one (keeps running inside compiled region if PC == pc+4!)
    ctx.emitFallbackStep(pc, insn);
}

fn emitWebKitOmgAccount(ctx: *EmitCtx) void {
    if (!ctx.track_webkit_omg or ctx.slot_hot_ptr == 0) return;
    const b = &ctx.buf;
    // Edge-trigger at most once (`old_hot < thresh && new_hot >= thresh`) so
    // unpromoted slots never wrap `u32` or repeatedly write `omg_promote_slot`.
    b.u32Const(ctx.slot_hot_ptr);
    b.i32Load(2, 0);
    b.localTee(EmitCtx.l_t32_3);
    b.u32Const(ctx.webkit_omg_thresh);
    b.i32LtU();
    b.if_(.void);
    b.u32Const(ctx.slot_hot_ptr);
    b.localGet(EmitCtx.l_t32_3);
    b.localGet(EmitCtx.l_entry_budget);
    b.localGet(EmitCtx.p_budget);
    b.i32Sub();
    b.i32Add();
    b.localTee(EmitCtx.l_t32_3);
    b.i32Store(2, 0);
    b.localGet(EmitCtx.l_t32_3);
    b.u32Const(ctx.webkit_omg_thresh);
    b.i32GeU();
    b.if_(.void);
    b.localGet(EmitCtx.p_jit);
    b.u32Const(@as(u32, ctx.slot_off) + 1);
    b.i32Store(2, off_jit_omg_promote_slot);
    b.end();
    b.end();
}

/// What follows a region's blocks: the ends of `$chain_ind`, `$chain` and `$tlb_miss`, on the
/// way to `$exit`.
fn emitChainEnds(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    b.br(b.nest - ctx.exit_base);

    b.end(); // $chain_ind
    b.localGet(EmitCtx.l_npc);
    b.i32WrapI64();
    b.u32Const(rt.xfer_hash_mul);
    b.i32Mul();
    b.i32Const(32 - rt.xfer_bits - 6);
    b.i32ShrU();
    b.u32Const(@intCast(rt.xfer_mask << 6));
    b.i32And();
    b.localSet(EmitCtx.l_t32_0);

    b.end(); // $chain
    ctx.emitSpillAll();
    b.block(.void);
    const miss = b.nest;
    b.localGet(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32LeS();
    b.brIfCold(b.nest - miss);
    comptime std.debug.assert(rt.xfer_ways == 4 and @sizeOf(rt.XferEntry) == 16);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_t32_0);
    b.i32Add();
    b.localSet(EmitCtx.l_t32_0);
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, if (ctx.el == 0) off_jit_xfer_gen_el0 else off_jit_xfer_gen_el1);
    if (ctx.mode_bits != 0) {
        b.u32Const(ctx.mode_bits);
        b.i32Or();
    }
    b.localSet(EmitCtx.l_t32_1);

    b.block(.void);
    const hit = b.nest;
    inline for (0..rt.xfer_ways) |w| {
        const base_off: u32 = off_jit_xfer + @as(u32, @intCast(w * 16));
        const last = w + 1 == rt.xfer_ways;
        if (!last) b.block(.void);
        const next = if (last) miss else b.nest;
        b.localGet(EmitCtx.l_t32_0);
        b.i64Load(3, base_off);
        if (w == 0) b.localTee(EmitCtx.l_tag);
        b.localGet(EmitCtx.l_npc);
        b.i64Ne();
        b.brIf(b.nest - next);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Load(2, base_off + 12);
        if (w == 0) b.localTee(EmitCtx.l_t32_3);
        b.localGet(EmitCtx.l_t32_1);
        b.i32Ne();
        b.brIfCold(b.nest - next);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Load(2, base_off + 8);
        b.localSet(EmitCtx.l_t32_2);
        b.br(b.nest - hit);
        if (!last) b.end();
    }
    b.end(); // $hit
    emitWebKitOmgAccount(ctx);
    emitRegionJump(ctx);
    b.end(); // $miss
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_tag);
    b.i64Store(3, off_jit_probe_sink);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_t32_3);
    b.i32Store(2, off_jit_probe_sink_gen);
    b.u32Const(rt.ExitReason.branch_miss);
    b.localSet(EmitCtx.l_exit_reason);
    b.br(b.nest - ctx.exit_base);

    b.end(); // $tlb_miss
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_miss_va);
    b.i64Store(3, off_jit_exit_va);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_miss_tag);
    b.i64Store(3, off_jit_probe_sink);
    b.u64Const(ctx.entry_pc);
    b.localGet(EmitCtx.l_exit_reason);
    b.i32Const(8);
    b.i32ShrS();
    b.i32Const(2);
    b.i32Shl();
    b.i64ExtendI32S();
    b.i64Add();
    b.localSet(EmitCtx.l_npc);
    b.localGet(EmitCtx.l_exit_reason);
    b.i32Const(0xff);
    b.i32And();
    b.localSet(EmitCtx.l_exit_reason);
}

/// Marks the region that `l_t32_2` names (an XferEntry's packed index) as in use
/// and jumps to it.
fn emitRegionJump(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_t32_2);
    b.u32Const(0x00ff_ffff);
    b.i32And();
    b.localTee(EmitCtx.l_t32_0);
    b.i32Add();
    b.i32Const(1);
    b.i32Store8(ctx.slot_ref_off);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.p_budget);
    b.localGet(EmitCtx.l_t32_2);
    b.u32Const(0x7f00_0000);
    b.i32And();
    b.i32Or();
    b.localGet(EmitCtx.l_t32_0);
    b.returnCallIndirect(W.TypeIdx.region);
}

/// Emit the single shared epilogue + inter-module `return_call_indirect` Xfer chain!
fn emitEpilogue(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    ctx.emitSpillAll();
    emitWebKitOmgAccount(ctx);

    // Inter-module tail-call chain via L1D-resident 2-way 2048-set Xfer cache!
    // Uses `l_exit_reason` in local (zero memory round-trip!) and ONE merged
    // `return_call_indirect` site for clean BTB prediction on Apple Silicon!
    if (ctx.has_tail_call and !ctx.fast_chain) {
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        b.localGet(EmitCtx.l_exit_reason);
        b.u32Const(rt.ExitReason.branch_miss);
        b.i32Eq();
        b.i32And();
        if (ctx.track_webkit_omg) {
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_omg_promote_slot);
            b.i32Eqz();
            b.i32And();
        }
        b.ifHot(.void);

        // l_t32_0 = jit + (xferSetIndex(l_npc) << 6) via Fibonacci multiplicative hash (4-way 64B set, 7 ops)
        comptime std.debug.assert(rt.xfer_ways == 4 and @sizeOf(rt.XferEntry) == 16);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_npc);
        b.i32WrapI64();
        b.u32Const(rt.xfer_hash_mul);
        b.i32Mul();
        b.i32Const(32 - rt.xfer_bits - 6);
        b.i32ShrU();
        b.u32Const(@intCast(rt.xfer_mask << 6));
        b.i32And();
        b.i32Add();
        b.localSet(EmitCtx.l_t32_0);

        // l_t32_1 = jit.xfer_gen_{el0,el1} | mode_bits (EL1 kernel xfer survives TTBR0_EL1 switches!)
        b.localGet(EmitCtx.p_jit);
        b.i32Load(2, if (ctx.el == 0) off_jit_xfer_gen_el0 else off_jit_xfer_gen_el1);
        if (ctx.mode_bits != 0) {
            b.u32Const(ctx.mode_bits);
            b.i32Or();
        }
        b.localSet(EmitCtx.l_t32_1);

        // Check Ways 0..3 -> merge into ONE `return_call_indirect` site!
        b.i32Const(0);
        b.localSet(EmitCtx.l_t32_2);

        inline for (0..rt.xfer_ways) |w| {
            const base_off: u32 = off_jit_xfer + @as(u32, @intCast(w * 16));
            if (w > 0) b.else_();
            b.localGet(EmitCtx.l_t32_0);
            b.i64Load(3, base_off);
            b.localGet(EmitCtx.l_npc);
            b.i64Eq();
            b.localGet(EmitCtx.l_t32_0);
            b.i32Load(2, base_off + 12);
            b.localGet(EmitCtx.l_t32_1);
            b.i32Eq();
            b.i32And();
            b.if_(.void);
            b.localGet(EmitCtx.l_t32_0);
            b.i32Load(2, base_off + 8);
            b.localSet(EmitCtx.l_t32_2);
        }
        inline for (0..rt.xfer_ways) |_| {
            b.end();
        }

        b.localGet(EmitCtx.l_t32_2);
        b.ifHot(.void);
        emitRegionJump(ctx);
        b.end();

        b.end(); // if (budget > 0 && branch_miss)
    }

    // Returning to `runChunk`: publish exit_reason, next PC, and owning slot `entry_pc` once!
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_exit_reason);
    b.i32Store(2, off_jit_exit_reason);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.l_npc);
    b.i64Store(3, off_cpu_pc);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_npc);
    b.i64Store(3, off_jit_exit_pc);
    b.localGet(EmitCtx.p_jit);
    b.u64Const(ctx.entry_pc);
    b.i64Store(3, off_jit_fault_entry_pc);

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

/// Emit inverted terminator condition test (pushes i32 1 when NOT taken, zero extra `i32.eqz`!).
fn emitTermCondInverted(ctx: *EmitCtx, blk: *const Block) void {
    switch (blk.term) {
        .branch_cond => {
            if (blk.cond >= 14) {
                ctx.buf.i32Const(0);
            } else {
                emitCondFor(ctx, .branch_cond, blk.cond ^ 1, blk.reg, blk.bit_pos, blk.is64);
            }
        },
        .cbz => emitCondFor(ctx, .cbnz, blk.cond, blk.reg, blk.bit_pos, blk.is64),
        .cbnz => emitCondFor(ctx, .cbz, blk.cond, blk.reg, blk.bit_pos, blk.is64),
        .tbz => emitCondFor(ctx, .tbnz, blk.cond, blk.reg, blk.bit_pos, blk.is64),
        .tbnz => emitCondFor(ctx, .tbz, blk.cond, blk.reg, blk.bit_pos, blk.is64),
        else => ctx.buf.i32Const(0),
    }
}

fn insnWritesFlags(insn: u32) bool {
    const op0 = (insn >> 25) & 0xf;
    if ((op0 & 0x7) == 0x7) {
        // Only FCMP/FCMPE (0x1e20_2000), FCCMP/FCCMPE (0x1e20_0400), and FJCVTZS (0x1e7e_0000) write NZCV!
        return (insn & 0x5f20_fc00) == 0x1e20_2000 or
            (insn & 0x5f20_0c00) == 0x1e20_0400 or
            (insn & 0xffff_fc00) == 0x1e7e_0000;
    }
    if ((insn & 0xffc0_0000) == 0xd500_0000) return true; // sys
    if ((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS imm
    if ((insn & 0x1f00_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS reg
    if ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS imm
    if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS/BICS reg
    if ((insn & 0x1fe0_fc00) == 0x1a00_0000 and (insn & 0x2000_0000) != 0) return true; // ADCS/SBCS
    if ((insn & 0x1fe0_0410) == 0x1a40_0000) return true; // CCMP/CCMN
    if ((insn & 0xffe0_7c10) == 0xba00_0400) return true; // RMIF
    if ((insn & 0xffff_bc1f) == 0x3a00_080d) return true; // SETF8/SETF16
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

const IndirectInfo = struct {
    is_call_ret: [max_blocks]bool = @splat(false),
    is_seed_entry: [max_blocks]bool = @splat(false),
    is_br_target: [max_blocks]bool = @splat(false),
    br_to_seeds: bool = false,
    has_br: bool = false,
    has_ret_target: bool = false,
    has_blr_target: bool = false,
};

/// Emit a block's exit to `target_pc` (with `exit_reason = branch_miss`) and branch to `$exit`.
fn emitExternalExit(ctx: *EmitCtx, target_pc: u64) void {
    const b = &ctx.buf;
    ctx.emitEnsureFlagsMaterializedCold();
    b.u64Const(target_pc);
    b.localSet(EmitCtx.l_npc);
    ctx.emitBrChain(target_pc);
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
    if (ctx.track_webkit_omg) {
        b.localGet(EmitCtx.p_jit);
        b.i32Load(2, off_jit_omg_promote_slot);
        b.i32Eqz();
        b.i32And();
    }
    b.if_(.void);
    ctx.emitEnsureFlagsMaterializedCold();
    ctx.emitSpillRegsOnly();
    emitWebKitOmgAccount(ctx);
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
    b.u32Const(rt.ExitReason.budget);
    b.localSet(EmitCtx.l_exit_reason);
    ctx.emitBrExit();
    b.end();
}

/// Emit a single basic block's body instructions (excluding terminator if terminator is a branch).
fn updateSpAlignedState(ctx: *EmitCtx, insn: u32) void {
    if (!ctx.sp_aligned_known) return;
    const r0: u5 = @truncate(insn & 0x1f);
    const r5: u5 = @truncate((insn >> 5) & 0x1f);
    const op0 = (insn >> 25) & 0xf;
    if ((op0 & 0x7) == 0x7) return; // FP/SIMD data-processing never writes SP
    if ((insn & 0xffc0_0000) == 0xd500_0000) {
        ctx.sp_aligned_known = false;
        return;
    }
    // Load/Store instructions: only base-register writeback (r5 == 31) can modify SP.
    if ((op0 & 0x5) == 0x4) {
        if ((insn & 0x3b00_0000) == 0x3900_0000 or // Unsigned-offset LDR/STR
            (insn & 0x3b00_0000) == 0x1800_0000 or // Literal LDR
            (insn & 0x3b20_0c00) == 0x3820_0800) // Register-offset LDR/STR
        {
            return;
        }
        // Load/Store pair pre/post-index on SP: keeps alignment iff (byte_off & 15) == 0!
        if ((insn & 0x3a00_0000) == 0x2800_0000) {
            const mode: u3 = @truncate((insn >> 23) & 7);
            if (r5 == 31 and mode != 0 and mode != 2) {
                if (mode == 1 or mode == 3) {
                    const opc: u2 = @truncate((insn >> 30) & 3);
                    const is_vec = ((insn >> 26) & 1) != 0;
                    const shift: u3 = if (is_vec) (@as(u3, opc) + 2) else (if ((opc & 2) != 0) @as(u3, 3) else @as(u3, 2));
                    const imm7_raw: u64 = (insn >> 15) & 0x7f;
                    const imm7: i64 = @as(i64, @bitCast(imm7_raw << 57)) >> 57;
                    const byte_off: i64 = imm7 << shift;
                    if ((@as(u64, @bitCast(byte_off)) & 15) != 0) ctx.sp_aligned_known = false;
                } else {
                    ctx.sp_aligned_known = false;
                }
            }
            return;
        }
        // Load/Store unscaled/pre/post/unpriv on SP
        if ((insn & 0x3b20_0000) == 0x3800_0000) {
            const mode: u2 = @truncate((insn >> 10) & 3);
            if ((mode == 1 or mode == 3) and r5 == 31) {
                const simm9_raw: u64 = (insn >> 12) & 0x1ff;
                const simm9: i64 = @as(i64, @bitCast(simm9_raw << 55)) >> 55;
                if ((@as(u64, @bitCast(simm9)) & 15) != 0) ctx.sp_aligned_known = false;
            }
            return;
        }
        // Any other load/store on SP (AdvSIMD structure post-index LD1..LD4/ST1..ST4,
        // LDRAA/LDRAB pre-index writeback, etc.): conservatively invalidate SP alignment!
        if (r5 == 31) ctx.sp_aligned_known = false;
        return;
    }
    // 64-bit ADD/SUB SP, SP, #imm12 (S=0): keeps 16-byte alignment iff (imm & 15) == 0!
    if ((insn & 0xbf80_0000) == 0x9100_0000) {
        if (r0 == 31) {
            const sh = (insn >> 22) & 1;
            const imm12 = (insn >> 10) & 0xfff;
            const imm: u64 = if (sh != 0) imm12 << 12 else imm12;
            if (((insn >> 22) & 2) != 0 or r5 != 31 or (imm & 15) != 0) ctx.sp_aligned_known = false;
        }
        return;
    }
    // Any other instruction that could write SP (e.g. ADD/SUB imm32/ext, logical imm, MTE ADDG/SUBG/IRG)
    if (r0 == 31 and (((insn & 0x3f80_0000) == 0x1100_0000) or
        ((insn & 0x1f80_0000) == 0x1180_0000) or
        ((insn & 0x3f20_0000) == 0x0b20_0000) or
        ((insn & 0x5fe0_f000) == 0x1ac0_1000) or
        ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) != 3)))
    {
        ctx.sp_aligned_known = false;
    }
}

fn emitBlockBody(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry) void {
    _ = emitBlockBodyWithRg(ctx, blk, entries, 0);
}

fn emitBlockBodyWithRg(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry, dom_rg_mask: u8) u8 {
    const b = &ctx.buf;
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    if (!ctx.mem_home) ctx.body_nest = b.nest;
    ctx.sp_aligned_known = false;
    ctx.sha1_sc_reg = @splat(0xff);
    ctx.sha1_sc_dirty = 0;
    ctx.sha1_sc_lane0_only = 0;
    const body_slice = entries[blk.insn_start .. blk.insn_start + body_len];
    var rg_uncond: u8 = dom_rg_mask;
    if ((ctx.allow_coalesce or ctx.rg_hoist_count > 0) and !ctx.hoists_active and body_len >= 1) {
        const plan_res = emit_mem.planBlockMem(ctx, body_slice, dom_rg_mask);
        ctx.mem_plan_active = plan_res.active;
        rg_uncond = plan_res.rg_uncond;
    } else {
        ctx.mem_plan_active = false;
    }
    // Intra-block backward dead-flag analysis: flag-setting ALU ops whose NZCV
    // output is overwritten before any read, memory op, or exit skip flag updates!
    var dead_fl: u64 = 0;
    {
        var flags_live = true;
        var bi_rev = body_len;
        while (bi_rev > 0) {
            bi_rev -= 1;
            const e = body_slice[bi_rev];
            if (e.kind == .normal) {
                if (insnGuaranteedInlineWritesFlags(e.word)) {
                    if (!flags_live and bi_rev < 64) dead_fl |= @as(u64, 1) << @intCast(bi_rev);
                    flags_live = false;
                } else if (insnReadsFlags(e.word) or !insnIsGuaranteedInlinePureAlu(e.word)) {
                    flags_live = true;
                }
            } else if (e.kind == .skip_if) {
                flags_live = true;
            }
        }
    }
    ctx.dead_flags_mask = dead_fl;
    var i: usize = 0;
    var prev_word: u32 = 0;
    var same_run: u32 = 0;
    while (i < body_len) {
        const e = body_slice[i];
        switch (e.kind) {
            .normal => {
                ctx.cur_blk_idx = @intCast(i);
                if (e.word == prev_word) {
                    same_run += 1;
                } else {
                    prev_word = e.word;
                    same_run = 1;
                }
                emitInsnSettled(ctx, body_slice[i..][0..1]);
                // Prevent host JIT constant-folding of synthetic CPU frequency/latency
                // calibration loops (e.g. 100 consecutive identical `adds w0, w0, #1`)
                // which would otherwise report >150 GHz and overflow 16-bit MHz fields.
                if (same_run >= 8 and (same_run & 1) == 0 and ctx.has_shared_mem and (e.word & 0x1f80_0000) == 0x1100_0000) {
                    const rd: u5 = @truncate(e.word & 0x1f);
                    const rn: u5 = @truncate((e.word >> 5) & 0x1f);
                    if (rd == rn and rd < 31) {
                        b.localGet(EmitCtx.p_jit);
                        ctx.getX(rd);
                        b.i64Store(3, off_jit_temp_v128);
                        b.localGet(EmitCtx.p_jit);
                        b.i64AtomicLoad(3, off_jit_temp_v128);
                        ctx.setX(rd);
                    }
                }
                updateSpAlignedState(ctx, e.word);
                i += 1;
            },
            .set_lr => {
                same_run = 0;
                b.u64Const(e.pc);
                ctx.setX(30);
                i += 1;
            },
            .skip_if => {
                same_run = 0;
                ctx.resetAndFlushSha1Scalar();
                const t = decodeTerm(e.pc, e.word, ctx.el, ctx.uci_enabled, ctx.smp_active);
                const skip_n: usize = e.extra;
                const saved_fl = ctx.saveFlags();
                const saved_sp_aligned = ctx.sp_aligned_known;
                if (skipConflicts(ctx, body_slice[i + 1 ..][0..skip_n])) ctx.settleV();
                emitCondFor(ctx, t.kind, t.cond, t.reg, t.bit_pos, t.is64);
                b.i32Eqz(); // Execute skipped body when branch is NOT taken!
                b.if_(.void);
                ctx.cur_blk_idx = 0xff;
                emitSkippedInsns(ctx, body_slice[i + 1 ..][0..skip_n]);
                // Account for the conditionally executed instructions!
                ctx.resetAndFlushSha1Scalar();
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
    ctx.resetAndFlushSha1Scalar();
    ctx.endBlockV();
    ctx.mem_plan_active = false;
    ctx.dead_flags_mask = 0;
    ctx.cur_blk_idx = 0xff;
    return rg_uncond;
}

fn emitSkippedInsns(ctx: *EmitCtx, insns: []const InsnEntry) void {
    for (insns) |se| {
        emitInsn(ctx, se.pc, se.word);
        updateSpAlignedState(ctx, se.word);
    }
}

/// Whether these instructions, which run only sometimes, write a register that is in a scalar
/// local only: tries it, and takes everything back.
fn skipConflicts(ctx: *EmitCtx, insns: []const InsnEntry) bool {
    if (ctx.vs.loose() == 0 or ctx.v_conflict) return false;
    const before = ctx.*;
    ctx.buf.nest += 1;
    ctx.cur_blk_idx = 0xff;
    emitSkippedInsns(ctx, insns);
    const conflict = ctx.v_conflict;
    ctx.* = before;
    return conflict;
}

/// Emits an instruction of a block's straight code. Some write a V register or call a helper
/// on one of several ways: if that meets a register in a scalar local only, once more with all
/// of them in their v128 locals.
fn emitInsnSettled(ctx: *EmitCtx, insn: *const [1]InsnEntry) void {
    const e = insn[0];
    if (ctx.vs.loose() == 0 or ctx.v_conflict or !mayBranchInside(e.word)) return emitInsn(ctx, e.pc, e.word);
    const before = ctx.*;
    emitInsn(ctx, e.pc, e.word);
    if (!ctx.v_conflict) return;
    ctx.* = before;
    ctx.settleV();
    emitInsn(ctx, e.pc, e.word);
}

/// False for instructions that surely emit no code for V registers that runs only sometimes:
/// scalar floating point and data processing.
fn mayBranchInside(insn: u32) bool {
    const op0 = (insn >> 25) & 0xf;
    if ((insn & 0x5e00_0000) == 0x1e00_0000) return false;
    return !((op0 & 0xe) == 0x8 or (op0 & 0x7) == 0x5);
}

/// Compile a multi-block region starting at `entry_pc` into `jit.emit_buf`.
/// Code that gets too long for the buffer is compiled again with half the instructions.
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
    inline_slow_mem: bool,
    no_coal_pcs: []const u64,
    straddle_pcs: []const u64,
    tlb_fill_pcs: []const u64,
    extra_seeds: []const u64,
    slot_off: u16,
    allow_omg: bool,
) ?CompileResult {
    var most_insns: usize = if (jit.building_hot) max_region_insns else usual_region_insns;
    while (true) {
        var too_long: usize = 0;
        if (compileRegionOf(jit, cpu, mem, entry_pc, el, sa_enabled, uci_enabled, uct_enabled, fpcr_rn, fpcr_fz, allow_coalesce, inline_slow_mem, no_coal_pcs, straddle_pcs, tlb_fill_pcs, extra_seeds, slot_off, allow_omg, most_insns, &too_long)) |res| return res;
        most_insns = too_long / 2;
        if (most_insns < 8) return null;
        jit.stats.too_long += 1;
        jit.recipe_at = 0;
    }
}

/// Uses Shape B for standalone self-loops and multi-function SCC clusters with
/// direct intra-module `return_call` (`0x12`) for multi-block regions!
/// `too_long`: how many instructions there were, if their code did not fit the buffer.
fn compileRegionOf(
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
    inline_slow_mem: bool,
    no_coal_pcs: []const u64,
    straddle_pcs: []const u64,
    tlb_fill_pcs: []const u64,
    extra_seeds: []const u64,
    slot_off: u16,
    allow_omg: bool,
    most_insns: usize,
    too_long: *usize,
) ?CompileResult {
    const start_epoch = cpu.decoded_epoch;
    const smp_active = jit.smp_active != 0;
    // The seeds are places where samples found the code running (`WasmJit.buildHot`).
    const hot = jit.building_hot;

    // 1. Discover CFG blocks via 3-stage BFS:
    //    - Stage 1: caller's intra-function CFG (including BL & BLR return sites).
    //    - Stage 2: uncompiled nearby BL callees (1-hop, up to 6 blocks/callee) so
    //               caller+callee execute inside ONE Wasm function with zero spills!
    //    - Stage 3: dynamic hot-exit `extra_seeds` (hot BR jump-table targets, hot
    //               BLR callees, hot cross-page branches merged via `noteHot`).
    var blocks: [max_blocks]Block = undefined;
    var num_blocks: usize = 0;
    var entries: [max_region_insns]InsnEntry = undefined;
    var num_insns: usize = 0;
    var paddrs: [max_code_pages]u64 = @splat(0);
    var vpages: [max_code_pages]u64 = @splat(0);
    var paddr_count: u8 = 0;

    var bl_seeds: [4]u64 = @splat(0);
    var bl_seed_count: usize = 0;
    var plt_seeds: [4]u64 = @splat(0);
    var plt_seed_count: usize = 0;
    var is_standalone_self_loop = false;

    var queue: [2 * max_blocks]u64 = undefined;
    var q_anchor: [2 * max_blocks]u64 = undefined;
    var q_stage: [2 * max_blocks]u8 = undefined; // 0 = main, 1 = bl_seed, 2 = extra_seed
    // End of the code known to have run when the block was found, 0 = unknown.
    var q_ran: [2 * max_blocks]u64 = @splat(0);
    var q_head: usize = 0;
    var q_tail: usize = 0;
    queue[0] = entry_pc;
    q_anchor[0] = entry_pc;
    q_stage[0] = 0;
    q_tail = 1;
    // All of them at once: what is near a hot place comes before what is far from all.
    if (hot) for (extra_seeds) |spc| {
        if (spc == entry_pc) continue;
        queue[q_tail] = spc;
        q_anchor[q_tail] = spc;
        q_stage[q_tail] = 0;
        q_tail += 1;
    };
    const most_queued: usize = if (hot) queue.len else usual_blocks;

    var bl_seed_next: usize = 0;
    var extra_seed_next: usize = 0;
    const eff_max_blocks: usize = if (hot) max_blocks else usual_blocks;
    const eff_max_insns: usize = most_insns;
    var seed_blk_budget: usize = eff_max_blocks;

    while (num_blocks < eff_max_blocks and num_insns < eff_max_insns) {
        if (q_head >= q_tail) {
            if (is_standalone_self_loop) break;
            // Drain Stage 2 (uncompiled BL callees) after caller's own blocks finish!
            var pushed = false;
            while (bl_seed_next < bl_seed_count and num_blocks + 2 < eff_max_blocks and num_insns + 24 < eff_max_insns) {
                const spc = bl_seeds[bl_seed_next];
                bl_seed_next += 1;
                if (findBlock(blocks[0..num_blocks], spc) >= 0) continue;
                q_head = 0;
                q_tail = 1;
                queue[0] = spc;
                q_anchor[0] = spc;
                q_stage[0] = 1;
                q_ran[0] = 0;
                seed_blk_budget = @min(eff_max_blocks, num_blocks + 4);
                pushed = true;
                break;
            }
            if (!pushed) {
                // Drain Stage 3 (`extra_seeds` from dynamic `noteHot` merging)!
                while (extra_seed_next < extra_seeds.len and num_blocks < eff_max_blocks and num_insns + 16 < eff_max_insns) {
                    const spc = extra_seeds[extra_seed_next];
                    extra_seed_next += 1;
                    if (findBlock(blocks[0..num_blocks], spc) >= 0) continue;
                    q_head = 0;
                    q_tail = 1;
                    queue[0] = spc;
                    q_anchor[0] = spc;
                    q_stage[0] = 2;
                    q_ran[0] = 0;
                    seed_blk_budget = if (hot) eff_max_blocks else @min(eff_max_blocks, num_blocks + 8);
                    pushed = true;
                    break;
                }
            }
            if (!pushed) break;
        }
        if (num_blocks >= seed_blk_budget) {
            q_head = q_tail;
            continue;
        }
        const bpc = queue[q_head];
        const anchor = q_anchor[q_head];
        const stage = q_stage[q_head];
        var ran_end = q_ran[q_head];
        q_head += 1;
        if (findBlock(blocks[0..num_blocks], bpc) >= 0) continue;
        // Another region has this block: a jump to it costs less than a second copy.
        if (jit.is_v8 and num_blocks > 0 and bpc != anchor) {
            if (jit.followed() orelse jit.choose(jit.compiledElsewhere(cpu, mem, bpc, slot_off))) {
                jit.stats.left_out += 1;
                continue;
            }
        }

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

        while (b_len < max_block_insns and num_insns < eff_max_insns) {
            // Stop before crossing into an existing block header (except on insn 0)
            if (b_len > 0 and findBlock(blocks[0..num_blocks], cur_pc) >= 0) break;
            // The interpreter's blocks end earlier: at a call that is inline here, behind a
            // skip, at a page's end. Its next block tells how far the code ran from here.
            if (jit.is_v8 and ran_end <= cur_pc) ran_end = @max(ran_end, rt.WasmJit.ranEnd(cpu, mem, cur_pc));
            const fetched = cpu.fetchCodeWordNoFault(mem, cur_pc) orelse break;
            if (!recordCodePage(&vpages, &paddrs, &paddr_count, cur_pc & ~@as(u64, 0xfff), fetched.paddr_base)) break;
            const word = fetched.insn;

            const t = decodeTerm(cur_pc, word, el, uci_enabled, smp_active);
            if (t.is_term) {
                // Optimization A: Inline pure leaf `BL` callees (<= 24 insns ending in `RET X30`)!
                if (t.kind == .branch_link and b_len + 26 <= max_block_insns and num_insns + 26 <= eff_max_insns) {
                    var leaf_words: [24]u32 = undefined;
                    var leaf_pcs: [24]u64 = undefined;
                    var leaf_paddrs: [4]u64 = undefined;
                    var leaf_vpages: [4]u64 = undefined;
                    var leaf_paddr_cnt: usize = 0;
                    var leaf_len: usize = 0;
                    var leaf_ok = false;
                    var lpc = t.taken_pc;
                    while (leaf_len < 24) {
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
                    if (skip_n >= 1 and skip_n <= 6 and b_len + 1 + skip_n < max_block_insns and num_insns + 1 + skip_n < eff_max_insns) {
                        var sk_words: [6]u32 = undefined;
                        var sk_pcs: [6]u64 = undefined;
                        var sk_paddrs: [2]u64 = undefined;
                        var sk_vpages: [2]u64 = undefined;
                        var sk_paddr_cnt: usize = 0;
                        var sk_ok = true;
                        var spc = cur_pc +% 4;
                        for (0..skip_n) |k| {
                            if (findBlock(blocks[0..num_blocks], spc) >= 0 or inPcQueue(queue[q_head..q_tail], spc)) {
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
        if (idx == 0 and extra_seeds.len == 0 and
            (term_kind == .branch_cond or term_kind == .cbz or term_kind == .cbnz or term_kind == .tbz or term_kind == .tbnz or term_kind == .branch_uncond) and
            taken_pc == entry_pc)
        {
            is_standalone_self_loop = true;
            break;
        }

        // Enqueue nearby intra-function branch targets (and record Stage-1 BL callees).
        // Keep SpiderMonkey regions compact (4 KiB BFS) to prevent background Tier-2 Ion queue buildup.
        const max_dist: u64 = if (stage == 0 or hot) (if (jit.is_spidermonkey) 4096 else 12288) else 2048;
        switch (term_kind) {
            .branch_uncond => {
                // Always follow 1-instruction tail-jump thunks (e.g. `operator delete` -> `b free`)
                // regardless of `max_dist`, re-anchoring BFS at `taken_pc`!
                const is_thunk = (idx == 0 and b_len == 1);
                if ((is_thunk or absDiff(taken_pc, anchor) <= max_dist) and q_tail < most_queued and findBlock(blocks[0..num_blocks], taken_pc) < 0 and !inPcQueue(queue[q_head..q_tail], taken_pc)) {
                    queue[q_tail] = taken_pc;
                    q_anchor[q_tail] = if (is_thunk) taken_pc else anchor;
                    q_stage[q_tail] = stage;
                    q_ran[q_tail] = 0;
                    q_tail += 1;
                }
            },
            .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
                // Leave out the side that never ran: it costs its share of the
                // compile and of the region's 32 blocks. Nothing known about
                // the branch or about either side: take both.
                var fall_ran = true;
                var taken_ran = true;
                var fall_end: u64 = 0;
                if (jit.is_v8) {
                    fall_end = if (ran_end > cur_pc) ran_end else rt.WasmJit.ranEnd(cpu, mem, cur_pc);
                    if (jit.followed()) |fall| {
                        fall_ran = fall;
                        taken_ran = jit.followed() orelse true;
                    } else {
                        fall_ran = ran_end < cur_pc or fall_end != 0 or jit.hasCompiledPc(cpu, mem, cur_pc);
                        taken_ran = rt.WasmJit.ranEnd(cpu, mem, taken_pc) != 0 or findBlock(blocks[0..num_blocks], taken_pc) >= 0 or jit.hasCompiledPc(cpu, mem, taken_pc);
                        if (!fall_ran and !taken_ran) {
                            fall_ran = true;
                            taken_ran = true;
                        }
                        _ = jit.choose(fall_ran);
                        _ = jit.choose(taken_ran);
                    }
                    jit.stats.cold_sides += @as(u64, @intFromBool(!fall_ran)) + @intFromBool(!taken_ran);
                }
                if (fall_ran and absDiff(cur_pc, anchor) <= max_dist and q_tail < most_queued and findBlock(blocks[0..num_blocks], cur_pc) < 0 and !inPcQueue(queue[q_head..q_tail], cur_pc)) {
                    queue[q_tail] = cur_pc;
                    q_anchor[q_tail] = anchor;
                    q_stage[q_tail] = stage;
                    q_ran[q_tail] = fall_end;
                    q_tail += 1;
                }
                // Mid-loop fault tail recovery: if a backward branch targets an ALREADY-compiled
                // Shape B self-loop (e.g. glibc `__memcpy_generic` `0x9d200` after a demand-page
                // fault at `0x9d208`), do NOT swallow `taken_pc` into a slow multi-block region —
                // finish the partial iteration and `Xfer`-chain straight back into the fast self-loop!
                const skip_compiled_self_loop = (idx == 0 and stage == 0 and extra_seeds.len == 0 and taken_pc < bpc) and (jit.followed() orelse jit.choose(blk_sl: {
                    if (jit.compiledHintAt(cpu, mem, taken_pc)) |th| {
                        const ts = jit.slotAt(th.slot_offset);
                        if (ts.valid and ts.is_self_loop and ts.entry_pc == taken_pc) break :blk_sl true;
                    }
                    break :blk_sl false;
                }));
                if (taken_ran and !skip_compiled_self_loop and absDiff(taken_pc, anchor) <= max_dist and q_tail < most_queued and findBlock(blocks[0..num_blocks], taken_pc) < 0 and !inPcQueue(queue[q_head..q_tail], taken_pc)) {
                    queue[q_tail] = taken_pc;
                    q_anchor[q_tail] = anchor;
                    q_stage[q_tail] = stage;
                    q_ran[q_tail] = 0;
                    q_tail += 1;
                }
            },
            .fallthrough => {
                if (absDiff(cur_pc, anchor) <= max_dist and q_tail < most_queued and findBlock(blocks[0..num_blocks], cur_pc) < 0 and !inPcQueue(queue[q_head..q_tail], cur_pc)) {
                    queue[q_tail] = cur_pc;
                    q_anchor[q_tail] = anchor;
                    q_stage[q_tail] = stage;
                    q_ran[q_tail] = 0;
                    q_tail += 1;
                }
            },
            .branch_link => {
                if (absDiff(cur_pc, anchor) <= max_dist and q_tail < most_queued and findBlock(blocks[0..num_blocks], cur_pc) < 0 and !inPcQueue(queue[q_head..q_tail], cur_pc)) {
                    queue[q_tail] = cur_pc;
                    q_anchor[q_tail] = anchor;
                    q_stage[q_tail] = stage;
                    q_ran[q_tail] = 0;
                    q_tail += 1;
                }
                // Record uncompiled nearby BL callees (or tiny pure GPR leaf callees like
                // `utf8_char_len` even when already compiled, since `registerSlotMembers`
                // preserves their standalone slot!) for Stage 2 expansion.
                if (stage == 0 and bl_seed_count < bl_seeds.len and absDiff(taken_pc, entry_pc) <= 65536 and
                    !inPcQueue(bl_seeds[0..bl_seed_count], taken_pc) and
                    (jit.followed() orelse jit.choose(!jit.hasCompiledPc(cpu, mem, taken_pc) or isTinyPureGprLeaf(cpu, mem, taken_pc, el, uci_enabled, smp_active))))
                {
                    bl_seeds[bl_seed_count] = taken_pc;
                    bl_seed_count += 1;
                } else if (stage == 0 and !jit.is_spidermonkey and bl_seed_count + 2 <= bl_seeds.len and plt_seed_count < plt_seeds.len and
                    !inPcQueue(bl_seeds[0..bl_seed_count], taken_pc))
                {
                    // Guarded 4-insn PLT -> tiny pure GPR leaf (e.g. `malloc` -> `pthread_getspecific@plt`):
                    // include both PLT stub and its resolved GOT target with exact runtime `l_npc == got_target` guard!
                    if (resolvePltGotTarget(cpu, mem, taken_pc)) |got_target| {
                        if (!inPcQueue(bl_seeds[0..bl_seed_count], got_target) and
                            isTinyPureGprLeaf(cpu, mem, got_target, el, uci_enabled, smp_active))
                        {
                            bl_seeds[bl_seed_count] = taken_pc;
                            bl_seed_count += 1;
                            bl_seeds[bl_seed_count] = got_target;
                            bl_seed_count += 1;
                            plt_seeds[plt_seed_count] = got_target;
                            plt_seed_count += 1;
                        }
                    }
                }
            },
            .branch_reg => {
                // Guarded AArch64 4-insn PLT stub devirtualization (`adrp x16; ldr x17, [x16, #off];
                // add x16, x16, #off; br x17`): peek resolved GOT target at compile time and
                // follow it into this region with an exact runtime `l_npc == got_target` guard!
                if (idx == 0 and cond == 0 and reg == 17 and b_len == 4 and extra_seeds.len == 0 and q_tail < most_queued and plt_seed_count < plt_seeds.len) {
                    if (resolvePltGotTarget(cpu, mem, bpc)) |got_target| {
                        if (findBlock(blocks[0..num_blocks], got_target) < 0) {
                            queue[q_tail] = got_target;
                            q_anchor[q_tail] = got_target;
                            q_stage[q_tail] = 0;
                            q_ran[q_tail] = 0;
                            q_tail += 1;
                            plt_seeds[plt_seed_count] = got_target;
                            plt_seed_count += 1;
                        }
                    }
                }
                // For BLR (cond == 1), also include the return site so merged callees RET back inline!
                if (cond == 1 and absDiff(cur_pc, anchor) <= max_dist and q_tail < most_queued and findBlock(blocks[0..num_blocks], cur_pc) < 0 and !inPcQueue(queue[q_head..q_tail], cur_pc)) {
                    queue[q_tail] = cur_pc;
                    q_anchor[q_tail] = anchor;
                    q_stage[q_tail] = stage;
                    q_ran[q_tail] = 0;
                    q_tail += 1;
                }
            },
            .exit_step => {
                // Keep `TLBI` (`0xd508_8xxx`) loops (e.g. Linux `__flush_tlb_range`) inside
                // one compiled region when `helperStepOne` returns 0 on data-page TLBIs.
                const term_w = entries[start_idx + b_len - 1].word;
                if ((term_w & 0xfff8_f000) == 0xd508_8000 and absDiff(cur_pc, anchor) <= max_dist and
                    q_tail < most_queued and findBlock(blocks[0..num_blocks], cur_pc) < 0 and !inPcQueue(queue[q_head..q_tail], cur_pc))
                {
                    queue[q_tail] = cur_pc;
                    q_anchor[q_tail] = anchor;
                    q_stage[q_tail] = stage;
                    q_ran[q_tail] = 0;
                    q_tail += 1;
                }
            },
        }
    }

    if (num_blocks == 0 or num_insns == 0) return null;

    // Resolve internal block edge indices (including BL -> intra-region callee!)
    var ind_info: IndirectInfo = .{};
    var has_internal_bl = false;
    for (blocks[0..num_blocks]) |*blk| {
        switch (blk.term) {
            .fallthrough => blk.fall_bb = findBlock(blocks[0..num_blocks], blk.fall_pc),
            .branch_uncond => blk.taken_bb = findBlock(blocks[0..num_blocks], blk.taken_pc),
            .branch_link => {
                blk.taken_bb = findBlock(blocks[0..num_blocks], blk.taken_pc);
                if (blk.taken_bb >= 0) {
                    has_internal_bl = true;
                    ind_info.is_seed_entry[@intCast(blk.taken_bb)] = true;
                }
                const ret_bb = findBlock(blocks[0..num_blocks], blk.fall_pc);
                if (ret_bb >= 0) ind_info.is_call_ret[@intCast(ret_bb)] = true;
            },
            .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
                blk.taken_bb = findBlock(blocks[0..num_blocks], blk.taken_pc);
                blk.fall_bb = findBlock(blocks[0..num_blocks], blk.fall_pc);
            },
            .branch_reg => {
                if (blk.cond == 0) ind_info.has_br = true;
                if (blk.cond == 1) {
                    const ret_bb = findBlock(blocks[0..num_blocks], blk.fall_pc);
                    if (ret_bb >= 0) ind_info.is_call_ret[@intCast(ret_bb)] = true;
                }
            },
            .exit_step => {
                const term_w = entries[blk.insn_start + blk.insn_len - 1].word;
                if ((term_w & 0xfff8_f000) == 0xd508_8000) {
                    blk.fall_bb = findBlock(blocks[0..num_blocks], blk.fall_pc);
                }
            },
        }
    }
    for (plt_seeds[0..plt_seed_count]) |psp| {
        const pbb = findBlock(blocks[0..num_blocks], psp);
        if (pbb >= 0) ind_info.is_seed_entry[@intCast(pbb)] = true;
    }
    for (extra_seeds) |spc| {
        const sbb = findBlock(blocks[0..num_blocks], spc);
        if (sbb >= 0) ind_info.is_seed_entry[@intCast(sbb)] = true;
    }
    if (hot) {
        // A computed branch goes to seeds only: the other blocks keep what is known about
        // the one way into them. First to those that nothing else leads to.
        ind_info.br_to_seeds = true;
        ind_info.is_br_target = ind_info.is_seed_entry;
        for (blocks[0..num_blocks]) |*blk| {
            if (blk.taken_bb >= 0) ind_info.is_br_target[@intCast(blk.taken_bb)] = false;
            if (blk.fall_bb >= 0) ind_info.is_br_target[@intCast(blk.fall_bb)] = false;
        }
    }
    const br_to_any = ind_info.has_br and !hot;
    var any_call_ret = false;
    var any_seed_entry = false;
    for (0..num_blocks) |bi| {
        if (ind_info.is_call_ret[bi]) any_call_ret = true;
        if (ind_info.is_seed_entry[bi]) any_seed_entry = true;
    }
    for (blocks[0..num_blocks]) |blk| {
        if (blk.term == .branch_reg) {
            if (blk.cond == 2 and any_call_ret) ind_info.has_ret_target = true;
            if (blk.cond == 1 and any_seed_entry) ind_info.has_blr_target = true;
        }
    }

    // 2. Keep multi-block regions in ONE single Wasm function (disabling SCC cluster
    //    splitting eliminates `emitSpillRegsOnly` + `return_call` + `emitReloadAll` on
    //    short-trip inner loops like `zstd` match-finders & `g++`!), while standalone
    //    self-loops still use Shape B and single-header loops still use Shape C-Natural.
    const enable_multi_cluster = false;
    var cl_info: ClusterInfo = .{};
    const has_tail_call = (jit.caps & rt.cap_tail_call) != 0;
    if (enable_multi_cluster and num_blocks >= 2 and has_tail_call) {
        var reach: [max_blocks]BlockMask = @splat(0);
        for (0..num_blocks) |i| {
            const blk = &blocks[i];
            if (blk.taken_bb >= 0) reach[i] |= @as(BlockMask, 1) << @intCast(blk.taken_bb);
            if (blk.fall_bb >= 0) reach[i] |= @as(BlockMask, 1) << @intCast(blk.fall_bb);
        }
        for (0..num_blocks) |k| {
            const kbit = @as(BlockMask, 1) << @intCast(k);
            for (0..num_blocks) |i| {
                if ((reach[i] & kbit) != 0) reach[i] |= reach[k];
            }
        }
        var raw_cl: [max_blocks]u8 = @splat(0);
        var raw_size: [max_blocks]u8 = @splat(0);
        var raw_nc: usize = 0;
        for (0..num_blocks) |m| {
            const mbit = @as(BlockMask, 1) << @intCast(m);
            var found: ?u8 = null;
            for (0..m) |j| {
                const jbit = @as(BlockMask, 1) << @intCast(j);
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

    // 2a-bis. Isolate tight nested inner loops (`1..6` blocks) from enclosing outer
    //         loop SCCs (`k >= 4`) into their own dedicated Wasm cluster function!
    //         Gives inner loops minimal locals, loop-invariant `rg_hoist`, Shape B /
    //         Shape C-Natural (ZERO `br_table`!), and direct `return_call` to/from
    //         the outer loop (eliminates outer-loop register & br_table pollution!).
    if (enable_multi_cluster and has_tail_call and num_blocks >= 4) {
        var split_iter: usize = 0;
        while (split_iter < 4 and cl_info.nc < max_blocks) : (split_iter += 1) {
            var did_split = false;
            for (0..cl_info.nc) |c| {
                const ck: usize = cl_info.cl_size[c];
                if (ck < 4) continue;
                var best_mask: BlockMask = 0;
                var best_cnt: usize = 0xff;
                var best_has_b0 = false;
                var best_hpc: u64 = std.math.maxInt(u64);

                for (0..num_blocks) |l_bi| {
                    if (cl_info.cl_of[l_bi] != c) continue;
                    const l_blk = &blocks[l_bi];
                    const cand_targets = [2]i16{ l_blk.taken_bb, l_blk.fall_bb };
                    for (cand_targets) |t_i16| {
                        if (t_i16 < 0) continue;
                        const h_bi: usize = @intCast(t_i16);
                        if (cl_info.cl_of[h_bi] != c) continue;
                        const h_pc = blocks[h_bi].pc;
                        const l_pc = l_blk.pc;
                        if (h_pc > l_pc) continue; // not a backward PC edge

                        // Backward reachability from l_bi to h_bi within PC interval [h_pc, l_pc]
                        var sub_mask: BlockMask = (@as(BlockMask, 1) << @intCast(h_bi)) | (@as(BlockMask, 1) << @intCast(l_bi));
                        var changed = true;
                        while (changed) {
                            changed = false;
                            for (0..num_blocks) |u| {
                                if (cl_info.cl_of[u] != c) continue;
                                const ubit = @as(BlockMask, 1) << @intCast(u);
                                if ((sub_mask & ubit) != 0) continue;
                                if (blocks[u].pc < h_pc or blocks[u].pc > l_pc) continue;
                                const ut = blocks[u].taken_bb;
                                const uf = blocks[u].fall_bb;
                                const hits_t = ut >= 0 and @as(usize, @intCast(ut)) != h_bi and (sub_mask & (@as(BlockMask, 1) << @intCast(@as(usize, @intCast(ut))))) != 0;
                                const hits_f = uf >= 0 and @as(usize, @intCast(uf)) != h_bi and (sub_mask & (@as(BlockMask, 1) << @intCast(@as(usize, @intCast(uf))))) != 0;
                                if (hits_t or hits_f) {
                                    sub_mask |= ubit;
                                    changed = true;
                                }
                            }
                        }

                        // Verify forward reachability from h_bi covers ALL blocks in sub_mask!
                        var fwd_mask: BlockMask = @as(BlockMask, 1) << @intCast(h_bi);
                        changed = true;
                        while (changed) {
                            changed = false;
                            for (0..num_blocks) |u| {
                                const ubit = @as(BlockMask, 1) << @intCast(u);
                                if ((fwd_mask & ubit) == 0) continue;
                                const ut = blocks[u].taken_bb;
                                if (ut >= 0) {
                                    const tb = @as(BlockMask, 1) << @intCast(@as(usize, @intCast(ut)));
                                    if ((sub_mask & tb) != 0 and (fwd_mask & tb) == 0) {
                                        fwd_mask |= tb;
                                        changed = true;
                                    }
                                }
                                const uf = blocks[u].fall_bb;
                                if (uf >= 0) {
                                    const fb = @as(BlockMask, 1) << @intCast(@as(usize, @intCast(uf)));
                                    if ((sub_mask & fb) != 0 and (fwd_mask & fb) == 0) {
                                        fwd_mask |= fb;
                                        changed = true;
                                    }
                                }
                            }
                        }
                        if (fwd_mask != sub_mask) continue;

                        const cnt: usize = @popCount(sub_mask);
                        if (cnt < 1 or cnt > 6 or cnt >= ck) continue;
                        const has_b0 = (sub_mask & 1) != 0;
                        const better = if (has_b0 != best_has_b0)
                            has_b0
                        else if (cnt != best_cnt)
                            cnt < best_cnt
                        else
                            h_pc < best_hpc;
                        if (better) {
                            best_mask = sub_mask;
                            best_cnt = cnt;
                            best_has_b0 = has_b0;
                            best_hpc = h_pc;
                        }
                    }
                }

                if (best_mask != 0) {
                    const new_c: u8 = @intCast(cl_info.nc);
                    cl_info.nc += 1;
                    cl_info.multi = true;
                    // Keep blocks[0] in cluster 0! If blocks[0] is in best_mask, move (c \ best_mask) to new_c;
                    // otherwise move best_mask to new_c.
                    const move_complement = (c == 0 and best_has_b0);
                    for (0..num_blocks) |bi| {
                        if (cl_info.cl_of[bi] != c) continue;
                        const in_sub = (best_mask & (@as(BlockMask, 1) << @intCast(bi))) != 0;
                        if (if (move_complement) !in_sub else in_sub) {
                            cl_info.cl_of[bi] = new_c;
                        }
                    }
                    // Recompute cl_size & pos_of for all clusters.
                    for (0..cl_info.nc) |ci| cl_info.cl_size[ci] = 0;
                    for (0..num_blocks) |bi| {
                        const cc = cl_info.cl_of[bi];
                        cl_info.pos_of[bi] = cl_info.cl_size[cc];
                        cl_info.cl_size[cc] += 1;
                    }
                    did_split = true;
                    break;
                }
            }
            if (!did_split) break;
        }
    }

    // 2b. Reorder each multi-block cluster in Reverse Post-Order (RPO) so all
    //     non-loop edges go strictly forward (`pos_t > pos_cur`, bypassing br_table
    //     and back-edge budget/SMP checks) and fall-throughs land at `pos + 1`!
    var cl_order: [if (enable_multi_cluster) max_blocks else 1][max_blocks]usize = undefined;
    for (0..cl_info.nc) |c| {
        var k: usize = 0;
        for (0..num_blocks) |bi| {
            if (cl_info.cl_of[bi] == c) {
                cl_order[c][k] = bi;
                k += 1;
            }
        }
        if (k >= 2) {
            orderClusterRpo(cl_order[c][0..k], blocks[0..num_blocks], &cl_info, c);
        }
        for (0..k) |pos| {
            cl_info.pos_of[cl_order[c][pos]] = @intCast(pos);
        }
    }

    // 2c. Compute reducible single-header natural loop layout (`Shape C-Natural`)
    //     for multi-block cyclic clusters (`2..16` blocks) whose ONLY back-edge
    //     target is `pos == 0`! Eliminates `br_table` on LZMA/Zstd/LZ4 inner loops.
    var cl_layouts: [max_blocks]ClusterLayout = @splat(.{});
    const has_indirect_dispatch = has_internal_bl or ind_info.has_br or ind_info.has_ret_target or ind_info.has_blr_target;
    for (0..cl_info.nc) |c| {
        if (has_indirect_dispatch) continue;
        const k: usize = cl_info.cl_size[c];
        if (k < 2 or k > 16) continue;
        var back_mask: BlockMask = 0;
        for (0..k) |pos| {
            const gbi = cl_order[c][pos];
            const blk = &blocks[gbi];
            if (blk.taken_bb >= 0) {
                const tg: usize = @intCast(blk.taken_bb);
                if (cl_info.cl_of[tg] == c and cl_info.pos_of[tg] <= pos) {
                    back_mask |= @as(BlockMask, 1) << @intCast(cl_info.pos_of[tg]);
                }
            }
            if (blk.fall_bb >= 0) {
                const fg: usize = @intCast(blk.fall_bb);
                if (cl_info.cl_of[fg] == c and cl_info.pos_of[fg] <= pos) {
                    back_mask |= @as(BlockMask, 1) << @intCast(cl_info.pos_of[fg]);
                }
            }
        }
        if (back_mask != 1) continue; // not a single-header loop at pos == 0

        // Find every pos > 0 that MUST be enterable (blocks[0] if c == 0, or cross-cluster edges).
        var ext_pos_mask: BlockMask = 0;
        if (c == 0) {
            ext_pos_mask |= @as(BlockMask, 1) << @intCast(cl_info.pos_of[0]);
        }
        for (0..num_blocks) |bi| {
            if (cl_info.cl_of[bi] == c) continue;
            const blk = &blocks[bi];
            if (blk.taken_bb >= 0) {
                const tg: usize = @intCast(blk.taken_bb);
                if (cl_info.cl_of[tg] == c) ext_pos_mask |= @as(BlockMask, 1) << @intCast(cl_info.pos_of[tg]);
            }
            if (blk.fall_bb >= 0) {
                const fg: usize = @intCast(blk.fall_bb);
                if (cl_info.cl_of[fg] == c) ext_pos_mask |= @as(BlockMask, 1) << @intCast(cl_info.pos_of[fg]);
            }
        }
        const non0 = ext_pos_mask & ~@as(BlockMask, 1);
        if (non0 == 0) {
            cl_layouts[c] = .{ .natural = true, .peel_pos = 0 };
        } else if (@popCount(non0) == 1) {
            const p: usize = @ctz(non0);
            if (k - p <= 6) {
                cl_layouts[c] = .{ .natural = true, .peel_pos = @intCast(p) };
            }
        }
    }

    // 2d. Identify single-predecessor forward blocks inside clusters so we can
    //     carry lazy NZCV flags straight across `if`-then/else edges without
    //     emitting 28-op flag materialization!
    //     Track intra-cluster edges separately: inside `emitClusterNatural`'s
    //     `loop $L` (after peeling mid-loop entry), external entries from other
    //     clusters CANNOT enter `pos > 0`, so `cl_in_edges == 1` suffices!
    var in_edges: [max_blocks]u8 = @splat(0);
    var single_src: [max_blocks]u8 = @splat(0xff);
    var cl_in_edges: [max_blocks]u8 = @splat(0);
    var cl_single_src: [max_blocks]u8 = @splat(0xff);
    for (0..num_blocks) |bi| {
        const blk = &blocks[bi];
        if (blk.taken_bb >= 0) {
            const t: usize = @intCast(blk.taken_bb);
            in_edges[t] +|= 1;
            single_src[t] = @intCast(bi);
            if (cl_info.cl_of[bi] == cl_info.cl_of[t]) {
                cl_in_edges[t] +|= 1;
                cl_single_src[t] = @intCast(bi);
            }
        }
        if (blk.fall_bb >= 0) {
            const f: usize = @intCast(blk.fall_bb);
            in_edges[f] +|= 1;
            single_src[f] = @intCast(bi);
            if (cl_info.cl_of[bi] == cl_info.cl_of[f]) {
                cl_in_edges[f] +|= 1;
                cl_single_src[f] = @intCast(bi);
            }
        }
    }
    var single_pred_fwd: [max_blocks]bool = @splat(false);
    var loop_single_pred_fwd: [max_blocks]bool = @splat(false);
    for (0..num_blocks) |bi| {
        if (in_edges[bi] == 1 and single_src[bi] != 0xff) {
            const src = single_src[bi];
            if (cl_info.cl_of[src] == cl_info.cl_of[bi] and cl_info.pos_of[src] < cl_info.pos_of[bi]) {
                // Never hide a BL/BLR return site, BL callee, extra seed, or potential BR target!
                if (bi != 0 and blocks[src].term != .branch_link and
                    !ind_info.is_call_ret[bi] and !ind_info.is_seed_entry[bi] and !br_to_any)
                {
                    single_pred_fwd[bi] = true;
                }
            }
        }
        if (cl_in_edges[bi] == 1 and cl_single_src[bi] != 0xff) {
            const src = cl_single_src[bi];
            if (cl_info.pos_of[src] < cl_info.pos_of[bi] and
                !ind_info.is_call_ret[bi] and !ind_info.is_seed_entry[bi] and !br_to_any)
            {
                loop_single_pred_fwd[bi] = true;
            }
        }
    }

    // 2e. Detect disjoint single-header nested natural inner loops `[H .. E]` inside
    //     general Shape C `br_table` clusters (e.g., LZ4/Zstd/LZMA 2-6 block inner hash
    //     loops embedded inside 32-block functions!). Inner back-edges jump directly to
    //     `loop $L_H` with ZERO `br_table` and give V8 TurboFan true loop-depth-2 priority
    //     for x86_64 register allocation!
    var cl_inner: [max_blocks]InnerLoopInfo = @splat(.{});
    for (0..cl_info.nc) |c| {
        if (cl_layouts[c].natural or br_to_any) continue;
        const k: usize = cl_info.cl_size[c];
        if (k < 2) continue;
        var h: usize = 0;
        while (h < k) {
            var max_e: ?usize = null;
            for (h..k) |p| {
                const sblk = &blocks[cl_order[c][p]];
                if (sblk.taken_bb >= 0) {
                    const tg: usize = @intCast(sblk.taken_bb);
                    if (cl_info.cl_of[tg] == c and cl_info.pos_of[tg] == h) max_e = p;
                }
                if (sblk.fall_bb >= 0) {
                    const fg: usize = @intCast(sblk.fall_bb);
                    if (cl_info.cl_of[fg] == c and cl_info.pos_of[fg] == h) max_e = p;
                }
            }
            if (max_e) |e_pos| {
                var ok = (e_pos - h) <= 12;
                if (ok and e_pos > h) {
                    for (h + 1..e_pos + 1) |p| {
                        const gbi = cl_order[c][p];
                        if (gbi == 0 or !single_pred_fwd[gbi] or ind_info.is_call_ret[gbi] or ind_info.is_seed_entry[gbi]) {
                            ok = false;
                            break;
                        }
                    }
                }
                if (ok and e_pos > h) {
                    outer_chk: for (0..num_blocks) |src_bi| {
                        const src_in = (cl_info.cl_of[src_bi] == c and cl_info.pos_of[src_bi] >= h and cl_info.pos_of[src_bi] <= e_pos);
                        if (src_in) continue;
                        const sblk = &blocks[src_bi];
                        inline for (.{ sblk.taken_bb, sblk.fall_bb }) |tbb| {
                            if (tbb >= 0) {
                                const tg: usize = @intCast(tbb);
                                if (cl_info.cl_of[tg] == c) {
                                    const tpos = cl_info.pos_of[tg];
                                    if (tpos > h and tpos <= e_pos) {
                                        ok = false;
                                        break :outer_chk;
                                    }
                                }
                            }
                        }
                    }
                }
                if (ok and e_pos > h) {
                    inner_chk: for (h..e_pos + 1) |p| {
                        const sblk = &blocks[cl_order[c][p]];
                        inline for (.{ sblk.taken_bb, sblk.fall_bb }) |tbb| {
                            if (tbb >= 0) {
                                const tg: usize = @intCast(tbb);
                                if (cl_info.cl_of[tg] == c) {
                                    const tpos = cl_info.pos_of[tg];
                                    if (tpos > h and tpos <= p) {
                                        ok = false;
                                        break :inner_chk;
                                    }
                                }
                            }
                        }
                    }
                }
                if (ok) {
                    cl_inner[c].end_of[h] = @intCast(e_pos);
                    for (h + 1..e_pos + 1) |p| cl_inner[c].is_body[p] = true;
                    h = e_pos + 1;
                    continue;
                }
            }
            h += 1;
        }
    }

    // 3. Emit Wasm module (1 function if single cluster, `cl_info.nc` functions with
    //    direct `return_call` (`0x12`) between SCC clusters otherwise)!
    // Merge per-slot `straddle_pcs` with lockless cross-core physical straddle hints
    // so sibling cores and post-eviction recompiles emit inline 2-page straddle codegen
    // immediately on compile #1!
    var merged_straddle_pcs: [48]u64 = undefined;
    var merged_straddle_count: usize = @min(straddle_pcs.len, merged_straddle_pcs.len);
    @memcpy(merged_straddle_pcs[0..merged_straddle_count], straddle_pcs[0..merged_straddle_count]);
    var merged_tlb_fill_pcs: [16]u64 = undefined;
    var merged_tlb_fill_count: usize = @min(tlb_fill_pcs.len, merged_tlb_fill_pcs.len);
    @memcpy(merged_tlb_fill_pcs[0..merged_tlb_fill_count], tlb_fill_pcs[0..merged_tlb_fill_count]);
    if (paddr_count > 0) {
        for (entries[0..num_insns]) |e| {
            if (e.kind != .normal) continue;
            const vp = e.pc & ~@as(u64, 0xfff);
            var pa_base: u64 = 0;
            for (0..paddr_count) |pi| {
                if (vpages[pi] == vp) {
                    pa_base = paddrs[pi];
                    break;
                }
            }
            if (pa_base == 0) continue;
            const insn_pa = pa_base | (e.pc & 0xfff);
            if (merged_straddle_count < merged_straddle_pcs.len and rt.isSharedStraddlePaddr(insn_pa)) {
                var dup = false;
                for (merged_straddle_pcs[0..merged_straddle_count]) |spc| {
                    if (spc == e.pc) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    merged_straddle_pcs[merged_straddle_count] = e.pc;
                    merged_straddle_count += 1;
                }
            }
            if (merged_tlb_fill_count < merged_tlb_fill_pcs.len and rt.isSharedTlbFillPaddr(insn_pa)) {
                var dup = false;
                for (merged_tlb_fill_pcs[0..merged_tlb_fill_count]) |tpc| {
                    if (tpc == e.pc) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    merged_tlb_fill_pcs[merged_tlb_fill_count] = e.pc;
                    merged_tlb_fill_count += 1;
                }
            }
        }
    }

    var has_inner_loop0 = false;
    for (0..cl_info.cl_size[0]) |p| {
        if (cl_inner[0].end_of[p] != 0xff) {
            has_inner_loop0 = true;
            break;
        }
    }
    const shape_code: u32 = if (is_standalone_self_loop) 0 else if (cl_layouts[0].natural) 1 else if (has_inner_loop0) 3 else 2;
    const slot_ptr_valid = (@as(u32, slot_off) < jit.slot_limit);
    const slot_hot_ptr: u32 = if (slot_ptr_valid) @intCast(@intFromPtr(&jit.slotAt(slot_off).hot_retired)) else 0;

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
        .has_shared_mem = (jit.caps & rt.cap_shared_mem) != 0,
        .has_tail_call = has_tail_call,
        .has_relaxed_fma = (jit.caps & rt.cap_relaxed_fma) != 0,
        .has_wide_mul = (jit.caps & rt.cap_wide_mul) != 0,
        .smp_active = smp_active,
        .helpers = jit.helpers,
        .slot_off = slot_off,
        .slot_ref_off = off_jit_slot_ref - jit.base_slot,
        .slot_hot_ptr = slot_hot_ptr,
        .want_home = !jit.is_spidermonkey and cl_info.nc == 1,
        .others_park = !jit.is_spidermonkey,
        .want_scalars = true,
        .want_tier_up = jit.is_v8 and (jit.caps & rt.cap_simd128) != 0,
        .track_webkit_omg = jit.is_webkit and !allow_omg and slot_ptr_valid,
        .webkit_omg_thresh = rt.webkitOmgThreshold(shape_code),
        .allow_coalesce = allow_coalesce,
        .inline_slow_mem = inline_slow_mem,
        .no_coal_pcs = no_coal_pcs,
        .straddle_pcs = merged_straddle_pcs[0..merged_straddle_count],
        .tlb_fill_pcs = merged_tlb_fill_pcs[0..merged_tlb_fill_count],
    };

    var cl_base: [max_blocks]u8 = @splat(0);
    {
        var acc: u8 = 0;
        for (0..cl_info.nc) |c| {
            cl_base[c] = acc;
            acc += cl_info.cl_size[c];
        }
    }

    const shared_mem = (jit.caps & rt.cap_shared_mem) != 0;
    if (jit.is_v8) ctx.buf.hints = &jit.hint_buf;
    const at_start = ctx;
    var code_sec_pos: usize = undefined;
    while (true) {
        code_sec_pos = ctx.buf.beginMultiModule(shared_mem, 1, 65536, 1, @intCast(cl_info.nc));
        var conflict = false;
        for (0..cl_info.nc) |c| {
            const k: usize = cl_info.cl_size[c];
            emitClusterFunc(&ctx, c, cl_order[c][0..k], blocks[0..num_blocks], entries[0..num_insns], &cl_info, cl_layouts[c], &cl_inner[c], &single_pred_fwd, &loop_single_pred_fwd, &ind_info);
            conflict = conflict or ctx.v_conflict;
        }
        if (!conflict) break;
        ctx = at_start;
        ctx.want_scalars = false;
        jit.stats.no_scalars += 1;
    }

    ctx.buf.finishMultiModule(code_sec_pos);
    if (cpu_profile_options.jit_names) {
        var name_buf: [40]u8 = undefined;
        ctx.buf.nameFunctions(std.fmt.bufPrint(&name_buf, "el{d}_{x}_{d}", .{ el, entry_pc, num_insns }) catch unreachable, @intCast(cl_info.nc));
    }

    if (ctx.buf.overflow) {
        too_long.* = num_insns;
        return null;
    }
    // Register enterable blocks across EVERY cluster!
    // Natural loops register ONLY `pos == 0` (plus `peel_pos` if peeled);
    // other clusters register all non-`single_pred_fwd` blocks.
    var entry_pcs: [max_members]u64 = @splat(0);
    var entry_pos: [max_members]u8 = @splat(0);
    var entry_count: u8 = 0;
    for (0..num_blocks) |bi| {
        const c = cl_info.cl_of[bi];
        const pos = cl_info.pos_of[bi];
        const lay = cl_layouts[c];
        const allow_entry = if (lay.natural)
            (pos == 0 or (lay.peel_pos > 0 and pos == lay.peel_pos))
        else
            !single_pred_fwd[bi] and !cl_inner[c].is_body[pos] and (!hot or bi == 0 or ind_info.is_seed_entry[bi]);
        if (allow_entry and entry_count < max_members) {
            entry_pcs[entry_count] = blocks[bi].pc;
            entry_pos[entry_count] = cl_base[c] + pos;
            entry_count += 1;
        }
    }
    var has_blr_term = false;
    for (blocks[0..num_blocks]) |blk| {
        if (blk.term == .branch_reg and blk.cond == 1) {
            has_blr_term = true;
            break;
        }
    }
    const xregs_used: u32 = @popCount(ctx.x_read_mask | ctx.x_write_mask);
    const rg_used: u32 = @min(@as(u32, ctx.rg_hoist_count), 15);
    const blks_clamped: u32 = @min(@as(u32, @intCast(num_blocks)), 63);
    const insns_clamped: u32 = @min(@as(u32, @intCast(num_insns)), 1023);
    const prof_meta: u32 = shape_code | (xregs_used << 2) | (rg_used << 8) | (blks_clamped << 12) | (insns_clamped << 18) |
        (if (ind_info.has_br) meta_has_br else 0) |
        (if (has_blr_term) meta_has_blr else 0);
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
        .is_self_loop = is_standalone_self_loop,
        .prof_meta = prof_meta,
    };
}

fn orderClusterRpo(cl_blocks: []usize, all_blocks: []const Block, cl_info: *const ClusterInfo, cur_cluster: usize) void {
    const k = cl_blocks.len;
    if (k < 2) return;
    var loc_of: [max_blocks]u8 = @splat(0xff);
    for (cl_blocks, 0..) |gbi, li| loc_of[gbi] = @intCast(li);

    var edges: [max_blocks][2]u8 = undefined;
    var n_ed: [max_blocks]u8 = @splat(0);
    var in_deg: [max_blocks]u8 = @splat(0);
    for (cl_blocks, 0..) |gbi, li| {
        const blk = &all_blocks[gbi];
        var t_loc: u8 = 0xff;
        var f_loc: u8 = 0xff;
        if (blk.taken_bb >= 0) {
            const tg: usize = @intCast(blk.taken_bb);
            if (cl_info.cl_of[tg] == cur_cluster) t_loc = loc_of[tg];
        }
        if (blk.fall_bb >= 0) {
            const fg: usize = @intCast(blk.fall_bb);
            if (cl_info.cl_of[fg] == cur_cluster) f_loc = loc_of[fg];
        }
        // Visit taken branch first and fall-through LAST in DFS so fall-through
        // lands right after its predecessor (`pos + 1`) in reverse post-order!
        if (t_loc != 0xff and t_loc != li) {
            edges[li][n_ed[li]] = t_loc;
            n_ed[li] += 1;
            in_deg[t_loc] +|= 1;
        }
        if (f_loc != 0xff and f_loc != li and f_loc != t_loc) {
            edges[li][n_ed[li]] = f_loc;
            n_ed[li] += 1;
            in_deg[f_loc] +|= 1;
        }
    }

    var visited: BlockMask = 0;
    var post: [max_blocks]u8 = undefined;
    var n_post: usize = 0;
    var sm: [max_blocks]u8 = undefined;
    var si: [max_blocks]u8 = undefined;
    const dfs = struct {
        fn run(start: usize, vis: *BlockMask, ed: *const [max_blocks][2]u8, ned: *const [max_blocks]u8, po: *[max_blocks]u8, npo: *usize, s_m: *[max_blocks]u8, s_i: *[max_blocks]u8) void {
            const sb = @as(BlockMask, 1) << @intCast(start);
            if ((vis.* & sb) != 0) return;
            vis.* |= sb;
            var sp: usize = 1;
            s_m[0] = @intCast(start);
            s_i[0] = 0;
            while (sp > 0) {
                const cur = s_m[sp - 1];
                const ei = s_i[sp - 1];
                if (ei < ned[cur]) {
                    s_i[sp - 1] = ei + 1;
                    const nxt = ed[cur][ei];
                    const nb = @as(BlockMask, 1) << @intCast(nxt);
                    if ((vis.* & nb) == 0) {
                        vis.* |= nb;
                        s_m[sp] = nxt;
                        s_i[sp] = 0;
                        sp += 1;
                    }
                } else {
                    po[npo.*] = cur;
                    npo.* += 1;
                    sp -= 1;
                }
            }
        }
    };
    // Check whether this cluster is a cyclic SCC (no zero-indegree root).
    // If cyclic, evaluate every candidate loop header `root` in 0..k and pick the
    // natural loop header that yields a single back-edge target (`pos == 0` only),
    // breaking ties by `root == 0` (avoids peel on cur_cluster == 0!) then lowest PC!
    var has_zero_in = false;
    for (0..k) |li| {
        if (in_deg[li] == 0) {
            has_zero_in = true;
            break;
        }
    }
    var reordered: [max_blocks]usize = undefined;
    if (!has_zero_in) {
        var best_pos0_only = false;
        var best_n_back: u32 = 0xffff;
        var best_is_root0 = false;
        var best_pc: u64 = std.math.maxInt(u64);
        var best_order: [max_blocks]usize = undefined;

        for (0..k) |root| {
            visited = 0;
            n_post = 0;
            dfs.run(root, &visited, &edges, &n_ed, &post, &n_post, &sm, &si);
            for (0..k) |li| dfs.run(li, &visited, &edges, &n_ed, &post, &n_post, &sm, &si);

            var cpos: [max_blocks]u8 = @splat(0);
            for (0..k) |i| cpos[post[k - 1 - i]] = @intCast(i);

            var back_mask: BlockMask = 0;
            for (0..k) |u| {
                const gbi = cl_blocks[u];
                const blk = &all_blocks[gbi];
                if (blk.taken_bb >= 0) {
                    const tg: usize = @intCast(blk.taken_bb);
                    if (cl_info.cl_of[tg] == cur_cluster) {
                        const v = loc_of[tg];
                        if (cpos[v] <= cpos[u]) back_mask |= @as(BlockMask, 1) << @intCast(cpos[v]);
                    }
                }
                if (blk.fall_bb >= 0) {
                    const fg: usize = @intCast(blk.fall_bb);
                    if (cl_info.cl_of[fg] == cur_cluster) {
                        const v = loc_of[fg];
                        if (cpos[v] <= cpos[u]) back_mask |= @as(BlockMask, 1) << @intCast(cpos[v]);
                    }
                }
            }
            const pos0_only = (back_mask == 1);
            const n_back: u32 = @popCount(back_mask);
            const is_root0 = (cur_cluster == 0 and root == 0);
            const root_pc = all_blocks[cl_blocks[root]].pc;

            var better = false;
            if (pos0_only != best_pos0_only) {
                better = pos0_only;
            } else if (n_back != best_n_back) {
                better = n_back < best_n_back;
            } else if (pos0_only and is_root0 != best_is_root0) {
                better = is_root0;
            } else if (root_pc < best_pc) {
                better = true;
            }
            if (better) {
                best_pos0_only = pos0_only;
                best_n_back = n_back;
                best_is_root0 = is_root0;
                best_pc = root_pc;
                for (0..k) |i| best_order[i] = cl_blocks[post[k - 1 - i]];
            }
        }
        for (0..k) |i| cl_blocks[i] = best_order[i];
        return;
    }

    // Acyclic / rooted cluster: prioritize entry block (li == 0) if in_deg == 0, then other roots, then all.
    if (in_deg[0] == 0) dfs.run(0, &visited, &edges, &n_ed, &post, &n_post, &sm, &si);
    for (1..k) |li| {
        if (in_deg[li] == 0) dfs.run(li, &visited, &edges, &n_ed, &post, &n_post, &sm, &si);
    }
    dfs.run(0, &visited, &edges, &n_ed, &post, &n_post, &sm, &si);
    for (1..k) |li| dfs.run(li, &visited, &edges, &n_ed, &post, &n_post, &sm, &si);

    for (0..k) |i| reordered[i] = cl_blocks[post[k - 1 - i]];
    for (0..k) |i| cl_blocks[i] = reordered[i];
}

fn insnIsGuaranteedInlinePureAlu(insn: u32) bool {
    if (insn == 0xd503_201f) return true; // NOP
    if ((insn & 0x1f00_0000) == 0x1000_0000) return true; // ADR / ADRP
    if ((insn & 0x1f80_0000) == 0x1280_0000) { // MOVZ / MOVN / MOVK
        const opc = (insn >> 29) & 3;
        const sf = (insn >> 31) & 1;
        const hw = (insn >> 21) & 3;
        return opc != 1 and (sf == 1 or hw < 2);
    }
    if ((insn & 0x3f80_0000) == 0x1100_0000) return ((insn >> 22) & 3) <= 1; // ADD/SUB imm (S=0)
    if ((insn & 0x3f20_0000) == 0x0b00_0000) { // ADD/SUB shifted reg (S=0)
        return ((insn >> 22) & 3) < 3 and ((insn & 0x8000_0000) != 0 or ((insn >> 10) & 0x3f) < 32);
    }
    if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) != 3) { // logical shifted reg (S=0)
        return (insn & 0x8000_0000) != 0 or ((insn >> 10) & 0x3f) < 32;
    }
    if ((insn & 0x1f80_0000) == 0x1300_0000) { // SBFM / BFM / UBFM
        const sf = (insn >> 31) & 1;
        const n_bit = (insn >> 22) & 1;
        return sf == n_bit and ((insn >> 29) & 3) != 3 and (sf == 1 or (((insn >> 16) & 0x20) == 0 and ((insn >> 10) & 0x20) == 0));
    }
    return false;
}

fn insnGuaranteedInlineWritesFlags(insn: u32) bool {
    if ((insn & 0x3f80_0000) == 0x3100_0000) return ((insn >> 22) & 3) <= 1; // ADDS/SUBS imm
    if ((insn & 0x3f20_0000) == 0x2b00_0000) { // ADDS/SUBS shifted reg
        return ((insn >> 22) & 3) < 3 and ((insn & 0x8000_0000) != 0 or ((insn >> 10) & 0x3f) < 32);
    }
    if ((insn & 0x7f00_0000) == 0x6a00_0000) { // ANDS/BICS shifted reg
        return (insn & 0x8000_0000) != 0 or ((insn >> 10) & 0x3f) < 32;
    }
    return false;
}

/// True iff block `blk` unconditionally overwrites all 4 NZCV flags before any
/// instruction in `blk` can read NZCV or exit/fault/fallback!
/// When `dom_rg_mask != 0`, dominated `rg_hoist` memory ops are guaranteed non-faulting!
fn blockHeadDeadNzcvWithRg(ctx: ?*const EmitCtx, blk: *const Block, entries: []const InsnEntry, dom_rg_mask: u8) bool {
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    for (entries[blk.insn_start .. blk.insn_start + body_len]) |e| {
        if (e.kind == .set_lr) continue;
        if (e.kind == .skip_if) return false;
        if (insnReadsFlags(e.word)) return false;
        if (insnGuaranteedInlineWritesFlags(e.word)) return true;
        if (insnIsGuaranteedInlinePureAlu(e.word)) continue;
        if (ctx) |c| {
            if (emit_mem.isInsnDominatedRgHoist(c, e.word, dom_rg_mask)) continue;
        }
        return false;
    }
    return false;
}

fn blockHeadDeadNzcv(blk: *const Block, entries: []const InsnEntry) bool {
    return blockHeadDeadNzcvWithRg(null, blk, entries, 0);
}

/// True iff `blk` has no `skip_if`, never reads flags before its first unconditional
/// flag writer, and unconditionally executes at least one inline flag writer!
fn blockAlwaysWritesFlagsWithoutRead(blk: *const Block, entries: []const InsnEntry) bool {
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    var saw_writer = false;
    for (entries[blk.insn_start .. blk.insn_start + body_len]) |e| {
        if (e.kind == .skip_if) return false;
        if (e.kind == .set_lr) continue;
        if (!saw_writer and insnReadsFlags(e.word)) return false;
        if (insnGuaranteedInlineWritesFlags(e.word)) saw_writer = true;
    }
    return saw_writer;
}

const ClusterLayout = struct {
    natural: bool = false,
    peel_pos: u8 = 0,
};

const InnerLoopInfo = struct {
    end_of: [max_blocks]u8 = @splat(0xff),
    is_body: [max_blocks]bool = @splat(false),
};

const ClusterFlagInfo = struct {
    head_dead: [max_blocks]bool = @splat(false),
    /// The position that heads the inner loop which the block is in, or 0xff.
    in_inner: [max_blocks]u8 = @splat(0xff),
    single_pred_fwd: [max_blocks]bool = @splat(false),
    fwd_valid: [max_blocks]u32 = @splat(0),
    fwd_dirty: [max_blocks]u32 = @splat(0),
    fwd_v: [max_blocks]VState = @splat(.{}),
    fwd_flags: [max_blocks]EmitCtx.FlagSnapshot = @splat(.{ .state = .materialized, .imm = null, .def_state = .materialized, .def_imm = null }),
};

const EntryKills = struct {
    x: u32 = 0,
    nzcv: bool = false,
};

fn computeEntryKills(blk: *const Block, entries: []const InsnEntry) EntryKills {
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    var read_x: u32 = 0;
    var kill_x: u32 = 0;
    for (entries[blk.insn_start .. blk.insn_start + body_len]) |e| {
        if (e.kind == .set_lr) {
            kill_x |= (@as(u32, 1) << 30) & ~read_x;
            continue;
        }
        if (e.kind == .skip_if) break;
        const insn = e.word;
        if (insn == 0xd503_201f) continue; // NOP
        const r0: u5 = @truncate(insn & 0x1f);
        const r5: u5 = @truncate((insn >> 5) & 0x1f);
        const r16: u5 = @truncate((insn >> 16) & 0x1f);
        // ADR / ADRP
        if ((insn & 0x1f00_0000) == 0x1000_0000) {
            if (r0 != 31) kill_x |= (@as(u32, 1) << r0) & ~read_x;
            continue;
        }
        // MOVZ / MOVN (not MOVK which reads r0!)
        if ((insn & 0x1f80_0000) == 0x1280_0000) {
            const opc = (insn >> 29) & 3;
            const sf = (insn >> 31) & 1;
            const hw = (insn >> 21) & 3;
            if ((opc == 0 or opc == 2) and (sf == 1 or hw < 2)) {
                if (r0 != 31) kill_x |= (@as(u32, 1) << r0) & ~read_x;
                continue;
            }
            break;
        }
        // ADD / SUB imm (with or without S)
        if ((insn & 0x1f80_0000) == 0x1100_0000 and ((insn >> 22) & 3) <= 1) {
            const sets_flags = (insn & 0x2000_0000) != 0;
            read_x |= @as(u32, 1) << r5;
            if (r0 != 31 or !sets_flags) kill_x |= (@as(u32, 1) << r0) & ~read_x;
            continue;
        }
        // ADD / SUB shifted reg (with or without S)
        if ((insn & 0x1f20_0000) == 0x0b00_0000 and ((insn >> 22) & 3) < 3 and ((insn & 0x8000_0000) != 0 or ((insn >> 10) & 0x3f) < 32)) {
            if (r5 != 31) read_x |= @as(u32, 1) << r5;
            if (r16 != 31) read_x |= @as(u32, 1) << r16;
            if (r0 != 31) kill_x |= (@as(u32, 1) << r0) & ~read_x;
            continue;
        }
        // Logical shifted reg (AND/ORR/EOR/BIC/ORN/EON/ANDS/BICS)
        if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn & 0x8000_0000) != 0 or ((insn >> 10) & 0x3f) < 32)) {
            if (r5 != 31) read_x |= @as(u32, 1) << r5;
            if (r16 != 31) read_x |= @as(u32, 1) << r16;
            if (r0 != 31) kill_x |= (@as(u32, 1) << r0) & ~read_x;
            continue;
        }
        break;
    }
    return .{
        .x = kill_x,
        .nzcv = blockHeadDeadNzcv(blk, entries),
    };
}

/// V8 optimizes a function once its first-tier code has used up a budget, which each
/// jump back costs as many units as it spans bytes of machine code. This loop spans a
/// good kilobyte that never runs, so a few thousand turns in the warm-up call, some
/// microseconds, do what otherwise takes thousands of visits in slow code.
/// `p_mem` has the number of turns there; `p_cpu` is 0 in that call alone.
fn emitTierUp(b: *W.Buf) void {
    b.localGet(EmitCtx.p_cpu);
    b.i32Eqz();
    b.localGet(EmitCtx.p_mem);
    b.i32Const(0);
    b.i32Ne();
    b.i32And();
    b.if_(.void);
    b.loop(.void);
    b.block(.void);
    b.localGet(EmitCtx.p_mem);
    b.brIf(0);
    // Pure and unused: the optimized code has none of it.
    for (0..24) |_| {
        b.localGet(EmitCtx.l_npc);
        b.simdOp(18); // i64x2.splat
        b.localGet(EmitCtx.l_npc);
        b.simdOp(18);
        b.simdOp(213); // i64x2.mul
        b.drop();
    }
    b.end();
    b.localGet(EmitCtx.p_mem);
    b.i32Const(1);
    b.i32Sub();
    b.localTee(EmitCtx.p_mem);
    b.brIf(0);
    b.end();
    b.end();
}

fn emitClusterFunc(
    ctx: *EmitCtx,
    cur_cluster: usize,
    cl_blocks: []const usize,
    all_blocks: []const Block,
    entries: []const InsnEntry,
    cl_info: *const ClusterInfo,
    layout: ClusterLayout,
    inner_info: *const InnerLoopInfo,
    global_single_pred_fwd: *const [max_blocks]bool,
    loop_single_pred_fwd: *const [max_blocks]bool,
    ind_info: *const IndirectInfo,
) void {
    const k = cl_blocks.len;
    const b0_idx = cl_blocks[0];
    const b0 = &all_blocks[b0_idx];
    const is_self_loop = (k == 1) and
        (b0.term == .branch_cond or b0.term == .cbz or b0.term == .cbnz or b0.term == .tbz or b0.term == .tbnz or b0.term == .branch_uncond) and
        (b0.taken_bb == @as(i16, @intCast(b0_idx)));
    // A region that is one loop keeps its registers in locals throughout.
    ctx.mem_home = ctx.want_home and !is_self_loop and !layout.natural;
    const counts = scanUsageCluster(ctx, entries, all_blocks, cl_blocks);

    const body_pos = ctx.buf.beginFuncBodyWithExtra(
        EmitCtx.n_fixed_i32,
        EmitCtx.n_fixed_i64 + counts.n_dyn_i64,
        counts.n_f32,
        counts.n_f64,
        counts.n_v128,
        counts.n_extra_i32,
        counts.n_extra_i64,
    );
    const b = &ctx.buf;

    // Prologue: return at once when there is no budget. The host's warm-up call,
    // f(0, turns, 0, 0), comes this way too.
    // For multi-function cluster modules, func 0 warms up funcs 1..nc-1 inside the
    // SMP compile window when p_cpu == 0 so V8 initializes every cluster eagerly!
    b.localGet(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32LeS();
    b.ifCold(.void);
    if (cur_cluster == 0 and cl_info.nc > 1) {
        b.localGet(EmitCtx.p_cpu);
        b.i32Eqz();
        b.if_(.void);
        for (1..cl_info.nc) |ci| {
            b.i32Const(0);
            b.localGet(EmitCtx.p_mem);
            b.i32Const(0);
            b.i32Const(0);
            b.call(@intCast(ci));
            b.drop();
        }
        b.end();
    }
    if (ctx.want_tier_up) emitTierUp(b);
    b.i32Const(0);
    b.return_();
    b.end();

    // Unpack entry dispatch_id / pos from bits 30..24 of p_budget (skipped for single-entry natural loops)!
    const need_bb = (cur_cluster == 0 and cl_info.multi) or (k >= 2 and (!layout.natural or layout.peel_pos > 0));
    if (need_bb) {
        b.localGet(EmitCtx.p_budget);
        b.i32Const(24);
        b.i32ShrU();
        b.localSet(EmitCtx.l_bb);
        b.localGet(EmitCtx.p_budget);
        b.u32Const(0x00ff_ffff);
        b.i32And();
        b.localSet(EmitCtx.p_budget);
    }
    if (ctx.track_webkit_omg) {
        b.localGet(EmitCtx.p_budget);
        b.localSet(EmitCtx.l_entry_budget);
    }

    // For multi-cluster modules, func 0 dispatches non-cluster-0 entry IDs
    // (`l_bb >= cl_size[0]`) straight to their owning cluster via direct
    // `return_call` BEFORE reloading any cluster-0 registers!
    if (cur_cluster == 0 and cl_info.multi) {
        const rem_blocks = all_blocks.len - k;
        if (rem_blocks > 0) {
            b.localGet(EmitCtx.l_bb);
            b.u32Const(@intCast(k));
            b.i32GeU();
            b.if_(.void);
            for (0..rem_blocks) |_| b.block(.void);
            var d_targets: [max_blocks]u32 = undefined;
            for (0..rem_blocks) |i| d_targets[i] = @intCast(i);
            b.localGet(EmitCtx.l_bb);
            b.u32Const(@intCast(k));
            b.i32Sub();
            b.brTable(d_targets[0..rem_blocks], 0);
            for (1..cl_info.nc) |tc| {
                const tsz: usize = cl_info.cl_size[tc];
                for (0..tsz) |tpos| {
                    b.end();
                    b.localGet(EmitCtx.p_cpu);
                    b.localGet(EmitCtx.p_mem);
                    b.localGet(EmitCtx.p_jit);
                    b.localGet(EmitCtx.p_budget);
                    if (tsz >= 2 and tpos != 0) {
                        b.u32Const(@as(u32, @intCast(tpos)) << 24);
                        b.i32Or();
                    }
                    b.returnCall(@intCast(tc));
                }
            }
            b.end();
        }
    }

    // Compute entry-kill elision whenever this cluster can ONLY be entered at `pos == 0`!
    var only_pos0_entry = true;
    if (layout.natural) {
        only_pos0_entry = (layout.peel_pos == 0);
    } else if (k >= 2) {
        for (1..k) |pos| {
            const gbi = cl_blocks[pos];
            if (!global_single_pred_fwd[gbi]) {
                only_pos0_entry = false;
                break;
            }
        }
    }
    const kills: EntryKills = if (only_pos0_entry) computeEntryKills(&all_blocks[cl_blocks[0]], entries) else .{};

    // Load touched guest state for THIS cluster into minimal Wasm locals.
    ctx.body_nest = b.nest;
    ctx.emitReloadAll(kills.x, kills.nzcv);

    // Outermost shared `$exit` block: every fault, SMP sync, and external exit
    // branches here via `ctx.emitBrExit()` -> ONE spill epilogue!
    b.block(.void);
    ctx.exit_base = b.nest;
    ctx.fast_chain = ctx.mem_home and ctx.has_tail_call;
    if (ctx.fast_chain) {
        b.block(.void);
        ctx.tlb_miss_base = b.nest;
        b.block(.void);
        ctx.chain_base = b.nest;
        b.block(.void);
        ctx.chain_ind_base = b.nest;
    }

    if (is_self_loop) {
        // ---- SHAPE B: Ultra-fast Single-Block Self-Loop with Base Hoisting! ---
        const blk_entries = entries[b0.insn_start .. b0.insn_start + b0.insn_len];
        emitMemCopySelfLoopFastPath(ctx, b0, blk_entries, cl_info, cur_cluster);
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
                const tlb_off: u32 = if (h.is_write) @offsetOf(rt.WasmJit, "tlb_w") else @offsetOf(rt.WasmJit, "tlb_r");
                b.localGet(EmitCtx.l_va);
                b.i32WrapI64();
                b.localGet(EmitCtx.l_tlbe);
                b.i32Load(2, tlb_off + 8);
                b.i32Add();
                b.localSet(EmitCtx.l_hoist_ptr0 + h.slot);
                b.end();
            }
            b.localGet(EmitCtx.l_t32_2);
            const flags = ctx.saveFlags();
            b.if_(.void);
            ctx.hoists_active = true;
            emitSelfLoopBody(ctx, b0, entries, cl_info, cur_cluster);
            ctx.hoists_active = false;
            b.else_();
            ctx.restoreFlags(flags);
            emitSelfLoopBody(ctx, b0, entries, cl_info, cur_cluster);
            b.end();
        } else {
            emitSelfLoopBody(ctx, b0, entries, cl_info, cur_cluster);
        }
    } else if (k == 1) {
        // ---- SHAPE A: Straight-line single basic block! ----------------------
        ctx.body_nest = b.nest;
        emitBlockBody(ctx, b0, entries);
        b.localGet(EmitCtx.p_budget);
        b.i32Const(@intCast(b0.exec_len));
        b.i32Sub();
        b.localSet(EmitCtx.p_budget);
        emitBlockTerminatorSingle(ctx, b0, entries, cl_info, cur_cluster);
    } else if (layout.natural) {
        // ---- SHAPE C-NATURAL: Reducible Single-Header Loop (ZERO `br_table`!) --
        emitClusterNatural(ctx, cur_cluster, cl_blocks, all_blocks, entries, cl_info, layout, global_single_pred_fwd, loop_single_pred_fwd, ind_info);
    } else {
        // ---- SHAPE C: Compact RPO SCC loop (`loop $dispatch` + direct forward `br`)
        var cfl: ClusterFlagInfo = .{};
        var is_cyclic = false;
        for (0..k) |pos| {
            const gbi = cl_blocks[pos];
            const blk = &all_blocks[gbi];
            cfl.head_dead[pos] = blockHeadDeadNzcv(blk, entries);
            cfl.single_pred_fwd[pos] = global_single_pred_fwd[gbi];
            if (inner_info.end_of[pos] != 0xff) {
                @memset(cfl.in_inner[pos .. @as(usize, inner_info.end_of[pos]) + 1], @intCast(pos));
            }
            if (blk.taken_bb >= 0) {
                const tg: usize = @intCast(blk.taken_bb);
                if (cl_info.cl_of[tg] == cur_cluster and cl_info.pos_of[tg] <= pos) is_cyclic = true;
            }
            if (blk.fall_bb >= 0) {
                const fg: usize = @intCast(blk.fall_bb);
                if (cl_info.cl_of[fg] == cur_cluster and cl_info.pos_of[fg] <= pos) is_cyclic = true;
            }
            if (blk.term == .branch_reg and (ind_info.has_br or ind_info.has_ret_target or ind_info.has_blr_target)) {
                is_cyclic = true;
            }
        }

        // Region-wide loop-invariant SoftTLB hoisting for cyclic Shape C loops!
        if (is_cyclic and ctx.allow_coalesce) {
            ctx.rg_hoist_count = emit_mem.findClusterRgHoists(ctx, cl_blocks, all_blocks, entries);
            if (ctx.rg_hoist_count > 0) {
                b.i32Const(0);
                b.localSet(EmitCtx.l_hoist_mask);
            }
        }

        b.loop(.void);
        const dispatch_nest = b.nest;

        var bb_nest: [max_blocks]u32 = @splat(0);
        var oi: usize = k;
        while (oi > 0) {
            oi -= 1;
            if (!inner_info.is_body[oi]) {
                b.block(.void);
                bb_nest[oi] = b.nest;
            }
        }

        var targets: [max_blocks]u32 = @splat(0);
        for (0..k) |i| {
            // A block with one way in never is the target: saying so keeps the engine from
            // merging that way's values with the dispatch's.
            if (!inner_info.is_body[i] and !(ctx.mem_home and cfl.single_pred_fwd[i] and i != 0)) {
                targets[i] = b.nest - bb_nest[i];
            } else if (ctx.mem_home) {
                targets[i] = b.nest - bb_nest[0];
            }
        }
        b.localGet(EmitCtx.l_bb);
        b.brTable(targets[0..k], 0);

        var cur_inner_nest: u32 = 0;
        var cur_inner_h: usize = 0;
        var cur_inner_e: usize = 0;
        for (0..k) |pos| {
            if (!inner_info.is_body[pos]) {
                b.end(); // close outer `$b_pos` -> land here for outer block `pos`!
            }
            if (inner_info.end_of[pos] != 0xff) {
                if (ctx.mem_home) {
                    // The loop's registers stay in locals until a way out of it.
                    const lu = scanUsage(ctx.has_simd, entries, all_blocks, cl_blocks[pos .. @as(usize, inner_info.end_of[pos]) + 1]);
                    ctx.emitLoadX(lu.x);
                    ctx.loop_valid = lu.x;
                    ctx.loop_dirty = lu.x_write;
                    if (ctx.v_in_cpu) {
                        ctx.resetV();
                        ctx.emitLoadV(lu.v);
                        ctx.loop_v = lu.v;
                        ctx.loop_v_dirty = lu.v_write;
                    }
                }
                b.loop(.void);
                cur_inner_nest = b.nest;
                cur_inner_h = pos;
                cur_inner_e = inner_info.end_of[pos];
                var pi: usize = cur_inner_e;
                while (pi > pos) : (pi -= 1) {
                    b.block(.void);
                    bb_nest[pi] = b.nest;
                }
            } else if (inner_info.is_body[pos]) {
                b.end(); // close inner `$in_pos` -> land here for inner loop body block `pos`!
            }
            const gbi = cl_blocks[pos];
            const blk = &all_blocks[gbi];

            ctx.body_nest = b.nest;
            if (cfl.single_pred_fwd[pos]) {
                ctx.restoreFlags(cfl.fwd_flags[pos]);
                ctx.x_valid = cfl.fwd_valid[pos];
                ctx.x_dirty = cfl.fwd_dirty[pos];
                if (ctx.v_in_cpu) ctx.vs = cfl.fwd_v[pos];
            } else {
                ctx.flag_state = if (ctx.mem_home) .parked else .materialized;
                ctx.flag_imm = null;
                ctx.deferred_loop_state = .materialized;
                ctx.deferred_loop_imm = null;
                const heads_loop = cur_inner_nest != 0 and pos == cur_inner_h;
                ctx.x_valid = if (heads_loop) ctx.loop_valid else 0;
                ctx.x_dirty = if (heads_loop) ctx.loop_dirty else 0;
                ctx.resetV();
                if (ctx.v_in_cpu and heads_loop) ctx.vs = .{ .vec = ctx.loop_v, .dirty = ctx.loop_v_dirty };
            }
            // The fast paths for loops have loops of their own, with ways out before their
            // writes: each register that the block names is in its local and to be stored.
            const before = ctx.homeState();
            if (ctx.mem_home) {
                const bu = scanUsage(ctx.has_simd, entries, all_blocks, cl_blocks[pos..][0..1]);
                ctx.emitLoadX(bu.x & ~ctx.x_valid);
                ctx.x_valid |= bu.x;
                ctx.x_dirty = ctx.x_valid;
                if (ctx.v_in_cpu) {
                    ctx.settleV();
                    ctx.emitLoadV(bu.v);
                    ctx.vs = .{ .vec = ctx.vs.vec | bu.v, .dirty = ctx.vs.vec | bu.v };
                }
                ctx.materializeFlags();
            }
            const prepared_len = b.len;
            emitByteLoopFastPath(ctx, blk, all_blocks, entries, cl_info, cur_cluster);
            const had_bulk_c = blk.taken_bb == @as(i16, @intCast(gbi)) and ctx.flag_state == .materialized and
                emitBulkMemSelfLoopFastPath(ctx, blk, entries[blk.insn_start .. blk.insn_start + blk.insn_len], false);
            if (ctx.mem_home and b.len == prepared_len) ctx.restoreHomeState(before);
            const saved_ism_c = ctx.inline_slow_mem;
            const saved_coal_c = ctx.allow_coalesce;
            if (had_bulk_c) {
                ctx.inline_slow_mem = true;
                ctx.allow_coalesce = false;
            }
            emitBlockBody(ctx, blk, entries);
            ctx.inline_slow_mem = saved_ism_c;
            ctx.allow_coalesce = saved_coal_c;

            b.localGet(EmitCtx.p_budget);
            b.i32Const(@intCast(blk.exec_len));
            b.i32Sub();
            b.localSet(EmitCtx.p_budget);

            emitBlockTerminatorMulti(ctx, blk, pos, cl_blocks, all_blocks, entries, cl_info, cur_cluster, dispatch_nest, &bb_nest, &cfl, ind_info, false, cur_inner_h, cur_inner_nest);

            if (cur_inner_nest != 0 and pos == cur_inner_e) {
                b.end(); // close inner `loop $L_H`!
                cur_inner_nest = 0;
                ctx.loop_valid = 0;
                ctx.loop_dirty = 0;
                ctx.loop_v = 0;
                ctx.loop_v_dirty = 0;
            }
        }

        b.end(); // $dispatch
    }

    // Shared epilogue + inter-module `return_call_indirect` Xfer chain!
    ctx.flag_state = if (ctx.mem_home) .parked else .materialized;
    ctx.x_valid = 0;
    ctx.x_dirty = 0;
    ctx.resetV();
    ctx.flag_imm = null;
    ctx.deferred_loop_state = .materialized;
    ctx.deferred_loop_imm = null;
    if (ctx.fast_chain) emitChainEnds(ctx);
    b.end(); // $exit
    emitEpilogue(ctx);
    ctx.buf.endFuncBody(body_pos);
}

fn insnUnconditionallyWritesFlags(insn: u32) bool {
    if (insnGuaranteedInlineWritesFlags(insn)) return true;
    if ((insn & 0x1f20_0000) == 0x0b20_0000 and (insn & 0x2000_0000) != 0) { // ADDS/SUBS ext reg
        return ((insn >> 22) & 3) == 0 and ((insn >> 10) & 7) <= 4;
    }
    if ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) == 3) { // ANDS imm
        const is64 = (insn & 0x8000_0000) != 0;
        const n: u1 = @truncate((insn >> 22) & 1);
        const immr: u6 = @truncate((insn >> 16) & 0x3f);
        const imms: u6 = @truncate((insn >> 10) & 0x3f);
        return emit_alu.decodeBitmaskImm(is64, n, immr, imms) != null;
    }
    return false;
}

fn insnReadsFlags(insn: u32) bool {
    return (insn & 0x1fe0_fc00) == 0x1a00_0000 or // ADC/SBC
        (insn & 0x1fe0_0410) == 0x1a40_0000 or // CCMP/CCMN
        (insn & 0x1fe0_0800) == 0x1a80_0000 or // CSEL/CSINC/CSINV/CSNEG
        (insn & 0xffe0_7c10) == 0xba00_0400 or // RMIF
        (insn & 0xffff_f01f) == 0xd500_401f or // CFINV/XAFLAG/AXFLAG
        (insn & 0xffff_ffe0) == 0xd53b_4200 or // MRS NZCV
        (insn & 0x5f20_0c00) == 0x1e20_0400 or // FCCMP/FCCMPE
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
fn predictBlockEndFlags(body: []const InsnEntry) DeferredLoopPlan {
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

fn predictDeferredLoopFlags(body: []const InsnEntry, hoists_active: bool) DeferredLoopPlan {
    if (bodyReadsFlagsBeforeWrite(body)) return .{};
    if (!bodyMayNeedFlagsOrExit(body, hoists_active)) return .{};
    return predictBlockEndFlags(body);
}

/// Emit a reducible single-header cyclic cluster (`Shape C-Natural`) with ZERO
/// `br_table` inside `loop $L`, optional straight-line peel for mid-loop entry,
/// B0-dominated `rg_hoist` propagation, deferred loop flags, and single-latch `br_if $L`!
fn emitClusterNatural(
    ctx: *EmitCtx,
    cur_cluster: usize,
    cl_blocks: []const usize,
    all_blocks: []const Block,
    entries: []const InsnEntry,
    cl_info: *const ClusterInfo,
    layout: ClusterLayout,
    global_single_pred_fwd: *const [max_blocks]bool,
    loop_single_pred_fwd: *const [max_blocks]bool,
    ind_info: *const IndirectInfo,
) void {
    const b = &ctx.buf;
    const k = cl_blocks.len;

    if (ctx.allow_coalesce) {
        ctx.rg_hoist_count = emit_mem.findClusterRgHoists(ctx, cl_blocks, all_blocks, entries);
        if (ctx.rg_hoist_count > 0) {
            b.i32Const(0);
            b.localSet(EmitCtx.l_hoist_mask);
        }
    }

    // Optional straight-line peel when a mid-loop entry (`peel_pos > 0`) is reached!
    // Runs `peel_pos .. k-1` once until hitting a back-edge to `pos == 0`, then falls
    // straight into `loop $L` with ZERO `br_table`!
    if (layout.peel_pos > 0) {
        const p0: usize = layout.peel_pos;
        var peel_cfl: ClusterFlagInfo = .{};
        for (0..k) |pos| {
            const gbi = cl_blocks[pos];
            peel_cfl.head_dead[pos] = blockHeadDeadNzcv(&all_blocks[gbi], entries);
            peel_cfl.single_pred_fwd[pos] = (pos > p0) and global_single_pred_fwd[gbi];
        }

        b.localGet(EmitCtx.l_bb);
        b.if_(.void);
        b.block(.void);
        const peel_done_nest = b.nest;

        var peel_nest: [max_blocks]u32 = @splat(0);
        var pi: usize = k;
        while (pi > p0 + 1) {
            pi -= 1;
            b.block(.void);
            peel_nest[pi] = b.nest;
        }

        for (p0..k) |pos| {
            if (pos > p0) b.end(); // close $p_pos
            const gbi = cl_blocks[pos];
            const blk = &all_blocks[gbi];
            if (peel_cfl.single_pred_fwd[pos]) {
                ctx.restoreFlags(peel_cfl.fwd_flags[pos]);
            } else {
                ctx.flag_state = .materialized;
                ctx.flag_imm = null;
                ctx.deferred_loop_state = .materialized;
                ctx.deferred_loop_imm = null;
            }
            emitBlockBody(ctx, blk, entries);

            b.localGet(EmitCtx.p_budget);
            b.i32Const(@intCast(blk.exec_len));
            b.i32Sub();
            b.localSet(EmitCtx.p_budget);

            // Note: `peel_done_nest` is the target for back-edge `pos == 0` -> breaks out into `loop $L`!
            emitBlockTerminatorMulti(ctx, blk, pos, cl_blocks, all_blocks, entries, cl_info, cur_cluster, peel_done_nest, &peel_nest, &peel_cfl, ind_info, true, 0, 0);
        }

        b.end(); // $peel_done
        b.end(); // if l_bb != 0
    }

    // Check if deferred loop flags apply across the single back-edge `pos == k - 1 -> pos == 0`:
    // requires: (a) ONLY `pos == k - 1` has a back-edge, (b) B0 isn't already head_dead,
    // (c) B0 unconditionally overwrites flags without reading them first, and
    // (d) `last_blk` ends in a predictable lazy FlagState!
    var back_edge_count: usize = 0;
    var last_has_taken_back = false;
    var last_has_fall_back = false;
    for (0..k) |pos| {
        const blk = &all_blocks[cl_blocks[pos]];
        if (blk.taken_bb >= 0) {
            const tg: usize = @intCast(blk.taken_bb);
            if (cl_info.cl_of[tg] == cur_cluster and cl_info.pos_of[tg] == 0) {
                back_edge_count += 1;
                if (pos == k - 1) last_has_taken_back = true;
            }
        }
        if (blk.fall_bb >= 0) {
            const fg: usize = @intCast(blk.fall_bb);
            if (cl_info.cl_of[fg] == cur_cluster and cl_info.pos_of[fg] == 0) {
                back_edge_count += 1;
                if (pos == k - 1) last_has_fall_back = true;
            }
        }
    }

    const b0 = &all_blocks[cl_blocks[0]];
    const last_blk = &all_blocks[cl_blocks[k - 1]];
    var defer_plan: DeferredLoopPlan = .{};
    if (back_edge_count == 1 and (last_has_taken_back or last_has_fall_back) and
        !blockHeadDeadNzcv(b0, entries) and blockAlwaysWritesFlagsWithoutRead(b0, entries))
    {
        const last_body_len: usize = switch (last_blk.term) {
            .fallthrough => last_blk.insn_len,
            else => last_blk.insn_len - 1,
        };
        defer_plan = predictBlockEndFlags(entries[last_blk.insn_start .. last_blk.insn_start + last_body_len]);
    }

    var cfl: ClusterFlagInfo = .{};
    for (0..k) |pos| {
        const gbi = cl_blocks[pos];
        cfl.head_dead[pos] = blockHeadDeadNzcv(&all_blocks[gbi], entries);
        cfl.single_pred_fwd[pos] = (pos > 0) and loop_single_pred_fwd[gbi];
    }

    if (defer_plan.use_deferred) {
        b.i32Const(0);
        b.localSet(EmitCtx.l_fl_pending);
    }

    // Check 2-block natural byte-copy loop where B0 falls straight through into
    // a 1-instruction latch B1 (e.g. musl `memmove` backward loop `5e808..5e814`,
    // split only because preheader `5e804: b 5e814` enters at the latch!).
    if (k == 2 and b0.term == .fallthrough and last_blk.insn_len == 1 and last_has_taken_back and
        b0.insn_len >= 3 and b0.insn_len <= 4 and b0.fall_bb == @as(i16, @intCast(cl_blocks[1])))
    {
        var merged_entries: [5]InsnEntry = undefined;
        for (0..b0.insn_len) |mi| merged_entries[mi] = entries[b0.insn_start + mi];
        merged_entries[b0.insn_len] = entries[last_blk.insn_start];
        var merged_blk = last_blk.*;
        merged_blk.pc = b0.pc;
        merged_blk.insn_len = b0.insn_len + 1;
        emitMemCopySelfLoopFastPath(ctx, &merged_blk, merged_entries[0 .. b0.insn_len + 1], cl_info, cur_cluster);
    }

    // ---- NATURAL REDUCIBLE LOOP (`loop $L` — ZERO `br_table`!) ----
    b.loop(.void);
    const loop_nest = b.nest;

    var bb_nest: [max_blocks]u32 = @splat(0);
    var bi_open: usize = k;
    while (bi_open > 1) {
        bi_open -= 1;
        b.block(.void);
        bb_nest[bi_open] = b.nest;
    }

    var b0_dom_rg: u8 = 0;
    var closed_loop_in_latch = false;

    for (0..k) |pos| {
        if (pos > 0) b.end(); // close $b_pos
        const gbi = cl_blocks[pos];
        const blk = &all_blocks[gbi];

        if (pos == 0) {
            ctx.flag_state = .materialized;
            ctx.flag_imm = null;
            if (defer_plan.use_deferred) {
                ctx.deferred_loop_state = defer_plan.state;
                ctx.deferred_loop_imm = defer_plan.imm;
            } else {
                ctx.deferred_loop_state = .materialized;
                ctx.deferred_loop_imm = null;
            }
            emitByteLoopFastPath(ctx, blk, all_blocks, entries, cl_info, cur_cluster);
            const had_bulk_n0 = blk.taken_bb == @as(i16, @intCast(gbi)) and !defer_plan.use_deferred and
                emitBulkMemSelfLoopFastPath(ctx, blk, entries[blk.insn_start .. blk.insn_start + blk.insn_len], false);
            const saved_ism_n0 = ctx.inline_slow_mem;
            const saved_coal_n0 = ctx.allow_coalesce;
            if (had_bulk_n0) {
                ctx.inline_slow_mem = true;
                ctx.allow_coalesce = false;
            }
            b0_dom_rg = emitBlockBodyWithRg(ctx, blk, entries, 0);
            ctx.inline_slow_mem = saved_ism_n0;
            ctx.allow_coalesce = saved_coal_n0;
            ctx.deferred_loop_state = .materialized;
            ctx.deferred_loop_imm = null;
            // Recompute head_dead[1..k] knowing B0-dominated `rg_hoist` loads/stores never fault!
            if (b0_dom_rg != 0) {
                for (1..k) |p2| {
                    if (!cfl.head_dead[p2]) {
                        cfl.head_dead[p2] = blockHeadDeadNzcvWithRg(ctx, &all_blocks[cl_blocks[p2]], entries, b0_dom_rg);
                    }
                }
            }
        } else {
            if (cfl.single_pred_fwd[pos]) {
                ctx.restoreFlags(cfl.fwd_flags[pos]);
            } else {
                ctx.flag_state = .materialized;
                ctx.flag_imm = null;
                ctx.deferred_loop_state = .materialized;
                ctx.deferred_loop_imm = null;
            }
            emitByteLoopFastPath(ctx, blk, all_blocks, entries, cl_info, cur_cluster);
            const had_bulk_np = blk.taken_bb == @as(i16, @intCast(gbi)) and ctx.flag_state == .materialized and
                emitBulkMemSelfLoopFastPath(ctx, blk, entries[blk.insn_start .. blk.insn_start + blk.insn_len], false);
            const saved_ism_np = ctx.inline_slow_mem;
            const saved_coal_np = ctx.allow_coalesce;
            if (had_bulk_np) {
                ctx.inline_slow_mem = true;
                ctx.allow_coalesce = false;
            }
            _ = emitBlockBodyWithRg(ctx, blk, entries, b0_dom_rg);
            ctx.inline_slow_mem = saved_ism_np;
            ctx.allow_coalesce = saved_coal_np;
        }

        b.localGet(EmitCtx.p_budget);
        b.i32Const(@intCast(blk.exec_len));
        b.i32Sub();
        b.localSet(EmitCtx.p_budget);

        // Single-latch `br_if $L` fast paths at `pos == k - 1` (last block in loop)!
        if (pos == k - 1) {
            const use_defer = defer_plan.use_deferred and
                ctx.flag_state == defer_plan.state and
                ctx.flag_imm == defer_plan.imm;
            const is_cond_term = (blk.term == .branch_cond or blk.term == .cbz or blk.term == .cbnz or blk.term == .tbz or blk.term == .tbnz);
            const taken_is_hdr = blk.taken_bb >= 0 and cl_info.cl_of[@intCast(blk.taken_bb)] == cur_cluster and cl_info.pos_of[@intCast(blk.taken_bb)] == 0;
            const fall_is_hdr = blk.fall_bb >= 0 and cl_info.cl_of[@intCast(blk.fall_bb)] == cur_cluster and cl_info.pos_of[@intCast(blk.fall_bb)] == 0;
            const taken_is_out = blk.taken_bb < 0 or cl_info.cl_of[@intCast(blk.taken_bb)] != cur_cluster;
            const fall_is_out = blk.fall_bb < 0 or cl_info.cl_of[@intCast(blk.fall_bb)] != cur_cluster;

            if (is_cond_term and taken_is_hdr and fall_is_out and (use_defer or cfl.head_dead[0] or ctx.flag_state == .materialized)) {
                // Case L1: split latch — predicted-not-taken exit `if (!cond)` + pure `budget > 0; br_if $L`
                // (eliminates `cset`, `i32.and`, `l_t32_0`, and per-iteration `poll_flags` memory load!).
                const saved_fl = ctx.saveFlags();
                emitTermCondInverted(ctx, blk);
                b.if_(.void);
                _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, false);
                emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster);
                b.end();
                ctx.restoreFlags(saved_fl);
                if (use_defer) {
                    b.i32Const(1);
                    b.localSet(EmitCtx.l_fl_pending);
                }
                b.localGet(EmitCtx.p_budget);
                b.i32Const(0);
                b.i32GtS();
                b.brIfHot(b.nest - loop_nest);
                b.end(); // $L
                closed_loop_in_latch = true;

                // Cold budget/SMP safepoint exit outside `$L`
                _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, true);
                ctx.emitEnsureFlagsMaterializedCold();
                b.u64Const(blk.taken_pc);
                b.localSet(EmitCtx.l_npc);
                b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
                b.localSet(EmitCtx.l_exit_reason);
                ctx.emitBrExit();
                continue;
            } else if (is_cond_term and fall_is_hdr and taken_is_out) {
                // Case L2: e.g. `cbz x2, exit; fall -> loop_hdr` -> ONE `br_if $L` at loop bottom!
                const saved_fl = ctx.saveFlags();
                emitTermCond(ctx, blk);
                b.if_(.void);
                _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, true);
                emitSingleTargetEdge(ctx, blk.taken_bb, blk.taken_pc, cl_info, cur_cluster);
                b.end();
                ctx.restoreFlags(saved_fl);
                if (use_defer) {
                    b.i32Const(1);
                    b.localSet(EmitCtx.l_fl_pending);
                } else if (!cfl.head_dead[0]) {
                    _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, false);
                    ctx.materializeFlags();
                }
                b.localGet(EmitCtx.p_budget);
                b.i32Const(0);
                b.i32GtS();
                b.brIfHot(b.nest - loop_nest);
                b.end(); // $L
                closed_loop_in_latch = true;

                ctx.emitEnsureFlagsMaterializedCold();
                b.u64Const(blk.fall_pc);
                b.localSet(EmitCtx.l_npc);
                b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
                b.localSet(EmitCtx.l_exit_reason);
                ctx.emitBrExit();
                continue;
            } else if ((blk.term == .fallthrough and fall_is_hdr) or (blk.term == .branch_uncond and taken_is_hdr)) {
                // Case L3: Unconditional back-edge at bottom of `loop $L`!
                const loop_pc = if (blk.term == .fallthrough) blk.fall_pc else blk.taken_pc;
                if (use_defer) {
                    b.i32Const(1);
                    b.localSet(EmitCtx.l_fl_pending);
                } else if (!cfl.head_dead[0]) {
                    ctx.materializeFlags();
                }
                b.localGet(EmitCtx.p_budget);
                b.i32Const(0);
                b.i32GtS();
                b.brIfHot(b.nest - loop_nest);
                b.end(); // $L
                closed_loop_in_latch = true;

                ctx.emitEnsureFlagsMaterializedCold();
                b.u64Const(loop_pc);
                b.localSet(EmitCtx.l_npc);
                b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
                b.localSet(EmitCtx.l_exit_reason);
                ctx.emitBrExit();
                continue;
            }
        }

        emitBlockTerminatorMulti(ctx, blk, pos, cl_blocks, all_blocks, entries, cl_info, cur_cluster, loop_nest, &bb_nest, &cfl, ind_info, true, 0, 0);
    }

    if (!closed_loop_in_latch) {
        b.end(); // $L
    }
    ctx.deferred_loop_state = .materialized;
    ctx.deferred_loop_imm = null;
}

/// Hardware `memory.copy` fast path for musl-style byte-by-byte `memmove`/`memcpy`
/// self-loops (both backward `sub idx,#1; ldrb [src,idx]; strb [dst,idx]; cbnz idx`
/// and forward `ldrb [src,idx]; strb [dst,idx]; add idx,#1; cmp end,idx; b.ne`).
/// Copies up to 4 KiB per iteration via Wasm bulk-memory `memory.copy` while
/// preserving 100% bit-exact guest registers, NZCV flags, budget, overlap, and SMC.
fn emitMemCopySelfLoopFastPath(
    ctx: *EmitCtx,
    blk: *const Block,
    blk_entries: []const InsnEntry,
    cl_info: *const ClusterInfo,
    cur_cluster: usize,
) void {
    if (blk_entries.len < 4 or blk_entries.len > 5) return;
    const body = blk_entries[0 .. blk_entries.len - 1];
    for (body) |e| {
        if (e.kind != .normal) return;
    }

    const tlb_r_off: u32 = @offsetOf(rt.WasmJit, "tlb_r");
    const tlb_w_off: u32 = @offsetOf(rt.WasmJit, "tlb_w");
    const b = &ctx.buf;

    // Pattern 1: Backward byte copy (`sub xI, xI, #1; ldrb wT, [xS, xI]; strb wT, [xD, xI]; cbnz xI, self`)
    if (body.len == 3 and blk.term == .cbnz and blk.is64) {
        const w0 = body[0].word;
        const w1 = body[1].word;
        const w2 = body[2].word;
        if ((w0 & 0xffff_fc00) != 0xd100_0400) return; // SUB Xd, Xn, #1
        const r_idx: u5 = @truncate(w0 & 0x1f);
        const rn0: u5 = @truncate((w0 >> 5) & 0x1f);
        if (r_idx == 31 or r_idx != rn0 or blk.reg != r_idx) return;

        if ((w1 & 0xffe0_fc00) != 0x3860_6800) return; // LDRB Wt, [Xn, Xm]
        const r_tmp: u5 = @truncate(w1 & 0x1f);
        const r_src: u5 = @truncate((w1 >> 5) & 0x1f);
        const rm1: u5 = @truncate((w1 >> 16) & 0x1f);
        if (r_tmp == 31 or r_src == 31 or rm1 != r_idx) return;

        if ((w2 & 0xffe0_fc00) != 0x3820_6800) return; // STRB Wt, [Xn, Xm]
        const rt2: u5 = @truncate(w2 & 0x1f);
        const r_dst: u5 = @truncate((w2 >> 5) & 0x1f);
        const rm2: u5 = @truncate((w2 >> 16) & 0x1f);
        if (rt2 != r_tmp or r_dst == 31 or rm2 != r_idx) return;

        if (r_idx == r_src or r_idx == r_dst or r_idx == r_tmp or r_tmp == r_src or r_tmp == r_dst) return;

        b.block(.void);
        const fb_nest = b.nest;
        b.loop(.void);
        const fast_nest = b.nest;

        // Require x_idx >= 4 and budget >= 16 (and SMP poll_flags == 0)
        ctx.getX(r_idx);
        b.u64Const(4);
        b.i64LtU();
        b.localGet(EmitCtx.p_budget);
        b.i32Const(16);
        b.i32LtS();
        b.i32Or();
        b.brIfCold(b.nest - fb_nest);

        // l_t64_2 = x_idx - 1; l_t64_0 = src_hi = x_src + (x_idx - 1); l_t64_1 = dst_hi = x_dst + (x_idx - 1)
        ctx.getX(r_idx);
        b.u64Const(1);
        b.i64Sub();
        b.localSet(EmitCtx.l_t64_2);
        ctx.getX(r_src);
        b.localGet(EmitCtx.l_t64_2);
        b.i64Add();
        b.localSet(EmitCtx.l_t64_0);
        ctx.getX(r_dst);
        b.localGet(EmitCtx.l_t64_2);
        b.i64Add();
        b.localSet(EmitCtx.l_t64_1);

        // src_rem = (i32(src_hi) & 0xfff) + 1; dst_rem = (i32(dst_hi) & 0xfff) + 1
        b.localGet(EmitCtx.l_t64_0);
        b.i32WrapI64();
        b.i32Const(0xfff);
        b.i32And();
        b.i32Const(1);
        b.i32Add();
        b.localSet(EmitCtx.l_t32_0);

        b.localGet(EmitCtx.l_t64_1);
        b.i32WrapI64();
        b.i32Const(0xfff);
        b.i32And();
        b.i32Const(1);
        b.i32Add();
        b.localTee(EmitCtx.l_t32_1);
        b.localGet(EmitCtx.l_t32_0);
        b.i32LtU();
        b.if_(.void);
        b.localGet(EmitCtx.l_t32_1);
        b.localSet(EmitCtx.l_t32_0);
        b.end();

        // Clamp by bud_rem = p_budget >> 2
        b.localGet(EmitCtx.p_budget);
        b.i32Const(2);
        b.i32ShrU();
        b.localTee(EmitCtx.l_t32_1);
        b.localGet(EmitCtx.l_t32_0);
        b.i32LtU();
        b.if_(.void);
        b.localGet(EmitCtx.l_t32_1);
        b.localSet(EmitCtx.l_t32_0);
        b.end();

        // Clamp by x_idx (64-bit unsigned)
        ctx.getX(r_idx);
        b.localGet(EmitCtx.l_t32_0);
        b.i64ExtendI32U();
        b.i64LtU();
        b.if_(.void);
        ctx.getX(r_idx);
        b.i32WrapI64();
        b.localSet(EmitCtx.l_t32_0);
        b.end();

        // Require chunk >= 4
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(4);
        b.i32LtU();
        b.brIfCold(b.nest - fb_nest);

        // src_lo = src_hi - (chunk - 1) -> l_t64_2; dst_lo = dst_hi - (chunk - 1) -> l_t64_3
        b.localGet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(1);
        b.i32Sub();
        b.i64ExtendI32U();
        b.i64Sub();
        b.localSet(EmitCtx.l_t64_2);

        b.localGet(EmitCtx.l_t64_1);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(1);
        b.i32Sub();
        b.i64ExtendI32U();
        b.i64Sub();
        b.localSet(EmitCtx.l_t64_3);

        // Probe read SoftTLB for src_lo (same 4 KiB page as src_hi)
        b.localGet(EmitCtx.l_t64_2);
        b.localSet(EmitCtx.l_va);
        emit_mem.emitTlbProbe(ctx, false, 1);
        b.i32Eqz();
        b.brIfCold(b.nest - fb_nest);
        b.localGet(EmitCtx.l_va);
        b.i32WrapI64();
        b.localGet(EmitCtx.l_tlbe);
        b.i32Load(2, tlb_r_off + 8);
        b.i32Add();
        b.localSet(EmitCtx.l_hoist_ptr0); // h_src

        // Probe write SoftTLB for dst_lo (same 4 KiB page as dst_hi, excludes code pages)
        b.localGet(EmitCtx.l_t64_3);
        b.localSet(EmitCtx.l_va);
        emit_mem.emitTlbProbe(ctx, true, 1);
        b.i32Eqz();
        b.brIfCold(b.nest - fb_nest);
        b.localGet(EmitCtx.l_va);
        b.i32WrapI64();
        b.localGet(EmitCtx.l_tlbe);
        b.i32Load(2, tlb_w_off + 8);
        b.i32Add();
        b.localSet(EmitCtx.l_hoist_ptr0 + 1); // h_dst

        // Backward-copy physical overlap safety: safe iff (h_dst >= h_src) || (h_dst + chunk - 1 < h_src)
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.i32GeU();
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(1);
        b.i32Sub();
        b.i32Add();
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.i32LtU();
        b.i32Or();
        b.i32Eqz();
        b.brIfCold(b.nest - fb_nest);

        // Hardware bulk copy!
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.localGet(EmitCtx.l_t32_0);
        b.memoryCopy();

        // Exact architectural post-state: w_tmp = dst[0] (last byte written), x_idx -= chunk, budget -= chunk*4
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.i64Load8U(0);
        ctx.setX(r_tmp);

        ctx.getX(r_idx);
        b.localGet(EmitCtx.l_t32_0);
        b.i64ExtendI32U();
        b.i64Sub();
        ctx.setX(r_idx);

        b.localGet(EmitCtx.p_budget);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(2);
        b.i32Shl();
        b.i32Sub();
        b.localSet(EmitCtx.p_budget);

        // If x_idx == 0: loop finished -> exit directly to fallthrough!
        ctx.getX(r_idx);
        b.i64Eqz();
        b.if_(.void);
        emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster);
        b.end();

        // If budget <= 0: clean budget/smp exit at blk.pc
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32LeS();
        b.ifCold(.void);
        b.u64Const(blk.pc);
        b.localSet(EmitCtx.l_npc);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.localSet(EmitCtx.l_exit_reason);
        ctx.emitBrExit();
        b.end();

        b.br(b.nest - fast_nest);
        b.end(); // $fast
        b.end(); // $fallback
        return;
    }

    // Pattern 2: Forward byte copy (`ldrb wT, [xS, xI]; strb wT, [xD, xI]; add xI, xI, #1; cmp xE, xI; b.ne self`)
    if (body.len == 4 and blk.term == .branch_cond and blk.cond == 1) {
        const w0 = body[0].word;
        const w1 = body[1].word;
        const w2 = body[2].word;
        const w3 = body[3].word;
        if ((w0 & 0xffe0_fc00) != 0x3860_6800) return; // LDRB Wt, [Xn, Xm]
        const r_tmp: u5 = @truncate(w0 & 0x1f);
        const r_src: u5 = @truncate((w0 >> 5) & 0x1f);
        const r_idx: u5 = @truncate((w0 >> 16) & 0x1f);
        if (r_tmp == 31 or r_src == 31 or r_idx == 31) return;

        if ((w1 & 0xffe0_fc00) != 0x3820_6800) return; // STRB Wt, [Xn, Xm]
        const rt1: u5 = @truncate(w1 & 0x1f);
        const r_dst: u5 = @truncate((w1 >> 5) & 0x1f);
        const rm1: u5 = @truncate((w1 >> 16) & 0x1f);
        if (rt1 != r_tmp or r_dst == 31 or rm1 != r_idx) return;

        if ((w2 & 0xffff_fc00) != 0x9100_0400) return; // ADD Xd, Xn, #1
        const rd2: u5 = @truncate(w2 & 0x1f);
        const rn2: u5 = @truncate((w2 >> 5) & 0x1f);
        if (rd2 != r_idx or rn2 != r_idx) return;

        if ((w3 & 0xffe0_fc1f) != 0xeb00_001f) return; // CMP Xn, Xm (unshifted 64-bit)
        const rn3: u5 = @truncate((w3 >> 5) & 0x1f);
        const rm3: u5 = @truncate((w3 >> 16) & 0x1f);
        var r_end: u5 = 31;
        var end_is_lhs = true;
        if (rm3 == r_idx and rn3 != 31 and rn3 != r_idx) {
            r_end = rn3;
            end_is_lhs = true;
        } else if (rn3 == r_idx and rm3 != 31 and rm3 != r_idx) {
            r_end = rm3;
            end_is_lhs = false;
        } else return;

        if (r_idx == r_src or r_idx == r_dst or r_idx == r_tmp or r_tmp == r_src or r_tmp == r_dst or r_tmp == r_end) return;

        b.i32Const(0);
        b.localSet(EmitCtx.l_t32_2); // ran_fast = 0

        b.block(.void);
        const fb_nest = b.nest;
        b.loop(.void);
        const fast_nest = b.nest;

        // Require x_idx < x_end (unsigned), rem >= 4, budget >= 20
        ctx.getX(r_idx);
        ctx.getX(r_end);
        b.i64GeU();
        b.localGet(EmitCtx.p_budget);
        b.i32Const(20);
        b.i32LtS();
        b.i32Or();
        b.brIfCold(b.nest - fb_nest);

        // l_t64_0 = rem = x_end - x_idx
        ctx.getX(r_end);
        ctx.getX(r_idx);
        b.i64Sub();
        b.localTee(EmitCtx.l_t64_0);
        b.u64Const(4);
        b.i64LtU();
        b.brIfCold(b.nest - fb_nest);

        // src_lo = x_src + x_idx -> l_t64_2; dst_lo = x_dst + x_idx -> l_t64_3
        ctx.getX(r_src);
        ctx.getX(r_idx);
        b.i64Add();
        b.localSet(EmitCtx.l_t64_2);
        ctx.getX(r_dst);
        ctx.getX(r_idx);
        b.i64Add();
        b.localSet(EmitCtx.l_t64_3);

        // src_rem = 4096 - (i32(src_lo) & 0xfff); dst_rem = 4096 - (i32(dst_lo) & 0xfff)
        b.i32Const(4096);
        b.localGet(EmitCtx.l_t64_2);
        b.i32WrapI64();
        b.i32Const(0xfff);
        b.i32And();
        b.i32Sub();
        b.localSet(EmitCtx.l_t32_0);

        b.i32Const(4096);
        b.localGet(EmitCtx.l_t64_3);
        b.i32WrapI64();
        b.i32Const(0xfff);
        b.i32And();
        b.i32Sub();
        b.localTee(EmitCtx.l_t32_1);
        b.localGet(EmitCtx.l_t32_0);
        b.i32LtU();
        b.if_(.void);
        b.localGet(EmitCtx.l_t32_1);
        b.localSet(EmitCtx.l_t32_0);
        b.end();

        // Clamp by bud_rem = p_budget / 5
        b.localGet(EmitCtx.p_budget);
        b.i32Const(5);
        b.i32DivU();
        b.localTee(EmitCtx.l_t32_1);
        b.localGet(EmitCtx.l_t32_0);
        b.i32LtU();
        b.if_(.void);
        b.localGet(EmitCtx.l_t32_1);
        b.localSet(EmitCtx.l_t32_0);
        b.end();

        // Clamp by rem (64-bit unsigned)
        b.localGet(EmitCtx.l_t64_0);
        b.localGet(EmitCtx.l_t32_0);
        b.i64ExtendI32U();
        b.i64LtU();
        b.if_(.void);
        b.localGet(EmitCtx.l_t64_0);
        b.i32WrapI64();
        b.localSet(EmitCtx.l_t32_0);
        b.end();

        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(4);
        b.i32LtU();
        b.brIfCold(b.nest - fb_nest);

        // Probe SoftTLB for src_lo (read) and dst_lo (write)
        b.localGet(EmitCtx.l_t64_2);
        b.localSet(EmitCtx.l_va);
        emit_mem.emitTlbProbe(ctx, false, 1);
        b.i32Eqz();
        b.brIfCold(b.nest - fb_nest);
        b.localGet(EmitCtx.l_va);
        b.i32WrapI64();
        b.localGet(EmitCtx.l_tlbe);
        b.i32Load(2, tlb_r_off + 8);
        b.i32Add();
        b.localSet(EmitCtx.l_hoist_ptr0); // h_src

        b.localGet(EmitCtx.l_t64_3);
        b.localSet(EmitCtx.l_va);
        emit_mem.emitTlbProbe(ctx, true, 1);
        b.i32Eqz();
        b.brIfCold(b.nest - fb_nest);
        b.localGet(EmitCtx.l_va);
        b.i32WrapI64();
        b.localGet(EmitCtx.l_tlbe);
        b.i32Load(2, tlb_w_off + 8);
        b.i32Add();
        b.localSet(EmitCtx.l_hoist_ptr0 + 1); // h_dst

        // Forward-copy physical overlap safety: safe iff (h_dst <= h_src) || (h_src + chunk - 1 < h_dst)
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.i32LeU();
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(1);
        b.i32Sub();
        b.i32Add();
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.i32LtU();
        b.i32Or();
        b.i32Eqz();
        b.brIfCold(b.nest - fb_nest);

        // Hardware bulk copy!
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.localGet(EmitCtx.l_t32_0);
        b.memoryCopy();

        // Exact architectural post-state: w_tmp = dst[chunk - 1], x_idx += chunk, budget -= chunk * 5
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(1);
        b.i32Sub();
        b.i32Add();
        b.i64Load8U(0);
        ctx.setX(r_tmp);

        ctx.getX(r_idx);
        b.localGet(EmitCtx.l_t32_0);
        b.i64ExtendI32U();
        b.i64Add();
        ctx.setX(r_idx);

        b.localGet(EmitCtx.p_budget);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Const(5);
        b.i32Mul();
        b.i32Sub();
        b.localSet(EmitCtx.p_budget);

        b.i32Const(1);
        b.localSet(EmitCtx.l_t32_2); // ran_fast = 1

        // If x_idx == x_end: done! Exact NZCV for CMP(x, x) is 0x6000_0000 (Z=1, C=1)!
        ctx.getX(r_idx);
        ctx.getX(r_end);
        b.i64Eq();
        b.if_(.void);
        b.u32Const(0x6000_0000);
        b.localSet(EmitCtx.l_nzcv);
        ctx.flag_state = .materialized;
        ctx.flag_imm = null;
        emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster);
        b.end();

        // If budget <= 0: materialize exact CMP(lhs, rhs) flags and exit!
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32LeS();
        b.ifCold(.void);
        ctx.getX(if (end_is_lhs) r_end else r_idx);
        b.localSet(EmitCtx.l_fl_a);
        ctx.getX(if (end_is_lhs) r_idx else r_end);
        b.localSet(EmitCtx.l_fl_b);
        b.localGet(EmitCtx.l_fl_a);
        b.localGet(EmitCtx.l_fl_b);
        b.i64Sub();
        b.localSet(EmitCtx.l_fl_r);
        ctx.flag_state = .sub64;
        ctx.flag_imm = null;
        ctx.materializeFlags();
        b.u64Const(blk.pc);
        b.localSet(EmitCtx.l_npc);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.localSet(EmitCtx.l_exit_reason);
        ctx.emitBrExit();
        b.end();

        b.br(b.nest - fast_nest);
        b.end(); // $fast
        b.end(); // $fallback

        // If $fast copied >= 1 chunk before falling back (e.g. next page TLB miss),
        // ensure l_nzcv reflects the last CMP before the normal byte loop runs!
        b.localGet(EmitCtx.l_t32_2);
        b.if_(.void);
        ctx.getX(if (end_is_lhs) r_end else r_idx);
        b.localSet(EmitCtx.l_fl_a);
        ctx.getX(if (end_is_lhs) r_idx else r_end);
        b.localSet(EmitCtx.l_fl_b);
        b.localGet(EmitCtx.l_fl_a);
        b.localGet(EmitCtx.l_fl_b);
        b.i64Sub();
        b.localSet(EmitCtx.l_fl_r);
        ctx.flag_state = .sub64;
        ctx.flag_imm = null;
        ctx.materializeFlags();
        b.end();
        ctx.flag_state = .materialized;
        ctx.flag_imm = null;
    }
}

/// The plain `memset` and `memcpy` of a freestanding C or Rust program, a byte a
/// round (VioletOS has them in each of its services):
///   head: cmp xEnd, xIdx; b.eq out
///         [ldrb wT, [xSrc, xIdx];] strb wT, [xDst, xIdx]; add xIdx, xIdx, #1; b head
/// Before the comparison, whole pieces of pages by `memory.fill` or `memory.copy`.
/// The instructions do what is left, and what cannot be done here.
fn emitByteLoopFastPath(ctx: *EmitCtx, head: *const Block, all_blocks: []const Block, entries: []const InsnEntry, cl_info: *const ClusterInfo, cur_cluster: usize) void {
    if (head.insn_len != 2 or head.term != .branch_cond or head.cond != 0 or head.fall_bb < 0) return;
    const latch_bb: usize = @intCast(head.fall_bb);
    const latch = &all_blocks[latch_bb];
    if (latch.term != .branch_uncond or latch.taken_pc != head.pc or cl_info.cl_of[latch_bb] != cur_cluster) return;
    const top = entries[head.insn_start .. head.insn_start + head.insn_len];
    const body = entries[latch.insn_start .. latch.insn_start + latch.insn_len];
    if (body.len != 3 and body.len != 4) return;
    for (top) |e| if (e.kind != .normal) return;
    for (body) |e| if (e.kind != .normal) return;

    const copies = body.len == 4;
    const cmp = top[0].word;
    const strb = body[body.len - 3].word;
    const add = body[body.len - 2].word;
    if ((cmp & 0xffe0_fc1f) != 0xeb00_001f or (strb & 0xffe0_fc00) != 0x3820_6800) return;
    const r_end: u5 = @truncate(cmp >> 5);
    const r_idx: u5 = @truncate(cmp >> 16);
    const r_val: u5 = @truncate(strb);
    const r_dst: u5 = @truncate(strb >> 5);
    if (@as(u5, @truncate(strb >> 16)) != r_idx or add != (0x9100_0400 | (@as(u32, r_idx) << 5) | r_idx)) return;
    if (r_end == 31 or r_idx == 31 or r_dst == 31 or r_idx == r_end or r_idx == r_dst or r_idx == r_val) return;
    var r_src: u5 = 31;
    if (copies) {
        const ldrb = body[0].word;
        r_src = @truncate(ldrb >> 5);
        if ((ldrb & 0xffe0_fc00) != 0x3860_6800 or @as(u5, @truncate(ldrb >> 16)) != r_idx or @as(u5, @truncate(ldrb)) != r_val) return;
        if (r_val == 31 or r_src == 31 or r_src == r_idx or r_val == r_src or r_val == r_dst or r_val == r_end) return;
    }
    const insns_per_byte: i32 = @intCast(head.exec_len + latch.exec_len);

    const b = &ctx.buf;
    b.block(.void);
    const fb_nest = b.nest;
    b.loop(.void);
    const fast_nest = b.nest;

    // l_t64_0 = the bytes to go, at least 16. Below 2 GiB, so that the last CMP left
    // N and Z clear.
    ctx.getX(r_end);
    ctx.getX(r_idx);
    b.i64Sub();
    b.localTee(EmitCtx.l_t64_0);
    b.u64Const(16);
    b.i64Sub();
    b.u64Const(0x7fff_ffef);
    b.i64GtU();
    emitFastPathBusy(ctx, 16 * insns_per_byte);
    b.i32Or();
    b.brIfCold(b.nest - fb_nest);

    // l_t32_0 = the bytes to do at once
    b.localGet(EmitCtx.l_t64_0);
    b.i32WrapI64();
    b.localSet(EmitCtx.l_t32_0);
    ctx.getX(r_dst);
    ctx.getX(r_idx);
    b.i64Add();
    b.localSet(EmitCtx.l_t64_3);
    emitClampToPage(ctx, EmitCtx.l_t64_3, 0);
    if (copies) {
        ctx.getX(r_src);
        ctx.getX(r_idx);
        b.i64Add();
        b.localSet(EmitCtx.l_t64_2);
        emitClampToPage(ctx, EmitCtx.l_t64_2, 0);
    }
    b.localGet(EmitCtx.p_budget);
    b.i32Const(insns_per_byte);
    b.i32DivU();
    emitClampTo(ctx);

    b.localGet(EmitCtx.l_t64_3);
    b.localSet(EmitCtx.l_va);
    emitFastPathTlbLookupOrFill(ctx, true, fb_nest);
    b.localSet(EmitCtx.l_hoist_ptr0 + 1); // where the bytes go
    if (copies) {
        b.localGet(EmitCtx.l_t64_2);
        b.localSet(EmitCtx.l_va);
        emitFastPathTlbLookupOrFill(ctx, false, fb_nest);
        b.localSet(EmitCtx.l_hoist_ptr0);
        b.localGet(EmitCtx.l_t32_0);
        b.localSet(EmitCtx.l_t32_1);
        emitFastPathNoOverlap(ctx, fb_nest);
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.localGet(EmitCtx.l_t32_0);
        b.memoryCopy();
        b.localGet(EmitCtx.l_hoist_ptr0);
        b.localGet(EmitCtx.l_t32_0);
        b.i32Add();
        b.i32Const(1);
        b.i32Sub();
        b.i64Load8U(0);
        ctx.setX(r_val);
    } else {
        b.localGet(EmitCtx.l_hoist_ptr0 + 1);
        if (r_val == 31) {
            b.i32Const(0);
        } else {
            ctx.getX(r_val);
            b.i32WrapI64();
        }
        b.localGet(EmitCtx.l_t32_0);
        b.memoryFill();
    }

    ctx.getX(r_idx);
    b.localGet(EmitCtx.l_t32_0);
    b.i64ExtendI32U();
    b.i64Add();
    ctx.setX(r_idx);

    // C and V of the last CMP, which was with the index before: between the two may
    // be 0 (no C) or the end of the positive numbers (V).
    ctx.getX(r_end);
    ctx.getX(r_idx);
    b.i64Const(1);
    b.i64Sub();
    b.localTee(EmitCtx.l_t64_0);
    b.i64GeU();
    b.i32Const(29);
    b.i32Shl();
    ctx.getX(r_end);
    b.localGet(EmitCtx.l_t64_0);
    b.i64Const(-1);
    b.i64Xor();
    b.i64And();
    b.i64Const(63);
    b.i64ShrU();
    b.i32WrapI64();
    b.i32Const(28);
    b.i32Shl();
    b.i32Or();
    b.localSet(EmitCtx.l_nzcv);
    emitFastPathRoundsDone(ctx, insns_per_byte, head.pc);
    b.br(b.nest - fast_nest);
    b.end(); // $fast
    b.end(); // $fallback
}

/// Pushes whether a fast path has to leave its work to the plain loop: too little
/// budget, or another core wants this one's attention.
fn emitFastPathBusy(ctx: *EmitCtx, min_budget: i32) void {
    const b = &ctx.buf;
    b.localGet(EmitCtx.p_budget);
    b.i32Const(min_budget);
    b.i32LtS();
    if (ctx.smp_active) {
        b.localGet(EmitCtx.p_jit);
        b.i32Load(2, off_jit_smp_poll_ptr);
        b.i32AtomicLoad(2, 0);
        b.i32Or();
    }
}

/// l_t32_0 = min(l_t32_0, the value on the stack).
fn emitClampTo(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    b.localTee(EmitCtx.l_t32_1);
    b.localGet(EmitCtx.l_t32_0);
    b.i32LtU();
    b.if_(.void);
    b.localGet(EmitCtx.l_t32_1);
    b.localSet(EmitCtx.l_t32_0);
    b.end();
}

/// l_t32_0 = at most the rounds of 1 << `shift` bytes that the page of the address
/// in `va_local` has from there on.
fn emitClampToPage(ctx: *EmitCtx, va_local: u32, shift: i32) void {
    const b = &ctx.buf;
    b.i32Const(4096);
    b.localGet(va_local);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.i32Sub();
    if (shift != 0) {
        b.i32Const(shift);
        b.i32ShrU();
    }
    emitClampTo(ctx);
}

/// Leaves for $fallback if the l_t32_1 bytes at l_hoist_ptr0 and at
/// l_hoist_ptr0 + 1 have any in common: a loop then reads what it wrote.
fn emitFastPathNoOverlap(ctx: *EmitCtx, fb_nest: u32) void {
    const b = &ctx.buf;
    inline for (.{ .{ 0, 1 }, .{ 1, 0 } }) |pair| {
        b.localGet(EmitCtx.l_hoist_ptr0 + pair[0]);
        b.localGet(EmitCtx.l_hoist_ptr0 + pair[1]);
        b.i32Sub();
        b.localGet(EmitCtx.l_t32_1);
        b.i32LtU();
    }
    b.i32Or();
    b.brIfCold(b.nest - fb_nest);
}

/// After l_t32_0 rounds: the budget, and out at `loop_pc` once that is used up.
fn emitFastPathRoundsDone(ctx: *EmitCtx, insns_per_round: i32, loop_pc: u64) void {
    const b = &ctx.buf;
    b.localGet(EmitCtx.p_budget);
    b.localGet(EmitCtx.l_t32_0);
    b.i32Const(insns_per_round);
    b.i32Mul();
    b.i32Sub();
    b.localTee(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32LeS();
    b.ifCold(.void);
    b.u64Const(loop_pc);
    b.localSet(EmitCtx.l_npc);
    b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
    b.localSet(EmitCtx.l_exit_reason);
    ctx.emitBrExit();
    b.end();
}

/// Peek a standard 4-instruction AArch64 PLT stub (`adrp x16; ldr x17, [x16, #off];
/// add x16, x16, #off; br x17`) and return its currently resolved GOT target PC.
fn resolvePltGotTarget(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, stub_pc: u64) ?u64 {
    const f0 = cpu.fetchCodeWordNoFault(mem, stub_pc) orelse return null;
    const f1 = cpu.fetchCodeWordNoFault(mem, stub_pc +% 4) orelse return null;
    const f2 = cpu.fetchCodeWordNoFault(mem, stub_pc +% 8) orelse return null;
    const f3 = cpu.fetchCodeWordNoFault(mem, stub_pc +% 12) orelse return null;
    const w0 = f0.insn;
    const w1 = f1.insn;
    const w2 = f2.insn;
    const w3 = f3.insn;
    if ((w0 & 0x9f00_001f) != 0x9000_0010 or // ADRP X16
        (w1 & 0xffc0_03ff) != 0xf940_0211 or // LDR X17, [X16, #uimm12*8]
        (w2 & 0xffc0_03ff) != 0x9100_0210 or // ADD X16, X16, #uimm12
        w3 != 0xd61f_0220) // BR X17
    {
        return null;
    }
    const immlo: u64 = (w0 >> 29) & 3;
    const immhi: u64 = (w0 >> 5) & 0x7ffff;
    const imm21: u64 = (immhi << 2) | immlo;
    const imm_s: i64 = @as(i64, @bitCast(imm21 << 43)) >> 43;
    const page = (stub_pc & ~@as(u64, 0xfff)) +% @as(u64, @bitCast(imm_s << 12));
    const ldr_off: u64 = ((w1 >> 10) & 0xfff) << 3;
    const got_va = page +% ldr_off;
    const got_off: usize = @intCast(got_va & 0xfff);
    if (got_off > 4088) return null;
    const host_page = cpu.translateDataPageFast(mem, got_va, .read) orelse return null;
    const got_target = std.mem.readInt(u64, host_page[got_off..][0..8], .little);
    if (got_target == 0 or (got_target & 3) != 0 or absDiff(got_target, stub_pc) <= 4096) return null;
    if (cpu.fetchCodeWordNoFault(mem, got_target) == null) return null;
    return got_target;
}

/// True iff `target_pc` is a tiny pure-GPR leaf function (reaches `RET X30` within
/// <= 20 linear instructions with no calls, indirect jumps, FP/SIMD ops, or stack
/// frame setup `stp x29, x30`) — e.g. `utf8_char_len` or `pthread_getspecific`.
fn isTinyPureGprLeaf(
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    target_pc: u64,
    el: u2,
    uci_enabled: bool,
    smp_active: bool,
) bool {
    var pc = target_pc;
    for (0..20) |_| {
        const f = cpu.fetchCodeWordNoFault(mem, pc) orelse return false;
        const w = f.insn;
        if (w == 0xd65f_03c0) return true; // RET X30
        // Reject stack-frame setup (`stp x29, x30, [sp, ...]`) or any write to X30.
        if (insnMayWriteX30(w)) return false;
        // Reject FP/SIMD instructions (keeps memcpy/memset/libm in dedicated slots).
        const op0 = (w >> 25) & 0xf;
        if ((op0 & 0x7) == 0x7) return false; // Data processing SIMD/FP
        if ((op0 & 0x5) == 0x4 and ((w >> 26) & 1) != 0) return false; // SIMD/FP load/store
        const t = decodeTerm(pc, w, el, uci_enabled, smp_active);
        if (t.is_term) {
            switch (t.kind) {
                .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {}, // internal short branch OK
                else => return false, // BL, BLR, BR, B, SVC, ERET, SYS, MSR -> reject
            }
        }
        pc +%= 4;
    }
    return false;
}

inline fn emitFastPathTlbLookupOrFillEl(ctx: *EmitCtx, is_write: bool, force_el0: bool, fb_nest: u32) void {
    const b = &ctx.buf;
    const tlb_off: u32 = if (is_write) @offsetOf(rt.WasmJit, "tlb_w") else @offsetOf(rt.WasmJit, "tlb_r");
    const probe_el: u2 = if (force_el0) 0 else ctx.el;
    emit_mem.emitTlbProbeEl(ctx, is_write, 1, probe_el);
    b.i32Eqz();
    b.ifCold(.void);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.p_mem);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_va);
    b.i32Const((if (is_write) @as(i32, 1) else 0) | (if (force_el0) @as(i32, 2) else 0));
    b.u32Const(ctx.helpers.fill_tlb);
    b.callIndirect(W.TypeIdx.fill_tlb);
    b.i32Eqz();
    b.brIfCold(b.nest - fb_nest);
    b.end();
    b.localGet(EmitCtx.l_va);
    b.i32WrapI64();
    b.localGet(EmitCtx.l_tlbe);
    b.i32Load(2, tlb_off + 8);
    b.i32Add();
}

inline fn emitFastPathTlbLookupOrFill(ctx: *EmitCtx, is_write: bool, fb_nest: u32) void {
    emitFastPathTlbLookupOrFillEl(ctx, is_write, false, fb_nest);
}

/// Shared hardware `memory.copy` fast path for software-pipelined 64-byte GPR copy loops
/// (Linux `__arch_copy_from_user`, `__arch_copy_to_user`, and kernel `memcpy` forward).
fn emitPipelined64GprCopyFastPath(
    ctx: *EmitCtx,
    blk_pc: u64,
    r_dst: u5,
    r_src: u5,
    r_cnt: u5,
    data_regs: [8]u5,
    src_el0: bool,
    dst_el0: bool,
    insns_per_iter: u32,
    start_off: i64,
) void {
    const b = &ctx.buf;
    b.block(.void);
    const fb_nest = b.nest;
    b.loop(.void);
    const fast_nest = b.nest;

    // Require signed x_cnt > 128 (>= 2 full 64B iters, leaves x_cnt > 0 so NZCV = 0x2000_0000 exact!)
    // and budget >= 2 * insns_per_iter (and SMP poll_flags == 0).
    ctx.getX(r_cnt);
    b.i64Const(128);
    b.i64LeS();
    b.localGet(EmitCtx.p_budget);
    b.i32Const(@intCast(insns_per_iter * 2));
    b.i32LtS();
    b.i32Or();
    if (ctx.smp_active) {
        b.localGet(EmitCtx.p_jit);
        b.i32Load(2, off_jit_smp_poll_ptr);
        b.i32AtomicLoad(2, 0);
        b.i32Or();
    }
    b.brIfCold(b.nest - fb_nest);

    // l_t64_0 = dst_base, l_t64_1 = src_base
    ctx.getX(r_dst);
    if (start_off != 0) {
        b.i64Const(start_off);
        b.i64Add();
    }
    b.localSet(EmitCtx.l_t64_0);
    ctx.getX(r_src);
    if (start_off != 0) {
        b.i64Const(start_off);
        b.i64Add();
    }
    b.localSet(EmitCtx.l_t64_1);

    // dst_chunks = (4096 - (dst_base & 0xfff)) >> 6
    b.i32Const(4096);
    b.localGet(EmitCtx.l_t64_0);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.i32Sub();
    b.i32Const(6);
    b.i32ShrU();
    b.localSet(EmitCtx.l_t32_0);

    // src_chunks = (4096 - (src_base & 0xfff)) >> 6
    b.i32Const(4096);
    b.localGet(EmitCtx.l_t64_1);
    b.i32WrapI64();
    b.i32Const(0xfff);
    b.i32And();
    b.i32Sub();
    b.i32Const(6);
    b.i32ShrU();
    b.localTee(EmitCtx.l_t32_1);
    b.localGet(EmitCtx.l_t32_0);
    b.i32LtU();
    b.if_(.void);
    b.localGet(EmitCtx.l_t32_1);
    b.localSet(EmitCtx.l_t32_0);
    b.end();

    // bud_chunks = p_budget / insns_per_iter
    b.localGet(EmitCtx.p_budget);
    b.i32Const(@intCast(insns_per_iter));
    b.i32DivU();
    b.localTee(EmitCtx.l_t32_1);
    b.localGet(EmitCtx.l_t32_0);
    b.i32LtU();
    b.if_(.void);
    b.localGet(EmitCtx.l_t32_1);
    b.localSet(EmitCtx.l_t32_0);
    b.end();

    // cnt_chunks = (x_cnt - 1) >> 6 (leaves >= 1 remaining so final B.GE/B.HI was taken & NZCV = 0x2000_0000!)
    ctx.getX(r_cnt);
    b.u64Const(1);
    b.i64Sub();
    b.i64Const(6);
    b.i64ShrU();
    b.localTee(EmitCtx.l_t64_2);
    b.localGet(EmitCtx.l_t32_0);
    b.i64ExtendI32U();
    b.i64LtU();
    b.if_(.void);
    b.localGet(EmitCtx.l_t64_2);
    b.i32WrapI64();
    b.localSet(EmitCtx.l_t32_0);
    b.end();

    // Require chunks >= 2
    b.localGet(EmitCtx.l_t32_0);
    b.i32Const(2);
    b.i32LtU();
    b.brIfCold(b.nest - fb_nest);

    // bytes = chunks << 6 -> l_t32_1
    b.localGet(EmitCtx.l_t32_0);
    b.i32Const(6);
    b.i32Shl();
    b.localSet(EmitCtx.l_t32_1);

    // Probe/fill write SoftTLB for dst_base -> h_dst (l_hoist_ptr0)
    b.localGet(EmitCtx.l_t64_0);
    b.localSet(EmitCtx.l_va);
    emitFastPathTlbLookupOrFillEl(ctx, true, dst_el0, fb_nest);
    b.localSet(EmitCtx.l_hoist_ptr0);

    // Probe/fill read SoftTLB for src_base -> h_src (l_hoist_ptr0 + 1)
    b.localGet(EmitCtx.l_t64_1);
    b.localSet(EmitCtx.l_va);
    emitFastPathTlbLookupOrFillEl(ctx, false, src_el0, fb_nest);
    b.localSet(EmitCtx.l_hoist_ptr0 + 1);

    // Bail on overlapping host pages: require (h_dst + bytes <= h_src) || (h_src + bytes <= h_dst)
    b.localGet(EmitCtx.l_hoist_ptr0);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Add();
    b.localGet(EmitCtx.l_hoist_ptr0 + 1);
    b.i32GtU();
    b.localGet(EmitCtx.l_hoist_ptr0 + 1);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Add();
    b.localGet(EmitCtx.l_hoist_ptr0);
    b.i32GtU();
    b.i32And();
    b.brIfCold(b.nest - fb_nest);

    // 1. Flush incoming pipelined 64B (data_regs[0..8]) to h_dst[0..64)
    inline for (0..8) |ri| {
        b.localGet(EmitCtx.l_hoist_ptr0);
        ctx.getX(data_regs[ri]);
        b.i64Store(3, ri * 8);
    }

    // 2. Bulk memory.copy(h_dst + 64, h_src, bytes - 64)
    b.localGet(EmitCtx.l_t32_1);
    b.i32Const(64);
    b.i32Sub();
    b.localSet(EmitCtx.l_t32_2); // copy_len = (chunks - 1) * 64
    b.localGet(EmitCtx.l_hoist_ptr0);
    b.i32Const(64);
    b.i32Add();
    b.localGet(EmitCtx.l_hoist_ptr0 + 1);
    b.localGet(EmitCtx.l_t32_2);
    b.memoryCopy();

    // 3. Reload outgoing pipelined 64B (data_regs[0..8]) from h_src + copy_len
    b.localGet(EmitCtx.l_hoist_ptr0 + 1);
    b.localGet(EmitCtx.l_t32_2);
    b.i32Add();
    b.localSet(EmitCtx.l_t32_3);
    inline for (0..8) |ri| {
        b.localGet(EmitCtx.l_t32_3);
        b.i64Load(3, ri * 8);
        ctx.setX(data_regs[ri]);
    }

    // 4. Advance pointers, decrement count & budget, set exact NZCV = 0x2000_0000
    b.localGet(EmitCtx.l_t32_1);
    b.i64ExtendI32U();
    b.localSet(EmitCtx.l_t64_2);

    ctx.getX(r_dst);
    b.localGet(EmitCtx.l_t64_2);
    b.i64Add();
    ctx.setX(r_dst);

    ctx.getX(r_src);
    b.localGet(EmitCtx.l_t64_2);
    b.i64Add();
    ctx.setX(r_src);

    ctx.getX(r_cnt);
    b.localGet(EmitCtx.l_t64_2);
    b.i64Sub();
    ctx.setX(r_cnt);

    b.localGet(EmitCtx.p_budget);
    b.localGet(EmitCtx.l_t32_0);
    b.i32Const(@intCast(insns_per_iter));
    b.i32Mul();
    b.i32Sub();
    b.localSet(EmitCtx.p_budget);

    b.u32Const(0x2000_0000);
    b.localSet(EmitCtx.l_nzcv);

    // Budget safepoint check
    b.localGet(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32LeS();
    b.ifCold(.void);
    b.u64Const(blk_pc);
    b.localSet(EmitCtx.l_npc);
    b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
    b.localSet(EmitCtx.l_exit_reason);
    ctx.emitBrExit();
    b.end();

    b.br(b.nest - fast_nest);
    b.end(); // $fast
    b.end(); // $fallback
}

/// Hardware Wasm `memory.copy` / `memory.fill` fast paths for 64/128-byte bulk loops
/// that work identically in BOTH standalone Shape B AND nested Shape C / C-Natural
/// inner loops (always leaving >= 1 final iteration for exact loop exit/tail):
/// - Pattern 3: glibc `__memcpy_generic` 64-byte `STP/LDP Q` software-pipelined loop
/// - Pattern 4: Linux `clear_page` 4 KiB `DC ZVA` loop (`memory.fill(4032)` + 1 iter)
/// - Pattern 5: glibc `__memset_generic` 64-byte `DC ZVA` zero loop
/// - Pattern 6: glibc `__memset_generic` 64-byte `STP Qv, Qv` fill loop
/// - Pattern 7: Linux `__arch_copy_from_user` 64-byte `STP`/`LDTR` loop
/// - Pattern 8: Linux `__arch_copy_to_user` 64-byte `STTR`/`LDP` loop
/// - Pattern 9: Linux `copy_page` 4 KiB 128-byte `STNP`/`LDP` loop
/// - Pattern 10: Linux kernel `memcpy` forward 64-byte `STP`/`LDP X` loop
/// - Pattern 11: VioletOS picture copies, 32-byte `LDP X`/`STP X` loop
/// When `dry_run == true`, only tests whether a pattern matches without emitting Wasm.
fn emitBulkMemSelfLoopFastPath(
    ctx: *EmitCtx,
    blk: *const Block,
    blk_entries: []const InsnEntry,
    dry_run: bool,
) bool {
    @setEvalBranchQuota(15000);
    if (blk_entries.len < 4 or blk_entries.len > 20) return false;
    const body = blk_entries[0 .. blk_entries.len - 1];
    for (body) |e| {
        if (e.kind != .normal) return false;
    }
    const b = &ctx.buf;

    // Pattern 3: glibc `__memcpy_generic` 64-byte loop:
    //   stp qA, qB, [xD, #imm_d0]
    //   ldp qA, qB, [xS, #imm_s0]
    //   stp qC, qD, [xD, #imm_d0+32]
    //   ldp qC, qD, [xS, #imm_s0+32]
    //   add xS, xS, #64  (or swapped with xD)
    //   add xD, xD, #64
    //   subs xN, xN, #64
    //   b.hi self
    if (ctx.has_simd and body.len == 7 and blk.term == .branch_cond and blk.cond == 8) {
        const w0 = body[0].word;
        const w1 = body[1].word;
        const w2 = body[2].word;
        const w3 = body[3].word;
        const w4 = body[4].word;
        const w5 = body[5].word;
        const w6 = body[6].word;
        if ((w0 & 0xffc0_0000) == 0xad00_0000 and
            (w1 & 0xffc0_0000) == 0xad40_0000 and
            (w2 & 0xffc0_0000) == 0xad00_0000 and
            (w3 & 0xffc0_0000) == 0xad40_0000 and
            (w6 & 0xffff_fc00) == 0xf101_0000)
        {
            const qA: u5 = @truncate(w0 & 0x1f);
            const qB: u5 = @truncate((w0 >> 10) & 0x1f);
            const r_dst: u5 = @truncate((w0 >> 5) & 0x1f);
            const qA1: u5 = @truncate(w1 & 0x1f);
            const qB1: u5 = @truncate((w1 >> 10) & 0x1f);
            const r_src: u5 = @truncate((w1 >> 5) & 0x1f);
            const qC: u5 = @truncate(w2 & 0x1f);
            const qD: u5 = @truncate((w2 >> 10) & 0x1f);
            const r_dst2: u5 = @truncate((w2 >> 5) & 0x1f);
            const qC1: u5 = @truncate(w3 & 0x1f);
            const qD1: u5 = @truncate((w3 >> 10) & 0x1f);
            const r_src2: u5 = @truncate((w3 >> 5) & 0x1f);
            const r_cnt: u5 = @truncate(w6 & 0x1f);
            const r_cnt_rn: u5 = @truncate((w6 >> 5) & 0x1f);

            const imm_d0: i64 = @as(i64, @as(i7, @bitCast(@as(u7, @truncate((w0 >> 15) & 0x7f))))) * 16;
            const imm_s0: i64 = @as(i64, @as(i7, @bitCast(@as(u7, @truncate((w1 >> 15) & 0x7f))))) * 16;
            const imm_d1: i64 = @as(i64, @as(i7, @bitCast(@as(u7, @truncate((w2 >> 15) & 0x7f))))) * 16;
            const imm_s1: i64 = @as(i64, @as(i7, @bitCast(@as(u7, @truncate((w3 >> 15) & 0x7f))))) * 16;

            const add_src = 0x9101_0000 | (@as(u32, r_src) << 5) | r_src;
            const add_dst = 0x9101_0000 | (@as(u32, r_dst) << 5) | r_dst;
            const adds_ok = (w4 == add_src and w5 == add_dst) or (w4 == add_dst and w5 == add_src);

            if (r_src < 31 and r_dst < 31 and r_cnt < 31 and r_cnt == r_cnt_rn and
                r_src != r_dst and r_src != r_cnt and r_dst != r_cnt and
                r_dst2 == r_dst and r_src2 == r_src and
                qA == qA1 and qB == qB1 and qC == qC1 and qD == qD1 and
                qA != qB and qA != qC and qA != qD and qB != qC and qB != qD and qC != qD and
                imm_d1 == imm_d0 + 32 and imm_s1 == imm_s0 + 32 and adds_ok)
            {
                if (dry_run) return true;
                b.block(.void);
                const fb_nest = b.nest;
                b.loop(.void);
                const fast_nest = b.nest;

                // Require signed x_cnt > 128 (guarantees >= 2 iters, x_cnt_new > 0, and exact NZCV=0x2000_0000!)
                // and budget >= 16 (and SMP poll_flags == 0).
                ctx.getX(r_cnt);
                b.i64Const(128);
                b.i64LeS();
                b.localGet(EmitCtx.p_budget);
                b.i32Const(16);
                b.i32LtS();
                b.i32Or();
                if (ctx.smp_active) {
                    b.localGet(EmitCtx.p_jit);
                    b.i32Load(2, off_jit_smp_poll_ptr);
                    b.i32AtomicLoad(2, 0);
                    b.i32Or();
                }
                b.brIfCold(b.nest - fb_nest);

                // l_t64_2 = src_lo = x_src + imm_s0; l_t64_3 = dst_lo = x_dst + imm_d0
                ctx.getX(r_src);
                if (imm_s0 != 0) {
                    b.i64Const(imm_s0);
                    b.i64Add();
                }
                b.localSet(EmitCtx.l_t64_2);

                ctx.getX(r_dst);
                if (imm_d0 != 0) {
                    b.i64Const(imm_d0);
                    b.i64Add();
                }
                b.localSet(EmitCtx.l_t64_3);

                // l_t32_0 = N = min(src_iters, dst_iters, p_budget >> 3, (x_cnt - 1) >> 6)
                b.i32Const(4096);
                b.localGet(EmitCtx.l_t64_2);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.i32Sub();
                b.i32Const(6);
                b.i32ShrU();
                b.localSet(EmitCtx.l_t32_0);

                b.i32Const(4096);
                b.localGet(EmitCtx.l_t64_3);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.i32Sub();
                b.i32Const(6);
                b.i32ShrU();
                b.localTee(EmitCtx.l_t32_1);
                b.localGet(EmitCtx.l_t32_0);
                b.i32LtU();
                b.if_(.void);
                b.localGet(EmitCtx.l_t32_1);
                b.localSet(EmitCtx.l_t32_0);
                b.end();

                b.localGet(EmitCtx.p_budget);
                b.i32Const(3);
                b.i32ShrU();
                b.localTee(EmitCtx.l_t32_1);
                b.localGet(EmitCtx.l_t32_0);
                b.i32LtU();
                b.if_(.void);
                b.localGet(EmitCtx.l_t32_1);
                b.localSet(EmitCtx.l_t32_0);
                b.end();

                // Clamp by (x_cnt - 1) >> 6 (leaves >= 1 final iteration for exact loop tail!)
                ctx.getX(r_cnt);
                b.u64Const(1);
                b.i64Sub();
                b.i64Const(6);
                b.i64ShrU();
                b.localTee(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t32_0);
                b.i64ExtendI32U();
                b.i64LtU();
                b.if_(.void);
                b.localGet(EmitCtx.l_t64_0);
                b.i32WrapI64();
                b.localSet(EmitCtx.l_t32_0);
                b.end();

                // Require N >= 2
                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(2);
                b.i32LtU();
                b.brIfCold(b.nest - fb_nest);

                // l_t32_1 = bytes = N << 6 (128..4096)
                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(6);
                b.i32Shl();
                b.localSet(EmitCtx.l_t32_1);

                // Probe/fill read SoftTLB for src_lo -> l_hoist_ptr0 = h_src
                b.localGet(EmitCtx.l_t64_2);
                b.localSet(EmitCtx.l_va);
                emitFastPathTlbLookupOrFill(ctx, false, fb_nest);
                b.localSet(EmitCtx.l_hoist_ptr0);

                // Probe/fill write SoftTLB for dst_lo -> l_hoist_ptr0 + 1 = h_dst
                b.localGet(EmitCtx.l_t64_3);
                b.localSet(EmitCtx.l_va);
                emitFastPathTlbLookupOrFill(ctx, true, fb_nest);
                b.localSet(EmitCtx.l_hoist_ptr0 + 1);

                // Strict physical non-overlap check (overflow-safe):
                // safe iff (h_dst >= h_src && h_dst - h_src >= bytes) || (h_src >= h_dst && h_src - h_dst >= bytes)
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                b.localGet(EmitCtx.l_hoist_ptr0);
                b.i32GeU();
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                b.localGet(EmitCtx.l_hoist_ptr0);
                b.i32Sub();
                b.localGet(EmitCtx.l_t32_1);
                b.i32GeU();
                b.i32And();

                b.localGet(EmitCtx.l_hoist_ptr0);
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                b.i32GeU();
                b.localGet(EmitCtx.l_hoist_ptr0);
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                b.i32Sub();
                b.localGet(EmitCtx.l_t32_1);
                b.i32GeU();
                b.i32And();

                b.i32Or();
                b.i32Eqz();
                b.brIfCold(b.nest - fb_nest);

                // 1. Store initial qA..qD to h_dst[0..64)
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                ctx.getV(qA);
                b.v128Store(0, 0);
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                ctx.getV(qB);
                b.v128Store(0, 16);
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                ctx.getV(qC);
                b.v128Store(0, 32);
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                ctx.getV(qD);
                b.v128Store(0, 48);

                // 2. Hardware bulk memory.copy(h_dst + 64, h_src, bytes - 64)
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                b.i32Const(64);
                b.i32Add();
                b.localGet(EmitCtx.l_hoist_ptr0);
                b.localGet(EmitCtx.l_t32_1);
                b.i32Const(64);
                b.i32Sub();
                b.memoryCopy();

                // 3. Load final qA..qD from h_src + (bytes - 64)
                b.localGet(EmitCtx.l_hoist_ptr0);
                b.localGet(EmitCtx.l_t32_1);
                b.i32Const(64);
                b.i32Sub();
                b.i32Add();
                b.localSet(EmitCtx.l_t32_2);

                b.localGet(EmitCtx.l_t32_2);
                b.v128Load(0, 0);
                ctx.setV(qA);
                b.localGet(EmitCtx.l_t32_2);
                b.v128Load(0, 16);
                ctx.setV(qB);
                b.localGet(EmitCtx.l_t32_2);
                b.v128Load(0, 32);
                ctx.setV(qC);
                b.localGet(EmitCtx.l_t32_2);
                b.v128Load(0, 48);
                ctx.setV(qD);

                // 4. Advance x_src, x_dst, x_cnt, p_budget, and exact l_nzcv = 0x2000_0000!
                b.localGet(EmitCtx.l_t32_1);
                b.i64ExtendI32U();
                b.localSet(EmitCtx.l_t64_0);

                ctx.getX(r_src);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Add();
                ctx.setX(r_src);

                ctx.getX(r_dst);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Add();
                ctx.setX(r_dst);

                ctx.getX(r_cnt);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Sub();
                ctx.setX(r_cnt);

                b.localGet(EmitCtx.p_budget);
                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(3);
                b.i32Shl();
                b.i32Sub();
                b.localSet(EmitCtx.p_budget);

                b.u32Const(0x2000_0000);
                b.localSet(EmitCtx.l_nzcv);

                // Clean budget/SMP exit at blk.pc if budget <= 0
                b.localGet(EmitCtx.p_budget);
                b.i32Const(0);
                b.i32LeS();
                b.ifCold(.void);
                b.u64Const(blk.pc);
                b.localSet(EmitCtx.l_npc);
                b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
                b.localSet(EmitCtx.l_exit_reason);
                ctx.emitBrExit();
                b.end();

                b.br(b.nest - fast_nest);
                b.end(); // $fast
                b.end(); // $fallback
                return true;
            }
        }
    }

    // Pattern 4: Linux `clear_page` 4 KiB `DC ZVA` loop:
    //   dc zva, xR; add xR, xR, xS; tst xR, #0xfff; b.ne self
    if (body.len == 3 and blk.term == .branch_cond and blk.cond == 1) {
        const w0 = body[0].word;
        const w1 = body[1].word;
        const w2 = body[2].word;
        if ((w0 & 0xffff_ffe0) == 0xd50b_7420 and (w1 & 0xffe0_fc00) == 0x8b00_0000) {
            const r_dst: u5 = @truncate(w0 & 0x1f);
            const rd1: u5 = @truncate(w1 & 0x1f);
            const rn1: u5 = @truncate((w1 >> 5) & 0x1f);
            const r_step: u5 = @truncate((w1 >> 16) & 0x1f);
            if (r_dst < 31 and r_step < 31 and r_dst != r_step and rd1 == r_dst and rn1 == r_dst and
                w2 == (0xf240_2c1f | (@as(u32, r_dst) << 5)))
            {
                if (dry_run) return true;
                b.block(.void);
                const fb_nest = b.nest;
                // Require (xR & 0xfff) == 0, xS == 64, budget >= 256, and SMP poll == 0
                ctx.getX(r_dst);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                ctx.getX(r_step);
                b.u64Const(64);
                b.i64Ne();
                b.i32Or();
                b.localGet(EmitCtx.p_budget);
                b.i32Const(256);
                b.i32LtS();
                b.i32Or();
                if (ctx.smp_active) {
                    b.localGet(EmitCtx.p_jit);
                    b.i32Load(2, off_jit_smp_poll_ptr);
                    b.i32AtomicLoad(2, 0);
                    b.i32Or();
                }
                b.brIfCold(b.nest - fb_nest);

                ctx.getX(r_dst);
                b.localSet(EmitCtx.l_va);
                emitFastPathTlbLookupOrFill(ctx, true, fb_nest);
                b.i32Const(0);
                b.i32Const(4032); // 63 * 64B -> leave 64th iter for exact loop exit!
                b.memoryFill();

                ctx.getX(r_dst);
                b.u64Const(4032);
                b.i64Add();
                ctx.setX(r_dst);

                b.localGet(EmitCtx.p_budget);
                b.i32Const(252);
                b.i32Sub();
                b.localSet(EmitCtx.p_budget);

                b.i32Const(0);
                b.localSet(EmitCtx.l_nzcv);
                b.end(); // $fallback
                return true;
            }
        }
    }

    // Pattern 5: glibc `__memset_generic` 64-byte `DC ZVA` zero loop:
    //   add xD, xD, #64; dc zva, xD; subs xN, xN, #64; b.hi self
    if (body.len == 3 and blk.term == .branch_cond and blk.cond == 8) {
        const w0 = body[0].word;
        const w1 = body[1].word;
        const w2 = body[2].word;
        if ((w0 & 0xffff_fc00) == 0x9101_0000 and (w2 & 0xffff_fc00) == 0xf101_0000) {
            const r_dst: u5 = @truncate(w0 & 0x1f);
            const r_dst_rn: u5 = @truncate((w0 >> 5) & 0x1f);
            const r_cnt: u5 = @truncate(w2 & 0x1f);
            const r_cnt_rn: u5 = @truncate((w2 >> 5) & 0x1f);
            if (r_dst < 31 and r_cnt < 31 and r_dst == r_dst_rn and r_cnt == r_cnt_rn and r_dst != r_cnt and
                w1 == (0xd50b_7420 | @as(u32, r_dst)))
            {
                if (dry_run) return true;
                b.block(.void);
                const fb_nest = b.nest;
                b.loop(.void);
                const fast_nest = b.nest;

                // Require signed xN > 128, budget >= 8, (xD & 63) == 0, SMP poll == 0
                ctx.getX(r_cnt);
                b.i64Const(128);
                b.i64LeS();
                b.localGet(EmitCtx.p_budget);
                b.i32Const(8);
                b.i32LtS();
                b.i32Or();
                ctx.getX(r_dst);
                b.i32WrapI64();
                b.i32Const(63);
                b.i32And();
                b.i32Or();
                if (ctx.smp_active) {
                    b.localGet(EmitCtx.p_jit);
                    b.i32Load(2, off_jit_smp_poll_ptr);
                    b.i32AtomicLoad(2, 0);
                    b.i32Or();
                }
                b.brIfCold(b.nest - fb_nest);

                // l_va = dst_lo = xD + 64
                ctx.getX(r_dst);
                b.u64Const(64);
                b.i64Add();
                b.localSet(EmitCtx.l_va);

                // l_t32_0 = N = min((4096 - (dst_lo & 0xfff)) >> 6, p_budget >> 2, (xN - 1) >> 6)
                b.i32Const(4096);
                b.localGet(EmitCtx.l_va);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.i32Sub();
                b.i32Const(6);
                b.i32ShrU();
                b.localSet(EmitCtx.l_t32_0);

                b.localGet(EmitCtx.p_budget);
                b.i32Const(2);
                b.i32ShrU();
                b.localTee(EmitCtx.l_t32_1);
                b.localGet(EmitCtx.l_t32_0);
                b.i32LtU();
                b.if_(.void);
                b.localGet(EmitCtx.l_t32_1);
                b.localSet(EmitCtx.l_t32_0);
                b.end();

                ctx.getX(r_cnt);
                b.u64Const(1);
                b.i64Sub();
                b.i64Const(6);
                b.i64ShrU();
                b.localTee(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t32_0);
                b.i64ExtendI32U();
                b.i64LtU();
                b.if_(.void);
                b.localGet(EmitCtx.l_t64_0);
                b.i32WrapI64();
                b.localSet(EmitCtx.l_t32_0);
                b.end();

                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(2);
                b.i32LtU();
                b.brIfCold(b.nest - fb_nest);

                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(6);
                b.i32Shl();
                b.localSet(EmitCtx.l_t32_1); // bytes

                emitFastPathTlbLookupOrFill(ctx, true, fb_nest);
                b.i32Const(0);
                b.localGet(EmitCtx.l_t32_1);
                b.memoryFill();

                b.localGet(EmitCtx.l_t32_1);
                b.i64ExtendI32U();
                b.localSet(EmitCtx.l_t64_0);

                ctx.getX(r_dst);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Add();
                ctx.setX(r_dst);

                ctx.getX(r_cnt);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Sub();
                ctx.setX(r_cnt);

                b.localGet(EmitCtx.p_budget);
                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(2);
                b.i32Shl();
                b.i32Sub();
                b.localSet(EmitCtx.p_budget);

                b.u32Const(0x2000_0000);
                b.localSet(EmitCtx.l_nzcv);

                b.localGet(EmitCtx.p_budget);
                b.i32Const(0);
                b.i32LeS();
                b.ifCold(.void);
                b.u64Const(blk.pc);
                b.localSet(EmitCtx.l_npc);
                b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
                b.localSet(EmitCtx.l_exit_reason);
                ctx.emitBrExit();
                b.end();

                b.br(b.nest - fast_nest);
                b.end(); // $fast
                b.end(); // $fallback
                return true;
            }
        }
    }

    // Pattern 6: glibc `__memset_generic` 64-byte non-zero `STP Qv, Qv` loop:
    //   stp qV, qV, [xD, #imm0]; stp qV, qV, [xD, #imm0+32]; add xD, xD, #64; subs xN, xN, #64; b.hi self
    if (ctx.has_simd and body.len == 4 and blk.term == .branch_cond and blk.cond == 8) {
        const w0 = body[0].word;
        const w1 = body[1].word;
        const w2 = body[2].word;
        const w3 = body[3].word;
        if ((w0 & 0xffc0_0000) == 0xad00_0000 and
            (w1 & 0xffc0_0000) == 0xad00_0000 and
            (w2 & 0xffff_fc00) == 0x9101_0000 and
            (w3 & 0xffff_fc00) == 0xf101_0000)
        {
            const qv: u5 = @truncate(w0 & 0x1f);
            const qt0b: u5 = @truncate((w0 >> 10) & 0x1f);
            const r_dst: u5 = @truncate((w0 >> 5) & 0x1f);
            const qt1a: u5 = @truncate(w1 & 0x1f);
            const qt1b: u5 = @truncate((w1 >> 10) & 0x1f);
            const r_dst1: u5 = @truncate((w1 >> 5) & 0x1f);
            const r_dst2: u5 = @truncate(w2 & 0x1f);
            const r_dst2_rn: u5 = @truncate((w2 >> 5) & 0x1f);
            const r_cnt: u5 = @truncate(w3 & 0x1f);
            const r_cnt_rn: u5 = @truncate((w3 >> 5) & 0x1f);
            const imm0: i64 = @as(i64, @as(i7, @bitCast(@as(u7, @truncate((w0 >> 15) & 0x7f))))) * 16;
            const imm1: i64 = @as(i64, @as(i7, @bitCast(@as(u7, @truncate((w1 >> 15) & 0x7f))))) * 16;

            if (r_dst < 31 and r_cnt < 31 and r_dst != r_cnt and
                qt0b == qv and qt1a == qv and qt1b == qv and
                r_dst1 == r_dst and r_dst2 == r_dst and r_dst2_rn == r_dst and
                r_cnt == r_cnt_rn and imm1 == imm0 + 32)
            {
                if (dry_run) return true;
                b.block(.void);
                const fb_nest = b.nest;

                // Verify qV is a uniform repeated byte (`l_t32_3 = qV[0]`, all 16 bytes equal)
                ctx.getV(qv);
                b.i8x16ExtractLaneU(0);
                b.localTee(EmitCtx.l_t32_3);
                b.simdOp(0x0f); // i8x16.splat
                ctx.getV(qv);
                b.simdOp(0x23); // i8x16.eq
                b.simdOp(0x63); // i8x16.all_true
                b.i32Eqz();
                b.brIfCold(b.nest - fb_nest);

                b.loop(.void);
                const fast_nest = b.nest;

                ctx.getX(r_cnt);
                b.i64Const(128);
                b.i64LeS();
                b.localGet(EmitCtx.p_budget);
                b.i32Const(10);
                b.i32LtS();
                b.i32Or();
                if (ctx.smp_active) {
                    b.localGet(EmitCtx.p_jit);
                    b.i32Load(2, off_jit_smp_poll_ptr);
                    b.i32AtomicLoad(2, 0);
                    b.i32Or();
                }
                b.brIfCold(b.nest - fb_nest);

                ctx.getX(r_dst);
                if (imm0 != 0) {
                    b.i64Const(imm0);
                    b.i64Add();
                }
                b.localSet(EmitCtx.l_va);

                b.i32Const(4096);
                b.localGet(EmitCtx.l_va);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.i32Sub();
                b.i32Const(6);
                b.i32ShrU();
                b.localSet(EmitCtx.l_t32_0);

                b.localGet(EmitCtx.p_budget);
                b.i32Const(5);
                b.i32DivU();
                b.localTee(EmitCtx.l_t32_1);
                b.localGet(EmitCtx.l_t32_0);
                b.i32LtU();
                b.if_(.void);
                b.localGet(EmitCtx.l_t32_1);
                b.localSet(EmitCtx.l_t32_0);
                b.end();

                ctx.getX(r_cnt);
                b.u64Const(1);
                b.i64Sub();
                b.i64Const(6);
                b.i64ShrU();
                b.localTee(EmitCtx.l_t64_0);
                b.localGet(EmitCtx.l_t32_0);
                b.i64ExtendI32U();
                b.i64LtU();
                b.if_(.void);
                b.localGet(EmitCtx.l_t64_0);
                b.i32WrapI64();
                b.localSet(EmitCtx.l_t32_0);
                b.end();

                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(2);
                b.i32LtU();
                b.brIfCold(b.nest - fb_nest);

                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(6);
                b.i32Shl();
                b.localSet(EmitCtx.l_t32_1);

                emitFastPathTlbLookupOrFill(ctx, true, fb_nest);
                b.localGet(EmitCtx.l_t32_3);
                b.localGet(EmitCtx.l_t32_1);
                b.memoryFill();

                b.localGet(EmitCtx.l_t32_1);
                b.i64ExtendI32U();
                b.localSet(EmitCtx.l_t64_0);

                ctx.getX(r_dst);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Add();
                ctx.setX(r_dst);

                ctx.getX(r_cnt);
                b.localGet(EmitCtx.l_t64_0);
                b.i64Sub();
                ctx.setX(r_cnt);

                b.localGet(EmitCtx.p_budget);
                b.localGet(EmitCtx.l_t32_0);
                b.i32Const(5);
                b.i32Mul();
                b.i32Sub();
                b.localSet(EmitCtx.p_budget);

                b.u32Const(0x2000_0000);
                b.localSet(EmitCtx.l_nzcv);

                b.localGet(EmitCtx.p_budget);
                b.i32Const(0);
                b.i32LeS();
                b.ifCold(.void);
                b.u64Const(blk.pc);
                b.localSet(EmitCtx.l_npc);
                b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
                b.localSet(EmitCtx.l_exit_reason);
                ctx.emitBrExit();
                b.end();

                b.br(b.nest - fast_nest);
                b.end(); // $fast
                b.end(); // $fallback
                return true;
            }
        }
    }

    // Pattern 7: Linux `__arch_copy_from_user` 64-byte software-pipelined loop (EL1):
    //   4x { stp xA, xB, [xD], #16; ldtr xA, [xS, #0]; ldtr xB, [xS, #8]; add xS, xS, #16 }
    //   subs xN, xN, #64; b.ge self
    if (ctx.el >= 1 and body.len == 17 and blk.term == .branch_cond and blk.cond == 10) {
        const w_sub = body[16].word;
        if ((w_sub & 0xffff_fc00) == 0xf101_0000 and (body[0].word & 0xffff_8000) == 0xa881_0000) {
            const r_dst: u5 = @truncate((body[0].word >> 5) & 0x1f);
            const r_src: u5 = @truncate((body[1].word >> 5) & 0x1f);
            const r_cnt: u5 = @truncate(w_sub & 0x1f);
            const r_cnt_rn: u5 = @truncate((w_sub >> 5) & 0x1f);
            var dregs: [8]u5 = undefined;
            var ok = r_dst < 31 and r_src < 31 and r_cnt < 31 and r_cnt == r_cnt_rn and
                r_dst != r_src and r_dst != r_cnt and r_src != r_cnt;
            var seen_mask: u32 = (@as(u32, 1) << r_dst) | (@as(u32, 1) << r_src) | (@as(u32, 1) << r_cnt) | (@as(u32, 1) << 31);
            const want_add_src: u32 = 0x9100_4000 | (@as(u32, r_src) << 5) | r_src;
            for (0..4) |g| {
                if (!ok) break;
                const ws = body[g * 4 + 0].word;
                const wl0 = body[g * 4 + 1].word;
                const wl1 = body[g * 4 + 2].word;
                const wa = body[g * 4 + 3].word;
                if ((ws & 0xffff_8000) != 0xa881_0000 or @as(u5, @truncate((ws >> 5) & 0x1f)) != r_dst or wa != want_add_src) {
                    ok = false;
                    break;
                }
                const ra: u5 = @truncate(ws & 0x1f);
                const rb: u5 = @truncate((ws >> 10) & 0x1f);
                if (wl0 != (0xf840_0800 | (@as(u32, r_src) << 5) | ra) or
                    wl1 != (0xf840_8800 | (@as(u32, r_src) << 5) | rb))
                {
                    ok = false;
                    break;
                }
                const m_ab = (@as(u32, 1) << ra) | (@as(u32, 1) << rb);
                if (ra == rb or (seen_mask & m_ab) != 0) {
                    ok = false;
                    break;
                }
                seen_mask |= m_ab;
                dregs[g * 2] = ra;
                dregs[g * 2 + 1] = rb;
            }
            if (ok) {
                if (dry_run) return true;
                emitPipelined64GprCopyFastPath(ctx, blk.pc, r_dst, r_src, r_cnt, dregs, true, false, 18, 0);
                return true;
            }
        }
    }

    // Pattern 8: Linux `__arch_copy_to_user` 64-byte software-pipelined loop (EL1):
    //   4x { sttr xA, [xD, #0]; sttr xB, [xD, #8]; add xD, xD, #16; ldp xA, xB, [xS], #16 }
    //   subs xN, xN, #64; b.ge self
    if (ctx.el >= 1 and body.len == 17 and blk.term == .branch_cond and blk.cond == 10) {
        const w_sub = body[16].word;
        if ((w_sub & 0xffff_fc00) == 0xf101_0000 and (body[3].word & 0xffff_8000) == 0xa8c1_0000) {
            const r_dst: u5 = @truncate((body[0].word >> 5) & 0x1f);
            const r_src: u5 = @truncate((body[3].word >> 5) & 0x1f);
            const r_cnt: u5 = @truncate(w_sub & 0x1f);
            const r_cnt_rn: u5 = @truncate((w_sub >> 5) & 0x1f);
            var dregs: [8]u5 = undefined;
            var ok = r_dst < 31 and r_src < 31 and r_cnt < 31 and r_cnt == r_cnt_rn and
                r_dst != r_src and r_dst != r_cnt and r_src != r_cnt;
            var seen_mask: u32 = (@as(u32, 1) << r_dst) | (@as(u32, 1) << r_src) | (@as(u32, 1) << r_cnt) | (@as(u32, 1) << 31);
            const want_add_dst: u32 = 0x9100_4000 | (@as(u32, r_dst) << 5) | r_dst;
            for (0..4) |g| {
                if (!ok) break;
                const ws0 = body[g * 4 + 0].word;
                const ws1 = body[g * 4 + 1].word;
                const wa = body[g * 4 + 2].word;
                const wl = body[g * 4 + 3].word;
                if ((wl & 0xffff_8000) != 0xa8c1_0000 or @as(u5, @truncate((wl >> 5) & 0x1f)) != r_src or wa != want_add_dst) {
                    ok = false;
                    break;
                }
                const ra: u5 = @truncate(wl & 0x1f);
                const rb: u5 = @truncate((wl >> 10) & 0x1f);
                if (ws0 != (0xf800_0800 | (@as(u32, r_dst) << 5) | ra) or
                    ws1 != (0xf800_8800 | (@as(u32, r_dst) << 5) | rb))
                {
                    ok = false;
                    break;
                }
                const m_ab = (@as(u32, 1) << ra) | (@as(u32, 1) << rb);
                if (ra == rb or (seen_mask & m_ab) != 0) {
                    ok = false;
                    break;
                }
                seen_mask |= m_ab;
                dregs[g * 2] = ra;
                dregs[g * 2 + 1] = rb;
            }
            if (ok) {
                if (dry_run) return true;
                emitPipelined64GprCopyFastPath(ctx, blk.pc, r_dst, r_src, r_cnt, dregs, false, true, 18, 0);
                return true;
            }
        }
    }

    // Pattern 9: Linux `copy_page` 4 KiB 128-byte `STNP`/`LDP` software-pipelined loop (EL1):
    //   tst xD, #0xfff; 8x { stnp xA,xB,[xD,#-256+16g]; ldp xA,xB,[xS,#16g] }; add xD,#128; add xS,#128; b.ne self
    if (ctx.el >= 1 and body.len == 19 and blk.term == .branch_cond and blk.cond == 1) {
        const w0 = body[0].word;
        if ((w0 & 0xffff_fc1f) == 0xf240_2c1f and (body[1].word & 0xffff_8000) == 0xa830_0000 and (body[2].word & 0xffff_8000) == 0xa940_0000) {
            const r_dst: u5 = @truncate((w0 >> 5) & 0x1f);
            const r_src: u5 = @truncate((body[2].word >> 5) & 0x1f);
            const want_add_dst: u32 = 0x9102_0000 | (@as(u32, r_dst) << 5) | r_dst;
            const want_add_src: u32 = 0x9102_0000 | (@as(u32, r_src) << 5) | r_src;
            var dregs: [16]u5 = undefined;
            var ok = r_dst < 31 and r_src < 31 and r_dst != r_src and
                ((body[17].word == want_add_dst and body[18].word == want_add_src) or
                    (body[17].word == want_add_src and body[18].word == want_add_dst));
            var seen_mask: u32 = (@as(u32, 1) << r_dst) | (@as(u32, 1) << r_src) | (@as(u32, 1) << 31);
            for (0..8) |g| {
                if (!ok) break;
                const ws = body[1 + g * 2].word;
                const wl = body[2 + g * 2].word;
                const want_stnp_hi: u32 = 0xa800_0000 | ((0x60 + @as(u32, @intCast(g * 2))) << 15);
                const want_ldp_hi: u32 = 0xa940_0000 | ((@as(u32, @intCast(g * 2))) << 15);
                if ((ws & 0xffff_8000) != want_stnp_hi or (wl & 0xffff_8000) != want_ldp_hi or
                    @as(u5, @truncate((ws >> 5) & 0x1f)) != r_dst or @as(u5, @truncate((wl >> 5) & 0x1f)) != r_src)
                {
                    ok = false;
                    break;
                }
                const ra: u5 = @truncate(ws & 0x1f);
                const rb: u5 = @truncate((ws >> 10) & 0x1f);
                if (ra != @as(u5, @truncate(wl & 0x1f)) or rb != @as(u5, @truncate((wl >> 10) & 0x1f))) {
                    ok = false;
                    break;
                }
                const m_ab = (@as(u32, 1) << ra) | (@as(u32, 1) << rb);
                if (ra == rb or (seen_mask & m_ab) != 0) {
                    ok = false;
                    break;
                }
                seen_mask |= m_ab;
                dregs[g * 2] = ra;
                dregs[g * 2 + 1] = rb;
            }
            if (ok) {
                if (dry_run) return true;
                b.block(.void);
                const fb_nest = b.nest;
                // Require (xD & 0xfff) == 256, (xS & 0xfff) == 128, budget >= 620, and SMP poll == 0
                ctx.getX(r_dst);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.i32Const(256);
                b.i32Ne();
                ctx.getX(r_src);
                b.i32WrapI64();
                b.i32Const(0xfff);
                b.i32And();
                b.i32Const(128);
                b.i32Ne();
                b.i32Or();
                b.localGet(EmitCtx.p_budget);
                b.i32Const(620);
                b.i32LtS();
                b.i32Or();
                if (ctx.smp_active) {
                    b.localGet(EmitCtx.p_jit);
                    b.i32Load(2, off_jit_smp_poll_ptr);
                    b.i32AtomicLoad(2, 0);
                    b.i32Or();
                }
                b.brIfCold(b.nest - fb_nest);

                // Probe/fill dst page (xD - 256) and src page (xS - 128)
                ctx.getX(r_dst);
                b.u64Const(256);
                b.i64Sub();
                b.localSet(EmitCtx.l_va);
                emitFastPathTlbLookupOrFillEl(ctx, true, false, fb_nest);
                b.localSet(EmitCtx.l_hoist_ptr0); // h_dst_page

                ctx.getX(r_src);
                b.u64Const(128);
                b.i64Sub();
                b.localSet(EmitCtx.l_va);
                emitFastPathTlbLookupOrFillEl(ctx, false, false, fb_nest);
                b.localSet(EmitCtx.l_hoist_ptr0 + 1); // h_src_page

                // Bail if same physical page (h_dst_page == h_src_page)
                b.localGet(EmitCtx.l_hoist_ptr0);
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                b.i32Eq();
                b.brIfCold(b.nest - fb_nest);

                // 1. Store incoming 128B (dregs[0..16]) to h_dst_page[0..128)
                inline for (0..16) |ri| {
                    b.localGet(EmitCtx.l_hoist_ptr0);
                    ctx.getX(dregs[ri]);
                    b.i64Store(3, ri * 8);
                }
                // 2. Copy 29 * 128 = 3712 bytes: h_src_page[128..3840) -> h_dst_page[128..3840)
                b.localGet(EmitCtx.l_hoist_ptr0);
                b.i32Const(128);
                b.i32Add();
                b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                b.i32Const(128);
                b.i32Add();
                b.i32Const(3712);
                b.memoryCopy();
                // 3. Reload outgoing 128B (dregs[0..16]) from h_src_page[3840..3968)
                inline for (0..16) |ri| {
                    b.localGet(EmitCtx.l_hoist_ptr0 + 1);
                    b.i64Load(3, 3840 + ri * 8);
                    ctx.setX(dregs[ri]);
                }
                // 4. Advance xD += 3840, xS += 3840, budget -= 600, l_nzcv = 0 -> fall into 31st iter!
                ctx.getX(r_dst);
                b.u64Const(3840);
                b.i64Add();
                ctx.setX(r_dst);

                ctx.getX(r_src);
                b.u64Const(3840);
                b.i64Add();
                ctx.setX(r_src);

                b.localGet(EmitCtx.p_budget);
                b.i32Const(600);
                b.i32Sub();
                b.localSet(EmitCtx.p_budget);

                b.i32Const(0);
                b.localSet(EmitCtx.l_nzcv);
                b.end(); // $fallback
                return true;
            }
        }
    }

    // Pattern 10: Linux kernel `memcpy` forward 64-byte `STP`/`LDP X` software-pipelined loop (EL1):
    //   stp xA,xB,[xD,#16]; ldp xA,xB,[xS,#16]; stp xC,xD,[xD,#32]; ldp xC,xD,[xS,#32];
    //   stp xE,xF,[xD,#48]; ldp xE,xF,[xS,#48]; stp xG,xH,[xD,#64]!; ldp xG,xH,[xS,#64]!;
    //   subs xN, xN, #64; b.hi self
    if (body.len == 9 and blk.term == .branch_cond and blk.cond == 8) {
        const w_sub = body[8].word;
        if ((w_sub & 0xffff_fc00) == 0xf101_0000 and
            (body[0].word & 0xffff_8000) == 0xa901_0000 and (body[1].word & 0xffff_8000) == 0xa941_0000 and
            (body[2].word & 0xffff_8000) == 0xa902_0000 and (body[3].word & 0xffff_8000) == 0xa942_0000 and
            (body[4].word & 0xffff_8000) == 0xa903_0000 and (body[5].word & 0xffff_8000) == 0xa943_0000 and
            (body[6].word & 0xffff_8000) == 0xa984_0000 and (body[7].word & 0xffff_8000) == 0xa9c4_0000)
        {
            const r_dst: u5 = @truncate((body[0].word >> 5) & 0x1f);
            const r_src: u5 = @truncate((body[1].word >> 5) & 0x1f);
            const r_cnt: u5 = @truncate(w_sub & 0x1f);
            const r_cnt_rn: u5 = @truncate((w_sub >> 5) & 0x1f);
            var dregs: [8]u5 = undefined;
            var ok = r_dst < 31 and r_src < 31 and r_cnt < 31 and r_cnt == r_cnt_rn and
                r_dst != r_src and r_dst != r_cnt and r_src != r_cnt;
            var seen_mask: u32 = (@as(u32, 1) << r_dst) | (@as(u32, 1) << r_src) | (@as(u32, 1) << r_cnt) | (@as(u32, 1) << 31);
            for (0..4) |g| {
                if (!ok) break;
                const ws = body[g * 2].word;
                const wl = body[g * 2 + 1].word;
                if (@as(u5, @truncate((ws >> 5) & 0x1f)) != r_dst or @as(u5, @truncate((wl >> 5) & 0x1f)) != r_src) {
                    ok = false;
                    break;
                }
                const ra: u5 = @truncate(ws & 0x1f);
                const rb: u5 = @truncate((ws >> 10) & 0x1f);
                if (ra != @as(u5, @truncate(wl & 0x1f)) or rb != @as(u5, @truncate((wl >> 10) & 0x1f))) {
                    ok = false;
                    break;
                }
                const m_ab = (@as(u32, 1) << ra) | (@as(u32, 1) << rb);
                if (ra == rb or (seen_mask & m_ab) != 0) {
                    ok = false;
                    break;
                }
                seen_mask |= m_ab;
                dregs[g * 2] = ra;
                dregs[g * 2 + 1] = rb;
            }
            if (ok) {
                if (dry_run) return true;
                emitPipelined64GprCopyFastPath(ctx, blk.pc, r_dst, r_src, r_cnt, dregs, false, false, 10, 16);
                return true;
            }
        }
    }

    // Pattern 11: 32 bytes a round by general registers, counted down by one, as
    // VioletOS copies pictures (4.6 MB, twice for each one an app presents):
    //   [prfm;] ldp xA, xB, [xS], #16; ldp xC, xD, [xS], #16
    //   stp xA, xB, [xD], #16; stp xC, xD, [xD], #16; subs rN, rN, #1; b.ne self
    const copy = if (body.len == 6 and (body[0].word & 0xffc0_0000) == 0xf980_0000) body[1..] else body;
    if (copy.len == 5 and blk.term == .branch_cond and blk.cond == 1 and (copy[4].word & 0x7fff_fc00) == 0x7100_0400) {
        const r_src: u5 = @truncate(copy[0].word >> 5);
        const r_dst: u5 = @truncate(copy[2].word >> 5);
        const r_cnt: u5 = @truncate(copy[4].word);
        const cnt64 = copy[4].word >> 31 != 0;
        var data: [4]u5 = undefined;
        var used: u32 = 1 << 31;
        var ok = @as(u5, @truncate(copy[4].word >> 5)) == r_cnt;
        for (0..2) |half| {
            data[half * 2] = @truncate(copy[half].word);
            data[half * 2 + 1] = @truncate(copy[half].word >> 10);
            const regs = copy[half].word & 0x7c1f;
            ok = ok and copy[half].word == (0xa8c1_0000 | (@as(u32, r_src) << 5) | regs) and
                copy[half + 2].word == (0xa881_0000 | (@as(u32, r_dst) << 5) | regs);
        }
        for ([_]u5{ r_src, r_dst, r_cnt } ++ data) |r| {
            const bit = @as(u32, 1) << r;
            ok = ok and used & bit == 0;
            used |= bit;
        }
        if (ok) {
            if (!dry_run) emitPairCopyFastPath(ctx, blk, r_dst, r_src, r_cnt, cnt64, data);
            return true;
        }
    }

    return false;
}

/// Pattern 11 of emitBulkMemSelfLoopFastPath. Leaves the last round, and those
/// that cross a page, to the loop.
fn emitPairCopyFastPath(ctx: *EmitCtx, blk: *const Block, r_dst: u5, r_src: u5, r_cnt: u5, cnt64: bool, data: [4]u5) void {
    const insns_per_round: i32 = @intCast(blk.exec_len);
    const b = &ctx.buf;
    b.block(.void);
    const fb_nest = b.nest;
    b.loop(.void);
    const fast_nest = b.nest;

    // l_t64_0 = the rounds before the last: at least 2, and few enough for SUBS
    // to leave the flags of a small positive number.
    ctx.getX(r_cnt);
    if (!cnt64) {
        b.u64Const(0xffff_ffff);
        b.i64And();
    }
    b.u64Const(1);
    b.i64Sub();
    b.localTee(EmitCtx.l_t64_0);
    b.u64Const(2);
    b.i64Sub();
    b.u64Const(0x7fff_fffc);
    b.i64GtU();
    emitFastPathBusy(ctx, 2 * insns_per_round);
    b.i32Or();
    b.brIfCold(b.nest - fb_nest);

    // l_t32_0 = the rounds to do at once, l_t32_1 their bytes
    b.localGet(EmitCtx.l_t64_0);
    b.i32WrapI64();
    b.localSet(EmitCtx.l_t32_0);
    ctx.getX(r_src);
    b.localSet(EmitCtx.l_t64_2);
    emitClampToPage(ctx, EmitCtx.l_t64_2, 5);
    ctx.getX(r_dst);
    b.localSet(EmitCtx.l_t64_3);
    emitClampToPage(ctx, EmitCtx.l_t64_3, 5);
    b.localGet(EmitCtx.p_budget);
    b.i32Const(insns_per_round);
    b.i32DivU();
    emitClampTo(ctx);
    b.localGet(EmitCtx.l_t32_0);
    b.i32Const(2);
    b.i32LtU();
    b.brIfCold(b.nest - fb_nest);
    b.localGet(EmitCtx.l_t32_0);
    b.i32Const(5);
    b.i32Shl();
    b.localSet(EmitCtx.l_t32_1);

    b.localGet(EmitCtx.l_t64_2);
    b.localSet(EmitCtx.l_va);
    emitFastPathTlbLookupOrFill(ctx, false, fb_nest);
    b.localSet(EmitCtx.l_hoist_ptr0);
    b.localGet(EmitCtx.l_t64_3);
    b.localSet(EmitCtx.l_va);
    emitFastPathTlbLookupOrFill(ctx, true, fb_nest);
    b.localSet(EmitCtx.l_hoist_ptr0 + 1);
    emitFastPathNoOverlap(ctx, fb_nest);

    b.localGet(EmitCtx.l_hoist_ptr0 + 1);
    b.localGet(EmitCtx.l_hoist_ptr0);
    b.localGet(EmitCtx.l_t32_1);
    b.memoryCopy();

    // What the last of these rounds had in its registers
    b.localGet(EmitCtx.l_hoist_ptr0);
    b.localGet(EmitCtx.l_t32_1);
    b.i32Add();
    b.i32Const(32);
    b.i32Sub();
    b.localSet(EmitCtx.l_t32_2);
    inline for (0..4) |i| {
        b.localGet(EmitCtx.l_t32_2);
        b.i64Load(3, i * 8);
        ctx.setX(data[i]);
    }
    inline for (.{ r_src, r_dst }) |r| {
        ctx.getX(r);
        b.localGet(EmitCtx.l_t32_1);
        b.i64ExtendI32U();
        b.i64Add();
        ctx.setX(r);
    }
    b.localGet(EmitCtx.l_t64_0);
    b.localGet(EmitCtx.l_t32_0);
    b.i64ExtendI32U();
    b.i64Sub();
    b.u64Const(1);
    b.i64Add();
    ctx.setX(r_cnt);
    b.u32Const(0x2000_0000);
    b.localSet(EmitCtx.l_nzcv);
    emitFastPathRoundsDone(ctx, insns_per_round, blk.pc);
    b.br(b.nest - fast_nest);
    b.end(); // $fast
    b.end(); // $fallback
}

fn emitSelfLoopBody(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry, cl_info: *const ClusterInfo, cur_cluster: usize) void {
    const b = &ctx.buf;
    const blk_entries = entries[blk.insn_start .. blk.insn_start + blk.insn_len];
    const body = entries[blk.insn_start .. blk.insn_start + blk.insn_len - 1];
    const has_bulk_fast = !ctx.hoists_active and emitBulkMemSelfLoopFastPath(ctx, blk, blk_entries, true);
    const defer_plan = if (has_bulk_fast) DeferredLoopPlan{} else predictDeferredLoopFlags(body, ctx.hoists_active);

    ctx.materializeFlags();
    if (defer_plan.use_deferred) {
        b.i32Const(0);
        b.localSet(EmitCtx.l_fl_pending);
    }

    var fall_nest: u32 = 0;
    if (blk.term != .branch_uncond) {
        b.block(.void); // $fall
        fall_nest = b.nest;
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

    if (has_bulk_fast) {
        _ = emitBulkMemSelfLoopFastPath(ctx, blk, blk_entries, false);
    }
    const saved_ism_b = ctx.inline_slow_mem;
    const saved_coal_b = ctx.allow_coalesce;
    if (has_bulk_fast) {
        ctx.inline_slow_mem = true;
        ctx.allow_coalesce = false;
    }
    emitBlockBody(ctx, blk, entries);
    ctx.inline_slow_mem = saved_ism_b;
    ctx.allow_coalesce = saved_coal_b;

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
        b.i32Const(@intCast(blk.exec_len));
        b.i32Sub();
        b.localTee(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        b.brIfHot(b.nest - loop_nest);
        ctx.emitEnsureFlagsMaterializedCold();
        b.u64Const(blk.taken_pc);
        b.localSet(EmitCtx.l_npc);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.localSet(EmitCtx.l_exit_reason);
        ctx.emitBrExit();
        b.end(); // $L
    } else {
        // Split single-latch conditional self-loop:
        //   1. `cbz`/`b.eq $fall` (ZERO `cset`, ZERO `i32.and`, ZERO `l_t32_0`!)
        //   2. `subs wBudget, wBudget, #N; b.gt $L` (ZERO per-iteration `poll_flags` memory load!)
        const saved_fl = ctx.saveFlags();
        emitTermCondInverted(ctx, blk);
        b.brIf(b.nest - fall_nest);

        if (use_defer_backedge) {
            b.i32Const(1);
            b.localSet(EmitCtx.l_fl_pending);
        } else if (ctx.flag_state != .materialized and bodyMayNeedFlagsOrExit(body, ctx.hoists_active)) {
            ctx.emitEnsureFlagsMaterializedCold();
        }
        b.localGet(EmitCtx.p_budget);
        b.i32Const(@intCast(blk.exec_len));
        b.i32Sub();
        b.localTee(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        b.brIfHot(b.nest - loop_nest);

        // Cold budget/SMP safepoint exit
        ctx.emitEnsureFlagsMaterializedCold();
        b.u64Const(blk.taken_pc);
        b.localSet(EmitCtx.l_npc);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.localSet(EmitCtx.l_exit_reason);
        ctx.emitBrExit();
        b.end(); // $L
        b.end(); // $fall

        // Fallthrough (executed once on loop exit)
        ctx.restoreFlags(saved_fl);
        b.localGet(EmitCtx.p_budget);
        b.i32Const(@intCast(blk.exec_len));
        b.i32Sub();
        b.localSet(EmitCtx.p_budget);
        if (blk.fall_bb >= 0 and cl_info.multi and cl_info.cl_of[@intCast(blk.fall_bb)] != cur_cluster) {
            emitClusterTransfer(ctx, @intCast(blk.fall_bb), blk.fall_pc, cl_info);
        } else {
            emitExternalExit(ctx, blk.fall_pc);
        }
    }
    ctx.deferred_loop_state = .materialized;
    ctx.deferred_loop_imm = null;
}

/// Emit cross-EL 2-way `Xfer` `return_call_indirect` after an inline `SVC` (to EL1)
/// or inline `ERET` (to EL0), or publish `ExitReason.fallback_exit` and return `p_budget`.
/// Precondition: all guest registers spilled, `cpu.current_el` & `cpu.block_validity` &
/// `jit.cur_el` updated to `target_el`, `l_npc` set to target PC.
fn emitCrossElXferOrExit(ctx: *EmitCtx, target_el: u2) void {
    const b = &ctx.buf;
    emitWebKitOmgAccount(ctx);
    if (ctx.has_tail_call) {
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        if (ctx.smp_active) {
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_smp_poll_ptr);
            b.i32AtomicLoad(2, 0);
            b.i32Eqz();
            b.i32And();
        }
        b.ifHot(.void);

        // l_t32_0 = jit + (xferSetIndex(l_npc) << 6) via Fibonacci multiplicative hash (4-way 64B set, 7 ops)
        comptime std.debug.assert(rt.xfer_ways == 4 and @sizeOf(rt.XferEntry) == 16);
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_npc);
        b.i32WrapI64();
        b.u32Const(rt.xfer_hash_mul);
        b.i32Mul();
        b.i32Const(32 - rt.xfer_bits - 6);
        b.i32ShrU();
        b.u32Const(@intCast(rt.xfer_mask << 6));
        b.i32And();
        b.i32Add();
        b.localSet(EmitCtx.l_t32_0);

        // Compute exact target `el_gen = xfer_gen_{el0,el1} | target_mode_bits` matching `WasmJit.currentModeBits`!
        const fpcr_bits: u32 = (if (ctx.fpcr_rn) @as(u32, 1 << 5) else 0) | (if (ctx.fpcr_fz) @as(u32, 1 << 6) else 0);
        if (target_el == 1) {
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_xfer_gen_el1);
            b.u32Const(0x19 | fpcr_bits); // el=1 | uci=1 | uct=1 | fpcr_rn | fpcr_fz
            b.i32Or();
            b.localGet(EmitCtx.p_cpu);
            b.i32Load(2, off_cpu_sctlr_el1);
            b.i32Const(1);
            b.i32ShrU();
            b.i32Const(4); // (sctlr.SA [bit 3]) << 2
            b.i32And();
            b.i32Or();
            b.localSet(EmitCtx.l_t32_1);
        } else {
            b.localGet(EmitCtx.p_cpu);
            b.i32Load(2, off_cpu_sctlr_el1);
            b.localTee(EmitCtx.l_t32_3);
            b.i32Const(2);
            b.i32ShrU();
            b.i32Const(4); // (sctlr.SA0 [bit 4]) << 2
            b.i32And();
            b.localGet(EmitCtx.l_t32_3);
            b.i32Const(23);
            b.i32ShrU();
            b.i32Const(8); // (sctlr.UCI [bit 26]) << 3
            b.i32And();
            b.i32Or();
            b.localGet(EmitCtx.l_t32_3);
            b.i32Const(11);
            b.i32ShrU();
            b.i32Const(16); // (sctlr.UCT [bit 15]) << 4
            b.i32And();
            b.i32Or();
            if (fpcr_bits != 0) {
                b.u32Const(fpcr_bits);
                b.i32Or();
            }
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_xfer_gen_el0);
            b.i32Or();
            b.localSet(EmitCtx.l_t32_1);
        }

        // Probe Ways 0..3 -> direct cross-EL `return_call_indirect`!
        b.i32Const(0);
        b.localSet(EmitCtx.l_t32_2);

        inline for (0..rt.xfer_ways) |w| {
            const base_off: u32 = off_jit_xfer + @as(u32, @intCast(w * 16));
            if (w > 0) b.else_();
            b.localGet(EmitCtx.l_t32_0);
            b.i64Load(3, base_off);
            b.localGet(EmitCtx.l_npc);
            b.i64Eq();
            b.localGet(EmitCtx.l_t32_0);
            b.i32Load(2, base_off + 12);
            b.localGet(EmitCtx.l_t32_1);
            b.i32Eq();
            b.i32And();
            b.if_(.void);
            b.localGet(EmitCtx.l_t32_0);
            b.i32Load(2, base_off + 8);
            b.localSet(EmitCtx.l_t32_2);
        }
        inline for (0..rt.xfer_ways) |_| {
            b.end();
        }

        b.localGet(EmitCtx.l_t32_2);
        b.ifHot(.void);
        emitRegionJump(ctx);
        b.end();

        b.end(); // if (budget > 0 && smp_poll == 0)
    }

    // Xfer miss / budget <= 0 / smp_poll != 0: hand back to `runChunk` via `fallback_exit`!
    b.localGet(EmitCtx.p_jit);
    b.u32Const(rt.ExitReason.fallback_exit);
    b.i32Store(2, off_jit_exit_reason);
    b.localGet(EmitCtx.p_cpu);
    b.localGet(EmitCtx.l_npc);
    b.i64Store(3, off_cpu_pc);
    b.localGet(EmitCtx.p_jit);
    b.localGet(EmitCtx.l_npc);
    b.i64Store(3, off_jit_exit_pc);
    b.localGet(EmitCtx.p_jit);
    b.u64Const(ctx.entry_pc);
    b.i64Store(3, off_jit_fault_entry_pc);
    b.localGet(EmitCtx.p_budget);
    b.return_();
}

/// Inline architectural fast paths for `SVC #imm16` (EL0 -> EL1) and `ERET` (EL1 -> EL0t)
/// with direct cross-EL `Xfer` `return_call_indirect` (eliminates ~20M `helperStepOne` exits!).
/// Returns `true` if handled (falling back cleanly to `emitFallbackStep` on rare edge cases).
fn emitFastExceptionTerm(ctx: *EmitCtx, pc: u64, insn: u32) bool {
    if (comptime cpu_profile_options.runtime_debug_trace_enabled) return false;
    const b = &ctx.buf;

    // 1. `SVC #imm16` at EL0 (`ctx.el == 0`, `(insn & 0xffe0_001f) == 0xd400_0001`)
    if (ctx.el == 0 and (insn & 0xffe0_001f) == 0xd400_0001) {
        ctx.materializeFlags();
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_vbar_el1);
        b.localTee(EmitCtx.l_t64_0);
        b.u64Const(0);
        b.i64Ne();
        b.if_(.void);

        ctx.emitSpillRegsOnly();
        // SPSR gets the flags, also in a region that itself neither reads nor sets any: those
        // of the region before it may still be parked.
        if (ctx.others_park and !ctx.mem_home and !ctx.uses_nzcv_in and !ctx.writes_nzcv) ctx.emitLoadNzcv();
        // Clear exclusive monitor
        b.localGet(EmitCtx.p_cpu);
        b.i32Const(0);
        b.i32Store8(off_cpu_exclusive_valid);
        b.localGet(EmitCtx.p_cpu);
        b.u64Const(0);
        b.i64Store(3, off_cpu_exclusive_addr);
        b.localGet(EmitCtx.p_cpu);
        b.i32Const(0);
        b.i32Store8(off_cpu_exclusive_size);

        // esr_el1 = (0x15 << 26) | (1 << 25) | imm16
        const esr_val: u64 = 0x5600_0000 | @as(u64, (insn >> 5) & 0xffff);
        b.localGet(EmitCtx.p_cpu);
        b.u64Const(esr_val);
        b.i64Store(3, off_cpu_esr_el1);

        // elr_el1 = pc + 4
        b.localGet(EmitCtx.p_cpu);
        b.u64Const(pc +% 4);
        b.i64Store(3, off_cpu_elr_el1);

        // spsr_el1 = cpu.nzcv | (cpu.dit << 24) | (cpu.daif & 0x3c0) | 0
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_cpu);
        b.i32Load(2, off_cpu_nzcv);
        b.i64ExtendI32U();
        b.localGet(EmitCtx.p_cpu);
        b.i32Load8U(off_cpu_dit);
        b.i64ExtendI32U();
        b.i64Const(24);
        b.i64Shl();
        b.i64Or();
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_daif);
        b.localTee(EmitCtx.l_t64_1);
        b.u64Const(0x3c0);
        b.i64And();
        b.i64Or();
        b.i64Store(3, off_cpu_spsr_el1);

        // daif |= 0x3c0
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_1);
        b.u64Const(0x3c0);
        b.i64Or();
        b.i64Store(3, off_cpu_daif);

        // current_el = 1, block_validity = (block_generation << 2) | 1, jit.cur_el = 1
        b.localGet(EmitCtx.p_cpu);
        b.i32Const(1);
        b.i32Store8(off_cpu_current_el);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_block_generation);
        b.i64Const(2);
        b.i64Shl();
        b.u64Const(1);
        b.i64Or();
        b.i64Store(3, off_cpu_block_validity);
        b.localGet(EmitCtx.p_jit);
        b.i32Const(1);
        b.i32Store(2, off_jit_cur_el);

        // l_npc = vbar_el1 + 0x400
        b.localGet(EmitCtx.l_t64_0);
        b.u64Const(0x400);
        b.i64Add();
        b.localSet(EmitCtx.l_npc);

        emitCrossElXferOrExit(ctx, 1);

        b.else_();
        ctx.emitFallbackStep(pc, insn);
        b.end();
        return true;
    }

    // 2. `ERET` at EL1 -> EL0t (`ctx.el == 1`, `insn == 0xd69f_03e0`)
    if (ctx.el == 1 and insn == 0xd69f_03e0) {
        ctx.materializeFlags();
        // Fast-path guard:
        //   (spsr_el1 & 0xf) == 0  &&  ((cpacr_el1 >> 20) & 3) == 3  &&
        //   elr_el1 canonical      &&  !irq_pending_now  &&  (!smp || smp_poll == 0)
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_spsr_el1);
        b.localTee(EmitCtx.l_t64_0);
        b.u64Const(0xf);
        b.i64And();
        b.i64Eqz();

        b.localGet(EmitCtx.p_cpu);
        b.i32Load(2, off_cpu_cpacr_el1);
        b.i32Const(20);
        b.i32ShrU();
        b.i32Const(3);
        b.i32And();
        b.i32Const(3);
        b.i32Eq();
        b.i32And();

        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_elr_el1);
        b.localTee(EmitCtx.l_t64_1);
        b.localGet(EmitCtx.l_t64_1);
        b.i64Const(8);
        b.i64Shl();
        b.i64Const(8);
        b.i64ShrS();
        b.i64Eq();
        b.i32And();

        if (ctx.smp_active) {
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_smp_irq_sig_ptr);
            b.i32AtomicLoad(2, 0);
            b.localGet(EmitCtx.p_cpu);
            b.i64Load(3, off_cpu_icc_pmr_el1);
            b.i32WrapI64();
            b.i32GeU();
            b.i32And();

            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_smp_poll_ptr);
            b.i32AtomicLoad(2, 0);
            b.i32Eqz();
            b.i32And();
        } else {
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_up_irq_pending);
            b.i32Eqz();
            b.i32And();
        }

        b.if_(.void);

        ctx.emitSpillRegsOnly();
        // Restore nzcv, dit, daif from spsr_el1 (`l_t64_0`)
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_0);
        b.i32WrapI64();
        b.u32Const(0xf000_0000);
        b.i32And();
        b.i32Store(2, off_cpu_nzcv);

        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_0);
        b.i64Const(24);
        b.i64ShrU();
        b.i32WrapI64();
        b.i32Const(1);
        b.i32And();
        b.i32Store8(off_cpu_dit);

        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.l_t64_0);
        b.u64Const(0x3c0);
        b.i64And();
        b.i64Store(3, off_cpu_daif);

        // current_el = 0, block_validity = user_block_generation << 2, jit.cur_el = 0
        b.localGet(EmitCtx.p_cpu);
        b.i32Const(0);
        b.i32Store8(off_cpu_current_el);
        b.localGet(EmitCtx.p_cpu);
        b.localGet(EmitCtx.p_cpu);
        b.i64Load(3, off_cpu_user_block_generation);
        b.i64Const(2);
        b.i64Shl();
        b.i64Store(3, off_cpu_block_validity);
        b.localGet(EmitCtx.p_jit);
        b.i32Const(0);
        b.i32Store(2, off_jit_cur_el);

        // l_npc = elr_el1
        b.localGet(EmitCtx.l_t64_1);
        b.localSet(EmitCtx.l_npc);

        emitCrossElXferOrExit(ctx, 0);

        b.else_();
        ctx.emitFallbackStep(pc, insn);
        b.end();
        return true;
    }

    return false;
}

/// Load `X[reg]` into `l_npc` applying `AArch64.BranchAddr` Top-Byte-Ignore (`TCR_EL1.TBI0`/`TBI1`).
fn emitLoadBranchRegTarget(ctx: *EmitCtx, reg: u5) void {
    const b = &ctx.buf;
    ctx.getX(reg);
    b.localTee(EmitCtx.l_npc);
    b.i64Const(8);
    b.i64Shl();
    b.i64Const(8);
    b.i64ShrS();
    b.localTee(EmitCtx.l_t64_0);
    b.localGet(EmitCtx.l_npc);
    b.i64Ne();
    b.if_(.void);
    b.localGet(EmitCtx.p_cpu);
    b.i64Load(3, off_cpu_tcr_el1);
    b.i64Const(37);
    b.localGet(EmitCtx.l_npc);
    b.i64Const(55);
    b.i64ShrU();
    b.i64Const(1);
    b.i64And();
    b.i64Add();
    b.i64ShrU();
    b.i64Const(1);
    b.i64And();
    b.i32WrapI64();
    b.if_(.void);
    b.localGet(EmitCtx.l_t64_0);
    b.localSet(EmitCtx.l_npc);
    b.end();
    b.end();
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
    if (ctx.mem_home and blk.term != .exit_step) {
        emitLinkFirst(ctx, blk);
        ctx.flushX(0xffff_ffff);
        if (ctx.v_in_cpu) ctx.flushV(0xffff_ffff);
    }
    switch (blk.term) {
        .fallthrough => emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster),
        .branch_uncond => emitSingleTargetEdge(ctx, blk.taken_bb, blk.taken_pc, cl_info, cur_cluster),
        .branch_link => {
            if (!ctx.mem_home) {
                b.u64Const(blk.fall_pc);
                ctx.setX(30);
            }
            emitExternalExit(ctx, blk.taken_pc);
        },
        .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
            const pending = ctx.saveFlags();
            if (ctx.mem_home) ctx.emitParkFlags();
            emitTermCond(ctx, blk);
            const saved_fl = if (ctx.mem_home) EmitCtx.parked_flags else pending;
            ctx.restoreFlags(saved_fl);
            b.if_(.void);
            _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, true);
            emitSingleTargetEdge(ctx, blk.taken_bb, blk.taken_pc, cl_info, cur_cluster);
            b.else_();
            ctx.restoreFlags(saved_fl);
            _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, false);
            emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster);
            b.end();
        },
        .branch_reg => {
            if (!ctx.mem_home) emitLoadBranchRegTarget(ctx, blk.reg);
            if (blk.cond == 1 and !ctx.mem_home) { // BLR writes X30 AFTER reading Xn
                b.u64Const(blk.fall_pc);
                ctx.setX(30);
            }
            ctx.emitEnsureFlagsMaterializedCold();
            ctx.emitBrChain(null);
        },
        .exit_step => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            if (!emitFastExceptionTerm(ctx, term_e.pc, term_e.word)) {
                ctx.emitFallbackStep(term_e.pc, term_e.word);
            }
            emitSingleTargetEdge(ctx, blk.fall_bb, blk.fall_pc, cl_info, cur_cluster);
        },
    }
}

/// What a branch does before it leaves the block for good: finds its target and links.
fn emitLinkFirst(ctx: *EmitCtx, blk: *const Block) void {
    if (blk.term == .branch_reg) emitLoadBranchRegTarget(ctx, blk.reg);
    if (blk.term == .branch_link or (blk.term == .branch_reg and blk.cond == 1)) {
        ctx.buf.u64Const(blk.fall_pc);
        ctx.setX(30);
    }
}

/// How the block that an edge leads to finds the guest state (`mem_home`).
const EdgeNeeds = struct {
    /// Registers that may stay ahead of `cpu`.
    keeps: u32 = 0,
    keeps_v: u32 = 0,
    /// The block takes flags as they are, or sets them before anything needs them.
    flags: bool = true,
};

fn edgeNeeds(ctx: *const EmitCtx, target_bb: i16, cl_info: *const ClusterInfo, cfl: *const ClusterFlagInfo, inner_h: usize, in_inner: bool) EdgeNeeds {
    if (target_bb < 0) return .{};
    const pos: usize = cl_info.pos_of[@intCast(target_bb)];
    const single = cfl.single_pred_fwd[pos];
    const stays = in_inner and (pos == inner_h or (single and cfl.in_inner[pos] == inner_h));
    return .{ .keeps = if (stays) ctx.loop_dirty else 0, .keeps_v = if (stays) ctx.loop_v_dirty else 0, .flags = !single and !cfl.head_dead[pos] };
}

/// An edge between two blocks of a region whose state is in `cpu` between blocks.
fn emitHomeEdge(
    ctx: *EmitCtx,
    target_bb: i16,
    target_pc: u64,
    cur_pos: usize,
    cl_info: *const ClusterInfo,
    dispatch_nest: u32,
    bb_nest: *const [max_blocks]u32,
    cfl: *ClusterFlagInfo,
    inner_loop_h: usize,
    inner_loop_nest: u32,
) void {
    const b = &ctx.buf;
    if (target_bb < 0) return emitExternalExit(ctx, target_pc);
    const target_pos: usize = cl_info.pos_of[@intCast(target_bb)];
    const need = edgeNeeds(ctx, target_bb, cl_info, cfl, inner_loop_h, inner_loop_nest != 0);
    if (target_pos > cur_pos) {
        ctx.emitStoreX(ctx.x_dirty & ~need.keeps);
        if (ctx.v_in_cpu) ctx.emitStoreV(ctx.vs.dirty & ~need.keeps_v);
        if (cfl.single_pred_fwd[target_pos]) {
            cfl.fwd_v[target_pos] = ctx.vs;
            cfl.fwd_v[target_pos].dirty &= need.keeps_v;
            cfl.fwd_flags[target_pos] = ctx.saveFlags();
            cfl.fwd_valid[target_pos] = ctx.x_valid;
            cfl.fwd_dirty[target_pos] = ctx.x_dirty & need.keeps;
        } else if (need.flags) ctx.emitParkFlags();
        b.br(b.nest - bb_nest[target_pos]);
        return;
    }
    const direct = inner_loop_nest != 0 and target_pos == inner_loop_h;
    if (!direct) {
        ctx.emitStoreX(ctx.x_dirty);
        if (ctx.v_in_cpu) ctx.emitStoreV(ctx.vs.dirty);
        if (need.flags) ctx.emitParkFlags();
    }
    b.localGet(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32GtS();
    b.ifHot(.void);
    if (direct) {
        ctx.emitStoreX(ctx.x_dirty & ~need.keeps);
        ctx.emitLoadX(ctx.loop_valid & ~ctx.x_valid);
        if (ctx.v_in_cpu) {
            ctx.emitStoreV(ctx.vs.dirty & ~need.keeps_v);
            ctx.emitLoadV(ctx.loop_v);
        }
        if (need.flags) ctx.emitParkFlags();
        b.br(b.nest - inner_loop_nest);
    } else {
        b.i32Const(@intCast(target_pos));
        b.localSet(EmitCtx.l_bb);
        b.br(b.nest - dispatch_nest);
    }
    b.else_();
    if (direct) {
        ctx.emitStoreX(ctx.x_dirty);
        if (ctx.v_in_cpu) ctx.emitStoreV(ctx.vs.dirty);
    }
    if (direct or !need.flags) ctx.emitParkFlags();
    b.u64Const(target_pc);
    b.localSet(EmitCtx.l_npc);
    b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
    b.localSet(EmitCtx.l_exit_reason);
    b.br(b.nest - ctx.exit_base);
    b.end();
}

/// Ends a block of a region whose state is in `cpu` between blocks: what every way
/// out needs is stored once, ahead of the branch.
fn emitHomeBranch(
    ctx: *EmitCtx,
    blk: *const Block,
    cur_pos: usize,
    cl_info: *const ClusterInfo,
    dispatch_nest: u32,
    bb_nest: *const [max_blocks]u32,
    cfl: *ClusterFlagInfo,
    inner_loop_h: usize,
    inner_loop_nest: u32,
) void {
    const b = &ctx.buf;
    emitLinkFirst(ctx, blk);
    const in_inner = inner_loop_nest != 0;
    switch (blk.term) {
        .fallthrough, .branch_uncond, .branch_link => {
            const taken = blk.term != .fallthrough;
            emitHomeEdge(ctx, if (taken) blk.taken_bb else blk.fall_bb, if (taken) blk.taken_pc else blk.fall_pc, cur_pos, cl_info, dispatch_nest, bb_nest, cfl, inner_loop_h, inner_loop_nest);
        },
        .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
            const t = edgeNeeds(ctx, blk.taken_bb, cl_info, cfl, inner_loop_h, in_inner);
            const f = edgeNeeds(ctx, blk.fall_bb, cl_info, cfl, inner_loop_h, in_inner);
            ctx.flushX(~(t.keeps | f.keeps));
            if (ctx.v_in_cpu) ctx.flushV(~(t.keeps_v | f.keeps_v));
            const pending = ctx.saveFlags();
            const park_first = t.flags and f.flags;
            if (park_first) ctx.emitParkFlags();
            emitTermCond(ctx, blk);
            b.if_(.void);
            const at_edge = if (park_first) EmitCtx.parked_flags else pending;
            ctx.restoreFlags(at_edge);
            if (t.flags) _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, true);
            emitHomeEdge(ctx, blk.taken_bb, blk.taken_pc, cur_pos, cl_info, dispatch_nest, bb_nest, cfl, inner_loop_h, inner_loop_nest);
            b.else_();
            ctx.restoreFlags(at_edge);
            if (f.flags) _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, false);
            emitHomeEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, dispatch_nest, bb_nest, cfl, inner_loop_h, inner_loop_nest);
            b.end();
        },
        else => unreachable,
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
    cfl: *ClusterFlagInfo,
    natural_no_bb: bool,
    inner_loop_h: usize,
    inner_loop_nest: u32,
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

    if (is_backedge) {
        const direct_inner = (inner_loop_nest != 0 and target_pos == inner_loop_h);
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        b.ifHot(.void);
        if (!cfl.head_dead[target_pos]) {
            ctx.emitEnsureFlagsMaterializedCold();
        }
        if (direct_inner) {
            b.br(b.nest - inner_loop_nest);
        } else {
            if (!natural_no_bb) {
                b.i32Const(@intCast(target_pos));
                b.localSet(EmitCtx.l_bb);
            }
            b.br(b.nest - dispatch_nest);
        }
        b.else_();
        // Cold exit to runChunk ALWAYS materializes exact architectural NZCV!
        ctx.emitEnsureFlagsMaterializedCold();
        b.u64Const(target_pc);
        b.localSet(EmitCtx.l_npc);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.localSet(EmitCtx.l_exit_reason);
        ctx.emitBrExit();
        b.end();
    } else {
        if (cfl.single_pred_fwd[target_pos]) {
            // Forward lazy-flag carry: zero materialization on hot edge!
            cfl.fwd_flags[target_pos] = ctx.saveFlags();
        } else if (!cfl.head_dead[target_pos]) {
            ctx.emitEnsureFlagsMaterializedCold();
        }
        // Direct structured forward branch straight to `$b_{target_pos}` (bypasses br_table!)
        b.br(b.nest - bb_nest[target_pos]);
    }
}

fn edgeIsHeadDead(target_bb: i16, cl_info: *const ClusterInfo, cur_cluster: usize, cfl: *const ClusterFlagInfo) bool {
    if (target_bb < 0) return false;
    const gbi: usize = @intCast(target_bb);
    if (cl_info.multi and cl_info.cl_of[gbi] != cur_cluster) return false;
    return cfl.head_dead[cl_info.pos_of[gbi]];
}

fn emitIndirectTargetIf(
    ctx: *EmitCtx,
    target_pos: usize,
    target_pc: u64,
    cur_pos: usize,
    dispatch_nest: u32,
    bb_nest: *const [max_blocks]u32,
) void {
    const b = &ctx.buf;
    b.localGet(EmitCtx.l_npc);
    b.u64Const(target_pc);
    b.i64Eq();
    b.if_(.void);
    if (target_pos > cur_pos) {
        b.br(b.nest - bb_nest[target_pos]);
    } else {
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        b.ifHot(.void);
        b.i32Const(@intCast(target_pos));
        b.localSet(EmitCtx.l_bb);
        b.br(b.nest - dispatch_nest);
        b.else_();
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.localSet(EmitCtx.l_exit_reason);
        ctx.emitBrExit();
        b.end();
    }
    b.end();
}

const IndirectTarget = struct {
    pc: u64,
    pos: usize,
};

fn emitIndirectBinSearch(
    ctx: *EmitCtx,
    cands: []const IndirectTarget,
    cur_pos: usize,
    dispatch_nest: u32,
    bb_nest: *const [max_blocks]u32,
) void {
    const b = &ctx.buf;
    if (cands.len == 0) return;
    if (cands.len <= 2) {
        for (cands) |c| emitIndirectTargetIf(ctx, c.pos, c.pc, cur_pos, dispatch_nest, bb_nest);
        return;
    }
    const mid = cands.len / 2;
    b.localGet(EmitCtx.l_npc);
    b.u64Const(cands[mid].pc);
    b.i64LtU();
    b.if_(.void);
    emitIndirectBinSearch(ctx, cands[0..mid], cur_pos, dispatch_nest, bb_nest);
    b.else_();
    emitIndirectBinSearch(ctx, cands[mid..], cur_pos, dispatch_nest, bb_nest);
    b.end();
}

fn emitBlockTerminatorMulti(
    ctx: *EmitCtx,
    blk: *const Block,
    cur_pos: usize,
    cl_blocks: []const usize,
    all_blocks: []const Block,
    entries: []const InsnEntry,
    cl_info: *const ClusterInfo,
    cur_cluster: usize,
    dispatch_nest: u32,
    bb_nest: *const [max_blocks]u32,
    cfl: *ClusterFlagInfo,
    ind_info: *const IndirectInfo,
    natural_no_bb: bool,
    inner_loop_h: usize,
    inner_loop_nest: u32,
) void {
    const b = &ctx.buf;
    if (ctx.mem_home) switch (blk.term) {
        .branch_reg => {
            emitLinkFirst(ctx, blk);
            ctx.flushX(0xffff_ffff);
            if (ctx.v_in_cpu) ctx.flushV(0xffff_ffff);
        },
        .exit_step => {},
        else => return emitHomeBranch(ctx, blk, cur_pos, cl_info, dispatch_nest, bb_nest, cfl, inner_loop_h, inner_loop_nest),
    };
    switch (blk.term) {
        .fallthrough => emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest, cfl, natural_no_bb, inner_loop_h, inner_loop_nest),
        .branch_uncond => emitInternalEdge(ctx, blk.taken_bb, blk.taken_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest, cfl, natural_no_bb, inner_loop_h, inner_loop_nest),
        .branch_link => {
            b.u64Const(blk.fall_pc);
            ctx.setX(30);
            emitInternalEdge(ctx, blk.taken_bb, blk.taken_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest, cfl, natural_no_bb, inner_loop_h, inner_loop_nest);
        },
        .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
            const saved_fl = ctx.saveFlags();
            emitTermCond(ctx, blk);
            b.if_(.void);
            if (!edgeIsHeadDead(blk.taken_bb, cl_info, cur_cluster, cfl)) {
                _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, true);
            }
            emitInternalEdge(ctx, blk.taken_bb, blk.taken_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest, cfl, natural_no_bb, inner_loop_h, inner_loop_nest);
            b.else_();
            ctx.restoreFlags(saved_fl);
            if (!edgeIsHeadDead(blk.fall_bb, cl_info, cur_cluster, cfl)) {
                _ = ctx.emitKnownBranchFlagsIfAny(blk.term, blk.cond, false);
            }
            emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest, cfl, natural_no_bb, inner_loop_h, inner_loop_nest);
            b.end();
            ctx.flag_state = .materialized;
            ctx.flag_imm = null;
        },
        .branch_reg => {
            if (!ctx.mem_home) emitLoadBranchRegTarget(ctx, blk.reg);
            if (blk.cond == 1 and !ctx.mem_home) {
                b.u64Const(blk.fall_pc);
                ctx.setX(30);
            }
            ctx.emitEnsureFlagsMaterializedCold();
            if (!natural_no_bb) {
                if (blk.cond == 2 and ind_info.has_ret_target) {
                    // RET: check intra-region call-return sites (zero-spill return to caller!)
                    for (cl_blocks, 0..) |tgbi, tpos| {
                        if (ind_info.is_call_ret[tgbi]) {
                            emitIndirectTargetIf(ctx, tpos, all_blocks[tgbi].pc, cur_pos, dispatch_nest, bb_nest);
                        }
                    }
                } else if (blk.cond == 0) {
                    // BR: prioritize merged seed entries, then other enterable blocks (up to 16,
                    // including `tpos == cur_pos` for back-to-back opcodes like `LOAD_FAST -> LOAD_FAST`!).
                    // Keep linear chain when <= 4 targets (preserves hot-seed order); use balanced
                    // binary search when > 4 targets.
                    var cands: [32]IndirectTarget = undefined;
                    const most: usize = if (ind_info.br_to_seeds) cands.len else 16;
                    var n_cands: usize = 0;
                    var n_seeds: usize = 0;
                    for (cl_blocks, 0..) |tgbi, tpos| {
                        if (n_cands >= most) break;
                        if (if (ind_info.br_to_seeds) ind_info.is_br_target[tgbi] else ind_info.is_seed_entry[tgbi]) {
                            cands[n_cands] = .{ .pc = all_blocks[tgbi].pc, .pos = tpos };
                            n_cands += 1;
                            n_seeds += 1;
                        }
                    }
                    for (cl_blocks, 0..) |tgbi, tpos| {
                        if (n_cands >= most or ind_info.br_to_seeds) break;
                        if (!ind_info.is_seed_entry[tgbi] and !cfl.single_pred_fwd[tpos]) {
                            cands[n_cands] = .{ .pc = all_blocks[tgbi].pc, .pos = tpos };
                            n_cands += 1;
                        }
                    }
                    if (n_cands <= 4) {
                        for (cands[0..n_cands]) |c| emitIndirectTargetIf(ctx, c.pos, c.pc, cur_pos, dispatch_nest, bb_nest);
                    } else {
                        // Probe top 1..2 `noteHot`-merged seed targets in 1 branch first,
                        // then binary-search the remaining enterable blocks!
                        const hot_prefix: usize = if (ind_info.br_to_seeds) 0 else @min(n_seeds, 2);
                        for (cands[0..hot_prefix]) |c| emitIndirectTargetIf(ctx, c.pos, c.pc, cur_pos, dispatch_nest, bb_nest);
                        const rest = cands[hot_prefix..n_cands];
                        if (rest.len <= 3) {
                            for (rest) |c| emitIndirectTargetIf(ctx, c.pos, c.pc, cur_pos, dispatch_nest, bb_nest);
                        } else {
                            std.mem.sort(IndirectTarget, rest, {}, struct {
                                fn lt(_: void, a: IndirectTarget, b_it: IndirectTarget) bool {
                                    return a.pc < b_it.pc;
                                }
                            }.lt);
                            emitIndirectBinSearch(ctx, rest, cur_pos, dispatch_nest, bb_nest);
                        }
                    }
                } else if (blk.cond == 1 and ind_info.has_blr_target) {
                    // BLR: check merged hot seed targets (up to 6)
                    var emitted: usize = 0;
                    for (cl_blocks, 0..) |tgbi, tpos| {
                        if (emitted >= 6) break;
                        if (ind_info.is_seed_entry[tgbi]) {
                            emitIndirectTargetIf(ctx, tpos, all_blocks[tgbi].pc, cur_pos, dispatch_nest, bb_nest);
                            emitted += 1;
                        }
                    }
                }
            }
            ctx.emitBrChain(null);
        },
        .exit_step => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            if (!emitFastExceptionTerm(ctx, term_e.pc, term_e.word)) {
                ctx.emitFallbackStep(term_e.pc, term_e.word);
            }
            if (ctx.mem_home) {
                ctx.flushX(~ctx.loop_dirty);
                if (ctx.v_in_cpu) ctx.flushV(~ctx.loop_v_dirty);
                return emitHomeEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, dispatch_nest, bb_nest, cfl, inner_loop_h, inner_loop_nest);
            }
            emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, cur_pos, cl_info, cur_cluster, dispatch_nest, bb_nest, cfl, natural_no_bb, inner_loop_h, inner_loop_nest);
        },
    }
}

fn testContext(storage: []u8) EmitCtx {
    return .{
        .buf = W.Buf.init(storage),
        .el = 0,
        .sa_enabled = true,
        .has_simd = true,
        .has_tail_call = true,
        .has_relaxed_fma = true,
        .has_wide_mul = true,
        .smp_active = false,
        .helpers = .{},
    };
}

test "branch hints: a section before the code names each marked branch" {
    const testing = std.testing;
    var storage: [4096]u8 = undefined;
    var marks: [4]u32 = undefined;
    var plain_len: usize = 0;
    // Room for all marks, for some of them, for none; then a buffer that the section does not fit in.
    for ([_]usize{ 4, 2, 0, 4 }, 0..) |room, round| {
        const full = round == 3;
        var b = W.Buf.init(if (full) storage[0 .. plain_len + 20] else &storage);
        b.hints = marks[0..room];
        const code_pos = b.beginMultiModule(true, 1, 65536, 1, 3);
        const code_start = code_pos - 1;
        for (0..3) |func| {
            const body = b.beginFuncBody(1, 0, 0, 0, 0);
            if (func != 1) { // the second has no marks
                b.localGet(0);
                b.ifCold(.void);
                b.end();
                b.block(.void);
                b.localGet(1);
                b.brIfHot(0);
                b.end();
            }
            b.i32Const(0);
            b.endFuncBody(body);
        }
        b.finishMultiModule(code_pos);
        try testing.expect(!b.overflow);
        if (room == 0) plain_len = b.len;
        if (room == 0 or full) {
            try testing.expectEqual(plain_len, b.len);
            try testing.expectEqual(@as(u8, 10), b.data[code_start]);
            continue;
        }

        const leb = struct {
            fn leb(data: []const u8, at: *usize) u32 {
                var v: u32 = 0;
                var shift: u5 = 0;
                while (true) : (shift += 7) {
                    const c = data[at.*];
                    at.* += 1;
                    v |= @as(u32, c & 0x7f) << shift;
                    if (c < 0x80) return v;
                }
            }
        }.leb;
        const data = b.data[0..b.len];
        const name = "metadata.code.branch_hint";
        var at = code_start;
        try testing.expectEqual(@as(u8, 0), data[at]);
        at += 1;
        const sec_len = leb(data, &at);
        const code_at = at + sec_len;
        try testing.expectEqual(@as(u8, 10), data[code_at]);
        try testing.expectEqual(@as(u32, name.len), leb(data, &at));
        try testing.expectEqualStrings(name, data[at..][0..name.len]);
        at += name.len;

        // Where the bodies are now.
        var body_start: [3]usize = undefined;
        var c = code_at + 1;
        _ = leb(data, &c);
        const n_bodies = leb(data, &c);
        try testing.expectEqual(@as(u32, 3), n_bodies);
        for (&body_start) |*start| {
            const len = leb(data, &c);
            start.* = c;
            c += len;
        }
        try testing.expectEqual(data.len, c);

        const with_hints = leb(data, &at);
        try testing.expectEqual(@as(u32, if (room == 4) 2 else 1), with_hints);
        for (0..with_hints) |i| {
            const func = leb(data, &at);
            try testing.expectEqual(@as(u32, if (i == 0) 0 else 2), func);
            try testing.expectEqual(@as(u32, 2), leb(data, &at));
            for ([_]u8{ 0x04, 0x0d }, [_]u8{ 0, 1 }) |opcode, likely| {
                const offset = leb(data, &at);
                try testing.expectEqual(opcode, data[body_start[func] + offset]);
                try testing.expectEqual(@as(u32, 1), leb(data, &at));
                try testing.expectEqual(likely, data[at]);
                at += 1;
            }
        }
        try testing.expectEqual(code_at, at);
    }
}

test "MSR FPCR leaves flags pending: the way through that keeps the mode does not write them" {
    var storage: [4096]u8 = undefined;
    var ctx = testContext(&storage);
    ctx.writes_nzcv = true;
    for ([_]EmitCtx.FlagSnapshot{
        .{ .state = .sub64, .imm = 7, .def_state = .materialized, .def_imm = null },
        .{ .state = .ccmp_add32, .imm = null, .ccmp_def = 5, .def_state = .materialized, .def_imm = null },
        .{ .state = .materialized, .imm = null, .def_state = .logic64, .def_imm = null },
    }) |pending| {
        ctx.restoreFlags(pending);
        emitInsn(&ctx, 0x1000, 0xd51b_4400); // msr fpcr, x0
        try std.testing.expectEqual(pending, ctx.saveFlags());
    }
    try std.testing.expect(!ctx.buf.overflow);
}

/// What the code of a vector FP instruction leaves in V0, from what is in V1 and V2.
/// Null when it leaves the instruction to the interpreter.
fn testRunVecFp(insn: u32, rn: u128, rm: u128) !?u128 {
    return testRunFused(insn, 0, rn, rm, true);
}

/// The same with `rd` in V0 before, in a browser with fused operations or without.
fn testRunFused(insn: u32, rd: u128, rn: u128, rm: u128, relaxed: bool) !?u128 {
    var storage: [4096]u8 = undefined;
    var ctx = testContext(&storage);
    ctx.has_relaxed_fma = relaxed;
    const regs = EmitCtx.first_dyn_i64;
    for (0..3) |v| ctx.v_loc[v] = regs + @as(u32, @intCast(v));
    ctx.v_tmp0 = regs + 3;
    ctx.v_tmp1 = regs + 4;
    ctx.f32_loc0 = regs + 5;
    ctx.f32_loc1 = regs + 6;
    ctx.f64_loc0 = regs + 7;
    ctx.f64_loc1 = regs + 8;
    if (!relaxed) {
        ctx.fma64_loc = regs + 9;
        ctx.fma_loc = regs + 9 + emit_fp.fma_f64_locals;
    }
    emitInsn(&ctx, 0x1000, insn);
    try std.testing.expect(!ctx.buf.overflow);

    const S = @Vector(4, f32);
    const D = @Vector(2, f64);
    const L = @Vector(2, u64);
    const W4 = @Vector(4, u32);
    const mask = struct {
        fn s(v: @Vector(4, bool)) u128 {
            return @bitCast(@select(u32, v, @as(W4, @splat(~@as(u32, 0))), @as(W4, @splat(0))));
        }
        fn d(v: @Vector(2, bool)) u128 {
            return @bitCast(@select(u64, v, @as(L, @splat(~@as(u64, 0))), @as(L, @splat(0))));
        }
    };
    var locals: [regs + 9 + emit_fp.fma_f64_locals + emit_fp.fma_locals]u128 = @splat(0);
    locals[regs..][0..3].* = .{ rd, rn, rm };
    var stack: [8]u128 = undefined;
    var sp: usize = 0;
    var code: std.Io.Reader = .fixed(ctx.buf.slice());
    var last: u8 = 0;
    // Within an `if` that is not taken nothing is written. What it leaves on the stack is dropped.
    var skipped_from: ?usize = null;
    while (code.seek < code.end) {
        const opcode = try code.takeByte();
        defer last = opcode;
        switch (opcode) {
            0x20 => { // local.get
                stack[sp] = locals[try code.takeByte()];
                sp += 1;
            },
            0x21 => { // local.set
                sp -= 1;
                const local = try code.takeByte();
                if (skipped_from == null) locals[local] = stack[sp];
            },
            0x22 => { // local.tee
                const local = try code.takeByte();
                if (skipped_from == null) locals[local] = stack[sp - 1];
            },
            0x41, 0x42 => { // i32.const, i64.const
                stack[sp] = @as(u64, @bitCast(try code.takeLeb128(i64)));
                sp += 1;
            },
            0x45 => stack[sp - 1] = @intFromBool(stack[sp - 1] == 0), // i32.eqz
            0x44 => { // f64.const
                stack[sp] = try code.takeInt(u64, .little);
                sp += 1;
            },
            0x8c => stack[sp - 1] ^= 0x8000_0000, // f32.neg
            0x99 => stack[sp - 1] &= 0x7fff_ffff_ffff_ffff, // f64.abs
            0xad, 0xbd, 0xbf => {}, // i64.extend_i32_u and the two reinterpretations
            0xb6 => stack[sp - 1] = @as(u32, @bitCast(@as(f32, @floatCast(@as(f64, @bitCast(@as(u64, @truncate(stack[sp - 1])))))))), // f32.demote_f64
            0xbb => stack[sp - 1] = @as(u64, @bitCast(@as(f64, @as(f32, @bitCast(@as(u32, @truncate(stack[sp - 1]))))))), // f64.promote_f32
            0xa0, 0xa1, 0xa2, 0x64 => {
                sp -= 1;
                const x: f64 = @bitCast(@as(u64, @truncate(stack[sp - 1])));
                const y: f64 = @bitCast(@as(u64, @truncate(stack[sp])));
                stack[sp - 1] = switch (opcode) {
                    0xa0 => @as(u64, @bitCast(x + y)), // f64.add
                    0xa1 => @as(u64, @bitCast(x - y)), // f64.sub
                    0xa2 => @as(u64, @bitCast(x * y)), // f64.mul
                    else => @intFromBool(x > y), // f64.gt
                };
            },
            0x51, 0x54, 0x5b, 0x61, 0x72, 0x7c, 0x7d, 0x83, 0x84, 0x85, 0x86, 0x87 => {
                sp -= 1;
                const x: u64 = @truncate(stack[sp - 1]);
                const y: u64 = @truncate(stack[sp]);
                stack[sp - 1] = switch (opcode) {
                    0x51 => @intFromBool(x == y), // i64.eq
                    0x54 => @intFromBool(x < y), // i64.lt_u
                    0x5b => @intFromBool(@as([2]f32, @bitCast(x))[0] == @as([2]f32, @bitCast(y))[0]), // f32.eq
                    0x61 => @intFromBool(@as(f64, @bitCast(x)) == @as(f64, @bitCast(y))), // f64.eq
                    0x72 => x | y, // i32.or
                    0x7d => x -% y, // i64.sub
                    0x7c => x +% y, // i64.add
                    0x83 => x & y, // i64.and
                    0x84 => x | y, // i64.or
                    0x85 => x ^ y, // i64.xor
                    0x87 => @as(u64, @bitCast(@as(i64, @bitCast(x)) >> @intCast(y))), // i64.shr_s
                    else => x << @intCast(y), // i64.shl
                };
            },
            0x04 => { // if
                _ = try code.takeByte();
                sp -= 1;
                if (last == 0x45) {
                    if (stack[sp] != 0) return null;
                    // The way out ends with a branch out of the function.
                    while (try code.takeByte() != 0x0b) {}
                } else if (stack[sp] == 0) skipped_from = sp;
            },
            0x0b => { // end
                if (skipped_from) |before| sp = before;
                skipped_from = null;
            },
            0xfd => {
                const op = try code.takeLeb128(u32);
                if (op == 0x0c) { // v128.const
                    stack[sp] = try code.takeInt(u128, .little);
                    sp += 1;
                    continue;
                }
                if (op == 0x0d) { // i8x16.shuffle
                    const lanes: [16]u8 = (try code.takeArray(16)).*;
                    sp -= 1;
                    const from: [32]u8 = @bitCast([2]u128{ stack[sp - 1], stack[sp] });
                    var to: [16]u8 = undefined;
                    for (&to, lanes) |*byte, lane| byte.* = from[lane];
                    stack[sp - 1] = @bitCast(to);
                    continue;
                }
                if (op == 0x1d or op == 0x1f or op == 0x21) { // extract_lane of i64x2, f32x4, f64x2
                    const lane = try code.takeByte();
                    const v = stack[sp - 1];
                    stack[sp - 1] = if (op == 0x1f) @as([4]u32, @bitCast(v))[lane] else @as([2]u64, @bitCast(v))[lane];
                    continue;
                }
                if (op == 0x1e or op == 0x22) { // replace_lane of i64x2, f64x2
                    const lane = try code.takeByte();
                    sp -= 1;
                    var v: [2]u64 = @bitCast(stack[sp - 1]);
                    v[lane] = @truncate(stack[sp]);
                    stack[sp - 1] = @bitCast(v);
                    continue;
                }
                if (op == 0x20) { // f32x4.replace_lane
                    const lane = try code.takeByte();
                    sp -= 1;
                    var v: [4]u32 = @bitCast(stack[sp - 1]);
                    v[lane] = @truncate(stack[sp]);
                    stack[sp - 1] = @bitCast(v);
                    continue;
                }
                if (op == 0x52) { // v128.bitselect
                    sp -= 2;
                    stack[sp - 1] = (stack[sp - 1] & stack[sp + 1]) | (stack[sp] & ~stack[sp + 1]);
                    continue;
                }
                const one: ?u128 = one: {
                    const v = stack[sp - 1];
                    const s: S = @bitCast(v);
                    const d: D = @bitCast(v);
                    break :one switch (op) {
                        0x4d => ~v,
                        0x53 => @intFromBool(v != 0),
                        0x5e => @bitCast([4]f32{ @floatCast(d[0]), @floatCast(d[1]), 0, 0 }),
                        0x5f => @bitCast([2]f64{ s[0], s[1] }),
                        0xe1 => @bitCast(-s),
                        0xec => @bitCast(@abs(d)),
                        0xed => @bitCast(-d),
                        else => null,
                    };
                };
                if (one) |v| {
                    stack[sp - 1] = v;
                    continue;
                }
                if (op == 0xa3 or op == 0xc3) { // i32x4.all_true, i64x2.all_true
                    const lanes: u128 = stack[sp - 1];
                    stack[sp - 1] = @intFromBool(if (op == 0xa3)
                        @reduce(.And, @as(@Vector(4, u32), @bitCast(lanes)) != @as(@Vector(4, u32), @splat(0)))
                    else
                        @reduce(.And, @as(@Vector(2, u64), @bitCast(lanes)) != @as(@Vector(2, u64), @splat(0))));
                    continue;
                }
                const operands: usize = if (op >= 0x105 and op <= 0x108) 3 else 2;
                sp -= operands;
                const a = stack[sp];
                const b = stack[sp + 1];
                const s: [2]S = .{ @bitCast(a), @bitCast(b) };
                const d: [2]D = .{ @bitCast(a), @bitCast(b) };
                const w: [2]W4 = .{ @bitCast(a), @bitCast(b) };
                const l: [2]L = .{ @bitCast(a), @bitCast(b) };
                stack[sp] = switch (op) {
                    0x37 => mask.s(w[0] == w[1]),
                    0x3a => mask.s(w[0] < w[1]),
                    0x41 => mask.s(s[0] == s[1]),
                    0x47 => mask.d(d[0] == d[1]),
                    0x49 => mask.d(d[0] < d[1]),
                    0x4a => mask.d(d[0] > d[1]),
                    0x4c => mask.d(d[0] >= d[1]),
                    0x4e => a & b,
                    0x50 => a | b,
                    0x51 => a ^ b,
                    0xab => @bitCast(w[0] << @splat(@as(u5, @intCast(b)))),
                    0xb1 => @bitCast(w[0] -% w[1]),
                    0xcc => @bitCast(@as(@Vector(2, i64), @bitCast(l[0])) >> @splat(@as(u6, @intCast(b)))),
                    0xce => @bitCast(l[0] +% l[1]),
                    0xd1 => @bitCast(l[0] -% l[1]),
                    0xf0 => @bitCast(d[0] + d[1]),
                    0xe5 => @bitCast(s[0] - s[1]),
                    0xe6 => @bitCast(s[0] * s[1]),
                    0xf1 => @bitCast(d[0] - d[1]),
                    0xf2 => @bitCast(d[0] * d[1]),
                    0x105 => @bitCast(@mulAdd(S, s[0], s[1], @bitCast(stack[sp + 2]))),
                    0x106 => @bitCast(@mulAdd(S, -s[0], s[1], @bitCast(stack[sp + 2]))),
                    0x107 => @bitCast(@mulAdd(D, d[0], d[1], @bitCast(stack[sp + 2]))),
                    0x108 => @bitCast(@mulAdd(D, -d[0], d[1], @bitCast(stack[sp + 2]))),
                    else => return error.UnknownSimdOp,
                };
                sp += 1;
            },
            else => return error.UnknownOp,
        }
    }
    return locals[regs];
}

test "FMADD, FMLA and FMLS without fused operations of the browser round once" {
    // Numbers whose sums and products come to lie in the middle between two others, and beside it.
    const pick = struct {
        fn number(comptime F: type, random: std.Random, near: i32) F {
            const digits = std.math.floatMantissaBits(F) + 1;
            const U = @Int(.unsigned, digits);
            const bits: U = switch (random.uintLessThan(u8, 6)) {
                0 => 1,
                1 => random.uintLessThan(U, 16),
                2 => (@as(U, 1) << (digits - 1)) | random.uintLessThan(U, 4),
                3 => std.math.maxInt(U) - random.uintLessThan(U, 4),
                4 => (@as(U, 1) << (digits - 1)) | (@as(U, 1) << random.uintLessThan(std.math.Log2Int(U), digits - 1)),
                else => random.int(U),
            };
            const value = std.math.scalbn(@as(F, @floatFromInt(bits)), near + random.intRangeAtMost(i32, -4, 4));
            return if (random.boolean()) -value else value;
        }
    }.number;
    var prng: std.Random.DefaultPrng = .init(0x7e1f);
    const random = prng.random();
    var left: usize = 0;
    const Form = struct { insn: u32, lanes: usize, can_subtract: bool = true };
    inline for (.{ f32, f64 }, .{
        [_]Form{
            .{ .insn = 0x4e22_cc20, .lanes = 4 }, // fmla v0.4s, v1.4s, v2.4s
            .{ .insn = 0x0e22_cc20, .lanes = 2 }, // fmla v0.2s, v1.2s, v2.2s
            .{ .insn = 0x5f82_1020, .lanes = 1, .can_subtract = false }, // fmla s0, s1, v2.s[0]
            .{ .insn = 0x1f02_0020, .lanes = 1, .can_subtract = false }, // fmadd s0, s1, s2, s0
        },
        [_]Form{
            .{ .insn = 0x4e62_cc20, .lanes = 2 }, // fmla v0.2d, v1.2d, v2.2d
            .{ .insn = 0x5fc2_1020, .lanes = 1, .can_subtract = false }, // fmla d0, d1, v2.d[0]
            .{ .insn = 0x1f42_0020, .lanes = 1, .can_subtract = false }, // fmadd d0, d1, d2, d0
        },
    }) |F, forms| {
        const digits = std.math.floatMantissaBits(F) + 1;
        const lowest = std.math.floatExponentMin(F) - digits;
        const V = @Vector(16 / @sizeOf(F), F);
        for (0..60_000) |round| {
            // How far apart c and the product are, and how small they are.
            const at: i32 = if (round % 3 == 0) @divTrunc(lowest, 2) else random.intRangeAtMost(i32, -digits, 0);
            const apart = random.intRangeAtMost(i32, -2 * digits - 2, digits + 2);
            var lanes: [3][16 / @sizeOf(F)]F = undefined;
            for (&lanes[0], &lanes[1], &lanes[2]) |*a, *b, *c| {
                a.* = pick(F, random, at);
                b.* = pick(F, random, at);
                c.* = if (random.uintLessThan(u8, 8) == 0) -a.* * b.* else pick(F, random, 2 * at + digits + apart);
                // The product is a hair less than half of the smallest float, too little for the double that is
                // the sum: that lies in the middle between two floats.
                if (F == f32 and random.uintLessThan(u8, 16) == 0) {
                    a.* = 0x1.000002p-75;
                    b.* = if (random.boolean()) 0x1.fffffcp-76 else -0x1.fffffcp-76;
                    c.* = std.math.scalbn(@as(f32, @floatFromInt((1 << 22) + random.uintLessThan(u32, 16))), -149);
                }
            }
            const a: V = lanes[0];
            const b: V = lanes[1];
            const c: V = lanes[2];
            const form = forms[random.uintLessThan(usize, forms.len)];
            const minus = form.can_subtract and random.boolean();
            const insn = form.insn | if (minus) @as(u32, 1 << 23) else 0; // fmls
            const got = try testRunFused(insn, @bitCast(c), @bitCast(a), @bitCast(b), false) orelse {
                left += 1;
                continue;
            };
            // Not @mulAdd: on a host without the instruction it rounds twice.
            var expected: [16 / @sizeOf(F)]F = @splat(0);
            for (expected[0..form.lanes], lanes[0][0..form.lanes], lanes[1][0..form.lanes], lanes[2][0..form.lanes]) |*e, x, y, z| {
                e.* = aarch64_cpu.mulAddExact(F, if (minus) -x else x, y, z);
            }
            std.testing.expectEqual(@as(u128, @bitCast(expected)), got) catch |err| {
                std.debug.print("{x}: {any} * {any} + {any}\n", .{ insn, a, b, c });
                return err;
            };
        }
    }
    // Only products of doubles near the ends of their range are left to the interpreter.
    try std.testing.expect(left < 25_000);
}

test "FRSQRTS rounds after halving: 3 - a*b may overflow where its half does not" {
    const vec4s = 0x4ea2_fc20; // frsqrts v0.4s, v1.4s, v2.4s
    const vec2d = 0x4ee2_fc20; // frsqrts v0.2d, v1.2d, v2.2d
    const s = struct {
        fn s(lanes: [4]f32) u128 {
            return @bitCast(lanes);
        }
    }.s;
    const d = struct {
        fn d(lanes: [2]f64) u128 {
            return @bitCast(lanes);
        }
    }.d;
    try std.testing.expectEqual(s(.{ 0.5, 1.5, 0, -0x1p126 }), try testRunVecFp(vec4s, s(.{ 2, 0, 1, 0x1p126 }), s(.{ 1, 9, 3, 2 })));
    try std.testing.expectEqual(d(.{ 0.5, -0x1p1022 }), try testRunVecFp(vec2d, d(.{ 2, 0x1p1022 }), d(.{ 1, 2 })));
    // -0x1p127 and -0x1p1023, which the interpreter finds; not an infinity.
    try std.testing.expectEqual(null, try testRunVecFp(vec4s, s(.{ 2, 0, 1, 0x1p127 }), s(.{ 1, 9, 3, 2 })));
    try std.testing.expectEqual(null, try testRunVecFp(vec2d, d(.{ 2, 0x1p1023 }), d(.{ 1, 2 })));
}

test "FCVTN2 finds Vd in its local on both ways through, after SHA-1 code left it in scalars" {
    var storage: [2][4096]u8 = undefined;
    var code: [2][]const u8 = undefined;
    for (&storage, &code, 0..) |*buf, *slice, written| {
        var ctx = testContext(buf);
        ctx.v_loc[5] = 0;
        ctx.v_loc[6] = 1;
        ctx.v_tmp0 = 2;
        ctx.v_tmp1 = 3;
        ctx.sha1_sc_base = 4;
        ctx.sha1_sc_reg[0] = 5;
        ctx.sha1_sc_dirty = 1;
        if (written == 1) ctx.flushAllSha1Scalar();
        emitInsn(&ctx, 0x1000, 0x4e61_68c5); // fcvtn2 v5.4s, v6.2d
        try std.testing.expectEqual(0, ctx.sha1_sc_dirty);
        try std.testing.expect(!ctx.buf.overflow);
        slice.* = ctx.buf.slice();
    }
    try std.testing.expectEqualSlices(u8, code[1], code[0]);
}
