//! Native AArch64-on-AArch64 multi-block JIT compiler.
//!
//! Compiles hot AArch64 regions (1..16 basic blocks, up to 192 instructions)
//! directly into native AArch64 machine code:
//! - Up to 18 hot guest GPRs (X0..X30 + SP) mapped directly into host x0..x15, x23..x24.
//! - Live hardware PSTATE.NZCV flags preserved across loads/stores via a
//!   7-instruction zero-flag-clobber SoftTLB check (simultaneously verifying
//!   validity, tag match, and non-page-crossing in ONE `eor` + `cbnz`!).
//! - 1:1 native register remapping for all integer ALU, logical, bitfield,
//!   shift, mul/div, conditional select/compare, bit-ops, and CRC32 instructions.
//! - 1:1 native `v0..v31` hardware passthrough for scalar FP & AdvSIMD NEON
//!   (guarded on default `FPCR == 0` for bit-exact parity).
//! - Loop-invariant SoftTLB base hoisting for single-block self-loops
//!   (1 native `ldr`/`str` per memory access inside hot loops!).
//! - Native `b`/`b.cond`/`cbz`/`cbnz`/`tbz`/`tbnz` for internal CFG edges and
//!   direct native `br x16` inter-region chaining via the 2-way 2048-set `Xfer` cache.
const std = @import("std");
const builtin = @import("builtin");
const cpu_profile_options = @import("cpu_profile_options");
const enc = @import("enc.zig");
const rt = @import("runtime.zig");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const host_clock = @import("../host_clock.zig");
const fast_engine = @import("../aarch64_fast.zig");
const unallocated = @import("../aarch64_unallocated.zig");
const memory = @import("../memory.zig");
const boot = @import("../boot.zig");

pub const max_blocks: usize = 16;
pub const max_block_insns: usize = 48;
pub const max_region_insns: usize = 192;
pub const max_code_pages: usize = 8;
pub const max_hoists: usize = 3;

const off_cpu_pc: u32 = @offsetOf(aarch64_cpu.Cpu, "pc");
const off_cpu_regs: u32 = @offsetOf(aarch64_cpu.Cpu, "regs");
const off_cpu_sp: u32 = @offsetOf(aarch64_cpu.Cpu, "sp");
const off_cpu_nzcv: u32 = @offsetOf(aarch64_cpu.Cpu, "nzcv");
const off_cpu_sp_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "sp_el0");
const off_cpu_sctlr: u32 = @offsetOf(aarch64_cpu.Cpu, "sctlr_el1");
const off_cpu_ttbr0_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "ttbr0_el1");
const off_cpu_ttbr1_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "ttbr1_el1");
const off_cpu_tpidr_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidr_el0");
const off_cpu_tpidrro_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidrro_el0");
const off_cpu_tpidr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidr_el1");
const off_cpu_vbar_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "vbar_el1");
const off_cpu_spsr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "spsr_el1");
const off_cpu_elr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "elr_el1");
const off_cpu_esr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "esr_el1");
const off_cpu_far_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "far_el1");
const off_cpu_cpacr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "cpacr_el1");
const off_cpu_icc_pmr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "icc_pmr_el1");
const off_cpu_fpcr: u32 = @offsetOf(aarch64_cpu.Cpu, "fpcr");
const off_cpu_fpsr: u32 = @offsetOf(aarch64_cpu.Cpu, "fpsr");
const off_cpu_vregs: u32 = @offsetOf(aarch64_cpu.Cpu, "vregs");
const off_cpu_daif: u32 = @offsetOf(aarch64_cpu.Cpu, "daif");
const off_cpu_dit: u32 = @offsetOf(aarch64_cpu.Cpu, "dit");
const off_cpu_current_el: u32 = @offsetOf(aarch64_cpu.Cpu, "current_el");
const off_cpu_tcr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "tcr_el1");
const off_cpu_block_generation: u32 = @offsetOf(aarch64_cpu.Cpu, "block_generation");
const off_cpu_user_block_generation: u32 = @offsetOf(aarch64_cpu.Cpu, "user_block_generation");
const off_cpu_block_validity: u32 = @offsetOf(aarch64_cpu.Cpu, "block_validity");
const off_cpu_exclusive_valid: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_valid");
const off_cpu_exclusive_addr: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_addr");
const off_cpu_exclusive_size: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_size");
const off_cpu_exclusive_value: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_value");
const off_cpu_smp_tlbi_targets: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_tlbi_targets");
const off_cpu_smp_ic_targets: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_ic_targets");
const off_cpu_smp_ic_last_page: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_ic_last_page");

const off_jit_exit_pc: u32 = @offsetOf(rt.Arm64Jit, "exit_pc");
const off_jit_exit_reason: u32 = @offsetOf(rt.Arm64Jit, "exit_reason");
const off_jit_faulted: u32 = @offsetOf(rt.Arm64Jit, "faulted");
const off_jit_xfer_gen_el0: u32 = @offsetOf(rt.Arm64Jit, "xfer_gen_el0");
const off_jit_cur_el: u32 = @offsetOf(rt.Arm64Jit, "cur_el");
const off_jit_mem_ptr: u32 = @offsetOf(rt.Arm64Jit, "mem_ptr");
/// Pairs: where the number of the clock's window is and that of the core's, where that starts and
/// the counter at its base, the time and the ticks to add.
const off_jit_timer_number: u32 = @offsetOf(rt.Arm64Jit, "timer") + @offsetOf(rt.Timer, "current_number");
const off_jit_timer_window: u32 = @offsetOf(rt.Arm64Jit, "timer") + @offsetOf(rt.Timer, "opened_cnt");
const off_jit_timer_bias: u32 = @offsetOf(rt.Arm64Jit, "timer") + @offsetOf(rt.Timer, "bias_ns");
const off_jit_helpers: u32 = @offsetOf(rt.Arm64Jit, "helpers");
const off_jit_temp_v128: u32 = @offsetOf(rt.Arm64Jit, "temp_v128");
const off_jit_smp_epoch_ptr: u32 = @offsetOf(rt.Arm64Jit, "smp_epoch_ptr");
const off_jit_smp_tlb_req_ptr: u32 = @offsetOf(rt.Arm64Jit, "smp_tlb_req_ptr");
const off_jit_smp_stop_ptr: u32 = @offsetOf(rt.Arm64Jit, "smp_stop_ptr");
const off_jit_smp_irq_sig_ptr: u32 = @offsetOf(rt.Arm64Jit, "smp_irq_sig_ptr");
const off_jit_up_irq_pending: u32 = @offsetOf(rt.Arm64Jit, "up_irq_pending");
const off_jit_seen_epoch: u32 = @offsetOf(rt.Arm64Jit, "seen_epoch");
const off_jit_seen_tlb_req: u32 = @offsetOf(rt.Arm64Jit, "seen_tlb_req");

comptime {
    std.debug.assert(@sizeOf(@FieldType(aarch64_cpu.Cpu, "dit")) == 1);
    std.debug.assert(@sizeOf(@FieldType(aarch64_cpu.Cpu, "current_el")) == 1);
    std.debug.assert(@sizeOf(@FieldType(aarch64_cpu.Cpu, "exclusive_valid")) == 1);
    std.debug.assert(@offsetOf(rt.Arm64Jit, "xfer_gen_el1") == off_jit_xfer_gen_el0 + 8);
    std.debug.assert(@offsetOf(rt.Arm64Jit, "timer") + @offsetOf(rt.Timer, "number") == off_jit_timer_number + 8);
    std.debug.assert(@offsetOf(rt.Arm64Jit, "timer") + @offsetOf(rt.Timer, "base_cnt") == off_jit_timer_window + 8);
    std.debug.assert(@offsetOf(rt.Arm64Jit, "timer") + @offsetOf(rt.Timer, "start_insn") == off_jit_timer_bias + 8);
    std.debug.assert(off_jit_timer_bias < 512); // An LDP's reach.
}

// Fixed host registers during JIT execution
const r_cpu: u5 = 19;
const r_tlb_r: u5 = 20;
const r_tlb_w: u5 = 21;
const r_budget: u5 = 22;
const r_jit: u5 = 25;
const r_tmp0: u5 = 26;
const r_tmp1: u5 = 27;
const r_tmp2: u5 = 28;
const r_scr0: u5 = 16;
const r_scr1: u5 = 17;

/// Allocatable host GPRs (18 total: x0..x15, x23, x24).
/// Note: when loop hoisting is active, we reserve the last `hoist_count` regs
/// (x24, x23, x15) for hoisted host base pointers!
const alloc_pool = [_]u5{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 23, 24 };

pub const CompileResult = struct {
    code_bytes: usize,
    block_count: u16,
    insn_count: u16,
    paddr_count: u8,
    paddrs: [max_code_pages]u64,
    /// Virtual page of each entry of `paddrs`.
    vpages: [max_code_pages]u64,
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
    svc,
    eret,
    exit_step,
};

const InsnKind = enum(u8) {
    normal,
    set_lr,
};

const InsnEntry = struct {
    pc: u64 = 0,
    word: u32 = 0,
    kind: InsnKind = .normal,
};

const Block = struct {
    pc: u64 = 0,
    insn_start: u16 = 0,
    insn_len: u16 = 0,
    exec_len: u16 = 0,
    term: TermKind = .fallthrough,
    cond: u4 = 0,
    reg: u5 = 0,
    bit_pos: u6 = 0,
    is64: bool = true,
    taken_pc: u64 = 0,
    fall_pc: u64 = 0,
    taken_bb: i16 = -1,
    fall_bb: i16 = -1,
    code_pos: usize = 0,
};

const HoistInfo = struct {
    rn: u5 = 0,
    is_write: bool = false,
    min_off: u64 = 0,
    max_end: u64 = 0,
    host_reg: u5 = 24,
};

const PatchKind = enum(u8) { b, imm19, imm14 };
const PendingPatch = struct {
    at: usize,
    target_bb: u16,
    kind: PatchKind,
};

const Ctx = struct {
    cb: enc.CodeBuf,
    el: u2,
    sa_enabled: bool,
    el0_sys_ok: bool,
    smp_active: bool,
    has_lse: bool,
    simd_caps: fast_engine.HostSimdCaps,
    timer_fast: ?aarch64_cpu.HostTimerFastParams = null,

    // Guest GPR (0..30 = X0..X30, 31 = SP) -> host GPR (0xff = lives in [x19, #off])
    reg_map: [32]u8 = @splat(0xff),
    reg_used_mask: u32 = 0,
    reg_write_mask: u32 = 0,
    v_used_mask: u32 = 0,

    // Loop-invariant hoisted pointers
    hoists: [max_hoists]HoistInfo = undefined,
    hoist_count: u8 = 0,
    hoists_active: bool = false,

    // Deferred branch patches
    patches: [256]PendingPatch = undefined,
    patch_count: usize = 0,

    // Deferred exits to shared epilogue & shared per-region subroutines
    epilogue_jumps: [256]usize = undefined,
    epilogue_jump_count: usize = 0,
    spill_calls: [512]usize = undefined,
    spill_call_count: usize = 0,
    reload_calls: [512]usize = undefined,
    reload_call_count: usize = 0,
    fault_jumps: [512]usize = undefined,
    fault_jump_count: usize = 0,

    inline fn addPatch(self: *Ctx, at: usize, target_bb: u16, kind: PatchKind) void {
        if (self.patch_count < self.patches.len) {
            self.patches[self.patch_count] = .{ .at = at, .target_bb = target_bb, .kind = kind };
            self.patch_count += 1;
        } else {
            self.cb.overflow = true;
        }
    }

    inline fn jumpEpilogue(self: *Ctx) void {
        if (self.epilogue_jump_count < self.epilogue_jumps.len) {
            self.epilogue_jumps[self.epilogue_jump_count] = self.cb.pos;
            self.epilogue_jump_count += 1;
            self.cb.bRel(0);
        } else {
            self.cb.overflow = true;
        }
    }

    inline fn callSpillSub(self: *Ctx) void {
        if (self.spill_call_count < self.spill_calls.len) {
            self.spill_calls[self.spill_call_count] = self.cb.pos;
            self.spill_call_count += 1;
            self.cb.blRel(0);
        } else {
            self.cb.overflow = true;
        }
    }

    inline fn callReloadSub(self: *Ctx) void {
        if (self.reload_call_count < self.reload_calls.len) {
            self.reload_calls[self.reload_call_count] = self.cb.pos;
            self.reload_call_count += 1;
            self.cb.blRel(0);
        } else {
            self.cb.overflow = true;
        }
    }

    inline fn jumpFaultSub(self: *Ctx) void {
        if (self.fault_jump_count < self.fault_jumps.len) {
            self.fault_jumps[self.fault_jump_count] = self.cb.pos;
            self.fault_jump_count += 1;
            self.cb.bRel(0);
        } else {
            self.cb.overflow = true;
        }
    }

    /// Return host register holding guest Xn (0..30, or 31=XZR), loading into `scratch` if spilled.
    fn loadX(self: *Ctx, reg: u5, scratch: u5) u5 {
        if (reg == 31) return 31; // XZR
        const m = self.reg_map[reg];
        if (m != 0xff) return @intCast(m);
        self.cb.ldr64(scratch, r_cpu, off_cpu_regs + @as(u32, reg) * 8);
        return scratch;
    }

    inline fn spOffset(self: *const Ctx) u32 {
        return if (self.el == 0) off_cpu_sp_el0 else off_cpu_sp;
    }

    /// Return host register holding guest Xn or SP (31=SP), loading into `scratch` if spilled.
    fn loadXOrSp(self: *Ctx, reg: u5, scratch: u5) u5 {
        const m = self.reg_map[reg];
        if (m != 0xff) return @intCast(m);
        if (reg == 31) {
            self.cb.ldr64(scratch, r_cpu, self.spOffset());
        } else {
            self.cb.ldr64(scratch, r_cpu, off_cpu_regs + @as(u32, reg) * 8);
        }
        return scratch;
    }

    /// Destination host register for guest Xd (31=XZR); call `commitX` if spilled.
    fn dstX(self: *const Ctx, reg: u5, scratch: u5) u5 {
        if (reg == 31) return 31;
        const m = self.reg_map[reg];
        return if (m != 0xff) @intCast(m) else scratch;
    }

    fn commitX(self: *Ctx, reg: u5, scratch: u5) void {
        if (reg == 31) return;
        if (self.reg_map[reg] == 0xff) {
            self.cb.str64(scratch, r_cpu, off_cpu_regs + @as(u32, reg) * 8);
        }
    }

    fn dstXOrSp(self: *const Ctx, reg: u5, scratch: u5) u5 {
        const m = self.reg_map[reg];
        return if (m != 0xff) @intCast(m) else scratch;
    }

    fn commitXOrSp(self: *Ctx, reg: u5, scratch: u5) void {
        if (self.reg_map[reg] == 0xff) {
            if (reg == 31) {
                self.cb.str64(scratch, r_cpu, self.spOffset());
            } else {
                self.cb.str64(scratch, r_cpu, off_cpu_regs + @as(u32, reg) * 8);
            }
        }
    }

    fn emitLoadMappedRegs(self: *Ctx) void {
        for (0..31) |r| {
            const m = self.reg_map[r];
            if (m != 0xff) {
                self.cb.ldr64(@intCast(m), r_cpu, off_cpu_regs + @as(u32, @intCast(r)) * 8);
            }
        }
        if (self.reg_map[31] != 0xff) {
            self.cb.ldr64(@intCast(self.reg_map[31]), r_cpu, self.spOffset());
        }
        if (self.v_used_mask != 0) {
            for (0..32) |v| {
                if (((self.v_used_mask >> @intCast(v)) & 1) != 0) {
                    self.cb.ldrQ(@intCast(v), r_cpu, off_cpu_vregs + @as(u32, @intCast(v)) * 16);
                }
            }
        }
    }

    fn emitSpillMappedRegs(self: *Ctx) void {
        for (0..31) |r| {
            const m = self.reg_map[r];
            if (m != 0xff and ((self.reg_write_mask >> @intCast(r)) & 1) != 0) {
                self.cb.str64(@intCast(m), r_cpu, off_cpu_regs + @as(u32, @intCast(r)) * 8);
            }
        }
        if (self.reg_map[31] != 0xff and ((self.reg_write_mask >> 31) & 1) != 0) {
            self.cb.str64(@intCast(self.reg_map[31]), r_cpu, self.spOffset());
        }
        if (self.v_used_mask != 0) {
            for (0..32) |v| {
                if (((self.v_used_mask >> @intCast(v)) & 1) != 0) {
                    self.cb.strQ(@intCast(v), r_cpu, off_cpu_vregs + @as(u32, @intCast(v)) * 16);
                }
            }
        }
    }

    /// Spill exact pre-instruction state and return immediately to Zig for exact
    /// fault / Data Abort / SMC re-execution at `pc`! (Tiny 2-4 insn jump to shared fault_sub!)
    fn emitFaultExit(self: *Ctx, pc: u64) void {
        self.cb.movImm64(r_tmp0, pc);
        self.jumpFaultSub();
    }

    /// Spill mapped state (leaving live PSTATE.NZCV intact for trampoline save)
    /// and exit cleanly with `ExitReason.smp_event` at `next_pc`.
    fn emitSmpSyncExit(self: *Ctx, next_pc: u64) void {
        self.cb.movImm64(r_tmp0, next_pc);
        self.cb.movz(r_scr0, rt.ExitReason.smp_event, 0);
        self.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
        self.cb.subImm64(r_budget, r_budget, 1);
        self.jumpEpilogue();
    }

    /// Compact inline fallback call to `helperStepOne(cpu, mem, jit, pc, insn)`!
    /// Uses per-region shared `spill_sub` & `reload_sub` (~16 insns total vs 110 inline!).
    fn emitFallbackStep(self: *Ctx, pc: u64, insn: u32) void {
        self.cb.stp64Pre(29, 30, 31, -16);
        self.callSpillSub();
        self.cb.movReg64(0, r_cpu);
        self.cb.ldr64(1, r_jit, off_jit_mem_ptr);
        self.cb.movReg64(2, r_jit);
        self.cb.movImm64(3, pc);
        self.cb.movImm64(4, insn);
        self.cb.ldr64(r_scr0, r_jit, off_jit_helpers + @offsetOf(rt.HelperPtrs, "step_one"));
        self.cb.blr(r_scr0);

        // If x0 != 0 -> helper exited (exception, PC changed, WFI, epoch change):
        // pop frame, restore cpu.nzcv into PSTATE.NZCV, and return to trampoline!
        const skip_exit = self.cb.pos;
        self.cb.cbz64(0, 0);
        self.cb.ldp64Post(29, 30, 31, 16);
        self.cb.ldr32(r_scr0, r_cpu, off_cpu_nzcv);
        self.cb.msrNzcv(r_scr0);
        self.cb.subImm64(r_budget, r_budget, 1);
        self.cb.ret();
        self.cb.patchImm19(skip_exit, self.cb.pos);

        self.callReloadSub();
        self.cb.ldp64Post(29, 30, 31, 16);
    }

    /// Fast SoftTLB refill on miss: calls `helperTlbFill(cpu, mem, jit, r_tmp0, meta)`!
    /// On valid single-page RAM hit, fills `jit.tlb`, sets `r_tmp0 = host_ptr`, and branches
    /// straight back to `retry_pos` (executing the native instruction!).
    /// Otherwise (cross-page, MMIO, code-page store, or fault) delegates to `emitFallbackStep`.
    fn emitTlbFillOrFallback(self: *Ctx, pc: u64, insn: u32, is_write: bool, force_el0: bool, bytes: u32, retry_pos: usize) void {
        self.cb.stp64Pre(29, 30, 31, -16);
        self.callSpillSub();
        self.cb.movReg64(0, r_cpu);
        self.cb.ldr64(1, r_jit, off_jit_mem_ptr);
        self.cb.movReg64(2, r_jit);
        self.cb.movReg64(3, r_tmp0);
        self.cb.movz(4, @intCast((bytes << 2) | (@as(u32, @intFromBool(force_el0)) << 1) | @intFromBool(is_write)), 0);
        self.cb.ldr64(r_scr0, r_jit, off_jit_helpers + @offsetOf(rt.HelperPtrs, "tlb_fill"));
        self.cb.blr(r_scr0);
        self.cb.movReg64(r_tmp1, 0);
        self.callReloadSub();
        self.cb.ldp64Post(29, 30, 31, 16);

        const no_fill = self.cb.pos;
        self.cb.cbz64(r_tmp1, 0);
        self.cb.movReg64(r_tmp0, r_tmp1);
        self.cb.bRel(@intCast(@as(isize, @intCast(retry_pos)) - @as(isize, @intCast(self.cb.pos))));
        self.cb.patchImm19(no_fill, self.cb.pos);

        self.emitFallbackStep(pc, insn);
    }

    fn findHoisted(self: *const Ctx, rn: u5, is_write: bool, off: u64, size: u32) ?struct { reg: u5, off: u32 } {
        if (!self.hoists_active) return null;
        for (self.hoists[0..self.hoist_count]) |h| {
            if (h.rn == rn and h.is_write == is_write and off >= h.min_off and off + size <= h.max_end) {
                return .{ .reg = h.host_reg, .off = @intCast(off - h.min_off) };
            }
        }
        return null;
    }

    /// Emit 7-instruction ZERO-FLAG-CLOBBER SoftTLB check!
    /// Input: `r_tmp0` (x26) holds guest VA.
    /// Output on hit: `r_tmp0` (x26) holds host pointer, hardware PSTATE.NZCV 100% UNTOUCHED!
    /// Returns position of `cbnz r_scr0, slow_path` to be patched by caller!
    fn emitSoftTlbCheck(self: *Ctx, is_write: bool, size: u32) usize {
        const tlb_reg: u5 = if (is_write) r_tlb_w else r_tlb_r;
        // x28 = ((va >> 12) & 0x1fff)
        self.cb.ubfx64(r_tmp2, r_tmp0, 12, rt.tlb_bits);
        // x28 = tlb_reg + (idx << 4)
        self.cb.addReg64(r_tmp2, tlb_reg, r_tmp2, 4);
        // x16 = tag, x17 = delta
        self.cb.ldp64(r_scr0, r_scr1, r_tmp2, 0);
        // x27 = (va + (size - 1)) >> 12   (checks BOTH tag match AND non-page-crossing!)
        if (size > 1) {
            self.cb.addImm64(r_tmp1, r_tmp0, @intCast(size - 1));
            self.cb.lsrImm64(r_tmp1, r_tmp1, 12);
        } else {
            self.cb.lsrImm64(r_tmp1, r_tmp0, 12);
        }
        self.cb.eorReg64(r_scr0, r_scr0, r_tmp1);
        const miss_br = self.cb.pos;
        self.cb.cbnz64(r_scr0, 0);
        // Hit! x26 = va + delta (ZERO NZCV clobber!)
        self.cb.addReg64(r_tmp0, r_tmp0, r_scr1, 0);
        return miss_br;
    }

    /// SoftTLB check against the EL0 translation bank (for EL1 `LDTR`/`STTR` unprivileged loads/stores).
    fn emitSoftTlbCheckEl0(self: *Ctx, is_write: bool, size: u32) usize {
        if (self.el == 0) return self.emitSoftTlbCheck(is_write, size);
        const tlb_reg: u5 = if (is_write) r_tlb_w else r_tlb_r;
        const tlb_stride_hi12: u12 = @intCast((rt.tlb_size * 16 * 2) >> 12);
        self.cb.ubfx64(r_tmp2, r_tmp0, 12, rt.tlb_bits);
        self.cb.subImm64Shifted12(r_scr1, tlb_reg, tlb_stride_hi12);
        self.cb.addReg64(r_tmp2, r_scr1, r_tmp2, 4);
        self.cb.ldp64(r_scr0, r_scr1, r_tmp2, 0);
        if (size > 1) {
            self.cb.addImm64(r_tmp1, r_tmp0, @intCast(size - 1));
            self.cb.lsrImm64(r_tmp1, r_tmp1, 12);
        } else {
            self.cb.lsrImm64(r_tmp1, r_tmp0, 12);
        }
        self.cb.eorReg64(r_scr0, r_scr0, r_tmp1);
        const miss_br = self.cb.pos;
        self.cb.cbnz64(r_scr0, 0);
        self.cb.addReg64(r_tmp0, r_tmp0, r_scr1, 0);
        return miss_br;
    }

    /// Emit zero-flag-clobber check for `cpu.irqPendingNow()`; returns branch index to patch on pending IRQ.
    /// Clobbers only `r_scr0` and `r_scr1`.
    fn emitBranchIfIrqPending(self: *Ctx) usize {
        if (self.smp_active) {
            self.cb.ldr64(r_scr0, r_jit, off_jit_smp_irq_sig_ptr);
            self.cb.ldar32(r_scr0, r_scr0);
            self.cb.ldr64(r_scr1, r_cpu, off_cpu_icc_pmr_el1);
            self.cb.subReg64(r_scr0, r_scr0, r_scr1);
            const at = self.cb.pos;
            self.cb.tbnz(r_scr0, 63, 0);
            return at;
        } else {
            self.cb.ldr32(r_scr0, r_jit, off_jit_up_irq_pending);
            const at = self.cb.pos;
            self.cb.cbnz32(r_scr0, 0);
            return at;
        }
    }

    fn patchIrqPendingBranch(self: *Ctx, at: usize, target: usize) void {
        if (self.smp_active) {
            self.cb.patchImm14(at, target);
        } else {
            self.cb.patchImm19(at, target);
        }
    }
};

// ---- CFG discovery & register frequency analysis ----------------------------

fn decodeTerm(pc: u64, insn: u32, el: u2, el0_sys_ok: bool, smp_active: bool) struct { is_term: bool, kind: TermKind, cond: u4, reg: u5, bit_pos: u6, is64: bool, taken_pc: u64 } {
    if (unallocated.isUnallocated(insn)) {
        return .{ .is_term = true, .kind = .exit_step, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = pc +% 4 };
    }
    if ((insn & 0x7c00_0000) == 0x1400_0000) {
        const is_link = (insn & 0x8000_0000) != 0;
        const imm26_raw: u64 = insn & 0x03ff_ffff;
        const imm26: i64 = @as(i64, @bitCast(imm26_raw << 38)) >> 38;
        return .{ .is_term = true, .kind = if (is_link) .branch_link else .branch_uncond, .cond = 14, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = pc +% @as(u64, @bitCast(imm26 << 2)) };
    }
    if ((insn & 0xff00_0010) == 0x5400_0000) {
        const imm19_raw: u64 = (insn >> 5) & 0x7_ffff;
        const imm19: i64 = @as(i64, @bitCast(imm19_raw << 45)) >> 45;
        return .{ .is_term = true, .kind = .branch_cond, .cond = @truncate(insn & 0xf), .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = pc +% @as(u64, @bitCast(imm19 << 2)) };
    }
    if ((insn & 0x7e00_0000) == 0x3400_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const is_nz = (insn & 0x0100_0000) != 0;
        const imm19_raw: u64 = (insn >> 5) & 0x7_ffff;
        const imm19: i64 = @as(i64, @bitCast(imm19_raw << 45)) >> 45;
        return .{ .is_term = true, .kind = if (is_nz) .cbnz else .cbz, .cond = 0, .reg = @truncate(insn & 0x1f), .bit_pos = 0, .is64 = is64, .taken_pc = pc +% @as(u64, @bitCast(imm19 << 2)) };
    }
    if ((insn & 0x7e00_0000) == 0x3600_0000) {
        const b5: u6 = @intCast((insn >> 31) & 1);
        const is_nz = (insn & 0x0100_0000) != 0;
        const b40: u6 = @intCast((insn >> 19) & 0x1f);
        const imm14_raw: u64 = (insn >> 5) & 0x3fff;
        const imm14: i64 = @as(i64, @bitCast(imm14_raw << 50)) >> 50;
        return .{ .is_term = true, .kind = if (is_nz) .tbnz else .tbz, .cond = 0, .reg = @truncate(insn & 0x1f), .bit_pos = (b5 << 5) | b40, .is64 = true, .taken_pc = pc +% @as(u64, @bitCast(imm14 << 2)) };
    }
    if (insn == 0xd65f_03c0 or
        (insn & 0xffff_fc1f) == 0xd61f_0000 or
        (insn & 0xffff_fc1f) == 0xd63f_0000 or
        (insn & 0xffff_fc1f) == 0xd65f_0000)
    {
        return .{ .is_term = true, .kind = .branch_reg, .cond = @truncate((insn >> 21) & 3), .reg = @truncate((insn >> 5) & 0x1f), .bit_pos = 0, .is64 = true, .taken_pc = 0 };
    }
    if (!cpu_profile_options.runtime_debug_trace_enabled and (insn & 0xffe0_001f) == 0xd400_0001) {
        return .{ .is_term = true, .kind = .svc, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = pc +% 4 };
    }
    if (!cpu_profile_options.runtime_debug_trace_enabled and el >= 1 and insn == 0xd69f_03e0) {
        return .{ .is_term = true, .kind = .eret, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = pc +% 4 };
    }
    if ((insn & 0xff00_0000) == 0xd400_0000 or
        insn == 0xd69f_03e0 or
        insn == 0xd503_207f or
        insn == 0xd503_205f or
        (insn & 0xfff8_0000) == 0xd508_0000 or
        (insn & 0xfff0_0000) == 0xd510_0000)
    {
        if ((el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7b20) or // DC CVAU
            (el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7420) or // DC ZVA
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd508_7620) or // EL1 DC IVAC (NOP)
            (!smp_active and el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7520) or // single-core IC IVAU
            (insn & 0xffff_ffe0) == 0xd51b_4200 or // MSR NZCV
            (insn & 0xffff_ffe0) == 0xd51b_42a0 or // MSR DIT
            (insn & 0xffff_ffe0) == 0xd51b_4400 or // MSR FPCR
            (insn & 0xffff_ffe0) == 0xd51b_4420 or // MSR FPSR
            (insn & 0xffff_ffe0) == 0xd51b_d040 or // MSR TPIDR_EL0
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd51b_d060) or // MSR TPIDRRO_EL0
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_2000) or // MSR TTBR0_EL1
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_2020) or // MSR TTBR1_EL1
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_4000) or // MSR SPSR_EL1
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_4020) or // MSR ELR_EL1
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_5200) or // MSR ESR_EL1
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_6000) or // MSR FAR_EL1
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_4100) or // MSR SP_EL0
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd518_d080) or // MSR TPIDR_EL1
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd51b_4220)) // MSR DAIF
        {
            return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
        }
        return .{ .is_term = true, .kind = .exit_step, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = pc +% 4 };
    }
    return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
}

fn recordCodePage(vpages: *[max_code_pages]u64, paddrs: *[max_code_pages]u64, count: *u8, vaddr: u64, pa_page: u64) bool {
    const vpage = vaddr & ~@as(u64, 0xfff);
    for (vpages[0..count.*], paddrs[0..count.*]) |v, p| if (v == vpage and p == pa_page) return true;
    if (count.* >= max_code_pages) return false;
    vpages[count.*] = vpage;
    paddrs[count.*] = pa_page;
    count.* += 1;
    return true;
}

fn findBlock(blocks: []const Block, pc: u64) i16 {
    for (blocks, 0..) |b, i| if (b.pc == pc) return @intCast(i);
    return -1;
}

fn absDiff(a: u64, b: u64) u64 {
    return if (a >= b) a - b else b - a;
}

fn allocateRegs(ctx: *Ctx, entries: []const InsnEntry, reserved_hoists: u8) void {
    var freq: [32]u32 = @splat(0);
    var write_mask: u32 = 0;
    var v_mask: u32 = 0;

    for (entries) |entry| {
        if (entry.kind == .set_lr) {
            freq[30] += 1;
            write_mask |= @as(u32, 1) << 30;
            continue;
        }
        const insn = entry.word;
        const r0: u5 = @truncate(insn & 0x1f);
        const r5: u5 = @truncate((insn >> 5) & 0x1f);
        const r10: u5 = @truncate((insn >> 10) & 0x1f);
        const r16: u5 = @truncate((insn >> 16) & 0x1f);
        const op0 = (insn >> 25) & 0xf;
        const is_ls = (op0 & 0x5) == 0x4;
        const is_vec_ls = is_ls and ((insn >> 26) & 1) != 0;
        const is_fp_simd = (op0 & 0x7) == 0x7;

        if (is_fp_simd) {
            // Include `r16 & 0xf` for 16-bit AdvSIMD indexed-element ops where `Rm` is 4 bits (`v0..v15`)
            // and bit 20 is `M` (part of lane index), plus consecutive table registers for 2..4-reg `TBL`/`TBX`.
            v_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r5) | (@as(u32, 1) << r16) | (@as(u32, 1) << (r16 & 0xf)) | (@as(u32, 1) << r10);
            if ((insn & 0xbf20_8c00) == 0x0e00_0000 and ((insn >> 22) & 3) == 0) {
                const len: usize = (insn >> 13) & 3;
                for (1..len + 1) |k| {
                    v_mask |= @as(u32, 1) << @truncate((@as(usize, r5) + k) & 31);
                }
            }
            if (fast_engine.classifyNativeFpSimd(insn, ctx.simd_caps)) |kind| {
                switch (kind) {
                    .pure_v => {},
                    .gpr_to_v => {
                        if (r5 != 31) freq[r5] += 2;
                    },
                    .v_to_gpr => {
                        if (r0 != 31) {
                            freq[r0] += 2;
                            write_mask |= @as(u32, 1) << r0;
                        }
                    },
                }
            } else {
                if (r0 != 31) {
                    freq[r0] += 1;
                    write_mask |= @as(u32, 1) << r0;
                }
                if (r5 != 31) freq[r5] += 1;
            }
            continue;
        }
        if (is_vec_ls) {
            v_mask |= @as(u32, 1) << r0;
            if ((insn & 0x3a00_0000) == 0x2800_0000) v_mask |= @as(u32, 1) << r10;
            if ((insn & 0xbe00_0000) == 0x0c00_0000) {
                inline for (1..4) |k| {
                    v_mask |= @as(u32, 1) << @truncate((@as(usize, r0) + k) & 31);
                }
            }
            freq[r5] += 2;
            write_mask |= @as(u32, 1) << r5;
            if (r16 != 31) freq[r16] += 1;
            continue;
        }
        if ((insn & 0x7c00_0000) == 0x1400_0000) {
            if ((insn & 0x8000_0000) != 0) {
                freq[30] += 1;
                write_mask |= @as(u32, 1) << 30;
            }
            continue;
        }
        if ((insn & 0xff00_0010) == 0x5400_0000) continue;
        if ((insn & 0x7c00_0000) == 0x3400_0000) {
            if (r0 != 31) freq[r0] += 2;
            continue;
        }
        if ((insn & 0xffff_fc1f) == 0xd61f_0000 or (insn & 0xffff_fc1f) == 0xd63f_0000 or (insn & 0xffff_fc1f) == 0xd65f_0000) {
            if (r5 != 31) freq[r5] += 2;
            if (((insn >> 21) & 3) == 1) {
                freq[30] += 1;
                write_mask |= @as(u32, 1) << 30;
            }
            continue;
        }

        const touches_sp_rn = is_ls or
            (insn & 0x1f80_0000) == 0x1100_0000 or
            (insn & 0x1f20_0000) == 0x0b20_0000;
        const touches_sp_rd = ((insn & 0x3f80_0000) == 0x1100_0000) or
            ((insn & 0x3f20_0000) == 0x0b20_0000) or
            ((insn & 0x1f80_0000) == 0x1200_0000 and ((insn >> 29) & 3) != 3);

        if (r0 != 31 or touches_sp_rd) {
            freq[r0] += 2;
            write_mask |= @as(u32, 1) << r0;
        }
        if (r5 != 31 or touches_sp_rn) {
            freq[r5] += 2;
            if (is_ls) write_mask |= @as(u32, 1) << r5;
        }
        if (r16 != 31) {
            freq[r16] += 1;
            if (is_ls) write_mask |= @as(u32, 1) << r16;
        }
        if (r10 != 31 and (is_ls or (insn & 0x1f00_0000) == 0x1b00_0000)) {
            freq[r10] += 1;
            if (is_ls) write_mask |= @as(u32, 1) << r10;
        }
    }

    // Sort touched guest regs by descending frequency and assign top (18 - reserved_hoists) to host GPRs!
    var order: [32]u5 = undefined;
    var n_touched: usize = 0;
    for (0..32) |r| {
        if (freq[r] > 0) {
            order[n_touched] = @intCast(r);
            n_touched += 1;
            ctx.reg_used_mask |= @as(u32, 1) << @intCast(r);
        }
    }
    for (0..n_touched) |i| {
        var best = i;
        for (i + 1..n_touched) |j| {
            if (freq[order[j]] > freq[order[best]]) best = j;
        }
        std.mem.swap(u5, &order[i], &order[best]);
    }

    const avail = alloc_pool.len - reserved_hoists;
    const n_alloc = @min(n_touched, avail);
    for (0..n_alloc) |i| {
        ctx.reg_map[order[i]] = alloc_pool[i];
    }
    ctx.reg_write_mask = write_mask;
    ctx.v_used_mask = v_mask;
}

// ---- Native AArch64 instruction remapping & emission ------------------------

/// Try to emit a 1:1 native ARM64 ALU/bitfield/mul/div/cond/FP/NEON instruction
/// by remapping its 5-bit register fields to host GPRs!
fn tryEmitNativeAlu(ctx: *Ctx, pc: u64, insn: u32) bool {
    const op0 = (insn >> 25) & 0xf;

    // ADR / ADRP -> materialize exact PC-relative constant!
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
        const hd = ctx.dstX(rd, r_tmp0);
        ctx.cb.movImm64(hd, target);
        ctx.commitX(rd, r_tmp0);
        return true;
    }

    // ADD/ADDS/SUB/SUBS (imm): Rd (SP if S=0), Rn (SP)
    if ((insn & 0x1f80_0000) == 0x1100_0000) {
        if (((insn >> 22) & 3) > 1) return false;
        const set_flags = (insn & 0x2000_0000) != 0;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const hn = ctx.loadXOrSp(rn, r_tmp0);
        const hd = if (set_flags) ctx.dstX(rd, r_tmp1) else ctx.dstXOrSp(rd, r_tmp1);
        const patched = (insn & ~@as(u32, 0x3ff)) | (@as(u32, hn) << 5) | hd;
        ctx.cb.emit(patched);
        if (set_flags) ctx.commitX(rd, r_tmp1) else ctx.commitXOrSp(rd, r_tmp1);
        return true;
    }

    // Logical (imm): AND/ORR/EOR/ANDS: Rd (SP if opc!=3), Rn (XZR)
    if ((insn & 0x1f80_0000) == 0x1200_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const n: u1 = @truncate((insn >> 22) & 1);
        const imms: u6 = @truncate((insn >> 10) & 0x3f);
        if (!is64 and n != 0) return false;
        // Validate non-reserved bitmask (avoid SIGILL on unallocated immediate!)
        const combined: u7 = (@as(u7, n) << 6) | (~imms & 0x3f);
        if (combined == 0) return false;
        const len: u3 = @intCast(6 - @clz(combined));
        if (len < 1) return false;
        const levels: u6 = @intCast((@as(u7, 1) << len) - 1);
        if ((imms & levels) == levels) return false;

        const opc: u2 = @truncate((insn >> 29) & 3);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const hn = ctx.loadX(rn, r_tmp0);
        const hd = if (opc == 3) ctx.dstX(rd, r_tmp1) else ctx.dstXOrSp(rd, r_tmp1);
        const patched = (insn & ~@as(u32, 0x3ff)) | (@as(u32, hn) << 5) | hd;
        ctx.cb.emit(patched);
        if (opc == 3) ctx.commitX(rd, r_tmp1) else ctx.commitXOrSp(rd, r_tmp1);
        return true;
    }

    // MOVN / MOVZ / MOVK
    if ((insn & 0x1f80_0000) == 0x1280_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc = (insn >> 29) & 3;
        const hw = (insn >> 21) & 3;
        if (opc == 1 or (!is64 and hw >= 2)) return false;
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        // For MOVK, load existing value into scratch if spilled!
        const hd = if (opc == 3) ctx.loadX(rd, r_tmp0) else ctx.dstX(rd, r_tmp0);
        const patched = (insn & ~@as(u32, 0x1f)) | hd;
        ctx.cb.emit(patched);
        ctx.commitX(rd, r_tmp0);
        return true;
    }

    // Bitfield: SBFM / BFM / UBFM
    if ((insn & 0x1f80_0000) == 0x1300_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        const opc = (insn >> 29) & 3;
        const n = (insn >> 22) & 1;
        const immr = (insn >> 16) & 0x3f;
        const imms = (insn >> 10) & 0x3f;
        if (opc == 3 or (is64 != (n == 1)) or (!is64 and (immr >= 32 or imms >= 32))) return false;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd == 31) return true;
        const hn = ctx.loadX(rn, r_tmp0);
        // BFM (opc == 1) reads old Rd!
        const hd = if (opc == 1) ctx.loadX(rd, r_tmp1) else ctx.dstX(rd, r_tmp1);
        const patched = (insn & ~@as(u32, 0x3ff)) | (@as(u32, hn) << 5) | hd;
        ctx.cb.emit(patched);
        ctx.commitX(rd, r_tmp1);
        return true;
    }

    // EXTR
    if ((insn & 0x1f80_0000) == 0x1380_0000) {
        const is64 = (insn & 0x8000_0000) != 0;
        if (((insn >> 29) & 3) != 0 or ((insn >> 21) & 1) != 0 or (is64 != (((insn >> 22) & 1) == 1))) return false;
        if (!is64 and ((insn >> 10) & 0x3f) >= 32) return false;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rd: u5 = @truncate(insn & 0x1f);
        const hn = ctx.loadX(rn, r_tmp0);
        const hm = ctx.loadX(rm, r_tmp1);
        const hd = ctx.dstX(rd, r_tmp2);
        const patched = (insn & ~@as(u32, 0x001f_03ff)) | (@as(u32, hm) << 16) | (@as(u32, hn) << 5) | hd;
        ctx.cb.emit(patched);
        ctx.commitX(rd, r_tmp2);
        return true;
    }

    // Data Processing (Register): op0 == 0b0101 / 0b1101
    if ((op0 & 0x7) == 0x5) {
        // Logical shifted reg, ADD/SUB shifted reg, ADC/SBC, CCMP/CCMN reg, CSEL/CSINC/CSINV/CSNEG, 2-src (UDIV/SDIV/LSLV/LSRV/ASRV/RORV/CRC32)
        if ((insn & 0x1f00_0000) == 0x0a00_0000 or // logical shifted reg
            ((insn & 0x1f20_0000) == 0x0b00_0000 and ((insn >> 22) & 3) != 3) or // add/sub shifted reg
            (insn & 0x1fe0_fc00) == 0x1a00_0000 or // adc/sbc
            ((insn & 0x1fe0_0c10) == 0x1a40_0000 and (insn & 0x2000_0000) != 0) or // ccmp/ccmn reg
            ((insn & 0x1fe0_0800) == 0x1a80_0000 and (insn & 0x2000_0000) == 0)) // csel/csinc/csinv/csneg
        {
            const is64 = (insn & 0x8000_0000) != 0;
            if (((insn & 0x1f00_0000) == 0x0a00_0000 or (insn & 0x1f20_0000) == 0x0b00_0000) and !is64 and ((insn >> 10) & 0x3f) >= 32) {
                return false;
            }
            const is_ccmp = (insn & 0x1fe0_0c10) == 0x1a40_0000;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            const hn = ctx.loadX(rn, r_tmp0);
            const hm = ctx.loadX(rm, r_tmp1);
            if (is_ccmp) {
                const patched = (insn & ~@as(u32, 0x001f_03e0)) | (@as(u32, hm) << 16) | (@as(u32, hn) << 5);
                ctx.cb.emit(patched);
            } else {
                const hd = ctx.dstX(rd, r_tmp2);
                const patched = (insn & ~@as(u32, 0x001f_03ff)) | (@as(u32, hm) << 16) | (@as(u32, hn) << 5) | hd;
                ctx.cb.emit(patched);
                ctx.commitX(rd, r_tmp2);
            }
            return true;
        }
        // CCMP / CCMN immediate
        if ((insn & 0x1fe0_0c10) == 0x1a40_0800 and (insn & 0x2000_0000) != 0) {
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const hn = ctx.loadX(rn, r_tmp0);
            const patched = (insn & ~@as(u32, 0x3e0)) | (@as(u32, hn) << 5);
            ctx.cb.emit(patched);
            return true;
        }
        // ADD/SUB extended reg (Rn is SP, Rd is SP if S=0!)
        if ((insn & 0x1f20_0000) == 0x0b20_0000 and ((insn >> 22) & 3) == 0 and ((insn >> 10) & 7) <= 4) {
            const set_flags = (insn & 0x2000_0000) != 0;
            const rm: u5 = @truncate((insn >> 16) & 0x1f);
            const rn: u5 = @truncate((insn >> 5) & 0x1f);
            const rd: u5 = @truncate(insn & 0x1f);
            const hn = ctx.loadXOrSp(rn, r_tmp0);
            const hm = ctx.loadX(rm, r_tmp1);
            const hd = if (set_flags) ctx.dstX(rd, r_tmp2) else ctx.dstXOrSp(rd, r_tmp2);
            const patched = (insn & ~@as(u32, 0x001f_03ff)) | (@as(u32, hm) << 16) | (@as(u32, hn) << 5) | hd;
            ctx.cb.emit(patched);
            if (set_flags) ctx.commitX(rd, r_tmp2) else ctx.commitXOrSp(rd, r_tmp2);
            return true;
        }
        // Data processing (2 source): UDIV/SDIV/LSLV/LSRV/ASRV/RORV/CRC32
        if ((insn & 0x5fe0_0000) == 0x1ac0_0000) {
            const opc = (insn >> 10) & 0x3f;
            if (opc == 2 or opc == 3 or (opc >= 8 and opc <= 11) or (opc >= 16 and opc <= 23)) {
                const is64 = (insn & 0x8000_0000) != 0;
                if (opc >= 16 and ((is64 and (opc & 3) != 3) or (!is64 and (opc & 3) == 3))) return false;
                const rm: u5 = @truncate((insn >> 16) & 0x1f);
                const rn: u5 = @truncate((insn >> 5) & 0x1f);
                const rd: u5 = @truncate(insn & 0x1f);
                const hn = ctx.loadX(rn, r_tmp0);
                const hm = ctx.loadX(rm, r_tmp1);
                const hd = ctx.dstX(rd, r_tmp2);
                const patched = (insn & ~@as(u32, 0x001f_03ff)) | (@as(u32, hm) << 16) | (@as(u32, hn) << 5) | hd;
                ctx.cb.emit(patched);
                ctx.commitX(rd, r_tmp2);
                return true;
            }
        }
        // Data processing (1 source): RBIT / REV16 / REV32 / REV / CLZ / CLS
        if ((insn & 0x5fe0_0000) == 0x5ac0_0000 and ((insn >> 16) & 0x1f) == 0) {
            const opc = (insn >> 10) & 0x3f;
            const is64 = (insn & 0x8000_0000) != 0;
            if (opc <= 5 and (is64 or opc != 3)) {
                const rn: u5 = @truncate((insn >> 5) & 0x1f);
                const rd: u5 = @truncate(insn & 0x1f);
                const hn = ctx.loadX(rn, r_tmp0);
                const hd = ctx.dstX(rd, r_tmp1);
                const patched = (insn & ~@as(u32, 0x3ff)) | (@as(u32, hn) << 5) | hd;
                ctx.cb.emit(patched);
                ctx.commitX(rd, r_tmp1);
                return true;
            }
        }
        // Data processing (3 source): MADD/MSUB/SMADDL/SMSUBL/UMADDL/UMSUBL/SMULH/UMULH
        if ((insn & 0x7f00_0000) == 0x1b00_0000) {
            const is64 = (insn & 0x8000_0000) != 0;
            const op31 = (insn >> 21) & 7;
            const o0 = (insn >> 15) & 1;
            const ok = (op31 == 0) or (is64 and (op31 == 1 or op31 == 5 or ((op31 == 2 or op31 == 6) and o0 == 0)));
            if (ok) {
                const rm: u5 = @truncate((insn >> 16) & 0x1f);
                const ra: u5 = @truncate((insn >> 10) & 0x1f);
                if ((op31 == 2 or op31 == 6) and ra != 31) return false;
                const rn: u5 = @truncate((insn >> 5) & 0x1f);
                const rd: u5 = @truncate(insn & 0x1f);
                const hn = ctx.loadX(rn, r_tmp0);
                const hm = ctx.loadX(rm, r_tmp1);
                const ha = if (op31 == 2 or op31 == 6) @as(u5, 31) else ctx.loadX(ra, r_tmp2);
                const hd = ctx.dstX(rd, r_scr0);
                const patched = (insn & ~@as(u32, 0x001f_7fff)) | (@as(u32, hm) << 16) | (@as(u32, ha) << 10) | (@as(u32, hn) << 5) | hd;
                ctx.cb.emit(patched);
                ctx.commitX(rd, r_scr0);
                return true;
            }
        }
    }

    // ---- 1:1 Hardware Scalar FP, AdvSIMD NEON & Crypto passthrough ----------
    // Hardware `FPCR` is synced to `cpu.fpcr & 0x07c0_0000` by the JIT trampoline
    // (and inline on `MSR FPCR`), so all allocated Scalar FP, AdvSIMD, and host-supported
    // Crypto instructions execute natively in 1 instruction with zero per-op FPCR checks!
    if ((op0 & 0x7) == 0x7) {
        if (fast_engine.classifyNativeFpSimd(insn, ctx.simd_caps)) |kind| {
            switch (kind) {
                .pure_v => ctx.cb.emit(insn),
                .gpr_to_v => {
                    const rn: u5 = @truncate((insn >> 5) & 0x1f);
                    const hn = ctx.loadX(rn, r_tmp0);
                    ctx.cb.emit((insn & ~@as(u32, 0x3e0)) | (@as(u32, hn) << 5));
                },
                .v_to_gpr => {
                    const rd: u5 = @truncate(insn & 0x1f);
                    const hd = ctx.dstX(rd, r_tmp0);
                    ctx.cb.emit((insn & ~@as(u32, 0x1f)) | hd);
                    ctx.commitX(rd, r_tmp0);
                },
            }
            return true;
        }
    }

    return false;
}

/// Emit native load/store with 7-instruction zero-flag-clobber SoftTLB + hoisting!
fn tryEmitNativeMem(ctx: *Ctx, pc: u64, insn: u32) bool {
    // DC CVAU = NOP (CTR_EL0.IDC = 1, requires el >= 1 or SCTLR_EL1.UCI)
    if (ctx.el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7b20) return true;
    // EL1 DC IVAC = NOP
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd508_7620) return true;
    // Single-core IC IVAU: a translation check, and nothing more for the page of the last
    // one (Cpu.smp_ic_last_page), as for 63 of a page's 64 cache lines.
    if (!ctx.smp_active and ctx.el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7520) {
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.movReg64(r_tmp0, ht);
        const miss_br = ctx.emitSoftTlbCheck(false, 1);
        const fast_op = ctx.cb.pos;
        ctx.cb.ubfx64(r_tmp1, ctx.loadX(rt_reg, r_tmp1), 0, 12);
        ctx.cb.subReg64(r_tmp0, r_tmp0, r_tmp1); // host address of the page
        ctx.cb.ldr64(r_tmp1, r_cpu, off_cpu_smp_ic_last_page);
        ctx.cb.eorReg64(r_tmp0, r_tmp0, r_tmp1);
        const same_br = ctx.cb.pos;
        ctx.cb.cbz64(r_tmp0, 0);
        ctx.emitFallbackStep(pc, insn);
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, false, false, 1, fast_op);
        ctx.cb.patchB(done_br, ctx.cb.pos);
        ctx.cb.patchImm19(same_br, ctx.cb.pos);
        return true;
    }
    // DC ZVA = fast 64-byte zero via 4 native STP XZR, XZR (with fast SoftTLB refill!)
    if (ctx.el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7420) {
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.lsrImm64(r_tmp0, ht, 6);
        ctx.cb.lslImm64(r_tmp0, r_tmp0, 6);
        const miss_br = ctx.emitSoftTlbCheck(true, 64);
        const fast_op = ctx.cb.pos;
        ctx.cb.stp64(31, 31, r_tmp0, 0);
        ctx.cb.stp64(31, 31, r_tmp0, 16);
        ctx.cb.stp64(31, 31, r_tmp0, 32);
        ctx.cb.stp64(31, 31, r_tmp0, 48);
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, true, false, 64, fast_op);
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Unsigned immediate offset load/store: [Xn, #uimm * scale] ----------
    if ((insn & 0x3b00_0000) == 0x3900_0000) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const imm12: u64 = (insn >> 10) & 0xfff;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);

        if (!is_vec and size == 3 and opc == 2) return true; // PRFM -> NOP
        if (!is_vec and ((size == 3 and opc == 3) or (size == 2 and opc == 3))) return false;
        if (is_vec and size != 0 and (opc & 2) != 0) return false;
        const is_128 = is_vec and size == 0 and (opc & 2) != 0;
        const is_load = if (is_vec) ((opc & 1) != 0) else (opc != 0);
        const shift: u3 = if (is_128) 4 else size;
        const bytes: u32 = @as(u32, 1) << shift;
        const byte_off: u64 = imm12 << shift;

        // Loop-invariant hoisted fast path: literally ONE native ARM64 load/store!
        if (ctx.findHoisted(rn, !is_load, byte_off, bytes)) |h| {
            if (is_vec) {
                const patched = (insn & ~@as(u32, 0x003f_ffe0)) | ((h.off >> shift) << 10) | (@as(u32, h.reg) << 5);
                ctx.cb.emit(patched);
            } else if (is_load) {
                const ht = ctx.dstX(rt_reg, r_tmp1);
                const patched = (insn & ~@as(u32, 0x003f_ffff)) | ((h.off >> shift) << 10) | (@as(u32, h.reg) << 5) | ht;
                ctx.cb.emit(patched);
                ctx.commitX(rt_reg, r_tmp1);
            } else {
                const ht = ctx.loadX(rt_reg, r_tmp1);
                const patched = (insn & ~@as(u32, 0x003f_ffff)) | ((h.off >> shift) << 10) | (@as(u32, h.reg) << 5) | ht;
                ctx.cb.emit(patched);
            }
            return true;
        }

        // Compute guest VA into r_tmp0 (x26) without clobbering NZCV
        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        if (byte_off == 0) {
            ctx.cb.movReg64(r_tmp0, hn);
        } else if (byte_off < 4096) {
            ctx.cb.addImm64(r_tmp0, hn, @intCast(byte_off));
        } else {
            ctx.cb.movImm64(r_tmp1, byte_off);
            ctx.cb.addReg64(r_tmp0, hn, r_tmp1, 0);
        }

        const miss_br = ctx.emitSoftTlbCheck(!is_load, bytes);
        const fast_op = ctx.cb.pos;
        // Hit! Emit native load/store from [x26, #0]!
        if (is_vec) {
            const patched = (insn & ~@as(u32, 0x003f_ffe0)) | (@as(u32, r_tmp0) << 5);
            ctx.cb.emit(patched);
        } else if (is_load) {
            const ht = ctx.dstX(rt_reg, r_tmp1);
            const patched = (insn & ~@as(u32, 0x003f_ffff)) | (@as(u32, r_tmp0) << 5) | ht;
            ctx.cb.emit(patched);
            ctx.commitX(rt_reg, r_tmp1);
        } else {
            const ht = ctx.loadX(rt_reg, r_tmp1);
            const patched = (insn & ~@as(u32, 0x003f_ffff)) | (@as(u32, r_tmp0) << 5) | ht;
            ctx.cb.emit(patched);
        }
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);

        // Miss path: fast SoftTLB refill for vector, slow helper for GPR!
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        if (is_vec) {
            ctx.emitTlbFillOrFallback(pc, insn, !is_load, false, bytes, fast_op);
        } else {
            emitMemSlowCall(ctx, pc, insn, is_vec, is_128, is_load, size, opc, rt_reg);
        }
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Unscaled / pre-index / post-index / unprivileged load/store --------
    if ((insn & 0x3b20_0000) == 0x3800_0000) {
        const mode: u2 = @truncate((insn >> 10) & 3);
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        if (mode == 2 and is_vec) return false;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const simm9_raw: u64 = (insn >> 12) & 0x1ff;
        const simm9: i64 = @as(i64, @bitCast(simm9_raw << 55)) >> 55;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);

        if (!is_vec and size == 3 and opc == 2 and mode == 0) return true; // PRFUM -> NOP
        if (!is_vec and ((size == 3 and opc >= 2) or (size == 2 and opc == 3))) return false;
        if (!is_vec and (mode == 1 or mode == 3) and rn != 31 and rt_reg == rn) return false;
        if (is_vec and size != 0 and (opc & 2) != 0) return false;
        const is_128 = is_vec and size == 0 and (opc & 2) != 0;
        const is_load = if (is_vec) ((opc & 1) != 0) else (opc != 0);
        const shift: u3 = if (is_128) 4 else size;
        const bytes: u32 = @as(u32, 1) << shift;

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        if ((mode == 0 or mode == 2 or mode == 3) and simm9 != 0) {
            if (simm9 > 0) ctx.cb.addImm64(r_tmp0, hn, @intCast(simm9)) else ctx.cb.subImm64(r_tmp0, hn, @intCast(-simm9));
        } else {
            ctx.cb.movReg64(r_tmp0, hn);
        }

        const miss_br = if (mode == 2) ctx.emitSoftTlbCheckEl0(!is_load, bytes) else ctx.emitSoftTlbCheck(!is_load, bytes);
        const fast_op = ctx.cb.pos;
        // Convert to unsigned offset #0 encoding from [x26, #0]!
        const base_op: u32 = (insn & 0xffc0_0000) | 0x0100_0000;
        if (is_vec) {
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | rt_reg);
        } else if (is_load) {
            const ht = ctx.dstX(rt_reg, r_tmp1);
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | ht);
            ctx.commitX(rt_reg, r_tmp1);
        } else {
            const ht = ctx.loadX(rt_reg, r_tmp1);
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | ht);
        }
        if (mode == 1 or mode == 3) {
            const wn = ctx.loadXOrSp(rn, r_tmp0);
            const dn = ctx.dstXOrSp(rn, r_tmp0);
            if (simm9 > 0) ctx.cb.addImm64(dn, wn, @intCast(simm9)) else if (simm9 < 0) ctx.cb.subImm64(dn, wn, @intCast(-simm9));
            ctx.commitXOrSp(rn, r_tmp0);
        }
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);

        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        if (mode == 2) {
            ctx.emitTlbFillOrFallback(pc, insn, !is_load, true, bytes, fast_op);
        } else if (is_vec) {
            ctx.emitTlbFillOrFallback(pc, insn, !is_load, false, bytes, fast_op);
        } else {
            emitMemSlowCall(ctx, pc, insn, is_vec, is_128, is_load, size, opc, rt_reg);
            if (mode == 1 or mode == 3) {
                const wn = ctx.loadXOrSp(rn, r_tmp0);
                const dn = ctx.dstXOrSp(rn, r_tmp0);
                if (simm9 > 0) ctx.cb.addImm64(dn, wn, @intCast(simm9)) else if (simm9 < 0) ctx.cb.subImm64(dn, wn, @intCast(-simm9));
                ctx.commitXOrSp(rn, r_tmp0);
            }
        }
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Load/Store Pair (LDP / STP / LDPSW / LDNP / STNP) ------------------
    if ((insn & 0x3a00_0000) == 0x2800_0000) {
        const opc: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const mode: u3 = @truncate((insn >> 23) & 7);
        if (mode > 3) return false;
        const is_load = ((insn >> 22) & 1) != 0;
        if (!is_vec and (opc == 3 or (opc == 1 and (!is_load or mode == 0)))) return false;
        if (is_vec and opc == 3) return false;
        const imm7_raw: u64 = (insn >> 15) & 0x7f;
        const imm7: i64 = @as(i64, @bitCast(imm7_raw << 57)) >> 57;
        const rt2: u5 = @truncate((insn >> 10) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt1: u5 = @truncate(insn & 0x1f);
        if (is_load and rt1 == rt2) return false;
        if (!is_vec and (mode == 1 or mode == 3) and rn != 31 and (rt1 == rn or rt2 == rn)) return false;

        const shift: u3 = if (is_vec) @as(u3, opc) + 2 else (if (opc == 2) @as(u3, 3) else @as(u3, 2));
        const total_bytes: u32 = (@as(u32, 1) << shift) * 2;
        const byte_off: i64 = imm7 << shift;

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        if (mode != 1 and byte_off != 0) {
            if (byte_off > 0) ctx.cb.addImm64(r_tmp0, hn, @intCast(byte_off)) else ctx.cb.subImm64(r_tmp0, hn, @intCast(-byte_off));
        } else {
            ctx.cb.movReg64(r_tmp0, hn);
        }

        const miss_br = ctx.emitSoftTlbCheck(!is_load, total_bytes);
        const fast_op = ctx.cb.pos;
        // Emit signed-offset #0 LDP/STP from [x26, #0]!
        const base_pair: u32 = (insn & 0xc440_0000) | 0x2900_0000;
        if (is_vec) {
            ctx.cb.emit(base_pair | (@as(u32, rt2) << 10) | (@as(u32, r_tmp0) << 5) | rt1);
        } else if (is_load) {
            const h1 = ctx.dstX(rt1, r_tmp1);
            const h2 = ctx.dstX(rt2, r_tmp2);
            ctx.cb.emit(base_pair | (@as(u32, h2) << 10) | (@as(u32, r_tmp0) << 5) | h1);
            ctx.commitX(rt1, r_tmp1);
            ctx.commitX(rt2, r_tmp2);
        } else {
            const h1 = ctx.loadX(rt1, r_tmp1);
            const h2 = ctx.loadX(rt2, r_tmp2);
            ctx.cb.emit(base_pair | (@as(u32, h2) << 10) | (@as(u32, r_tmp0) << 5) | h1);
        }
        if (mode == 1 or mode == 3) {
            const wn = ctx.loadXOrSp(rn, r_tmp0);
            const dn = ctx.dstXOrSp(rn, r_tmp0);
            if (byte_off > 0) ctx.cb.addImm64(dn, wn, @intCast(byte_off)) else if (byte_off < 0) ctx.cb.subImm64(dn, wn, @intCast(-byte_off));
            ctx.commitXOrSp(rn, r_tmp0);
        }
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);

        // Miss: fill SoftTLB and retry native LDP/STP directly (or fallback on fault/cross-page/code-page)!
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, !is_load, false, total_bytes, fast_op);
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Register-offset load/store: [Xn, Xm/Wm, ext/shift] -----------------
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
        if (!is_vec and size == 3 and opc == 2) return true; // PRFM -> NOP
        if (!is_vec and ((size == 3 and opc == 3) or (size == 2 and opc == 3))) return false;
        if (is_vec and size != 0 and (opc & 2) != 0) return false;
        const is_128 = is_vec and size == 0 and (opc & 2) != 0;
        const is_load = if (is_vec) ((opc & 1) != 0) else (opc != 0);
        const shift: u3 = if (s_bit) (if (is_128) @as(u3, 4) else @as(u3, size)) else 0;
        const bytes: u32 = @as(u32, 1) << (if (is_128) @as(u3, 4) else @as(u3, size));

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        if (rm == 31) {
            ctx.cb.movReg64(r_tmp0, hn);
        } else {
            const hm = ctx.loadX(rm, r_tmp1);
            // ADD X26, hn, hm, <option> #<shift>  (encoding: 0x8b20_0000 | (hm<<16) | (option<<13) | (shift<<10) | (hn<<5) | r_tmp0)
            // Note: ADD (extended reg) treats Rn=31 as SP, never clobbers NZCV!
            ctx.cb.emit(0x8b20_0000 | (@as(u32, hm) << 16) | (@as(u32, option) << 13) | (@as(u32, shift) << 10) | (@as(u32, hn) << 5) | r_tmp0);
        }

        const miss_br = ctx.emitSoftTlbCheck(!is_load, bytes);
        const fast_op = ctx.cb.pos;
        const base_op: u32 = (insn & 0xffc0_0000) | 0x0100_0000;
        if (is_vec) {
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | rt_reg);
        } else if (is_load) {
            const ht = ctx.dstX(rt_reg, r_tmp1);
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | ht);
            ctx.commitX(rt_reg, r_tmp1);
        } else {
            const ht = ctx.loadX(rt_reg, r_tmp1);
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | ht);
        }
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        if (is_vec) {
            ctx.emitTlbFillOrFallback(pc, insn, !is_load, false, bytes, fast_op);
        } else {
            emitMemSlowCall(ctx, pc, insn, is_vec, is_128, is_load, size, opc, rt_reg);
        }
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Literal load: LDR Wt/Xt/SWt/St/Dt/Qt, label ------------------------
    if ((insn & 0x3b00_0000) == 0x1800_0000) {
        const opc: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        if (!is_vec and opc == 3) return true; // PRFM literal -> NOP
        if (is_vec and opc == 3) return false;
        const imm19_raw: u64 = (insn >> 5) & 0x7_ffff;
        const imm19: i64 = @as(i64, @bitCast(imm19_raw << 45)) >> 45;
        const target = pc +% @as(u64, @bitCast(imm19 << 2));
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const sz: u2 = if (is_vec) (if (opc == 2) 0 else if (opc == 0) 2 else 3) else (if (opc == 1) 3 else 2);
        const is_128 = is_vec and opc == 2;
        const bytes: u32 = if (is_128) 16 else (@as(u32, 1) << sz);

        ctx.cb.movImm64(r_tmp0, target);
        const miss_br = ctx.emitSoftTlbCheck(false, bytes);
        if (is_vec) {
            const base_op: u32 = if (is_128) 0x3dc0_0000 else if (opc == 0) 0xbd40_0000 else 0xfd40_0000;
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | rt_reg);
        } else {
            const ht = ctx.dstX(rt_reg, r_tmp1);
            const base_op: u32 = if (opc == 0) 0xb940_0000 else if (opc == 1) 0xf940_0000 else 0xb980_0000;
            ctx.cb.emit(base_op | (@as(u32, r_tmp0) << 5) | ht);
            ctx.commitX(rt_reg, r_tmp1);
        }
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        const slow_opc: u2 = if (opc == 2) 2 else 1;
        emitMemSlowCall(ctx, pc, insn, is_vec, is_128, true, sz, slow_opc, rt_reg);
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return true;
    }

    // ---- AdvSIMD Structure LD1..LD4 / ST1..ST4 / LD1R..LD4R (no-offset & post-index) ----
    if ((insn & 0xbf20_0000) == 0x0c00_0000 or (insn & 0xbf00_0000) == 0x0d00_0000) {
        const q: u32 = (insn >> 30) & 1;
        const is_single = ((insn >> 24) & 1) != 0;
        const post = ((insn >> 23) & 1) != 0;
        const is_load = ((insn >> 22) & 1) != 0;
        const rm: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        if (!post and rm != 0) return false;

        var total_bytes: u32 = 0;
        if (!is_single) {
            const opcode = (insn >> 12) & 0xf;
            const sz2 = (insn >> 10) & 3;
            if (opcode == 8 or opcode == 4 or opcode == 0) {
                if (sz2 == 3 and q == 0) return false;
                const nregs: u32 = if (opcode == 8) 2 else if (opcode == 4) 3 else 4;
                total_bytes = nregs * (@as(u32, 8) << @intCast(q));
            } else {
                const count: u32 = switch (opcode) {
                    7 => 1,
                    10 => 2,
                    6 => 3,
                    2 => 4,
                    else => return false,
                };
                total_bytes = count * (@as(u32, 8) << @intCast(q));
            }
        } else {
            const r_bit = (insn >> 21) & 1;
            const opc3 = (insn >> 13) & 7;
            const s_bit = (insn >> 12) & 1;
            const sz2 = (insn >> 10) & 3;
            const nregs: u32 = (((opc3 & 1) << 1) | r_bit) + 1;
            const scale_raw = opc3 >> 1;
            var elem_bytes: u32 = 0;
            if (scale_raw == 0) {
                elem_bytes = 1;
            } else if (scale_raw == 1 and (sz2 & 1) == 0) {
                elem_bytes = 2;
            } else if (scale_raw == 2 and (sz2 & 2) == 0) {
                if ((sz2 & 1) == 0) {
                    elem_bytes = 4;
                } else if (s_bit == 0) {
                    elem_bytes = 8;
                } else {
                    return false;
                }
            } else if (scale_raw == 3 and is_load and s_bit == 0 and !(nregs > 1 and sz2 == 3 and q == 0)) {
                elem_bytes = @as(u32, 1) << @intCast(sz2);
            } else {
                return false;
            }
            total_bytes = nregs * elem_bytes;
        }

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        ctx.cb.movReg64(r_tmp0, hn);

        const miss_br = ctx.emitSoftTlbCheck(!is_load, total_bytes);
        const fast_op = ctx.cb.pos;
        // Strip post-index bit 23 and Rm[20:16], targeting [r_tmp0] (`[x26]`).
        ctx.cb.emit((insn & ~@as(u32, 0x009f_03e0)) | (@as(u32, r_tmp0) << 5));
        if (post) {
            if (rm == 31) {
                const wn = ctx.loadXOrSp(rn, r_tmp0);
                const dn = ctx.dstXOrSp(rn, r_tmp0);
                ctx.cb.addImm64(dn, wn, @intCast(total_bytes));
                ctx.commitXOrSp(rn, r_tmp0);
            } else {
                const hm = ctx.loadX(rm, r_tmp1);
                const wn = ctx.loadXOrSp(rn, r_tmp0);
                const dn = ctx.dstXOrSp(rn, r_tmp0);
                ctx.cb.addReg64(dn, wn, hm, 0);
                ctx.commitXOrSp(rn, r_tmp0);
            }
        }
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);

        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, !is_load, false, total_bytes, fast_op);
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Load-Acquire / Store-Release: LDAR / LDARH / LDARB / STLR / STLRH / STLRB / LDAPR -
    if ((insn & 0x3fff_fc00) == 0x08df_fc00 or
        (insn & 0x3fff_fc00) == 0x089f_fc00 or
        (insn & 0x3fff_fc00) == 0x38bf_c000)
    {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_store = (insn & 0x3fff_fc00) == 0x089f_fc00;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        ctx.cb.movReg64(r_tmp0, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.andLowBits64(r_scr0, r_tmp0, size);
            const pos = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            break :blk pos;
        } else null;
        const miss_br = ctx.emitSoftTlbCheck(is_store, bytes);
        const fast_op = ctx.cb.pos;
        if (is_store) {
            const ht = ctx.loadX(rt_reg, r_tmp1);
            ctx.cb.emit((insn & ~@as(u32, 0x3ff)) | (@as(u32, r_tmp0) << 5) | ht);
        } else {
            const ht = ctx.dstX(rt_reg, r_tmp1);
            // Emit ARMv8.0 LDAR for LDAPR too (strictly stronger ordering, works on every ARMv8.0+ host!).
            const base_ld = if ((insn & 0x3fff_fc00) == 0x38bf_c000)
                (0x08df_fc00 | (insn & 0xc000_0000))
            else
                (insn & ~@as(u32, 0x3ff));
            ctx.cb.emit(base_ld | (@as(u32, r_tmp0) << 5) | ht);
            ctx.commitX(rt_reg, r_tmp1);
        }
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, is_store, false, bytes, fast_op);
        const done_br2 = ctx.cb.pos;
        ctx.cb.bRel(0);
        if (unaligned_br) |ub| {
            ctx.cb.patchImm19(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchB(done_br, ctx.cb.pos);
        ctx.cb.patchB(done_br2, ctx.cb.pos);
        return true;
    }

    // ---- Native Hardware LSE Atomics: LDADD/LDCLR/LDEOR/LDSET/LD*MAX/MIN/SWP -
    if (ctx.has_lse and ((insn & 0x3f20_8c00) == 0x3820_0000 or (insn & 0x3f20_fc00) == 0x3820_8000)) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        ctx.cb.movReg64(r_tmp0, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.andLowBits64(r_scr0, r_tmp0, size);
            const pos = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            break :blk pos;
        } else null;
        const miss_br = ctx.emitSoftTlbCheck(true, bytes);
        const fast_op = ctx.cb.pos;
        const hs = ctx.loadX(rs, r_tmp1);
        const ht = ctx.dstX(rt_reg, r_tmp2);
        ctx.cb.emit((insn & ~@as(u32, 0x001f_03ff)) | (@as(u32, hs) << 16) | (@as(u32, r_tmp0) << 5) | ht);
        ctx.commitX(rt_reg, r_tmp2);
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, true, false, bytes, fast_op);
        const done_br2 = ctx.cb.pos;
        ctx.cb.bRel(0);
        if (unaligned_br) |ub| {
            ctx.cb.patchImm19(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchB(done_br, ctx.cb.pos);
        ctx.cb.patchB(done_br2, ctx.cb.pos);
        return true;
    }

    // ---- Native Hardware LSE Compare-and-Swap: CAS / CASA / CASL / CASAL ----
    if (ctx.has_lse and (insn & 0x3fa0_7c00) == 0x08a0_7c00) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        ctx.cb.movReg64(r_tmp0, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.andLowBits64(r_scr0, r_tmp0, size);
            const pos = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            break :blk pos;
        } else null;
        const miss_br = ctx.emitSoftTlbCheck(true, bytes);
        const fast_op = ctx.cb.pos;
        const hs = ctx.loadX(rs, r_tmp1);
        const ht = ctx.loadX(rt_reg, r_tmp2);
        ctx.cb.emit((insn & ~@as(u32, 0x001f_03ff)) | (@as(u32, hs) << 16) | (@as(u32, r_tmp0) << 5) | ht);
        ctx.commitX(rs, r_tmp1);
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, true, false, bytes, fast_op);
        const done_br2 = ctx.cb.pos;
        ctx.cb.bRel(0);
        if (unaligned_br) |ub| {
            ctx.cb.patchImm19(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchB(done_br, ctx.cb.pos);
        ctx.cb.patchB(done_br2, ctx.cb.pos);
        return true;
    }

    // ---- Fast Single-Core Exclusive Load/Store: LDXR/LDAXR & STXR/STLXR -----
    if (!ctx.smp_active and (insn & 0x3fff_7c00) == 0x085f_7c00) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        ctx.cb.movReg64(r_tmp0, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.andLowBits64(r_scr0, r_tmp0, size);
            const pos = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            break :blk pos;
        } else null;
        const miss_br = ctx.emitSoftTlbCheck(false, bytes);
        const fast_op = ctx.cb.pos;
        // Save guest VA (= Xn/SP, untouched before writing rt_reg!) into exclusive monitor
        const va_reg = ctx.loadXOrSp(rn, r_scr0);
        ctx.cb.str64(va_reg, r_cpu, off_cpu_exclusive_addr);
        ctx.cb.movz(r_scr0, 1, 0);
        ctx.cb.str8(r_scr0, r_cpu, off_cpu_exclusive_valid);
        ctx.cb.movz(r_scr0, @intCast(bytes), 0);
        ctx.cb.str8(r_scr0, r_cpu, off_cpu_exclusive_size);
        // Regular native unsigned-offset #0 load from [r_tmp0, #0]
        const ht = ctx.dstX(rt_reg, r_tmp1);
        const ld_op: u32 = switch (size) {
            0 => 0x3940_0000, // LDRB
            1 => 0x7940_0000, // LDRH
            2 => 0xb940_0000, // LDR W
            3 => 0xf940_0000, // LDR X
        };
        ctx.cb.emit(ld_op | (@as(u32, r_tmp0) << 5) | ht);
        ctx.cb.str64(ht, r_cpu, off_cpu_exclusive_value);
        ctx.commitX(rt_reg, r_tmp1);
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, false, false, bytes, fast_op);
        const done_br2 = ctx.cb.pos;
        ctx.cb.bRel(0);
        if (unaligned_br) |ub| {
            ctx.cb.patchImm19(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchB(done_br, ctx.cb.pos);
        ctx.cb.patchB(done_br2, ctx.cb.pos);
        return true;
    }

    if (!ctx.smp_active and (insn & 0x3fe0_7c00) == 0x0800_7c00) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        if (rs != 31 and (rs == rt_reg or (rs == rn and rn != 31))) return false;
        const bytes: u32 = @as(u32, 1) << size;

        const hn = ctx.loadXOrSp(rn, r_tmp0);
        if (ctx.sa_enabled and rn == 31) {
            ctx.cb.andLowBits64(r_scr0, hn, 4);
            const ok_sp = ctx.cb.pos;
            ctx.cb.cbz64(r_scr0, 0);
            ctx.emitFaultExit(pc);
            ctx.cb.patchImm19(ok_sp, ctx.cb.pos);
        }
        ctx.cb.movReg64(r_tmp0, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.andLowBits64(r_scr0, r_tmp0, size);
            const pos = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            break :blk pos;
        } else null;
        // Probe SoftTLB write BEFORE checking monitor (ARM architecture faults on unmapped/RO STXR even when monitor is clear!)
        const miss_br = ctx.emitSoftTlbCheck(true, bytes);
        const fast_op = ctx.cb.pos;
        // Check local monitor: exclusive_valid != 0 && ((va ^ exclusive_addr) >> 6) == 0
        ctx.cb.ldr8(r_scr0, r_cpu, off_cpu_exclusive_valid);
        const mon_fail0 = ctx.cb.pos;
        ctx.cb.cbz64(r_scr0, 0);
        ctx.cb.ldr64(r_scr0, r_cpu, off_cpu_exclusive_addr);
        const va_reg = ctx.loadXOrSp(rn, r_scr1);
        ctx.cb.eorReg64(r_scr0, r_scr0, va_reg);
        ctx.cb.lsrImm64(r_scr0, r_scr0, 6);
        const mon_fail1 = ctx.cb.pos;
        ctx.cb.cbnz64(r_scr0, 0);
        // Monitor matches & writable RAM verified!
        const ht = ctx.loadX(rt_reg, r_tmp1);
        const st_op: u32 = switch (size) {
            0 => 0x3900_0000, // STRB
            1 => 0x7900_0000, // STRH
            2 => 0xb900_0000, // STR W
            3 => 0xf900_0000, // STR X
        };
        ctx.cb.emit(st_op | (@as(u32, r_tmp0) << 5) | ht);
        ctx.cb.str8(31, r_cpu, off_cpu_exclusive_valid);
        if (rs != 31) {
            const hs = ctx.dstX(rs, r_tmp1);
            ctx.cb.movz(hs, 0, 0);
            ctx.commitX(rs, r_tmp1);
        }
        const done_ok = ctx.cb.pos;
        ctx.cb.bRel(0);

        // Monitor failed -> clear exclusive_valid and set Ws = 1!
        const fail_pos = ctx.cb.pos;
        ctx.cb.patchImm19(mon_fail0, fail_pos);
        ctx.cb.patchImm19(mon_fail1, fail_pos);
        ctx.cb.str8(31, r_cpu, off_cpu_exclusive_valid);
        if (rs != 31) {
            const hs = ctx.dstX(rs, r_tmp1);
            ctx.cb.movz(hs, 1, 0);
            ctx.commitX(rs, r_tmp1);
        }
        const done_fail = ctx.cb.pos;
        ctx.cb.bRel(0);

        ctx.cb.patchImm19(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, true, false, bytes, fast_op);
        const done_miss = ctx.cb.pos;
        ctx.cb.bRel(0);
        if (unaligned_br) |ub| {
            ctx.cb.patchImm19(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchB(done_ok, ctx.cb.pos);
        ctx.cb.patchB(done_fail, ctx.cb.pos);
        ctx.cb.patchB(done_miss, ctx.cb.pos);
        return true;
    }

    return false;
}

fn emitMemSlowCall(
    ctx: *Ctx,
    pc: u64,
    insn: u32,
    is_vec: bool,
    is_128: bool,
    is_load: bool,
    size: u2,
    opc: u2,
    rt_reg: u5,
) void {
    // r_tmp0 (x26) STILL holds guest VA because emitSoftTlbCheck jumped BEFORE `add x26, x26, x17`!
    // Save VA in r_tmp2 (callee-saved? x28 IS preserved across calls in our trampoline,
    // wait: x28 is callee-saved on ARM64 AAPCS64!! x19..x28 are ALL callee-saved!)
    // So r_tmp0 (x26) is ALREADY callee-saved across C helper calls!!
    if (is_vec) {
        ctx.emitFallbackStep(pc, insn);
        return;
    }
    _ = is_128;
    const signed = (opc >= 2);
    const sx64 = (opc == 2);

    ctx.cb.stp64Pre(29, 30, 31, -16);
    ctx.callSpillSub();
    ctx.cb.movImm64(r_scr0, pc);
    ctx.cb.str64(r_scr0, r_jit, off_jit_exit_pc);
    if (is_load) {
        ctx.cb.movReg64(0, r_cpu);
        ctx.cb.ldr64(1, r_jit, off_jit_mem_ptr);
        ctx.cb.movReg64(2, r_jit);
        ctx.cb.movReg64(3, r_tmp0); // guest VA!
        ctx.cb.movz(4, @as(u16, size) | (if (signed) @as(u16, 4) else 0), 0);
        ctx.cb.ldr64(r_scr0, r_jit, off_jit_helpers + @offsetOf(rt.HelperPtrs, "load_slow"));
        ctx.cb.blr(r_scr0);
        // Save loaded value in r_tmp1 (x27, callee-saved)
        ctx.cb.movReg64(r_tmp1, 0);
        if (signed and !sx64) {
            ctx.cb.movReg32(r_tmp1, r_tmp1);
        }
        // Check faulted flag!
        ctx.cb.ldr32(r_scr0, r_jit, off_jit_faulted);
        const ok_ld = ctx.cb.pos;
        ctx.cb.cbz32(r_scr0, 0);
        // Fault! cpu already has exact pre-instruction state from spill_sub!
        ctx.cb.ldp64Post(29, 30, 31, 16);
        ctx.cb.ldr32(r_scr0, r_cpu, off_cpu_nzcv);
        ctx.cb.msrNzcv(r_scr0);
        ctx.cb.movImm64(r_scr0, pc);
        ctx.cb.str64(r_scr0, r_cpu, off_cpu_pc);
        ctx.cb.ret();
        ctx.cb.patchImm19(ok_ld, ctx.cb.pos);

        ctx.callReloadSub();
        ctx.cb.ldp64Post(29, 30, 31, 16);
        if (rt_reg != 31) {
            const ht = ctx.dstX(rt_reg, r_tmp2);
            ctx.cb.movReg64(ht, r_tmp1);
            ctx.commitX(rt_reg, r_tmp2);
        }
    } else {
        // Store value: load guest rt_reg from cpu (already spilled!)
        ctx.cb.movReg64(0, r_cpu);
        ctx.cb.ldr64(1, r_jit, off_jit_mem_ptr);
        ctx.cb.movReg64(2, r_jit);
        ctx.cb.movReg64(3, r_tmp0); // guest VA!
        if (rt_reg == 31) {
            ctx.cb.movz(4, 0, 0);
        } else {
            ctx.cb.ldr64(4, r_cpu, off_cpu_regs + @as(u32, rt_reg) * 8);
        }
        ctx.cb.movz(5, size, 0);
        ctx.cb.ldr64(r_scr0, r_jit, off_jit_helpers + @offsetOf(rt.HelperPtrs, "store_slow"));
        ctx.cb.blr(r_scr0);
        const ok_st = ctx.cb.pos;
        ctx.cb.cbz64(0, 0);
        ctx.cb.ldp64Post(29, 30, 31, 16);
        ctx.cb.ldr32(r_scr0, r_cpu, off_cpu_nzcv);
        ctx.cb.msrNzcv(r_scr0);
        ctx.cb.movImm64(r_scr0, pc);
        ctx.cb.str64(r_scr0, r_cpu, off_cpu_pc);
        ctx.cb.ret();
        ctx.cb.patchImm19(ok_st, ctx.cb.pos);

        ctx.callReloadSub();
        ctx.cb.ldp64Post(29, 30, 31, 16);
    }
}

fn emitInsn(ctx: *Ctx, pc: u64, insn: u32) void {
    if (unallocated.isUnallocated(insn)) {
        ctx.emitFallbackStep(pc, insn);
        return;
    }
    // All ARM64 HINT NOPs (except WFE 0xd503_205f and WFI 0xd503_207f!)
    if ((insn & 0xffff_f01f) == 0xd503_201f and insn != 0xd503_205f and insn != 0xd503_207f) {
        return;
    }
    // CLREX: clear local exclusive monitor inline!
    if ((insn & 0xffff_f0ff) == 0xd503_305f) {
        ctx.cb.str8(31, r_cpu, off_cpu_exclusive_valid);
        return;
    }
    // DMB: pure hardware barrier in SMP, NOP on single-core (zero NZCV clobber!)
    if ((insn & 0xffff_f0ff) == 0xd503_30bf) {
        if (ctx.smp_active) ctx.cb.dmbIsh();
        return;
    }
    // DSB: when SMP active, check if any TLBI/IC shootdown is pending (zero NZCV clobber!);
    // fast path (99.9%) runs native `dsb ish`, slow path calls `helperStepOne` to wait.
    if ((insn & 0xffff_f0ff) == 0xd503_309f) {
        if (ctx.smp_active) {
            ctx.cb.ldr64(r_tmp0, r_cpu, off_cpu_smp_tlbi_targets);
            ctx.cb.ldr64(r_tmp1, r_cpu, off_cpu_smp_ic_targets);
            ctx.cb.orrReg64(r_tmp0, r_tmp0, r_tmp1);
            ctx.cb.ldr64(r_tmp1, r_cpu, off_cpu_smp_ic_last_page);
            ctx.cb.addImm64(r_tmp1, r_tmp1, 1); // 0 iff == maxInt(u64)
            ctx.cb.orrReg64(r_tmp0, r_tmp0, r_tmp1);
            const fast_br = ctx.cb.pos;
            ctx.cb.cbz64(r_tmp0, 0);
            ctx.emitFallbackStep(pc, insn);
            const done_br = ctx.cb.pos;
            ctx.cb.bRel(0);
            ctx.cb.patchImm19(fast_br, ctx.cb.pos);
            ctx.cb.dsbIsh();
            ctx.cb.patchB(done_br, ctx.cb.pos);
        }
        return;
    }
    // ISB: when SMP active, check if another core published a newer decoded_epoch or TLB request!
    if ((insn & 0xffff_f0ff) == 0xd503_30df) {
        if (ctx.smp_active) {
            ctx.cb.dmbIsh();
            ctx.cb.ldr64(r_tmp0, r_jit, off_jit_smp_epoch_ptr);
            ctx.cb.ldr64(r_tmp0, r_tmp0, 0);
            ctx.cb.ldr64(r_tmp1, r_jit, off_jit_seen_epoch);
            ctx.cb.eorReg64(r_tmp0, r_tmp0, r_tmp1);
            ctx.cb.ldr64(r_tmp1, r_jit, off_jit_smp_tlb_req_ptr);
            ctx.cb.ldr64(r_tmp1, r_tmp1, 0);
            ctx.cb.ldr64(r_tmp2, r_jit, off_jit_seen_tlb_req);
            ctx.cb.eorReg64(r_tmp1, r_tmp1, r_tmp2);
            ctx.cb.orrReg64(r_tmp0, r_tmp0, r_tmp1);
            const ok_br = ctx.cb.pos;
            ctx.cb.cbz64(r_tmp0, 0);
            ctx.emitSmpSyncExit(pc +% 4);
            ctx.cb.patchImm19(ok_br, ctx.cb.pos);
        }
        return;
    }
    // Hot MRS / MSR / DAIF / DIT / FP / TTBR0 fast-paths
    if ((insn & 0xffff_f0ff) == 0xd503_405f) { // MSR DIT, #imm4
        if (((insn >> 8) & 1) != 0) {
            ctx.cb.movz(r_tmp0, 1, 0);
            ctx.cb.str8(r_tmp0, r_cpu, off_cpu_dit);
        } else {
            ctx.cb.str8(31, r_cpu, off_cpu_dit);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_42a0) { // MRS Xt, DIT
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr8(hd, r_cpu, off_cpu_dit);
            ctx.cb.lslImm64(hd, hd, 24);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_42a0) { // MSR DIT, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.ubfx64(r_tmp0, ht, 24, 1);
        ctx.cb.str8(r_tmp0, r_cpu, off_cpu_dit);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_4420) { // MRS Xt, FPSR
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_fpsr);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_4420) { // MSR FPSR, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.movImm64(r_tmp1, 0x0800_009f);
        ctx.cb.andReg64(r_tmp0, ht, r_tmp1);
        ctx.cb.str64(r_tmp0, r_cpu, off_cpu_fpsr);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_4400) { // MRS Xt, FPCR
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_fpcr);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_4400) { // MSR FPCR, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.movImm64(r_tmp1, 0x07c0_0000);
        ctx.cb.andReg64(r_tmp0, ht, r_tmp1);
        ctx.cb.str64(r_tmp0, r_cpu, off_cpu_fpcr);
        ctx.cb.emit(0xd51b_4400 | @as(u32, r_tmp0)); // msr fpcr, r_tmp0
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd51b_d060) { // MSR TPIDRRO_EL0, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_tpidrro_el0);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd518_5200) { // MSR ESR_EL1, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_esr_el1);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd518_6000) { // MSR FAR_EL1, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_far_el1);
        return;
    }
    if (ctx.el >= 1 and ((insn & 0xffff_ffe0) == 0xd518_2000 or (insn & 0xffff_ffe0) == 0xd518_2020)) { // MSR TTBR0_EL1 / TTBR1_EL1, Xt
        const is_ttbr1 = (insn & 0x20) != 0;
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.movReg64(r_tmp0, ht);
        ctx.cb.ldr64(r_tmp1, r_cpu, if (is_ttbr1) off_cpu_ttbr1_el1 else off_cpu_ttbr0_el1);
        ctx.cb.eorReg64(r_scr0, r_tmp0, r_tmp1);
        const same_br = ctx.cb.pos;
        ctx.cb.cbz64(r_scr0, 0);

        ctx.cb.stp64Pre(29, 30, 31, -16);
        ctx.callSpillSub();
        ctx.cb.movReg64(0, r_cpu);
        ctx.cb.movReg64(1, r_jit);
        ctx.cb.movReg64(2, r_tmp0);
        ctx.cb.movImm64(3, (pc +% 4) | @as(u64, @intFromBool(is_ttbr1)));
        ctx.cb.ldr64(r_scr0, r_jit, off_jit_helpers + @offsetOf(rt.HelperPtrs, "write_ttbr0"));
        ctx.cb.blr(r_scr0);
        const stay_br = ctx.cb.pos;
        ctx.cb.cbz64(0, 0);
        ctx.cb.ldp64Post(29, 30, 31, 16);
        ctx.cb.ldr32(r_scr0, r_cpu, off_cpu_nzcv);
        ctx.cb.msrNzcv(r_scr0);
        ctx.cb.subImm64(r_budget, r_budget, 1);
        ctx.cb.ret();
        ctx.cb.patchImm19(stay_br, ctx.cb.pos);
        ctx.callReloadSub();
        ctx.cb.ldp64Post(29, 30, 31, 16);
        ctx.cb.patchImm19(same_br, ctx.cb.pos);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_f0ff) == 0xd503_40df) { // MSR DAIFSet, #imm4
        const mask: u16 = @intCast(((insn >> 8) & 0xf) << 6);
        if (mask != 0) {
            ctx.cb.ldr64(r_tmp0, r_cpu, off_cpu_daif);
            ctx.cb.movz(r_tmp1, mask, 0);
            ctx.cb.orrReg64(r_tmp0, r_tmp0, r_tmp1);
            ctx.cb.str64(r_tmp0, r_cpu, off_cpu_daif);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_f0ff) == 0xd503_40ff) { // MSR DAIFClr, #imm4
        const mask: u16 = @intCast(((insn >> 8) & 0xf) << 6);
        if (mask == 0) return;
        ctx.cb.ldr64(r_tmp0, r_cpu, off_cpu_daif);
        if ((mask & 0x80) == 0) {
            ctx.cb.movz(r_tmp1, mask, 0);
            ctx.cb.bicReg64(r_tmp0, r_tmp0, r_tmp1);
            ctx.cb.str64(r_tmp0, r_cpu, off_cpu_daif);
            return;
        }
        const already_unmasked = ctx.cb.pos;
        ctx.cb.tbz(r_tmp0, 7, 0);
        const irq_br = ctx.emitBranchIfIrqPending();
        ctx.cb.patchImm14(already_unmasked, ctx.cb.pos);
        ctx.cb.movz(r_tmp1, mask, 0);
        ctx.cb.bicReg64(r_tmp0, r_tmp0, r_tmp1);
        ctx.cb.str64(r_tmp0, r_cpu, off_cpu_daif);
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.patchIrqPendingBranch(irq_br, ctx.cb.pos);
        ctx.emitFallbackStep(pc, insn);
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd51b_4220) { // MSR DAIF, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp1);
        ctx.cb.ubfx64(r_tmp1, ht, 6, 4);
        ctx.cb.lslImm64(r_tmp1, r_tmp1, 6);
        const keep_masked = ctx.cb.pos;
        ctx.cb.tbnz(r_tmp1, 7, 0);
        ctx.cb.ldr64(r_tmp0, r_cpu, off_cpu_daif);
        const already_unmasked = ctx.cb.pos;
        ctx.cb.tbz(r_tmp0, 7, 0);
        const irq_br = ctx.emitBranchIfIrqPending();
        const store_pos = ctx.cb.pos;
        ctx.cb.patchImm14(keep_masked, store_pos);
        ctx.cb.patchImm14(already_unmasked, store_pos);
        ctx.cb.str64(r_tmp1, r_cpu, off_cpu_daif);
        const done_br = ctx.cb.pos;
        ctx.cb.bRel(0);
        ctx.patchIrqPendingBranch(irq_br, ctx.cb.pos);
        ctx.emitFallbackStep(pc, insn);
        ctx.cb.patchB(done_br, ctx.cb.pos);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_4000) { // MRS Xt, SPSR_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_spsr_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd518_4000) { // MSR SPSR_EL1, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_spsr_el1);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_4020) { // MRS Xt, ELR_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_elr_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd518_4020) { // MSR ELR_EL1, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_elr_el1);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_5200) { // MRS Xt, ESR_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_esr_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_6000) { // MRS Xt, FAR_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_far_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_c000) { // MRS Xt, VBAR_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_vbar_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_2000) { // MRS Xt, TTBR0_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_ttbr0_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_2020) { // MRS Xt, TTBR1_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_ttbr1_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_4100) { // MRS Xt, SP_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_sp_el0);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd518_4100) { // MSR SP_EL0, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_sp_el0);
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_d080) { // MRS Xt, TPIDR_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_tpidr_el1);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd518_d080) { // MSR TPIDR_EL1, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_tpidr_el1);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_d040) { // MRS Xt, TPIDR_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_tpidr_el0);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_d040) { // MSR TPIDR_EL0, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.str64(ht, r_cpu, off_cpu_tpidr_el0);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_d060) { // MRS Xt, TPIDRRO_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_tpidrro_el0);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd53b_4220) { // MRS Xt, DAIF (EL1 local_irq_save!)
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.ldr64(hd, r_cpu, off_cpu_daif);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_4200) { // MRS Xt, NZCV
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.mrsNzcv(hd);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_4200) { // MSR NZCV, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, r_tmp0);
        ctx.cb.msrNzcv(ht);
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_00e0) { // MRS Xt, DCZID_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            if (ctx.el0_sys_ok) {
                ctx.cb.movz(hd, 4, 0);
            } else {
                // EL0 without SCTLR_EL1.DZE or UCI: DZP (bit 4) = !DZE.
                ctx.cb.ldr64(r_tmp0, r_cpu, off_cpu_sctlr);
                ctx.cb.ubfx64(r_tmp0, r_tmp0, 14, 1);
                ctx.cb.lslImm64(r_tmp0, r_tmp0, 4);
                ctx.cb.movz(r_tmp1, 0x14, 0);
                ctx.cb.eorReg64(hd, r_tmp0, r_tmp1);
            }
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_e000) { // MRS Xt, CNTFRQ_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, r_tmp0);
            ctx.cb.movImm64(hd, boot.arch_timer_freq);
            ctx.commitX(rd, r_tmp0);
        }
        return;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_e040 or (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd53b_e020)) { // MRS Xt, CNTVCT_EL0 / EL1 CNTPCT_EL0
        if (ctx.timer_fast) |tf| {
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                ctx.cb.isb();
                ctx.cb.mrsCntvct(r_tmp0);
                if (comptime builtin.is_test) {
                    ctx.cb.movImm64(r_tmp1, @intFromPtr(&host_clock.testing.counter_offset));
                    ctx.cb.ldr64(r_tmp1, r_tmp1, 0);
                    ctx.cb.addReg64(r_tmp0, r_tmp0, r_tmp1, 0);
                }
                // As Clock.now does it (host_clock.zig): the core's copy of the window must still
                // be the clock's, and the counter in it. If not, the interpreter reads the
                // counter: that opens a window if there is none, and brings a new copy.
                ctx.cb.ldp64(r_scr0, r_scr1, r_jit, off_jit_timer_number);
                ctx.cb.ldp64(r_tmp1, r_tmp2, r_jit, off_jit_timer_window);
                ctx.cb.ldr64(r_scr0, r_scr0, 0);
                ctx.cb.subReg64(r_tmp1, r_tmp0, r_tmp1);
                ctx.cb.eorReg64(r_scr0, r_scr0, r_scr1);
                ctx.cb.orrRegLsr64(r_tmp1, r_scr0, r_tmp1, @intCast(tf.scale.window_shift));
                const outside = ctx.cb.pos;
                ctx.cb.cbnz64(r_tmp1, 0);
                ctx.cb.subReg64(r_tmp0, r_tmp0, r_tmp2);
                const mult_hi = tf.scale.mult_hi;
                const mult_lo = tf.scale.mult_lo;
                if (mult_lo == 0) {
                    if (mult_hi == 1) {
                        // 1 GHz host counter (Graviton3/4, ARMv8.6+): 1 tick == 1 ns.
                    } else if (mult_hi != 0 and std.math.isPowerOfTwo(mult_hi)) {
                        ctx.cb.lslImm64(r_tmp0, r_tmp0, @intCast(@ctz(mult_hi)));
                    } else {
                        ctx.cb.movImm64(r_tmp1, mult_hi);
                        ctx.cb.madd64(r_tmp0, r_tmp0, r_tmp1, 31);
                    }
                } else {
                    ctx.cb.movImm64(r_tmp2, mult_lo);
                    ctx.cb.umulh64(r_tmp2, r_tmp0, r_tmp2);
                    ctx.cb.movImm64(r_tmp1, mult_hi);
                    ctx.cb.madd64(r_tmp0, r_tmp0, r_tmp1, r_tmp2);
                }
                ctx.cb.ldp64(r_tmp1, r_tmp2, r_jit, off_jit_timer_bias);
                ctx.cb.addReg64(r_tmp0, r_tmp0, r_tmp1, 0);
                ctx.cb.bicAsr63(r_tmp0, r_tmp0);
                const hd = ctx.dstX(rd, r_tmp0);
                ctx.cb.addRegLsr64(hd, r_tmp2, r_tmp0, 4);
                ctx.commitX(rd, r_tmp0);
                const done = ctx.cb.pos;
                ctx.cb.bRel(0);
                ctx.cb.patchImm19(outside, ctx.cb.pos);
                ctx.emitFallbackStep(pc, insn);
                ctx.cb.patchB(done, ctx.cb.pos);
            }
            return;
        }
    }

    if (tryEmitNativeAlu(ctx, pc, insn)) return;
    if (tryEmitNativeMem(ctx, pc, insn)) return;
    ctx.emitFallbackStep(pc, insn);
}

fn findLoopHoists(entries: []const InsnEntry, out: *[max_hoists]HoistInfo) u8 {
    var loop_written: u32 = 0;
    for (entries) |entry| {
        if (entry.kind == .set_lr) {
            loop_written |= @as(u32, 1) << 30;
            continue;
        }
        const insn = entry.word;
        const r0: u5 = @truncate(insn & 0x1f);
        const r5: u5 = @truncate((insn >> 5) & 0x1f);
        const r10: u5 = @truncate((insn >> 10) & 0x1f);
        const r16: u5 = @truncate((insn >> 16) & 0x1f);
        const op0 = (insn >> 25) & 0xf;
        if ((insn & 0x3b00_0000) == 0x3900_0000) {
            const is_vec = ((insn >> 26) & 1) != 0;
            const opc = (insn >> 22) & 3;
            if (!is_vec and opc != 0 and r0 != 31) loop_written |= @as(u32, 1) << r0;
            continue;
        }
        if ((insn & 0x7c00_0000) == 0x1400_0000) {
            if ((insn & 0x8000_0000) != 0) loop_written |= @as(u32, 1) << 30;
            continue;
        }
        if ((insn & 0xff00_0010) == 0x5400_0000 or (insn & 0x7c00_0000) == 0x3400_0000) continue;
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

    const hoist_regs = [_]u5{ 24, 23, 15 };
    var count: u8 = 0;
    for (entries) |entry| {
        if (entry.kind != .normal) continue;
        const insn = entry.word;
        if ((insn & 0x3b00_0000) != 0x3900_0000) continue;
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        if (!is_vec and ((size == 3 and opc >= 2) or (size == 2 and opc == 3))) continue;
        const is_write = if (is_vec) ((opc & 1) == 0) else (opc == 0);
        const is_128 = is_vec and size == 0 and (opc & 2) != 0;
        const shift: u3 = if (is_128) 4 else size;
        const bytes: u64 = @as(u64, 1) << shift;
        const imm12: u64 = (insn >> 10) & 0xfff;
        const off: u64 = imm12 << shift;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        if (((loop_written >> rn) & 1) != 0) continue;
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
                .host_reg = hoist_regs[count],
            };
            count += 1;
        }
    }
    return count;
}

fn emitExternalBranch(ctx: *Ctx, target_pc: u64) void {
    ctx.cb.movImm64(r_tmp0, target_pc);
    ctx.cb.movz(r_scr0, rt.ExitReason.branch_miss, 0);
    ctx.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
    ctx.jumpEpilogue();
}

/// Emit budget decrement & SMP poll (zero NZCV clobber: uses `sub` + `tbz`/`tbnz`!)
fn emitBackedgeGuard(ctx: *Ctx, target_pc: u64, target_bb: u16) void {
    // If budget <= 0 (sign bit 63 set, OR zero via `cbz`!), exit cleanly with NZCV untouched!
    const ok_pos = ctx.cb.pos;
    ctx.cb.tbz(r_budget, 63, 0);
    // budget < 0 -> exit!
    ctx.cb.movImm64(r_tmp0, target_pc);
    ctx.cb.movz(r_scr0, if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget, 0);
    ctx.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
    ctx.jumpEpilogue();
    ctx.cb.patchImm14(ok_pos, ctx.cb.pos);

    if (ctx.smp_active) {
        // Check every 64 iterations via low 6 bits of budget: `(budget & 0x3f) != 0` skips poll!
        ctx.cb.andLowBits64(r_scr0, r_budget, 6);
        const skip_poll = ctx.cb.pos;
        ctx.cb.cbnz64(r_scr0, 0);

        // Check stop flag
        ctx.cb.ldr64(r_scr0, r_jit, off_jit_smp_stop_ptr);
        ctx.cb.ldr8(r_scr0, r_scr0, 0);
        const hit_stop = ctx.cb.pos;
        ctx.cb.cbnz64(r_scr0, 0);

        // Check decoded_epoch != seen_epoch (zero NZCV clobber: EOR + CBNZ!)
        ctx.cb.ldr64(r_scr0, r_jit, off_jit_smp_epoch_ptr);
        ctx.cb.ldr64(r_scr0, r_scr0, 0);
        ctx.cb.ldr64(r_scr1, r_jit, off_jit_seen_epoch);
        ctx.cb.eorReg64(r_scr0, r_scr0, r_scr1);
        const hit_ep = ctx.cb.pos;
        ctx.cb.cbnz64(r_scr0, 0);

        // Check tlb_request != seen_tlb_req
        ctx.cb.ldr64(r_scr0, r_jit, off_jit_smp_tlb_req_ptr);
        ctx.cb.ldr64(r_scr0, r_scr0, 0);
        ctx.cb.ldr64(r_scr1, r_jit, off_jit_seen_tlb_req);
        ctx.cb.eorReg64(r_scr0, r_scr0, r_scr1);
        const hit_tlb = ctx.cb.pos;
        ctx.cb.cbnz64(r_scr0, 0);

        const cont_br = ctx.cb.pos;
        ctx.cb.bRel(0);

        const smp_exit_pos = ctx.cb.pos;
        ctx.cb.patchImm19(hit_stop, smp_exit_pos);
        ctx.cb.patchImm19(hit_ep, smp_exit_pos);
        ctx.cb.patchImm19(hit_tlb, smp_exit_pos);
        ctx.cb.movImm64(r_tmp0, target_pc);
        ctx.cb.movz(r_scr0, rt.ExitReason.smp_event, 0);
        ctx.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
        ctx.jumpEpilogue();

        ctx.cb.patchB(cont_br, ctx.cb.pos);
        ctx.cb.patchImm19(skip_poll, ctx.cb.pos);
    }

    ctx.addPatch(ctx.cb.pos, target_bb, .b);
    ctx.cb.bRel(0);
}

fn emitSharedEpilogue(ctx: *Ctx) void {
    // Patch all jumps to epilogue!
    const ep_pos = ctx.cb.pos;
    for (ctx.epilogue_jumps[0..ctx.epilogue_jump_count]) |at| {
        ctx.cb.patchB(at, ep_pos);
    }

    // Spill mapped guest GPRs & V regs to cpu (hardware NZCV stays live for chaining!)
    ctx.emitSpillMappedRegs();

    // Store exit PC (in r_tmp0 = x26) to cpu.pc & jit.exit_pc
    ctx.cb.str64(r_tmp0, r_cpu, off_cpu_pc);
    ctx.cb.str64(r_tmp0, r_jit, off_jit_exit_pc);

    // Inter-region direct native `br x16` chaining via 2-way 2048-set Xfer cache!
    // Only chain if budget > 0 (sign bit 63 == 0 && budget != 0) AND exit_reason == branch_miss!
    const no_chain0 = ctx.cb.pos;
    ctx.cb.tbnz(r_budget, 63, 0);
    const no_chain1 = ctx.cb.pos;
    ctx.cb.cbz64(r_budget, 0);
    ctx.cb.ldr32(r_scr0, r_jit, off_jit_exit_reason);
    ctx.cb.movz(r_scr1, rt.ExitReason.branch_miss, 0);
    ctx.cb.eorReg64(r_scr0, r_scr0, r_scr1);
    const no_chain2 = ctx.cb.pos;
    ctx.cb.cbnz64(r_scr0, 0);

    // Compute x27 = &jit.xfer[(npc >> 2) & 2047][0] (each 2-way set = 64 bytes = 1 << 6)
    ctx.cb.ubfx64(r_tmp1, r_tmp0, 2, rt.xfer_bits);
    ctx.cb.movImm64(r_tmp2, @offsetOf(rt.Arm64Jit, "xfer"));
    ctx.cb.addReg64(r_tmp2, r_jit, r_tmp2, 0);
    ctx.cb.addReg64(r_tmp1, r_tmp2, r_tmp1, 6);

    // x28 = jit.xfer_gen[jit.cur_el] | jit.cur_el (supports direct native `br x16` chaining across SVC & ERET!)
    ctx.cb.ldr64(r_scr0, r_jit, off_jit_cur_el);
    ctx.cb.addReg64(r_tmp2, r_jit, r_scr0, 3);
    ctx.cb.ldr64(r_tmp2, r_tmp2, off_jit_xfer_gen_el0);
    ctx.cb.orrReg64(r_tmp2, r_tmp2, r_scr0);

    // Way 0: [x27 + 0] = tag_pc, [x27 + 8] = code_ptr, [x27 + 16] = el_gen
    ctx.cb.ldp64(r_scr0, r_scr1, r_tmp1, 0); // scr0 = tag_pc, scr1 = code_ptr
    ctx.cb.eorReg64(r_scr0, r_scr0, r_tmp0);
    const w0_miss0 = ctx.cb.pos;
    ctx.cb.cbnz64(r_scr0, 0);
    ctx.cb.ldr64(r_scr0, r_tmp1, 16);
    ctx.cb.eorReg64(r_scr0, r_scr0, r_tmp2);
    const w0_miss1 = ctx.cb.pos;
    ctx.cb.cbnz64(r_scr0, 0);
    ctx.cb.br(r_scr1); // CHAIN DIRECTLY TO NEXT REGION (ZERO RETURN TO ZIG, LIVE NZCV!)

    const w1_pos = ctx.cb.pos;
    ctx.cb.patchImm19(w0_miss0, w1_pos);
    ctx.cb.patchImm19(w0_miss1, w1_pos);

    // Way 1: +32 bytes
    ctx.cb.ldp64(r_scr0, r_scr1, r_tmp1, 32);
    ctx.cb.eorReg64(r_scr0, r_scr0, r_tmp0);
    const w1_miss0 = ctx.cb.pos;
    ctx.cb.cbnz64(r_scr0, 0);
    ctx.cb.ldr64(r_scr0, r_tmp1, 48);
    ctx.cb.eorReg64(r_scr0, r_scr0, r_tmp2);
    const w1_miss1 = ctx.cb.pos;
    ctx.cb.cbnz64(r_scr0, 0);
    ctx.cb.br(r_scr1);

    const ret_pos = ctx.cb.pos;
    ctx.cb.patchImm14(no_chain0, ret_pos);
    ctx.cb.patchImm19(no_chain1, ret_pos);
    ctx.cb.patchImm19(no_chain2, ret_pos);
    ctx.cb.patchImm19(w1_miss0, ret_pos);
    ctx.cb.patchImm19(w1_miss1, ret_pos);
    ctx.cb.ret();

    // Shared per-region subroutines (eliminates 90% of inline spill/reload/fault code bloat!)
    if (ctx.spill_call_count > 0) {
        const spill_pos = ctx.cb.pos;
        for (ctx.spill_calls[0..ctx.spill_call_count]) |at| ctx.cb.patchB(at, spill_pos);
        ctx.emitSpillMappedRegs();
        ctx.cb.mrsNzcv(r_scr0);
        ctx.cb.str32(r_scr0, r_cpu, off_cpu_nzcv);
        // Reset host FPCR to 0 before calling into Zig helpers.
        ctx.cb.emit(0xd53b_4400 | @as(u32, r_scr0)); // mrs r_scr0, fpcr
        const fpcr_z = ctx.cb.pos;
        ctx.cb.cbz64(r_scr0, 0);
        ctx.cb.emit(0xd51b_441f); // msr fpcr, xzr
        ctx.cb.patchImm19(fpcr_z, ctx.cb.pos);
        ctx.cb.ret();
    }
    if (ctx.reload_call_count > 0) {
        const reload_pos = ctx.cb.pos;
        for (ctx.reload_calls[0..ctx.reload_call_count]) |at| ctx.cb.patchB(at, reload_pos);
        ctx.emitLoadMappedRegs();
        // Re-sync hardware FPCR to `cpu.fpcr & 0x07c0_0000` after helper return.
        ctx.cb.ldr64(r_scr0, r_cpu, off_cpu_fpcr);
        ctx.cb.movz(r_scr1, 0x07c0, 1);
        ctx.cb.andReg64(r_scr0, r_scr0, r_scr1);
        ctx.cb.emit(0xd53b_4400 | @as(u32, r_scr1)); // mrs r_scr1, fpcr
        ctx.cb.eorReg64(r_scr1, r_scr0, r_scr1);
        const fpcr_same = ctx.cb.pos;
        ctx.cb.cbz64(r_scr1, 0);
        ctx.cb.emit(0xd51b_4400 | @as(u32, r_scr0)); // msr fpcr, r_scr0
        ctx.cb.patchImm19(fpcr_same, ctx.cb.pos);
        ctx.cb.ldr32(r_scr0, r_cpu, off_cpu_nzcv);
        ctx.cb.msrNzcv(r_scr0);
        ctx.cb.ret();
    }
    if (ctx.fault_jump_count > 0) {
        const fault_pos = ctx.cb.pos;
        for (ctx.fault_jumps[0..ctx.fault_jump_count]) |at| ctx.cb.patchB(at, fault_pos);
        ctx.emitSpillMappedRegs();
        ctx.cb.str64(r_tmp0, r_cpu, off_cpu_pc);
        ctx.cb.str64(r_tmp0, r_jit, off_jit_exit_pc);
        ctx.cb.movz(r_scr0, rt.ExitReason.fault, 0);
        ctx.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
        ctx.cb.movz(r_scr0, 1, 0);
        ctx.cb.str32(r_scr0, r_jit, off_jit_faulted);
        ctx.cb.ret();
    }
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

pub fn compileRegion(
    jit: *rt.Arm64Jit,
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    entry_pc: u64,
    el: u2,
    sa_enabled: bool,
    el0_sys_ok: bool,
    out_ptr: [*]u8,
    out_cap: usize,
) ?CompileResult {
    const start_epoch = cpu.decoded_epoch;
    const smp_active = jit.smp_active != 0;

    // 1. Discover CFG blocks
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
            if (b_len > 0 and findBlock(blocks[0..num_blocks], cur_pc) >= 0) break;
            const fetched = cpu.fetchCodeWordNoFault(mem, cur_pc) orelse break;
            if (!recordCodePage(&vpages, &paddrs, &paddr_count, cur_pc, fetched.paddr_base)) break;
            const word = fetched.insn;

            const t = decodeTerm(cur_pc, word, el, el0_sys_ok, smp_active);
            if (t.is_term) {
                // Inline pure leaf `BL` callees (<= 12 insns ending in `RET X30`)!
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
                        var seen_pa = false;
                        for (leaf_vpages[0..leaf_paddr_cnt], leaf_paddrs[0..leaf_paddr_cnt]) |va, pa| {
                            if (va == lpc & ~@as(u64, 0xfff) and pa == lf.paddr_base) {
                                seen_pa = true;
                                break;
                            }
                        }
                        if (!seen_pa) {
                            if (leaf_paddr_cnt >= leaf_paddrs.len) break;
                            leaf_paddrs[leaf_paddr_cnt] = lf.paddr_base;
                            leaf_vpages[leaf_paddr_cnt] = lpc & ~@as(u64, 0xfff);
                            leaf_paddr_cnt += 1;
                        }
                        if (lf.insn == 0xd65f_03c0) {
                            leaf_ok = true;
                            break;
                        }
                        const lt = decodeTerm(lpc, lf.insn, el, el0_sys_ok, smp_active);
                        if (lt.is_term or insnMayWriteX30(lf.insn)) break;
                        leaf_words[leaf_len] = lf.insn;
                        leaf_pcs[leaf_len] = lpc;
                        leaf_len += 1;
                        lpc +%= 4;
                    }
                    if (leaf_ok) {
                        var pages_fit = true;
                        for (leaf_vpages[0..leaf_paddr_cnt], leaf_paddrs[0..leaf_paddr_cnt]) |va, pa| {
                            if (!recordCodePage(&vpages, &paddrs, &paddr_count, va, pa)) {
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
                            b_exec_len += @intCast(leaf_len + 2);
                            cur_pc +%= 4;
                            continue;
                        }
                    }
                }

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

    var ctx = Ctx{
        .cb = enc.CodeBuf.init(out_ptr, out_cap),
        .el = el,
        .sa_enabled = sa_enabled,
        .el0_sys_ok = el0_sys_ok,
        .smp_active = smp_active,
        .has_lse = jit.has_lse,
        .simd_caps = jit.simd_caps,
        .timer_fast = cpu.hostTimerFastParams(),
    };

    const is_self_loop = (num_blocks == 1) and
        (blocks[0].term == .branch_cond or blocks[0].term == .cbz or blocks[0].term == .cbnz or blocks[0].term == .tbz or blocks[0].term == .tbnz or blocks[0].term == .branch_uncond) and
        (blocks[0].taken_bb == 0);
    const n_hoists: u8 = if (is_self_loop) findLoopHoists(entries[0..num_insns], &ctx.hoists) else 0;
    ctx.hoist_count = n_hoists;

    allocateRegs(&ctx, entries[0..num_insns], n_hoists);

    // 2. Prologue: load allocated guest regs (hardware NZCV is ALREADY live!)
    ctx.emitLoadMappedRegs();

    // If self-loop with loop-invariant hoists: pre-validate hoists into x24/x23/x15!
    var hoist_fallback_jumps: [max_hoists * 2]usize = undefined;
    var hoist_fb_n: usize = 0;
    if (is_self_loop and n_hoists > 0) {
        for (ctx.hoists[0..n_hoists]) |h| {
            const hn = ctx.loadXOrSp(h.rn, r_tmp0);
            if (ctx.sa_enabled and h.rn == 31) {
                ctx.cb.andLowBits64(r_scr0, hn, 4);
                hoist_fallback_jumps[hoist_fb_n] = ctx.cb.pos;
                hoist_fb_n += 1;
                ctx.cb.cbnz64(r_scr0, 0);
            }
            if (h.min_off == 0) {
                ctx.cb.movReg64(r_tmp0, hn);
            } else if (h.min_off < 4096) {
                ctx.cb.addImm64(r_tmp0, hn, @intCast(h.min_off));
            } else {
                ctx.cb.movImm64(r_tmp1, h.min_off);
                ctx.cb.addReg64(r_tmp0, hn, r_tmp1, 0);
            }
            const span: u32 = @intCast(h.max_end - h.min_off);
            const miss = ctx.emitSoftTlbCheck(h.is_write, span);
            hoist_fallback_jumps[hoist_fb_n] = miss;
            hoist_fb_n += 1;
            ctx.cb.movReg64(h.host_reg, r_tmp0);
        }

        // Fast hoisted self-loop!
        ctx.hoists_active = true;
        blocks[0].code_pos = ctx.cb.pos;
        emitBlockFull(&ctx, &blocks[0], 0, entries[0..num_insns]);
        ctx.hoists_active = false;

        // Patch hoisted self-loop back-edges right now before emitting fallback loop!
        for (ctx.patches[0..ctx.patch_count]) |p| {
            const target = blocks[p.target_bb].code_pos;
            switch (p.kind) {
                .b => ctx.cb.patchB(p.at, target),
                .imm19 => ctx.cb.patchImm19(p.at, target),
                .imm14 => ctx.cb.patchImm14(p.at, target),
            }
        }
        ctx.patch_count = 0;

        // Standard self-loop fallback (when hoist pre-check missed SoftTLB on first touch!)
        const fb_pos = ctx.cb.pos;
        for (hoist_fallback_jumps[0..hoist_fb_n]) |at| ctx.cb.patchImm19(at, fb_pos);
        blocks[0].code_pos = ctx.cb.pos;
        emitBlockFull(&ctx, &blocks[0], 0, entries[0..num_insns]);
    } else {
        for (0..num_blocks) |bi| {
            blocks[bi].code_pos = ctx.cb.pos;
            emitBlockFull(&ctx, &blocks[bi], bi, entries[0..num_insns]);
        }
    }

    // 3. Patch all internal branch targets!
    for (ctx.patches[0..ctx.patch_count]) |p| {
        const target = blocks[p.target_bb].code_pos;
        switch (p.kind) {
            .b => ctx.cb.patchB(p.at, target),
            .imm19 => ctx.cb.patchImm19(p.at, target),
            .imm14 => ctx.cb.patchImm14(p.at, target),
        }
    }

    // 4. Shared epilogue + inter-region direct native `br x16` chaining!
    emitSharedEpilogue(&ctx);

    if (ctx.cb.overflow) return null;
    return .{
        .code_bytes = ctx.cb.pos * 4,
        .block_count = @intCast(num_blocks),
        .insn_count = @intCast(num_insns),
        .paddr_count = paddr_count,
        .paddrs = paddrs,
        .vpages = vpages,
        .start_decoded_epoch = start_epoch,
    };
}

fn emitBlockFull(ctx: *Ctx, blk: *const Block, bi: usize, entries: []const InsnEntry) void {
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    for (0..body_len) |i| {
        const e = entries[blk.insn_start + i];
        switch (e.kind) {
            .normal => emitInsn(ctx, e.pc, e.word),
            .set_lr => {
                const h30 = ctx.dstX(30, r_tmp1);
                ctx.cb.movImm64(h30, e.pc);
                ctx.commitX(30, r_tmp1);
            },
        }
    }

    // Decrement budget (ZERO NZCV clobber: plain `sub`, NOT `subs`!)
    ctx.cb.subImm64(r_budget, r_budget, @intCast(blk.exec_len));

    switch (blk.term) {
        .fallthrough => emitEdge(ctx, blk.fall_bb, blk.fall_pc, bi),
        .branch_uncond => emitEdge(ctx, blk.taken_bb, blk.taken_pc, bi),
        .branch_link => {
            const h30 = ctx.dstX(30, r_tmp1);
            ctx.cb.movImm64(h30, blk.fall_pc);
            ctx.commitX(30, r_tmp1);
            emitExternalBranch(ctx, blk.taken_pc);
        },
        .branch_cond => {
            if (blk.cond >= 14) {
                emitEdge(ctx, blk.taken_bb, blk.taken_pc, bi);
                return;
            }
            // Invert condition to skip taken path!
            const skip_taken = ctx.cb.pos;
            ctx.cb.bCondRel(blk.cond ^ 1, 0);
            emitEdge(ctx, blk.taken_bb, blk.taken_pc, bi);
            ctx.cb.patchImm19(skip_taken, ctx.cb.pos);
            emitEdge(ctx, blk.fall_bb, blk.fall_pc, bi);
        },
        .cbz, .cbnz => {
            const ht = ctx.loadX(blk.reg, r_tmp1);
            const skip_taken = ctx.cb.pos;
            if (blk.term == .cbz) {
                if (blk.is64) ctx.cb.cbnz64(ht, 0) else ctx.cb.cbnz32(ht, 0);
            } else {
                if (blk.is64) ctx.cb.cbz64(ht, 0) else ctx.cb.cbz32(ht, 0);
            }
            emitEdge(ctx, blk.taken_bb, blk.taken_pc, bi);
            ctx.cb.patchImm19(skip_taken, ctx.cb.pos);
            emitEdge(ctx, blk.fall_bb, blk.fall_pc, bi);
        },
        .tbz, .tbnz => {
            const ht = ctx.loadX(blk.reg, r_tmp1);
            const skip_taken = ctx.cb.pos;
            if (blk.term == .tbz) {
                ctx.cb.tbnz(ht, blk.bit_pos, 0);
            } else {
                ctx.cb.tbz(ht, blk.bit_pos, 0);
            }
            emitEdge(ctx, blk.taken_bb, blk.taken_pc, bi);
            ctx.cb.patchImm14(skip_taken, ctx.cb.pos);
            emitEdge(ctx, blk.fall_bb, blk.fall_pc, bi);
        },
        .branch_reg => {
            const hn = ctx.loadX(blk.reg, r_tmp0);
            ctx.cb.movReg64(r_tmp0, hn);
            // Architectural TBI canonicalization (matches Cpu.branchTarget; 3 insns, 0 loads on canonical pointers!)
            ctx.cb.emit(0x9340_dc00 | (@as(u32, r_tmp0) << 5) | r_scr0); // sbfx r_scr0, r_tmp0, #0, #56
            ctx.cb.eorReg64(r_scr1, r_scr0, r_tmp0);
            const tbi_done0 = ctx.cb.pos;
            ctx.cb.cbz64(r_scr1, 0);
            ctx.cb.ldr64(r_scr1, r_cpu, off_cpu_tcr_el1);
            const tbi_hi = ctx.cb.pos;
            ctx.cb.tbnz(r_tmp0, 55, 0);
            const tbi_done1 = ctx.cb.pos;
            ctx.cb.tbz(r_scr1, 37, 0);
            ctx.cb.movReg64(r_tmp0, r_scr0);
            const tbi_done2 = ctx.cb.pos;
            ctx.cb.bRel(0);
            ctx.cb.patchImm14(tbi_hi, ctx.cb.pos);
            const tbi_done3 = ctx.cb.pos;
            ctx.cb.tbz(r_scr1, 38, 0);
            ctx.cb.movReg64(r_tmp0, r_scr0);
            const tbi_end = ctx.cb.pos;
            ctx.cb.patchImm19(tbi_done0, tbi_end);
            ctx.cb.patchImm14(tbi_done1, tbi_end);
            ctx.cb.patchB(tbi_done2, tbi_end);
            ctx.cb.patchImm14(tbi_done3, tbi_end);
            if (blk.cond == 1) { // BLR writes X30 AFTER reading target!
                const h30 = ctx.dstX(30, r_tmp1);
                ctx.cb.movImm64(h30, blk.fall_pc);
                ctx.commitX(30, r_tmp1);
            }
            ctx.cb.movz(r_scr0, rt.ExitReason.branch_miss, 0);
            ctx.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
            ctx.jumpEpilogue();
        },
        .svc => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            ctx.cb.ldr64(r_tmp0, r_cpu, off_cpu_vbar_el1);
            const cold_vbar = ctx.cb.pos;
            ctx.cb.cbz64(r_tmp0, 0);

            ctx.cb.str8(31, r_cpu, off_cpu_exclusive_valid);
            ctx.cb.mrsNzcv(r_tmp1);
            ctx.cb.ldr64(r_scr0, r_cpu, off_cpu_daif);
            ctx.cb.ubfx64(r_scr0, r_scr0, 6, 4);
            ctx.cb.lslImm64(r_scr0, r_scr0, 6);
            ctx.cb.orrReg64(r_tmp1, r_tmp1, r_scr0);
            ctx.cb.ldr8(r_scr0, r_cpu, off_cpu_dit);
            ctx.cb.lslImm64(r_scr0, r_scr0, 24);
            ctx.cb.orrReg64(r_tmp1, r_tmp1, r_scr0);
            if (ctx.el != 0) {
                ctx.cb.movz(r_scr0, 5, 0);
                ctx.cb.orrReg64(r_tmp1, r_tmp1, r_scr0);
            }
            ctx.cb.str64(r_tmp1, r_cpu, off_cpu_spsr_el1);

            const esr_val: u64 = (@as(u64, 0x15) << 26) | (@as(u64, 1) << 25) | ((term_e.word >> 5) & 0xffff);
            ctx.cb.movImm64(r_scr0, esr_val);
            ctx.cb.str64(r_scr0, r_cpu, off_cpu_esr_el1);
            ctx.cb.movImm64(r_scr0, blk.fall_pc);
            ctx.cb.str64(r_scr0, r_cpu, off_cpu_elr_el1);
            ctx.cb.movz(r_scr0, 0x3c0, 0);
            ctx.cb.str64(r_scr0, r_cpu, off_cpu_daif);
            ctx.cb.addImm64(r_tmp0, r_tmp0, if (ctx.el == 0) 0x400 else 0x200);

            if (ctx.el == 0) {
                ctx.cb.movz(r_scr0, 1, 0);
                ctx.cb.str8(r_scr0, r_cpu, off_cpu_current_el);
                ctx.cb.str64(r_scr0, r_jit, off_jit_cur_el);
                ctx.cb.ldr64(r_scr1, r_cpu, off_cpu_block_generation);
                ctx.cb.lslImm64(r_scr1, r_scr1, 2);
                ctx.cb.orrReg64(r_scr1, r_scr1, r_scr0);
                ctx.cb.str64(r_scr1, r_cpu, off_cpu_block_validity);
                const tlb_stride_hi12: u12 = @intCast((rt.tlb_size * 16 * 2) >> 12);
                ctx.cb.addImm64Shifted12(r_tlb_r, r_tlb_r, tlb_stride_hi12);
                ctx.cb.addImm64Shifted12(r_tlb_w, r_tlb_w, tlb_stride_hi12);
            }

            ctx.cb.movz(r_scr0, rt.ExitReason.branch_miss, 0);
            ctx.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
            ctx.jumpEpilogue();

            ctx.cb.patchImm19(cold_vbar, ctx.cb.pos);
            ctx.emitFallbackStep(term_e.pc, term_e.word);
            emitExternalBranch(ctx, blk.fall_pc);
        },
        .eret => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            ctx.cb.ldr64(r_tmp0, r_cpu, off_cpu_elr_el1);
            ctx.cb.ldr64(r_tmp1, r_cpu, off_cpu_spsr_el1);

            // Fast canonical address check (top 8 bits match bit 55)
            ctx.cb.emit(0x9340_dc00 | (@as(u32, r_tmp0) << 5) | r_scr0); // sbfx r_scr0, r_tmp0, #0, #56
            ctx.cb.eorReg64(r_scr0, r_scr0, r_tmp0);
            const cold_tbi = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);

            // When returning to EL0, ensure CPACR_EL1.FPEN == 3 (`!el0FpTrapped()`)
            ctx.cb.andLowBits64(r_scr0, r_tmp1, 4);
            const stay_el1_chk = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            ctx.cb.ldr64(r_scr0, r_cpu, off_cpu_cpacr_el1);
            ctx.cb.ubfx64(r_scr0, r_scr0, 20, 2);
            ctx.cb.movz(r_scr1, 3, 0);
            ctx.cb.eorReg64(r_scr0, r_scr0, r_scr1);
            const cold_fp = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            ctx.cb.patchImm19(stay_el1_chk, ctx.cb.pos);

            // Check `noteIrqUnmask`: if new I == 0 and old I == 1, bail to cold if IRQ pending
            const irq_stayed_masked = ctx.cb.pos;
            ctx.cb.tbnz(r_tmp1, 7, 0);
            ctx.cb.ldr64(r_scr0, r_cpu, off_cpu_daif);
            const already_unmasked = ctx.cb.pos;
            ctx.cb.tbz(r_scr0, 7, 0);
            const cold_irq = ctx.emitBranchIfIrqPending();
            const no_irq_pos = ctx.cb.pos;
            ctx.cb.patchImm14(irq_stayed_masked, no_irq_pos);
            ctx.cb.patchImm14(already_unmasked, no_irq_pos);

            // Commit PSTATE (NZCV, DIT, DAIF)
            ctx.cb.lsrImm64(r_scr0, r_tmp1, 28);
            ctx.cb.lslImm64(r_scr0, r_scr0, 28);
            ctx.cb.str32(r_scr0, r_cpu, off_cpu_nzcv);
            ctx.cb.msrNzcv(r_scr0);
            ctx.cb.ubfx64(r_scr0, r_tmp1, 24, 1);
            ctx.cb.str8(r_scr0, r_cpu, off_cpu_dit);
            ctx.cb.ubfx64(r_scr0, r_tmp1, 6, 4);
            ctx.cb.lslImm64(r_scr0, r_scr0, 6);
            ctx.cb.str64(r_scr0, r_cpu, off_cpu_daif);

            // Switch EL1 -> EL0 if (spsr & 0xf) == 0
            ctx.cb.andLowBits64(r_scr0, r_tmp1, 4);
            const keep_el1 = ctx.cb.pos;
            ctx.cb.cbnz64(r_scr0, 0);
            ctx.cb.str8(31, r_cpu, off_cpu_current_el);
            ctx.cb.str64(31, r_jit, off_jit_cur_el);
            ctx.cb.ldr64(r_scr1, r_cpu, off_cpu_user_block_generation);
            ctx.cb.lslImm64(r_scr1, r_scr1, 2);
            ctx.cb.str64(r_scr1, r_cpu, off_cpu_block_validity);
            const tlb_stride_hi12: u12 = @intCast((rt.tlb_size * 16 * 2) >> 12);
            ctx.cb.subImm64Shifted12(r_tlb_r, r_tlb_r, tlb_stride_hi12);
            ctx.cb.subImm64Shifted12(r_tlb_w, r_tlb_w, tlb_stride_hi12);
            ctx.cb.patchImm19(keep_el1, ctx.cb.pos);

            ctx.cb.movz(r_scr0, rt.ExitReason.branch_miss, 0);
            ctx.cb.str32(r_scr0, r_jit, off_jit_exit_reason);
            ctx.jumpEpilogue();

            const cold_pos = ctx.cb.pos;
            ctx.cb.patchImm19(cold_tbi, cold_pos);
            ctx.cb.patchImm19(cold_fp, cold_pos);
            ctx.patchIrqPendingBranch(cold_irq, cold_pos);
            ctx.emitFallbackStep(term_e.pc, term_e.word);
            emitExternalBranch(ctx, blk.fall_pc);
        },
        .exit_step => {
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
            ctx.emitFallbackStep(term_e.pc, term_e.word);
            emitExternalBranch(ctx, blk.fall_pc);
        },
    }
}

fn emitEdge(ctx: *Ctx, target_bb: i16, target_pc: u64, cur_bi: usize) void {
    if (target_bb < 0) {
        emitExternalBranch(ctx, target_pc);
        return;
    }
    const tbb: u16 = @intCast(target_bb);
    if (tbb <= cur_bi) {
        emitBackedgeGuard(ctx, target_pc, tbb);
    } else {
        ctx.addPatch(ctx.cb.pos, tbb, .b);
        ctx.cb.bRel(0);
    }
}
