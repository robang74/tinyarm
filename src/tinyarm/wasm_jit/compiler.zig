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
const off_cpu_sp_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "sp_el0");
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
const off_jit_exit_reason: u32 = @offsetOf(rt.WasmJit, "exit_reason");
const off_jit_faulted: u32 = @offsetOf(rt.WasmJit, "faulted");
const off_jit_xfer_gen: u32 = @offsetOf(rt.WasmJit, "xfer_gen");
const off_jit_xfer: u32 = @offsetOf(rt.WasmJit, "xfer");
const off_jit_smp_epoch_ptr: u32 = @offsetOf(rt.WasmJit, "smp_epoch_ptr");
const off_jit_smp_tlb_req_ptr: u32 = @offsetOf(rt.WasmJit, "smp_tlb_req_ptr");
const off_jit_smp_stop_ptr: u32 = @offsetOf(rt.WasmJit, "smp_stop_ptr");
const off_jit_seen_epoch: u32 = @offsetOf(rt.WasmJit, "seen_epoch");
const off_jit_seen_tlb_req: u32 = @offsetOf(rt.WasmJit, "seen_tlb_req");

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
    start_decoded_epoch: u64,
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

const InsnKind = enum(u8) {
    normal,
    set_lr,
    skip_if,
};

const InsnEntry = struct {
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

pub const EmitCtx = struct {
    // Parameter locals (0..3)
    pub const p_cpu: u32 = 0;
    pub const p_mem: u32 = 1;
    pub const p_jit: u32 = 2;
    pub const p_budget: u32 = 3;

    // Fixed i32 locals (4..15, count = 12)
    pub const l_nzcv: u32 = 4;
    pub const l_bb: u32 = 5;
    pub const l_hptr: u32 = 6;
    pub const l_tlbe: u32 = 7;
    pub const l_t32_0: u32 = 8;
    pub const l_t32_1: u32 = 9;
    pub const l_t32_2: u32 = 10;
    pub const l_t32_3: u32 = 11;
    pub const l_hoist_ptr0: u32 = 12;
    pub const n_fixed_i32: u32 = 12;

    // Fixed i64 locals (16..27, count = 12)
    pub const l_npc: u32 = 16;
    pub const l_fl_a: u32 = 17;
    pub const l_fl_b: u32 = 18;
    pub const l_fl_r: u32 = 19;
    pub const l_t64_0: u32 = 20;
    pub const l_t64_1: u32 = 21;
    pub const l_t64_2: u32 = 22;
    pub const l_t64_3: u32 = 23;
    pub const l_va: u32 = 24;
    pub const l_vpage: u32 = 25;
    pub const l_hoist_tag0: u32 = 26;
    pub const l_hoist_tag1: u32 = 27;
    pub const first_dyn_i64: u32 = 28;
    pub const n_fixed_i64: u32 = 12;

    buf: W.Buf,
    el: u2,
    sa_enabled: bool,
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
    v_loc: [32]u32 = @splat(0xffff_ffff),
    v_mask: u32 = 0,

    // Compile-time lazy flag state
    flag_state: FlagState = .materialized,
    flags_dirty: bool = false,

    // Nesting tracking for clean exit branches from anywhere
    exit_label_depth: u32 = 0,
    nest: u32 = 0,

    // Active loop-invariant hoists (only set while emitting fast hoisted self-loop)
    hoists: [max_hoists]HoistInfo = undefined,
    hoist_count: u8 = 0,
    hoists_active: bool = false,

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

    pub fn emitMaterializeExplicit(self: *EmitCtx, state: FlagState) void {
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
                b.localGet(l_fl_a);
                b.localGet(l_fl_b);
                b.i64GeU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = (((a ^ b) & (a ^ r)) >> 63) << 28
                b.localGet(l_fl_a);
                b.localGet(l_fl_b);
                b.i64Xor();
                b.localGet(l_fl_a);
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
                b.localGet(l_fl_a);
                b.i32WrapI64();
                b.localGet(l_fl_b);
                b.i32WrapI64();
                b.i32GeU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                b.localGet(l_fl_a);
                b.i32WrapI64();
                b.localGet(l_fl_b);
                b.i32WrapI64();
                b.i32Xor();
                b.localGet(l_fl_a);
                b.i32WrapI64();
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
                b.localGet(l_fl_a);
                b.i64LtU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                // V = ((~(a ^ b) & (a ^ r)) >> 63) << 28
                b.localGet(l_fl_a);
                b.localGet(l_fl_b);
                b.i64Xor();
                b.i64Const(-1);
                b.i64Xor();
                b.localGet(l_fl_a);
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
                b.localGet(l_fl_a);
                b.i32WrapI64();
                b.i32LtU();
                b.i32Const(29);
                b.i32Shl();
                b.i32Or();
                b.localGet(l_fl_a);
                b.i32WrapI64();
                b.localGet(l_fl_b);
                b.i32WrapI64();
                b.i32Xor();
                b.i32Const(-1);
                b.i32Xor();
                b.localGet(l_fl_a);
                b.i32WrapI64();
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
        if (self.flag_state == .materialized) return;
        self.emitMaterializeExplicit(self.flag_state);
        self.flag_state = .materialized;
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
            switch (cond) {
                0 => { b.localGet(l_fl_r); b.i64Eqz(); return; }, // EQ (lets V8 DCE l_fl_a/l_fl_b!)
                1 => { b.localGet(l_fl_r); b.i64Const(0); b.i64Ne(); return; }, // NE
                2 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64GeU(); return; }, // HS/CS
                3 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64LtU(); return; }, // LO/CC
                4 => { b.localGet(l_fl_r); b.i64Const(0); b.i64LtS(); return; }, // MI
                5 => { b.localGet(l_fl_r); b.i64Const(0); b.i64GeS(); return; }, // PL
                8 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64GtU(); return; }, // HI
                9 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64LeU(); return; }, // LS
                10 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64GeS(); return; }, // GE
                11 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64LtS(); return; }, // LT
                12 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64GtS(); return; }, // GT
                13 => { b.localGet(l_fl_a); b.localGet(l_fl_b); b.i64LeS(); return; }, // LE
                else => {},
            }
        } else if (self.flag_state == .sub32) {
            switch (cond) {
                0 => { b.localGet(l_fl_r); b.i64Eqz(); return; },
                1 => { b.localGet(l_fl_r); b.i64Const(0); b.i64Ne(); return; },
                2 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32GeU(); return; },
                3 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32LtU(); return; },
                4 => { b.localGet(l_fl_r); b.i32WrapI64(); b.i32Const(0); b.i32LtS(); return; },
                5 => { b.localGet(l_fl_r); b.i32WrapI64(); b.i32Const(0); b.i32GeS(); return; },
                8 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32GtU(); return; },
                9 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32LeU(); return; },
                10 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32GeS(); return; },
                11 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32LtS(); return; },
                12 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32GtS(); return; },
                13 => { b.localGet(l_fl_a); b.i32WrapI64(); b.localGet(l_fl_b); b.i32WrapI64(); b.i32LeS(); return; },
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

    pub fn emitSpillAll(self: *EmitCtx) void {
        const b = &self.buf;
        self.materializeFlags();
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
        if (self.has_simd and self.v_mask != 0) {
            for (0..32) |v| {
                if (self.v_loc[v] != 0xffff_ffff) {
                    b.localGet(p_cpu);
                    b.localGet(self.v_loc[v]);
                    b.v128Store(4, off_cpu_vregs + @as(u32, @intCast(v)) * 16);
                }
            }
        }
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
    }

    /// Spill ALL live architectural state and return immediately with `ExitReason.fault`
    /// at `pc` so `WasmJit.runChunk` re-executes `pc` via exact reference `stepInstructionHot`!
    pub fn emitFaultExit(self: *EmitCtx, pc: u64) void {
        const b = &self.buf;
        // Save lazy flag state cleanly for the caller (this runs inside a conditional `if`)
        const saved_state = self.flag_state;
        self.emitSpillAll();
        self.flag_state = saved_state;
        b.localGet(p_cpu);
        b.u64Const(pc);
        b.i64Store(3, off_cpu_pc);
        b.localGet(p_jit);
        b.u64Const(pc);
        b.i64Store(3, off_jit_exit_pc);
        b.localGet(p_jit);
        b.u32Const(rt.ExitReason.fault);
        b.i32Store(2, off_jit_exit_reason);
        b.localGet(p_jit);
        b.i32Const(1);
        b.i32Store(2, off_jit_faulted);
        b.localGet(p_budget);
        b.return_();
    }

    /// Spill ALL live architectural state and exit cleanly with `ExitReason.smp_event`
    /// at `next_pc` so `runForWithHooks` services pending SMP code/TLB invalidations.
    pub fn emitSmpSyncExit(self: *EmitCtx, next_pc: u64) void {
        const b = &self.buf;
        const saved_state = self.flag_state;
        self.emitSpillAll();
        self.flag_state = saved_state;
        b.localGet(p_cpu);
        b.u64Const(next_pc);
        b.i64Store(3, off_cpu_pc);
        b.localGet(p_jit);
        b.u64Const(next_pc);
        b.i64Store(3, off_jit_exit_pc);
        b.localGet(p_jit);
        b.u32Const(rt.ExitReason.smp_event);
        b.i32Store(2, off_jit_exit_reason);
        b.localGet(p_budget);
        b.i32Const(1);
        b.i32Sub();
        b.return_();
    }

    /// Inline fallback to `helperStepOne(cpu, mem, pc, insn)` for any instruction
    /// not emitted natively. Keeps running inside the compiled region if helper returns 0!
    pub fn emitFallbackStep(self: *EmitCtx, pc: u64, insn: u32) void {
        const b = &self.buf;
        self.emitSpillAll();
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

fn decodeTerm(pc: u64, insn: u32) struct { is_term: bool, kind: TermKind, cond: u4, reg: u5, bit_pos: u6, is64: bool, taken_pc: u64 } {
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
    // Exception / Privilege / Barrier-that-may-wait / MSR (except NZCV) -> terminate block after step_one!
    // Note: DSB and ISB are pure architectural barriers (never fault) and execute inline!
    if ((insn & 0xff00_0000) == 0xd400_0000 or // SVC/HVC/SMC/BRK/HLT
        insn == 0xd69f_03e0 or // ERET
        insn == 0xd503_207f or // WFI
        insn == 0xd503_205f or // WFE
        ((insn & 0xfff8_0000) == 0xd508_0000) or // SYS (IC/TLBI/AT/DC except DC CVAU & DC ZVA)
        ((insn & 0xfff0_0000) == 0xd510_0000)) // MSR (except NZCV handled inline!)
    {
        // Exceptions to exit_step: DC CVAU, DC ZVA, MSR NZCV are handled inline!
        if ((insn & 0xffff_ffe0) == 0xd50b_7b20 or
            (insn & 0xffff_ffe0) == 0xd50b_7420 or
            (insn & 0xffff_ffe0) == 0xd51b_4200)
        {
            return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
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

fn recordCodePage(paddrs: *[max_code_pages]u64, count: *u8, pa_page: u64) bool {
    for (paddrs[0..count.*]) |p| {
        if (p == pa_page) return true;
    }
    if (count.* >= max_code_pages) return false;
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

/// Conservative register usage scan across all instructions in the region.
fn scanUsage(ctx: *EmitCtx, entries: []const InsnEntry, blocks: []const Block) void {
    var x_mask: u32 = 0;
    var x_write: u32 = 0;
    var v_mask: u32 = 0;
    var uses_nzcv = false;
    var writes_nzcv = false;
    var uses_tpidr = false;

    for (entries) |entry| {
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
                v_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r5) | (@as(u32, 1) << r10) | (@as(u32, 1) << r16);
            }
            // FMOV / SCVTF / FCVTZS / UMOV / INS / DUP also touch GPRs!
            if (r0 != 31) {
                x_mask |= @as(u32, 1) << r0;
                x_write |= @as(u32, 1) << r0;
            }
            if (r5 != 31) x_mask |= @as(u32, 1) << r5;
            // FCMP / FCSEL touch NZCV
            uses_nzcv = true;
            writes_nzcv = true;
            continue;
        }
        if (is_vec_ls) {
            if (ctx.has_simd) {
                v_mask |= (@as(u32, 1) << r0);
                // LDP/STP also touches rt2 in r10
                if ((insn & 0x3a00_0000) == 0x2800_0000) {
                    v_mask |= (@as(u32, 1) << r10);
                }
            }
            // Base register rn (may be SP = 31!) and optional index rm
            x_mask |= @as(u32, 1) << r5;
            x_write |= @as(u32, 1) << r5; // conservative for pre/post index
            if (r16 != 31) x_mask |= @as(u32, 1) << r16;
            continue;
        }

        // System instructions
        if ((insn & 0xffc0_0000) == 0xd500_0000) {
            if ((insn & 0xffff_ffe0) == 0xd53b_d040) {
                uses_tpidr = true;
                if (r0 != 31) {
                    x_mask |= @as(u32, 1) << r0;
                    x_write |= @as(u32, 1) << r0;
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

        // General integer ALU & GPR load/store: conservative register bits
        // Check if SP (bit 31) can be touched by this op
        const touches_sp_rn = is_ls or
            (insn & 0x1f80_0000) == 0x1100_0000 or // ADD/SUB imm
            (insn & 0x1f20_0000) == 0x0b20_0000; // ADD/SUB ext
        const touches_sp_rd = ((insn & 0x3f80_0000) == 0x1100_0000) or // ADD/SUB imm (S=0)
            ((insn & 0x3f20_0000) == 0x0b20_0000) or // ADD/SUB ext (S=0)
            ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) != 3); // logical imm (not ANDS)

        if (r0 != 31 or touches_sp_rd) {
            x_mask |= @as(u32, 1) << r0;
            x_write |= @as(u32, 1) << r0;
        }
        if (r5 != 31 or touches_sp_rn) {
            x_mask |= @as(u32, 1) << r5;
            if (is_ls) x_write |= @as(u32, 1) << r5; // pre/post index writeback
        }
        if (r16 != 31) {
            x_mask |= @as(u32, 1) << r16;
            if (is_ls) x_write |= @as(u32, 1) << r16; // CAS writes Rs
        }
        if (r10 != 31 and (is_ls or (insn & 0x1f00_0000) == 0x1b00_0000)) {
            x_mask |= @as(u32, 1) << r10;
            if (is_ls) x_write |= @as(u32, 1) << r10; // LDP writes Rt2
        }

        // Flag readers/writers
        if ((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) != 0) writes_nzcv = true; // ADDS/SUBS imm
        if ((insn & 0x1f00_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0) writes_nzcv = true; // ADDS/SUBS reg
        if ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) == 3) writes_nzcv = true; // ANDS imm
        if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) == 3) writes_nzcv = true; // ANDS/BICS reg
        if ((insn & 0x1fe0_fc00) == 0x1a00_0000) { // ADC/SBC
            uses_nzcv = true;
            if ((insn & 0x2000_0000) != 0) writes_nzcv = true;
        }
        if ((insn & 0x1fe0_0410) == 0x1a40_0000) { // CCMP/CCMN
            uses_nzcv = true;
            writes_nzcv = true;
        }
        if ((insn & 0x1fe0_0800) == 0x1a80_0000) uses_nzcv = true; // CSEL/CSINC/CSINV/CSNEG
    }
    _ = blocks;

    ctx.x_read_mask = x_mask;
    ctx.x_write_mask = x_write;
    ctx.uses_nzcv_in = uses_nzcv;
    ctx.writes_nzcv = writes_nzcv;
    ctx.v_mask = v_mask;

    var next_i64: u32 = EmitCtx.first_dyn_i64;
    for (0..32) |r| {
        if (((x_mask >> @intCast(r)) & 1) != 0) {
            ctx.x_loc[r] = next_i64;
            next_i64 += 1;
        }
    }
    if (uses_tpidr) {
        ctx.tpidr_loc = next_i64;
        next_i64 += 1;
    }
    var next_v128: u32 = next_i64;
    if (ctx.has_simd and v_mask != 0) {
        for (0..32) |v| {
            if (((v_mask >> @intCast(v)) & 1) != 0) {
                ctx.v_loc[v] = next_v128;
                next_v128 += 1;
            }
        }
    }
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

    // Hot hints: NOP, YIELD, SEV, SEVL, BTI, CSDB, etc.
    if (insn == 0xd503_201f or insn == 0xd503_203f or insn == 0xd503_209f or insn == 0xd503_20bf or (insn & 0xffff_ff3f) == 0xd503_241f) {
        return;
    }
    // DMB barrier: pure memory fence in SMP, NOP on single-core!
    if ((insn & 0xffff_f0ff) == 0xd503_30bf) {
        if (ctx.smp_active) b.atomicFence();
        return;
    }
    // DSB barrier: when SMP active, wait via helperStepOne if any broadcast TLBI/IC
    // shootdown is pending; otherwise (99.9% of DSBs) pure inline atomicFence!
    if ((insn & 0xffff_f0ff) == 0xd503_309f) {
        if (ctx.smp_active) {
            ctx.materializeFlags();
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
    // ISB barrier: when SMP active, check if another core published a newer
    // decoded_epoch or TLB request; if so, exit at pc+4 to sync before next jump!
    if ((insn & 0xffff_f0ff) == 0xd503_30df) {
        if (ctx.smp_active) {
            b.atomicFence();
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_smp_epoch_ptr);
            b.i64AtomicLoad(3, 0);
            b.localGet(EmitCtx.p_jit);
            b.i64Load(3, off_jit_seen_epoch);
            b.i64Ne();
            b.localGet(EmitCtx.p_jit);
            b.i32Load(2, off_jit_smp_tlb_req_ptr);
            b.i64AtomicLoad(3, 0);
            b.localGet(EmitCtx.p_jit);
            b.i64Load(3, off_jit_seen_tlb_req);
            b.i64Ne();
            b.i32Or();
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
        ctx.flags_dirty = true;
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

/// Emit SMP poll check on loop back-edges: returns `1` on stack if an SMP
/// event (stop, TLB request, or decoded_epoch change) requires returning to the run loop.
fn emitSmpBackedgeCheck(ctx: *EmitCtx) void {
    const b = &ctx.buf;
    // Only poll every 64 back-edges using l_t32_3 counter (microsecond latency, <0.2% cost!)
    b.localGet(EmitCtx.l_t32_3);
    b.i32Const(1);
    b.i32Add();
    b.localTee(EmitCtx.l_t32_3);
    b.i32Const(63);
    b.i32And();
    b.i32Eqz();
    b.if_(.i32);
    // Check stop flag (u8 atomic load -> i32AtomicLoad8U)
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, off_jit_smp_stop_ptr);
    b.i32AtomicLoad8U(0);
    // Check decoded_epoch != seen_epoch
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, off_jit_smp_epoch_ptr);
    b.i64AtomicLoad(3, 0);
    b.localGet(EmitCtx.p_jit);
    b.i64Load(3, off_jit_seen_epoch);
    b.i64Ne();
    b.i32Or();
    // Check tlb_request != seen_tlb_req
    b.localGet(EmitCtx.p_jit);
    b.i32Load(2, off_jit_smp_tlb_req_ptr);
    b.i64AtomicLoad(3, 0);
    b.localGet(EmitCtx.p_jit);
    b.i64Load(3, off_jit_seen_tlb_req);
    b.i64Ne();
    b.i32Or();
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

        // l_t32_0 = jit + off_xfer + (((l_npc >> 2) & 1023) << 5)   (32 bytes per 2-way set)
        b.localGet(EmitCtx.p_jit);
        b.localGet(EmitCtx.l_npc);
        b.i64Const(2);
        b.i64ShrU();
        b.i32WrapI64();
        b.u32Const(@intCast(rt.xfer_mask));
        b.i32And();
        b.i32Const(5);
        b.i32Shl();
        b.i32Add();
        b.localSet(EmitCtx.l_t32_0);

        // l_t32_1 = jit.xfer_gen | el
        b.localGet(EmitCtx.p_jit);
        b.i32Load(2, off_jit_xfer_gen);
        if (ctx.el != 0) {
            b.u32Const(ctx.el);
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

/// Emit a block's exit to `target_pc` (with `exit_reason = branch_miss`) and branch to `$exit`.
fn emitExternalExit(ctx: *EmitCtx, target_pc: u64, exit_depth: u32) void {
    const b = &ctx.buf;
    // Materialize lazy flags BEFORE jumping to shared `$exit` so `emitEpilogue`
    // always spills the exact architectural NZCV computed on THIS exit path!
    if (ctx.flag_state != .materialized) {
        const saved = ctx.flag_state;
        ctx.materializeFlags();
        ctx.flag_state = saved;
    }
    b.u64Const(target_pc);
    b.localSet(EmitCtx.l_npc);
    b.localGet(EmitCtx.p_jit);
    b.u32Const(rt.ExitReason.branch_miss);
    b.i32Store(2, off_jit_exit_reason);
    b.br(exit_depth);
}

/// Emit a single basic block's body instructions (excluding terminator if terminator is a branch).
fn emitBlockBody(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry) void {
    const b = &ctx.buf;
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    var i: usize = 0;
    while (i < body_len) {
        const e = entries[blk.insn_start + i];
        switch (e.kind) {
            .normal => {
                emitInsn(ctx, e.pc, e.word);
                i += 1;
            },
            .set_lr => {
                b.u64Const(e.pc);
                ctx.setX(30);
                i += 1;
            },
            .skip_if => {
                const t = decodeTerm(e.pc, e.word);
                const skip_n: usize = e.extra;
                const saved_fl = ctx.flag_state;
                emitCondFor(ctx, t.kind, t.cond, t.reg, t.bit_pos, t.is64);
                b.i32Eqz(); // Execute skipped body when branch is NOT taken!
                b.if_(.void);
                for (0..skip_n) |k| {
                    const se = entries[blk.insn_start + i + 1 + k];
                    emitInsn(ctx, se.pc, se.word);
                }
                // Account for the conditionally executed instructions!
                b.localGet(EmitCtx.p_budget);
                b.i32Const(@intCast(skip_n));
                b.i32Sub();
                b.localSet(EmitCtx.p_budget);
                b.end();
                ctx.flag_state = saved_fl;
                i += 1 + skip_n;
            },
        }
    }
}

/// Compile a multi-block region starting at `entry_pc` into `jit.emit_buf`.
pub fn compileRegion(
    jit: *rt.WasmJit,
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    entry_pc: u64,
    el: u2,
    sa_enabled: bool,
) ?CompileResult {
    const start_epoch = cpu.decoded_epoch;

    // 1. Discover CFG blocks via BFS starting at `entry_pc`.
    var blocks: [max_blocks]Block = undefined;
    var num_blocks: usize = 0;
    var entries: [max_region_insns]InsnEntry = undefined;
    var num_insns: usize = 0;
    var paddrs: [max_code_pages]u64 = @splat(0);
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
            if (!recordCodePage(&paddrs, &paddr_count, fetched.paddr_base)) break;
            const word = fetched.insn;

            const t = decodeTerm(cur_pc, word);
            if (t.is_term) {
                // Optimization A: Inline pure leaf `BL` callees (<= 12 insns ending in `RET X30`)!
                if (t.kind == .branch_link and b_len + 14 <= max_block_insns and num_insns + 14 <= max_region_insns) {
                    var leaf_words: [12]u32 = undefined;
                    var leaf_pcs: [12]u64 = undefined;
                    var leaf_paddrs: [4]u64 = undefined;
                    var leaf_paddr_cnt: usize = 0;
                    var leaf_len: usize = 0;
                    var leaf_ok = false;
                    var lpc = t.taken_pc;
                    while (leaf_len < 12) {
                        const lf = cpu.fetchCodeWordNoFault(mem, lpc) orelse break;
                        // Track callee physical page
                        var seen_pa = false;
                        for (leaf_paddrs[0..leaf_paddr_cnt]) |pa| {
                            if (pa == lf.paddr_base) {
                                seen_pa = true;
                                break;
                            }
                        }
                        if (!seen_pa) {
                            if (leaf_paddr_cnt >= leaf_paddrs.len) break;
                            leaf_paddrs[leaf_paddr_cnt] = lf.paddr_base;
                            leaf_paddr_cnt += 1;
                        }
                        if (lf.insn == 0xd65f_03c0) { // RET X30!
                            leaf_ok = true;
                            break;
                        }
                        const lt = decodeTerm(lpc, lf.insn);
                        if (lt.is_term or insnMayWriteX30(lf.insn)) break;
                        leaf_words[leaf_len] = lf.insn;
                        leaf_pcs[leaf_len] = lpc;
                        leaf_len += 1;
                        lpc +%= 4;
                    }
                    if (leaf_ok) {
                        // Ensure all callee code pages fit in region's `paddrs`
                        var pages_fit = true;
                        for (leaf_paddrs[0..leaf_paddr_cnt]) |pa| {
                            if (!recordCodePage(&paddrs, &paddr_count, pa)) {
                                pages_fit = false;
                                break;
                            }
                        }
                        if (pages_fit) {
                            // Emit X30 = cur_pc + 4 + callee body inline!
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
                // directly into a structured Wasm `if` inside the same block!
                if ((t.kind == .branch_cond or t.kind == .cbz or t.kind == .cbnz or t.kind == .tbz or t.kind == .tbnz) and
                    t.taken_pc > cur_pc +% 4 and t.taken_pc - (cur_pc +% 4) <= 24)
                {
                    const skip_n: usize = @intCast((t.taken_pc - (cur_pc +% 4)) >> 2);
                    if (skip_n >= 1 and skip_n <= 6 and b_len + 1 + skip_n < max_block_insns and num_insns + 1 + skip_n < max_region_insns) {
                        var sk_words: [6]u32 = undefined;
                        var sk_pcs: [6]u64 = undefined;
                        var sk_paddrs: [2]u64 = undefined;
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
                            const st = decodeTerm(spc, sf.insn);
                            if (st.is_term or insnWritesFlags(sf.insn)) {
                                sk_ok = false;
                                break;
                            }
                            var seen_pa = false;
                            for (sk_paddrs[0..sk_paddr_cnt]) |pa| {
                                if (pa == sf.paddr_base) {
                                    seen_pa = true;
                                    break;
                                }
                            }
                            if (!seen_pa) {
                                if (sk_paddr_cnt >= sk_paddrs.len) {
                                    sk_ok = false;
                                    break;
                                }
                                sk_paddrs[sk_paddr_cnt] = sf.paddr_base;
                                sk_paddr_cnt += 1;
                            }
                            sk_words[k] = sf.insn;
                            sk_pcs[k] = spc;
                            spc +%= 4;
                        }
                        if (sk_ok) {
                            var pages_fit = true;
                            for (sk_paddrs[0..sk_paddr_cnt]) |pa| {
                                if (!recordCodePage(&paddrs, &paddr_count, pa)) {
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
                                b_exec_len += 1; // Only the branch is always executed; skipped insns decrement inside `if`!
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
            .fallthrough => {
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

    // 2. Scan register usage & allocate minimal dynamic Wasm locals.
    var ctx = EmitCtx{
        .buf = W.Buf.init(&jit.emit_buf),
        .el = el,
        .sa_enabled = sa_enabled,
        .has_simd = (jit.caps & rt.cap_simd128) != 0,
        .has_tail_call = (jit.caps & rt.cap_tail_call) != 0,
        .has_relaxed_fma = (jit.caps & rt.cap_relaxed_fma) != 0,
        .has_wide_mul = (jit.caps & rt.cap_wide_mul) != 0,
        .smp_active = jit.smp_active != 0,
        .helpers = jit.helpers,
    };
    scanUsage(&ctx, entries[0..num_insns], blocks[0..num_blocks]);

    var n_dyn_i64: u32 = 0;
    for (0..32) |r| {
        if (ctx.x_loc[r] != 0xffff_ffff) n_dyn_i64 += 1;
    }
    if (ctx.tpidr_loc != 0xffff_ffff) n_dyn_i64 += 1;
    var n_dyn_v128: u32 = 0;
    if (ctx.has_simd) {
        for (0..32) |v| {
            if (ctx.v_loc[v] != 0xffff_ffff) n_dyn_v128 += 1;
        }
    }

    // 3. Emit Wasm module header!
    const shared_mem = (jit.caps & rt.cap_shared_mem) != 0;
    const frame = ctx.buf.beginModule(
        shared_mem,
        512,
        32768,
        1,
        EmitCtx.n_fixed_i32,
        EmitCtx.n_fixed_i64 + n_dyn_i64,
        n_dyn_v128,
    );
    const b = &ctx.buf;

    // Prologue: instant return on budget <= 0 (used by JS host warmup f(0,0,0,0)!)
    b.localGet(EmitCtx.p_budget);
    b.i32Const(0);
    b.i32LeS();
    b.if_(.void);
    b.i32Const(0);
    b.return_();
    b.end();

    // Load touched guest state into locals
    ctx.emitReloadAll();

    // Detect Shape B: single-block self-loop (`num_blocks == 1` and taken_bb == 0)!
    const b0 = &blocks[0];
    const is_self_loop = (num_blocks == 1) and
        (b0.term == .branch_cond or b0.term == .cbz or b0.term == .cbnz or b0.term == .tbz or b0.term == .tbnz or b0.term == .branch_uncond) and
        (b0.taken_bb == 0);

    if (is_self_loop) {
        // ---- SHAPE B: Ultra-fast Single-Block Self-Loop with Base Hoisting! ---
        const n_hoists = findLoopHoists(entries[0..num_insns], ctx.x_write_mask, ctx.has_simd, &ctx.hoists);
        ctx.hoist_count = n_hoists;

        b.block(.void); // $exit (depth 0)
        if (n_hoists > 0) {
            // Check all hoisted bases ONCE before entering the loop!
            b.i32Const(1);
            b.localSet(EmitCtx.l_t32_2); // all_ok = 1
            for (ctx.hoists[0..n_hoists]) |h| {
                // If SP alignment is active and rn == 31, require (sp & 15) == 0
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
                // Compute va_min = rn + min_off
                ctx.getXOrSp(h.rn);
                if (h.min_off != 0) {
                    b.u64Const(h.min_off);
                    b.i64Add();
                }
                b.localSet(EmitCtx.l_va);
                const span: u32 = @intCast(h.max_end - h.min_off);
                emit_mem.emitTlbProbe(&ctx, h.is_write, span);
                b.localGet(EmitCtx.l_t32_2);
                b.i32And();
                b.localTee(EmitCtx.l_t32_2);
                b.if_(.void);
                // Store host pointer for (rn + min_off) into l_hoist_ptr0 + slot!
                const tlb_off: u32 = if (h.is_write) @offsetOf(rt.WasmJit, "tlb_w") else @offsetOf(rt.WasmJit, "tlb_r");
                b.localGet(EmitCtx.l_va);
                b.localGet(EmitCtx.l_tlbe);
                b.i64Load(3, tlb_off + 8);
                b.i64Add();
                b.i32WrapI64();
                b.localSet(EmitCtx.l_hoist_ptr0 + h.slot);
                b.end();
            }
            b.localGet(EmitCtx.l_t32_2);
            b.if_(.void);
            // FAST HOISTED SELF-LOOP! (depth: loop=0, if=1, exit=2)
            ctx.hoists_active = true;
            emitSelfLoopBody(&ctx, b0, entries[0..num_insns], 2);
            ctx.hoists_active = false;
            b.else_();
            // STANDARD SELF-LOOP fallback (fills SoftTLB on iteration 1!)
            emitSelfLoopBody(&ctx, b0, entries[0..num_insns], 2);
            b.end();
        } else {
            // STANDARD SELF-LOOP (no hoists needed, e.g. pure ALU / branch loop!)
            emitSelfLoopBody(&ctx, b0, entries[0..num_insns], 1);
        }
        b.end(); // $exit
    } else if (num_blocks == 1) {
        // ---- SHAPE A: Straight-line single basic block! ----------------------
        b.block(.void); // $exit (depth 0)
        emitBlockBody(&ctx, b0, entries[0..num_insns]);
        // Decrement budget
        b.localGet(EmitCtx.p_budget);
        b.i32Const(@intCast(b0.exec_len));
        b.i32Sub();
        b.localSet(EmitCtx.p_budget);
        emitBlockTerminatorSingle(&ctx, b0, entries[0..num_insns], 0);
        b.end(); // $exit
    } else {
        // ---- SHAPE C: Multi-block region (`loop $dispatch` + `br_table`) -----
        // Materialize flags at block boundaries so all blocks see canonical l_nzcv.
        b.i32Const(0);
        b.localSet(EmitCtx.l_bb);

        b.block(.void); // $exit
        b.loop(.void); // $dispatch

        // Open N nested blocks `$b_{N-1}` .. `$b_0`
        for (0..num_blocks) |_| b.block(.void);

        // Dispatch via br_table: target `i` jumps out of `$b_i` right into block `i`'s code!
        var targets: [max_blocks]u32 = undefined;
        for (0..num_blocks) |i| targets[i] = @intCast(i);
        b.localGet(EmitCtx.l_bb);
        b.brTable(targets[0..num_blocks], 0);

        for (0..num_blocks) |bi| {
            b.end(); // close $b_bi -> land here for block `bi`!
            const blk = &blocks[bi];
            // Enclosing labels right here:
            // 0 .. (num_blocks - 2 - bi) = remaining $b_* blocks
            // (num_blocks - 1 - bi) = $dispatch (loop!)
            // (num_blocks - bi) = $exit (block!)
            const dispatch_depth: u32 = @intCast(num_blocks - 1 - bi);
            const exit_depth: u32 = @intCast(num_blocks - bi);

            ctx.flag_state = .materialized;
            emitBlockBody(&ctx, blk, entries[0..num_insns]);

            // Account for executed instructions
            b.localGet(EmitCtx.p_budget);
            b.i32Const(@intCast(blk.exec_len));
            b.i32Sub();
            b.localSet(EmitCtx.p_budget);

            emitBlockTerminatorMulti(&ctx, blk, bi, entries[0..num_insns], dispatch_depth, exit_depth);
        }

        b.end(); // $dispatch
        b.end(); // $exit
    }

    // 4. Shared epilogue + inter-module tail-call chaining!
    // Every exit path materialized lazy flags before branching to `$exit`.
    ctx.flag_state = .materialized;
    emitEpilogue(&ctx);
    ctx.buf.finishModule(frame);

    if (ctx.buf.overflow) return null;
    return .{
        .wasm_len = ctx.buf.len,
        .block_count = @intCast(num_blocks),
        .insn_count = @intCast(num_insns),
        .paddr_count = paddr_count,
        .paddrs = paddrs,
        .start_decoded_epoch = start_epoch,
    };
}

fn insnUnconditionallyWritesFlags(insn: u32) bool {
    if ((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS imm
    if ((insn & 0x1f00_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0) return true; // ADDS/SUBS reg
    if ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS imm
    if ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) == 3) return true; // ANDS/BICS reg
    return false;
}

fn bodyMayNeedFlagsOrExit(body: []const InsnEntry, hoists_active: bool) bool {
    var skip_rem: usize = 0;
    for (body) |e| {
        if (e.kind == .set_lr) continue;
        if (e.kind == .skip_if) {
            skip_rem = e.extra;
            if ((e.word & 0xff00_0010) == 0x5400_0000) return true; // B.cond reads previous iter's flags!
            continue;
        }
        const inside_skip = skip_rem > 0;
        if (inside_skip) skip_rem -= 1;
        const insn = e.word;
        const op0 = (insn >> 25) & 0xf;
        // Any instruction reading flags before flags are overwritten
        if ((insn & 0x1fe0_fc00) == 0x1a00_0000 or // ADC/SBC
            (insn & 0x1fe0_0410) == 0x1a40_0000 or // CCMP/CCMN
            (insn & 0x1fe0_0800) == 0x1a80_0000 or // CSEL/CSINC/CSINV/CSNEG
            (insn & 0xffff_ffe0) == 0xd53b_4200 or // MRS NZCV
            (insn & 0xff20_0c00) == 0x1e20_0c00) // FCSEL
        {
            return true;
        }
        // System instructions can fall back / trap
        if ((insn & 0xffc0_0000) == 0xd500_0000) return true;
        // Non-hoisted memory accesses can fault on iteration 2 before flags are rewritten
        if ((op0 & 0x5) == 0x4) {
            if (inside_skip or !hoists_active or (insn & 0x3b00_0000) != 0x3900_0000) return true;
        }
        // FP/SIMD ops may call emitFallbackStep on non-default FPCR / NaN
        if ((op0 & 0x7) == 0x7) return true;
        // Once an unconditional ALU flag-setter runs, no subsequent op can see previous iter's flags!
        if (!inside_skip and insnUnconditionallyWritesFlags(insn)) return false;
    }
    return false;
}

fn emitSelfLoopBody(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry, exit_depth: u32) void {
    const b = &ctx.buf;
    // Materialize flags BEFORE entering loop if condition depends on pre-loop flags
    ctx.materializeFlags();
    b.loop(.void); // $L (depth 0; outer $exit is at `exit_depth`)
    ctx.flag_state = .materialized;
    emitBlockBody(ctx, blk, entries);

    // Budget decrement
    b.localGet(EmitCtx.p_budget);
    b.i32Const(@intCast(blk.exec_len));
    b.i32Sub();
    b.localSet(EmitCtx.p_budget);

    if (blk.term == .branch_uncond) {
        // Infinite/counted unconditional loop to self
        if (ctx.flag_state != .materialized and bodyMayNeedFlagsOrExit(entries[blk.insn_start .. blk.insn_start + blk.insn_len - 1], ctx.hoists_active)) {
            const saved = ctx.flag_state;
            ctx.materializeFlags();
            ctx.flag_state = saved;
        }
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        if (ctx.smp_active) {
            emitSmpBackedgeCheck(ctx);
            b.i32Eqz();
            b.i32And();
        }
        b.brIf(0); // continue $L!
        if (ctx.flag_state != .materialized) {
            const saved = ctx.flag_state;
            ctx.materializeFlags();
            ctx.flag_state = saved;
        }
        b.u64Const(blk.taken_pc);
        b.localSet(EmitCtx.l_npc);
        b.localGet(EmitCtx.p_jit);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.i32Store(2, off_jit_exit_reason);
        b.br(exit_depth);
    } else {
        // Conditional self-loop (`CMP; B.ne loop`, `SUBS; B.ne loop`, `CBNZ`, `TBZ`, etc.)!
        // Evaluate condition using LAZY FLAGS (zero NZCV materialization!)
        emitTermCond(ctx, blk);
        b.if_(.void);
        // Taken -> loop back if budget > 0 (and no SMP event)!
        // Materialize lazy flags on back-edge if body could read NZCV or exit/fault before rewriting flags.
        if (ctx.flag_state != .materialized and bodyMayNeedFlagsOrExit(entries[blk.insn_start .. blk.insn_start + blk.insn_len - 1], ctx.hoists_active)) {
            const saved = ctx.flag_state;
            ctx.materializeFlags();
            ctx.flag_state = saved;
        }
        b.localGet(EmitCtx.p_budget);
        b.i32Const(0);
        b.i32GtS();
        if (ctx.smp_active) {
            emitSmpBackedgeCheck(ctx);
            b.i32Eqz();
            b.i32And();
        }
        b.brIf(1); // continue $L (inside `if`, so loop is depth 1)!
        // Budget or SMP event hit while staying at loop header
        if (ctx.flag_state != .materialized) {
            const saved = ctx.flag_state;
            ctx.materializeFlags();
            ctx.flag_state = saved;
        }
        b.u64Const(blk.taken_pc);
        b.localSet(EmitCtx.l_npc);
        b.localGet(EmitCtx.p_jit);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.i32Store(2, off_jit_exit_reason);
        b.br(exit_depth + 1);
        b.else_();
        // Not taken -> exit loop cleanly to fall_pc (and chain via Xfer!)
        emitExternalExit(ctx, blk.fall_pc, exit_depth + 1);
        b.end();
    }
    b.end(); // $L
}

fn emitBlockTerminatorSingle(ctx: *EmitCtx, blk: *const Block, entries: []const InsnEntry, exit_depth: u32) void {
    const b = &ctx.buf;
    switch (blk.term) {
        .fallthrough => emitExternalExit(ctx, blk.fall_pc, exit_depth),
        .branch_uncond => emitExternalExit(ctx, blk.taken_pc, exit_depth),
        .branch_link => {
            // BL: X30 = fall_pc, jump to taken_pc
            b.u64Const(blk.fall_pc);
            ctx.setX(30);
            emitExternalExit(ctx, blk.taken_pc, exit_depth);
        },
        .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
            emitTermCond(ctx, blk);
            b.if_(.void);
            emitExternalExit(ctx, blk.taken_pc, exit_depth + 1);
            b.else_();
            emitExternalExit(ctx, blk.fall_pc, exit_depth + 1);
            b.end();
        },
        .branch_reg => {
            // BR (0), BLR (1), RET (2)
            ctx.getX(blk.reg);
            b.localSet(EmitCtx.l_npc);
            if (blk.cond == 1) { // BLR writes X30 AFTER reading Xn (handles BLR X30!)
                b.u64Const(blk.fall_pc);
                ctx.setX(30);
            }
            ctx.materializeFlags();
            b.localGet(EmitCtx.p_jit);
            b.u32Const(rt.ExitReason.branch_miss);
            b.i32Store(2, off_jit_exit_reason);
            b.br(exit_depth);
        },
        .exit_step => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            ctx.emitFallbackStep(term_e.pc, term_e.word);
            // If helper returned 0 (continued sequentially), exit cleanly at fall_pc
            emitExternalExit(ctx, blk.fall_pc, exit_depth);
        },
    }
}

fn emitInternalEdge(ctx: *EmitCtx, target_bb: i16, target_pc: u64, is_backedge: bool, dispatch_depth: u32, exit_depth: u32) void {
    const b = &ctx.buf;
    if (target_bb < 0) {
        emitExternalExit(ctx, target_pc, exit_depth);
        return;
    }
    // Materialize lazy flags across block boundary so target block sees exact l_nzcv!
    const saved = ctx.flag_state;
    ctx.materializeFlags();
    ctx.flag_state = saved;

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
        b.i32Const(target_bb);
        b.localSet(EmitCtx.l_bb);
        b.br(dispatch_depth + 1);
        b.else_();
        b.u64Const(target_pc);
        b.localSet(EmitCtx.l_npc);
        b.localGet(EmitCtx.p_jit);
        b.u32Const(if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
        b.i32Store(2, off_jit_exit_reason);
        b.br(exit_depth + 1);
        b.end();
    } else {
        b.i32Const(target_bb);
        b.localSet(EmitCtx.l_bb);
        b.br(dispatch_depth);
    }
}

fn emitBlockTerminatorMulti(
    ctx: *EmitCtx,
    blk: *const Block,
    bi: usize,
    entries: []const InsnEntry,
    dispatch_depth: u32,
    exit_depth: u32,
) void {
    const b = &ctx.buf;
    switch (blk.term) {
        .fallthrough => {
            const is_back = blk.fall_bb >= 0 and @as(usize, @intCast(blk.fall_bb)) <= bi;
            emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, is_back, dispatch_depth, exit_depth);
        },
        .branch_uncond => {
            const is_back = blk.taken_bb >= 0 and @as(usize, @intCast(blk.taken_bb)) <= bi;
            emitInternalEdge(ctx, blk.taken_bb, blk.taken_pc, is_back, dispatch_depth, exit_depth);
        },
        .branch_link => {
            b.u64Const(blk.fall_pc);
            ctx.setX(30);
            ctx.materializeFlags();
            emitExternalExit(ctx, blk.taken_pc, exit_depth);
        },
        .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
            emitTermCond(ctx, blk);
            b.if_(.void);
            const taken_back = blk.taken_bb >= 0 and @as(usize, @intCast(blk.taken_bb)) <= bi;
            emitInternalEdge(ctx, blk.taken_bb, blk.taken_pc, taken_back, dispatch_depth + 1, exit_depth + 1);
            b.else_();
            const fall_back = blk.fall_bb >= 0 and @as(usize, @intCast(blk.fall_bb)) <= bi;
            emitInternalEdge(ctx, blk.fall_bb, blk.fall_pc, fall_back, dispatch_depth + 1, exit_depth + 1);
            b.end();
            ctx.flag_state = .materialized;
        },
        .branch_reg => {
            ctx.getX(blk.reg);
            b.localSet(EmitCtx.l_npc);
            if (blk.cond == 1) {
                b.u64Const(blk.fall_pc);
                ctx.setX(30);
            }
            ctx.materializeFlags();
            b.localGet(EmitCtx.p_jit);
            b.u32Const(rt.ExitReason.branch_miss);
            b.i32Store(2, off_jit_exit_reason);
            b.br(exit_depth);
        },
        .exit_step => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            ctx.emitFallbackStep(term_e.pc, term_e.word);
            emitExternalExit(ctx, blk.fall_pc, exit_depth);
        },
    }
}
