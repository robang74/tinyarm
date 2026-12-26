//! Native AArch64-on-x86_64 multi-block JIT region compiler (`X86Jit`).
//!
//! Compiles hot AArch64 regions (1..24 basic blocks, up to 256 instructions)
//! directly into native x86-64 + AVX/AVX2/FMA/BMI/AES-NI machine code:
//! - Top-7 hot guest GPRs mapped to host `r8..r11, rsi, rdi, rbp`; top-12 hot
//!   guest vector registers `V0..V31` mapped to `xmm0..xmm11` (`xmm12..xmm15` scratch).
//! - Backward dead-flag elimination + live `EFLAGS` tracking so `CMP`/`SUBS`/`ADDS`/`TST`
//!   fuse directly into native `Jcc` / `CMOVcc` with zero flag materialization, while
//!   remaining 100% bit-exact across loads/stores, faults, and inter-region chains.
//! - 9-instruction 64K 4-bank SoftTLB inline loads/stores (`256 MiB` reach per bank),
//!   loop-invariant SoftTLB base hoisting, hardware `LOCK` LSE atomics, and direct
//!   native `jmp rcx` inter-region chaining via the 2-way 8192-set `Xfer` cache.
const std = @import("std");
const enc = @import("enc.zig");
const R = enc.Reg;
const Cond = enc.Cond;
const rt = @import("runtime.zig");
const emit_alu = @import("emit_alu.zig");
const emit_fp_simd = @import("emit_fp_simd.zig");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const unallocated = @import("../aarch64_unallocated.zig");
const memory = @import("../memory.zig");
const boot = @import("../boot.zig");

pub const max_blocks: usize = 24;
pub const max_block_insns: usize = 48;
pub const max_region_insns: usize = 256;
pub const max_code_pages: usize = 8;
pub const max_hoists: usize = 2;

pub const off_cpu_pc: u32 = @offsetOf(aarch64_cpu.Cpu, "pc");
pub const off_cpu_regs: u32 = @offsetOf(aarch64_cpu.Cpu, "regs");
pub const off_cpu_sp: u32 = @offsetOf(aarch64_cpu.Cpu, "sp");
pub const off_cpu_nzcv: u32 = @offsetOf(aarch64_cpu.Cpu, "nzcv");
pub const off_cpu_sp_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "sp_el0");
pub const off_cpu_sctlr: u32 = @offsetOf(aarch64_cpu.Cpu, "sctlr_el1");
pub const off_cpu_ttbr0_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "ttbr0_el1");
pub const off_cpu_ttbr1_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "ttbr1_el1");
pub const off_cpu_vbar_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "vbar_el1");
pub const off_cpu_spsr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "spsr_el1");
pub const off_cpu_elr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "elr_el1");
pub const off_cpu_esr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "esr_el1");
pub const off_cpu_far_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "far_el1");
pub const off_cpu_tpidr_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidr_el0");
pub const off_cpu_tpidrro_el0: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidrro_el0");
pub const off_cpu_tpidr_el1: u32 = @offsetOf(aarch64_cpu.Cpu, "tpidr_el1");
pub const off_cpu_fpcr: u32 = @offsetOf(aarch64_cpu.Cpu, "fpcr");
pub const off_cpu_fpsr: u32 = @offsetOf(aarch64_cpu.Cpu, "fpsr");
pub const off_cpu_vregs: u32 = @offsetOf(aarch64_cpu.Cpu, "vregs");
pub const off_cpu_daif: u32 = @offsetOf(aarch64_cpu.Cpu, "daif");
pub const off_cpu_exclusive_valid: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_valid");
pub const off_cpu_exclusive_addr: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_addr");
pub const off_cpu_exclusive_size: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_size");
pub const off_cpu_exclusive_value: u32 = @offsetOf(aarch64_cpu.Cpu, "exclusive_value");
pub const off_cpu_smp_tlbi_targets: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_tlbi_targets");
pub const off_cpu_smp_ic_targets: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_ic_targets");
pub const off_cpu_smp_ic_last_page: u32 = @offsetOf(aarch64_cpu.Cpu, "smp_ic_last_page");

pub const off_jit_exit_pc: u32 = @offsetOf(rt.X86Jit, "exit_pc");
pub const off_jit_exit_reason: u32 = @offsetOf(rt.X86Jit, "exit_reason");
pub const off_jit_faulted: u32 = @offsetOf(rt.X86Jit, "faulted");
pub const off_jit_xfer_gen_el0: u32 = @offsetOf(rt.X86Jit, "xfer_gen_el0");
pub const off_jit_xfer_gen_el1: u32 = @offsetOf(rt.X86Jit, "xfer_gen_el1");
pub const off_jit_mem_ptr: u32 = @offsetOf(rt.X86Jit, "mem_ptr");
pub const off_jit_helpers: u32 = @offsetOf(rt.X86Jit, "helpers");
pub const off_jit_temp_v128: u32 = @offsetOf(rt.X86Jit, "temp_v128");
pub const off_jit_smp_epoch_ptr: u32 = @offsetOf(rt.X86Jit, "smp_epoch_ptr");
pub const off_jit_smp_tlb_req_ptr: u32 = @offsetOf(rt.X86Jit, "smp_tlb_req_ptr");
pub const off_jit_smp_stop_ptr: u32 = @offsetOf(rt.X86Jit, "smp_stop_ptr");
pub const off_jit_seen_epoch: u32 = @offsetOf(rt.X86Jit, "seen_epoch");
pub const off_jit_seen_tlb_req: u32 = @offsetOf(rt.X86Jit, "seen_tlb_req");

// Fixed SysV callee-saved host registers inside JIT code
pub const r_cpu: u4 = R.rbx;
pub const r_jit: u4 = R.r12;
pub const r_tlb_r: u4 = R.r13;
pub const r_tlb_w: u4 = R.r14;
pub const r_budget: u4 = R.r15;

const alloc_pool = [_]u4{ R.r8, R.r9, R.r10, R.r11, R.rsi, R.rdi, R.rbp };
const hoist_regs = [_]u4{ R.rbp, R.rdi };
const v_alloc_pool = [_]u4{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };

pub const LiveFlags = enum(u8) {
    synced_mem,
    live_sub,
    live_add,
    live_logic,
};

pub const CompileResult = struct {
    code_bytes: usize,
    block_count: u16,
    insn_count: u16,
    paddr_count: u8,
    paddrs: [max_code_pages]u64,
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
    exit_step,
};

const InsnKind = enum(u8) {
    normal,
    set_lr,
    leaf_ret,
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
    dead_flags_mask: u64 = 0,
    kills_flags_on_entry: bool = false,
    code_pos: usize = 0,
};

const HoistInfo = struct {
    rn: u5 = 0,
    is_write: bool = false,
    min_off: u64 = 0,
    max_end: u64 = 0,
    host_reg: u4 = R.rbp,
};

const PendingPatch = struct {
    imm_pos: usize,
    target_bb: u16,
};

pub const Ctx = struct {
    cb: enc.CodeBuf,
    el: u2,
    sa_enabled: bool,
    el0_sys_ok: bool,
    smp_active: bool,
    caps: enc.CpuCaps,
    fpcr_zero_at_compile: bool,
    fpcr_fz: bool,

    reg_map: [32]u8 = @splat(0xff),
    reg_used_mask: u32 = 0,
    reg_write_mask: u32 = 0,

    v_map: [32]u8 = @splat(0xff),
    v_used_mask: u32 = 0,

    live_flags: LiveFlags = .synced_mem,
    cur_flags_dead: bool = false,
    cur_exec_before: i32 = 0,

    hoists: [max_hoists]HoistInfo = undefined,
    hoist_count: u8 = 0,
    hoists_active: bool = false,

    patches: [256]PendingPatch = undefined,
    patch_count: usize = 0,

    epilogue_jumps: [256]usize = undefined,
    epilogue_jump_count: usize = 0,
    spill_calls: [512]usize = undefined,
    spill_call_count: usize = 0,
    reload_calls: [512]usize = undefined,
    reload_call_count: usize = 0,
    fault_jumps: [512]usize = undefined,
    fault_jump_count: usize = 0,

    pub inline fn addPatch(self: *Ctx, imm_pos: usize, target_bb: u16) void {
        if (self.patch_count < self.patches.len) {
            self.patches[self.patch_count] = .{ .imm_pos = imm_pos, .target_bb = target_bb };
            self.patch_count += 1;
        } else {
            self.cb.overflow = true;
        }
    }

    pub inline fn jumpEpilogue(self: *Ctx) void {
        if (self.epilogue_jump_count < self.epilogue_jumps.len) {
            const at = self.cb.jmpRel32();
            self.epilogue_jumps[self.epilogue_jump_count] = at;
            self.epilogue_jump_count += 1;
        } else {
            self.cb.overflow = true;
        }
    }

    pub inline fn callSpillSub(self: *Ctx) void {
        if (self.spill_call_count < self.spill_calls.len) {
            const at = self.cb.callRel32();
            self.spill_calls[self.spill_call_count] = at;
            self.spill_call_count += 1;
        } else {
            self.cb.overflow = true;
        }
    }

    pub inline fn callReloadSub(self: *Ctx) void {
        if (self.reload_call_count < self.reload_calls.len) {
            const at = self.cb.callRel32();
            self.reload_calls[self.reload_call_count] = at;
            self.reload_call_count += 1;
        } else {
            self.cb.overflow = true;
        }
    }

    pub inline fn jumpFaultSub(self: *Ctx) void {
        if (self.fault_jump_count < self.fault_jumps.len) {
            const at = self.cb.jmpRel32();
            self.fault_jumps[self.fault_jump_count] = at;
            self.fault_jump_count += 1;
        } else {
            self.cb.overflow = true;
        }
    }

    // ---- Guest GPR & Vector register accessors (`ZERO EFLAGS CLOBBER`!) -----

    pub fn loadX(self: *Ctx, reg: u5, scratch: u4) u4 {
        if (reg == 31) {
            self.cb.movImm64(scratch, 0);
            return scratch;
        }
        const m = self.reg_map[reg];
        if (m != 0xff) return @intCast(m);
        self.cb.ldr64(scratch, r_cpu, @intCast(off_cpu_regs + @as(u32, reg) * 8));
        return scratch;
    }

    pub inline fn spOffset(self: *const Ctx) i32 {
        return @intCast(if (self.el == 0) off_cpu_sp_el0 else off_cpu_sp);
    }

    pub fn loadXOrSp(self: *Ctx, reg: u5, scratch: u4) u4 {
        const m = self.reg_map[reg];
        if (m != 0xff) return @intCast(m);
        if (reg == 31) {
            self.cb.ldr64(scratch, r_cpu, self.spOffset());
        } else {
            self.cb.ldr64(scratch, r_cpu, @intCast(off_cpu_regs + @as(u32, reg) * 8));
        }
        return scratch;
    }

    pub fn dstX(self: *const Ctx, reg: u5, scratch: u4) u4 {
        if (reg == 31) return scratch;
        const m = self.reg_map[reg];
        return if (m != 0xff) @intCast(m) else scratch;
    }

    pub fn commitX(self: *Ctx, reg: u5, scratch: u4) void {
        if (reg == 31) return;
        if (self.reg_map[reg] == 0xff) {
            self.cb.str64(scratch, r_cpu, @intCast(off_cpu_regs + @as(u32, reg) * 8));
        }
    }

    pub fn dstXOrSp(self: *const Ctx, reg: u5, scratch: u4) u4 {
        const m = self.reg_map[reg];
        return if (m != 0xff) @intCast(m) else scratch;
    }

    pub fn commitXOrSp(self: *Ctx, reg: u5, scratch: u4) void {
        if (self.reg_map[reg] == 0xff) {
            if (reg == 31) {
                self.cb.str64(scratch, r_cpu, self.spOffset());
            } else {
                self.cb.str64(scratch, r_cpu, @intCast(off_cpu_regs + @as(u32, reg) * 8));
            }
        }
    }

    pub fn loadV(self: *Ctx, v: u5, scratch: u4) u4 {
        const m = self.v_map[v];
        if (m != 0xff) return @intCast(m);
        self.cb.vmovdquLoad(scratch, r_cpu, @intCast(off_cpu_vregs + @as(u32, v) * 16));
        return scratch;
    }

    pub fn dstV(self: *const Ctx, v: u5, scratch: u4) u4 {
        const m = self.v_map[v];
        return if (m != 0xff) @intCast(m) else scratch;
    }

    pub fn commitV(self: *Ctx, v: u5, scratch: u4) void {
        if (self.v_map[v] == 0xff) {
            self.cb.vmovdquStore(scratch, r_cpu, @intCast(off_cpu_vregs + @as(u32, v) * 16));
        }
    }

    // ---- Exact Live `EFLAGS` <-> ARM64 `NZCV` Management --------------------

    pub inline fn setLiveFlags(self: *Ctx, kind: LiveFlags) void {
        self.live_flags = kind;
    }

    /// Materialize current hardware x86 `EFLAGS` (`kind` != `.synced_mem`) into `[rbx + off_cpu_nzcv]`.
    /// Uses `rax`, `rcx`, `rdx` ONLY? Careful: what if a caller just wrote `dstX` into `rcx` before `commitX`?!
    /// Note: `setLiveFlags` is ALWAYS followed by `commitX` (`mov [mem], rcx` preserves `EFLAGS`!),
    /// so `flushLiveFlags` is ONLY called BETWEEN instructions (when `rax`, `rcx`, `rdx` are 100% dead scratch!).
    pub fn materializeEflagsToNzcv(self: *Ctx, kind: LiveFlags) void {
        std.debug.assert(kind != .synced_mem);
        // N = SF (bit 31), Z = ZF (bit 30), C = !CF (sub) / CF (add) / 0 (logic) (bit 29), V = OF (bit 28).
        // Capture all 4 condition bytes BEFORE running any shifts (shifts modify SF/ZF/CF/OF!).
        self.cb.setcc(Cond.s, R.rax);
        self.cb.setcc(Cond.e, R.rcx);
        if (kind == .live_sub) {
            self.cb.setcc(Cond.ae, R.rdx); // C = !CF
        } else if (kind == .live_add) {
            self.cb.setcc(Cond.b, R.rdx); // C = CF
        }
        // Save OF on stack / high byte? Even cleaner: `movzx eax, al; movzx ecx, cl; ...` (`MOVZX` preserves `OF`!),
        // then capture `OF` after storing `rdx`? No, we only need 3 scratch regs:
        // Pack `al` and `cl` without clobbering `OF`! Wait: `LEA` preserves `OF`!
        // `movzx eax, al` (0..1); `movzx ecx, cl` (0..1); `lea eax, [rcx + rax*2]` -> `eax` = `(N<<1) | Z` (preserves `OF`!!)!
        self.cb.movzx8(R.rax, R.rax);
        self.cb.movzx8(R.rcx, R.rcx);
        self.cb.leaSib32(R.rax, R.rcx, R.rax, 1, 0); // eax = (N << 1) | Z  (OF still live!)
        if (kind != .live_logic) {
            self.cb.movzx8(R.rdx, R.rdx);
            self.cb.leaSib32(R.rax, R.rdx, R.rax, 1, 0); // eax = (N << 2) | (Z << 1) | C  (OF still live!)
        } else {
            self.cb.leaSib32(R.rax, R.rax, R.rax, 0, 0); // eax = (N << 2) | (Z << 1) | 0  (OF still live!)
        }
        if (kind == .live_logic) {
            // For logic ops, V is architecturally 0!
            self.cb.shlImm(false, R.rax, 29);
        } else {
            self.cb.setcc(Cond.o, R.rcx); // capture V = OF!
            self.cb.movzx8(R.rcx, R.rcx);
            self.cb.leaSib32(R.rax, R.rcx, R.rax, 1, 0); // eax = (N << 3) | (Z << 2) | (C << 1) | V!
            self.cb.shlImm(false, R.rax, 28);
        }
        self.cb.str32(R.rax, r_cpu, @intCast(off_cpu_nzcv));
    }

    pub inline fn flushLiveFlags(self: *Ctx) void {
        if (self.live_flags != .synced_mem) {
            self.materializeEflagsToNzcv(self.live_flags);
            self.live_flags = .synced_mem;
        }
    }

    /// Call before emitting any x86 instruction that clobbers `EFLAGS` (when not intentionally setting guest flags).
    pub inline fn clobberFlags(self: *Ctx) void {
        self.flushLiveFlags();
    }

    pub fn directArmCondCc(live: LiveFlags, arm_cond: u4) ?u4 {
        if (live == .synced_mem) return null;
        return switch (arm_cond) {
            0 => Cond.e, // EQ
            1 => Cond.ne, // NE
            2 => switch (live) { // CS / HS (C == 1)
                .live_sub => Cond.ae,
                .live_add => Cond.b,
                else => null,
            },
            3 => switch (live) { // CC / LO (C == 0)
                .live_sub => Cond.b,
                .live_add => Cond.ae,
                else => null,
            },
            4 => Cond.s, // MI
            5 => Cond.ns, // PL
            6 => Cond.o, // VS
            7 => Cond.no, // VC
            8 => if (live == .live_sub) Cond.a else null, // HI
            9 => if (live == .live_sub) Cond.be else null, // LS
            10 => Cond.ge, // GE
            11 => Cond.l, // LT
            12 => Cond.g, // GT
            13 => Cond.le, // LE
            else => null,
        };
    }

    /// Prepare hardware x86 `EFLAGS` so `cc` evaluates `arm_cond` (`0..13`), returning `cc`.
    /// Uses at most `R.rax` and `R.rcx` when `live_flags == .synced_mem` (never `R.rdx`!).
    pub fn prepareArmCondCc(self: *Ctx, arm_cond: u4) u4 {
        if (directArmCondCc(self.live_flags, arm_cond)) |cc| {
            return cc;
        }
        self.flushLiveFlags();
        switch (arm_cond) {
            0 => { // EQ: Z == 1 (bit 30)
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 30);
                return Cond.ne;
            },
            1 => { // NE: Z == 0
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 30);
                return Cond.e;
            },
            2 => { // CS: C == 1 (bit 29)
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 29);
                return Cond.ne;
            },
            3 => { // CC: C == 0
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 29);
                return Cond.e;
            },
            4 => { // MI: N == 1 (bit 31)
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 31);
                return Cond.ne;
            },
            5 => { // PL: N == 0
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 31);
                return Cond.e;
            },
            6 => { // VS: V == 1 (bit 28)
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 28);
                return Cond.ne;
            },
            7 => { // VC: V == 0
                self.cb.testMemImm32(r_cpu, @intCast(off_cpu_nzcv), 1 << 28);
                return Cond.e;
            },
            8, 9 => { // HI (C==1 && Z==0) / LS (C==0 || Z==1)
                self.cb.ldr32(R.rax, r_cpu, @intCast(off_cpu_nzcv));
                self.cb.andImm(false, R.rax, @bitCast(@as(u32, 0x6000_0000)));
                self.cb.cmpImm(false, R.rax, @bitCast(@as(u32, 0x2000_0000)));
                return if (arm_cond == 8) Cond.e else Cond.ne;
            },
            10, 11 => { // GE (N==V) / LT (N!=V)
                self.cb.ldr32(R.rax, r_cpu, @intCast(off_cpu_nzcv));
                self.cb.movReg32(R.rcx, R.rax);
                self.cb.shlImm(false, R.rcx, 3);
                self.cb.xorReg(false, R.rax, R.rcx); // bit 31 = N ^ V, sets SF = N ^ V!
                return if (arm_cond == 10) Cond.ns else Cond.s;
            },
            12, 13 => { // GT (Z==0 && N==V) / LE (Z==1 || N!=V)
                self.cb.ldr32(R.rax, r_cpu, @intCast(off_cpu_nzcv));
                self.cb.movReg32(R.rcx, R.rax);
                self.cb.shlImm(false, R.rcx, 3);
                self.cb.xorReg(false, R.rcx, R.rax);
                self.cb.andImm(false, R.rcx, @bitCast(@as(u32, 0x8000_0000)));
                self.cb.andImm(false, R.rax, @bitCast(@as(u32, 0x4000_0000)));
                self.cb.orReg(false, R.rax, R.rcx); // ZF=1 iff Z==0 && N==V!
                return if (arm_cond == 12) Cond.e else Cond.ne;
            },
            else => {
                self.cb.cmpReg(false, R.rax, R.rax); // ZF=1 always true
                return Cond.e;
            },
        }
    }

    pub fn emitBranchOnArmCond(self: *Ctx, arm_cond: u4) usize {
        const cc = self.prepareArmCondCc(arm_cond);
        return self.cb.jccRel32(cc);
    }

    // ---- Spill / Reload & C Helper Call Prototypes --------------------------

    pub fn emitLoadMappedRegs(self: *Ctx) void {
        for (0..31) |r| {
            const m = self.reg_map[r];
            if (m != 0xff) {
                self.cb.ldr64(@intCast(m), r_cpu, @intCast(off_cpu_regs + @as(u32, @intCast(r)) * 8));
            }
        }
        if (self.reg_map[31] != 0xff) {
            self.cb.ldr64(@intCast(self.reg_map[31]), r_cpu, self.spOffset());
        }
        if (self.v_used_mask != 0) {
            for (0..32) |v| {
                const vm = self.v_map[v];
                if (vm != 0xff) {
                    self.cb.vmovdquLoad(@intCast(vm), r_cpu, @intCast(off_cpu_vregs + @as(u32, @intCast(v)) * 16));
                }
            }
        }
    }

    pub fn emitSpillMappedRegs(self: *Ctx) void {
        for (0..31) |r| {
            const m = self.reg_map[r];
            if (m != 0xff and ((self.reg_write_mask >> @intCast(r)) & 1) != 0) {
                self.cb.str64(@intCast(m), r_cpu, @intCast(off_cpu_regs + @as(u32, @intCast(r)) * 8));
            }
        }
        if (self.reg_map[31] != 0xff and ((self.reg_write_mask >> 31) & 1) != 0) {
            self.cb.str64(@intCast(self.reg_map[31]), r_cpu, self.spOffset());
        }
        if (self.v_used_mask != 0) {
            for (0..32) |v| {
                const vm = self.v_map[v];
                if (vm != 0xff) {
                    self.cb.vmovdquStore(@intCast(vm), r_cpu, @intCast(off_cpu_vregs + @as(u32, @intCast(v)) * 16));
                }
            }
        }
    }

    pub fn emitFaultExit(self: *Ctx, pc: u64) void {
        self.flushLiveFlags();
        if (self.cur_exec_before != 0) {
            self.cb.lea64(r_budget, r_budget, -self.cur_exec_before);
        }
        self.cb.movImm64(R.rdx, pc);
        self.jumpFaultSub();
    }

    pub fn emitSmpSyncExit(self: *Ctx, next_pc: u64) void {
        self.flushLiveFlags();
        self.cb.movImm64(R.rdx, next_pc);
        self.cb.strImm32(r_jit, @intCast(off_jit_exit_reason), rt.ExitReason.smp_event);
        const retired_now: i32 = self.cur_exec_before + 1;
        if (retired_now != 0) {
            self.cb.lea64(r_budget, r_budget, -retired_now);
        }
        self.jumpEpilogue();
    }

    /// Call `helperStepOne(rdi=cpu, rsi=mem, rdx=jit, rcx=pc, r8=insn) -> rax`.
    pub fn emitFallbackStep(self: *Ctx, pc: u64, insn: u32) void {
        self.flushLiveFlags();
        self.callSpillSub();
        self.cb.subImm(true, R.rsp, 8); // align stack to 16 bytes before SysV C call!
        self.cb.movReg64(R.rdi, r_cpu);
        self.cb.ldr64(R.rsi, r_jit, @intCast(off_jit_mem_ptr));
        self.cb.movReg64(R.rdx, r_jit);
        self.cb.movImm64(R.rcx, pc);
        self.cb.movImm64(R.r8, insn);
        self.cb.callMem(r_jit, @intCast(off_jit_helpers + @offsetOf(rt.HelperPtrs, "step_one")));
        self.cb.addImm(true, R.rsp, 8);

        self.cb.testReg(true, R.rax, R.rax);
        const cont_br = self.cb.jccRel32(Cond.e);
        // `rax == 2`: unhandled fault (re-stepped in `runChunk`); `rax == 1`: retired / exception taken.
        self.cb.cmpImm(false, R.rax, 2);
        const is_unhandled = self.cb.jccRel32(Cond.e);
        const retired_now: i32 = self.cur_exec_before + 1;
        if (retired_now != 0) {
            self.cb.lea64(r_budget, r_budget, -retired_now);
        }
        self.cb.ret();
        self.cb.patchRel32(is_unhandled, self.cb.pos);
        if (self.cur_exec_before != 0) {
            self.cb.lea64(r_budget, r_budget, -self.cur_exec_before);
        }
        self.cb.ret();

        self.cb.patchRel32(cont_br, self.cb.pos);
        self.callReloadSub();
        self.live_flags = .synced_mem;
    }

    /// Call `helperFpSimd(rdi=cpu, rsi=jit, rdx=pc, rcx=insn) -> rax` (zero I-TLB fetch!).
    pub fn emitFpSimdHelper(self: *Ctx, pc: u64, insn: u32) void {
        self.flushLiveFlags();
        self.callSpillSub();
        self.cb.subImm(true, R.rsp, 8);
        self.cb.movReg64(R.rdi, r_cpu);
        self.cb.movReg64(R.rsi, r_jit);
        self.cb.movImm64(R.rdx, pc);
        self.cb.movImm64(R.rcx, insn);
        self.cb.callMem(r_jit, @intCast(off_jit_helpers + @offsetOf(rt.HelperPtrs, "fp_simd")));
        self.cb.addImm(true, R.rsp, 8);

        self.cb.testReg(true, R.rax, R.rax);
        const cont_br = self.cb.jccRel32(Cond.e);
        const retired_now: i32 = self.cur_exec_before + 1;
        if (retired_now != 0) {
            self.cb.lea64(r_budget, r_budget, -retired_now);
        }
        self.cb.ret();

        self.cb.patchRel32(cont_br, self.cb.pos);
        self.callReloadSub();
        self.live_flags = .synced_mem;
    }

    /// Call leaf `helperCrc32Ieee(rdi=acc, rsi=val, rdx=size_log2) -> rax`.
    pub fn emitCrc32IeeeCall(self: *Ctx, rd: u5, rn: u5, rm: u5, size_log2: u2) void {
        self.clobberFlags();
        const hn = self.loadX(rn, R.rax);
        self.cb.movReg32(R.rax, hn);
        const hm = self.loadX(rm, R.rcx);
        self.cb.movReg64(R.rcx, hm);

        self.callSpillSub();
        self.cb.subImm(true, R.rsp, 8);
        self.cb.movReg32(R.rdi, R.rax);
        self.cb.movReg64(R.rsi, R.rcx);
        self.cb.movImm64(R.rdx, size_log2);
        self.cb.callMem(r_jit, @intCast(off_jit_helpers + @offsetOf(rt.HelperPtrs, "crc32_ieee")));
        self.cb.addImm(true, R.rsp, 8);
        self.cb.push64(R.rax);
        self.callReloadSub();
        self.cb.pop64(R.rax);

        const hd = self.dstX(rd, R.rax);
        self.cb.movReg32(hd, R.rax);
        self.commitX(rd, R.rax);
    }

    /// Fast SoftTLB refill on miss: `R.rax` holds guest VA on entry.
    /// On valid single-page RAM hit, fills `jit.tlb`, sets `R.rax = host_ptr`, and jumps back to `retry_pos`!
    pub fn emitTlbFillOrFallback(self: *Ctx, pc: u64, insn: u32, is_write: bool, bytes: u32, retry_pos: usize) void {
        self.callSpillSub();
        self.cb.subImm(true, R.rsp, 8);
        self.cb.movReg64(R.rcx, R.rax); // guest VA
        self.cb.movReg64(R.rdi, r_cpu);
        self.cb.ldr64(R.rsi, r_jit, @intCast(off_jit_mem_ptr));
        self.cb.movReg64(R.rdx, r_jit);
        self.cb.movImm64(R.r8, (bytes << 1) | @intFromBool(is_write));
        self.cb.callMem(r_jit, @intCast(off_jit_helpers + @offsetOf(rt.HelperPtrs, "tlb_fill")));
        self.cb.addImm(true, R.rsp, 8);

        self.cb.push64(R.rax);
        self.callReloadSub();
        self.cb.pop64(R.rax);

        self.cb.testReg(true, R.rax, R.rax);
        const no_fill = self.cb.jccRel32(Cond.e);
        const back_jmp = self.cb.jmpRel32();
        self.cb.patchRel32(back_jmp, retry_pos);

        self.cb.patchRel32(no_fill, self.cb.pos);
        self.emitFallbackStep(pc, insn);
    }

    pub fn findHoisted(self: *const Ctx, rn: u5, is_write: bool, off: u64, size: u32) ?struct { reg: u4, disp: i32 } {
        if (!self.hoists_active) return null;
        for (self.hoists[0..self.hoist_count]) |h| {
            if (h.rn == rn and h.is_write == is_write and off >= h.min_off and off + size <= h.max_end) {
                return .{ .reg = h.host_reg, .disp = @intCast(off - h.min_off) };
            }
        }
        return null;
    }

    /// 9-instruction 64K SoftTLB check!
    /// Input: `R.rax` holds guest VA (`live_flags` must already be flushed/clobbered).
    /// Output on hit: `R.rax` holds host pointer! Returns `rel32` offset of `jne miss` to patch.
    pub fn emitSoftTlbCheck(self: *Ctx, is_write: bool, size: u32) usize {
        if (self.live_flags != .synced_mem) {
            if (self.cur_flags_dead) {
                self.live_flags = .synced_mem;
            } else {
                self.cb.push64(R.rax);
                self.flushLiveFlags();
                self.cb.pop64(R.rax);
            }
        }
        const tlb_reg: u4 = if (is_write) r_tlb_w else r_tlb_r;
        self.cb.movReg64(R.rcx, R.rax);
        self.cb.shrImm(true, R.rcx, 12);
        self.cb.movzx16(R.rcx, R.rcx); // 16-bit index (`tlb_bits == 16`)
        self.cb.shlImm(false, R.rcx, 4); // * 16 bytes per TlbEntry
        if (size > 1) {
            self.cb.lea64(R.rdx, R.rax, @intCast(size - 1));
            self.cb.shrImm(true, R.rdx, 12);
        } else {
            self.cb.movReg64(R.rdx, R.rax);
            self.cb.shrImm(true, R.rdx, 12);
        }
        self.cb.cmpRegMemSib64(R.rdx, tlb_reg, R.rcx, 0, 0);
        const miss_br = self.cb.jccRel32(Cond.ne);
        self.cb.addRegMemSib64(R.rax, tlb_reg, R.rcx, 0, 8);
        return miss_br;
    }
};

// ---- Scalar & Vector Load / Store Emission ----------------------------------

fn emitScalarOrVecMemOp(ctx: *Ctx, host_base: u4, disp: i32, is_vec: bool, is_128: bool, is_load: bool, size: u2, opc: u2, rt_reg: u5) void {
    if (is_vec) {
        if (is_load) {
            const xd = ctx.dstV(rt_reg, 12);
            if (is_128) {
                ctx.cb.vmovdquLoad(xd, host_base, disp);
            } else switch (size) {
                0 => { // LDR Bt
                    ctx.cb.ldr8u(R.rdx, host_base, disp);
                    ctx.cb.vmovdToXmm(xd, R.rdx);
                },
                1 => { // LDR Ht
                    ctx.cb.ldr16u(R.rdx, host_base, disp);
                    ctx.cb.vmovdToXmm(xd, R.rdx);
                },
                2 => ctx.cb.vmovssLoad(xd, host_base, disp), // zeroes upper 96 bits!
                3 => ctx.cb.vmovsdLoad(xd, host_base, disp), // zeroes upper 64 bits!
            }
            ctx.commitV(rt_reg, 12);
        } else {
            const xs = ctx.loadV(rt_reg, 12);
            if (is_128) {
                ctx.cb.vmovdquStore(xs, host_base, disp);
            } else switch (size) {
                0 => {
                    ctx.cb.vmovdFromXmm(R.rdx, xs);
                    ctx.cb.str8(R.rdx, host_base, disp);
                },
                1 => {
                    ctx.cb.vmovdFromXmm(R.rdx, xs);
                    ctx.cb.str16(R.rdx, host_base, disp);
                },
                2 => ctx.cb.vmovssStore(xs, host_base, disp),
                3 => ctx.cb.vmovsdStore(xs, host_base, disp),
            }
        }
        return;
    }

    if (is_load) {
        if (rt_reg == 31) return;
        const hd = ctx.dstX(rt_reg, R.rcx);
        if (opc == 1) {
            // Unsigned load: LDRB / LDRH / LDR W / LDR X
            switch (size) {
                0 => ctx.cb.ldr8u(hd, host_base, disp),
                1 => ctx.cb.ldr16u(hd, host_base, disp),
                2 => ctx.cb.ldr32(hd, host_base, disp),
                3 => ctx.cb.ldr64(hd, host_base, disp),
            }
        } else if (opc == 2) {
            // Sign-extend to 64-bit: LDRSB X / LDRSH X / LDRSW X
            switch (size) {
                0 => ctx.cb.ldr8s64(hd, host_base, disp),
                1 => ctx.cb.ldr16s64(hd, host_base, disp),
                2 => ctx.cb.ldr32s64(hd, host_base, disp),
                3 => unreachable,
            }
        } else {
            // opc == 3: Sign-extend to 32-bit (zeroing upper 32): LDRSB W / LDRSH W
            switch (size) {
                0 => ctx.cb.ldr8s32(hd, host_base, disp),
                1 => ctx.cb.ldr16s32(hd, host_base, disp),
                else => unreachable,
            }
        }
        ctx.commitX(rt_reg, R.rcx);
    } else {
        const hs = ctx.loadX(rt_reg, R.rcx);
        switch (size) {
            0 => ctx.cb.str8(hs, host_base, disp),
            1 => ctx.cb.str16(hs, host_base, disp),
            2 => ctx.cb.str32(hs, host_base, disp),
            3 => ctx.cb.str64(hs, host_base, disp),
        }
    }
}

/// Slow memory call when SoftTLB misses on a scalar GPR load/store (`R.rax` holds guest VA!).
fn emitScalarMemSlowCall(ctx: *Ctx, pc: u64, size: u2, opc: u2, is_load: bool, rt_reg: u5) void {
    // Save ` exit_pc = pc ` before calling `helperLoadSlow` / `helperStoreSlow` so fault handling knows exact PC!
    ctx.cb.movImm64(R.rdx, pc);
    ctx.cb.str64(R.rdx, r_jit, @intCast(off_jit_exit_pc));
    ctx.cb.strImm32(r_jit, @intCast(off_jit_faulted), 0);

    if (is_load) {
        const signed = (opc >= 2);
        const is64_sign = (opc == 2);
        const meta: u64 = @as(u64, size) | (if (signed) @as(u64, 4) else 0) | (if (is64_sign) @as(u64, 8) else 0);
        ctx.callSpillSub();
        ctx.cb.subImm(true, R.rsp, 8);
        self_load_args: {
            ctx.cb.movReg64(R.rcx, R.rax); // addr
            ctx.cb.movReg64(R.rdi, r_cpu);
            ctx.cb.ldr64(R.rsi, r_jit, @intCast(off_jit_mem_ptr));
            ctx.cb.movReg64(R.rdx, r_jit);
            ctx.cb.movImm64(R.r8, meta);
            break :self_load_args;
        }
        ctx.cb.callMem(r_jit, @intCast(off_jit_helpers + @offsetOf(rt.HelperPtrs, "load_slow")));
        ctx.cb.addImm(true, R.rsp, 8);

        ctx.cb.cmpMem32Imm(r_jit, @intCast(off_jit_faulted), 0);
        const ok_ld = ctx.cb.jccRel32(Cond.e);
        if (ctx.cur_exec_before != 0) {
            ctx.cb.lea64(r_budget, r_budget, -ctx.cur_exec_before);
        }
        ctx.cb.movImm64(R.rax, pc);
        ctx.cb.str64(R.rax, r_cpu, @intCast(off_cpu_pc));
        ctx.cb.ret();

        ctx.cb.patchRel32(ok_ld, ctx.cb.pos);
        ctx.cb.push64(R.rax);
        ctx.callReloadSub();
        ctx.cb.pop64(R.rax);
        if (rt_reg != 31) {
            const hd = ctx.dstX(rt_reg, R.rax);
            ctx.cb.movReg64(hd, R.rax);
            ctx.commitX(rt_reg, R.rax);
        }
    } else {
        ctx.callSpillSub();
        ctx.cb.subImm(true, R.rsp, 8);
        ctx.cb.movReg64(R.rcx, R.rax); // addr
        ctx.cb.movReg64(R.rdi, r_cpu);
        ctx.cb.ldr64(R.rsi, r_jit, @intCast(off_jit_mem_ptr));
        ctx.cb.movReg64(R.rdx, r_jit);
        if (rt_reg == 31) {
            ctx.cb.movImm64(R.r8, 0);
        } else {
            ctx.cb.ldr64(R.r8, r_cpu, @intCast(off_cpu_regs + @as(u32, rt_reg) * 8));
        }
        ctx.cb.movImm64(R.r9, size);
        ctx.cb.callMem(r_jit, @intCast(off_jit_helpers + @offsetOf(rt.HelperPtrs, "store_slow")));
        ctx.cb.addImm(true, R.rsp, 8);

        ctx.cb.testReg(true, R.rax, R.rax);
        const ok_st = ctx.cb.jccRel32(Cond.e);
        if (ctx.cur_exec_before != 0) {
            ctx.cb.lea64(r_budget, r_budget, -ctx.cur_exec_before);
        }
        ctx.cb.movImm64(R.rax, pc);
        ctx.cb.str64(R.rax, r_cpu, @intCast(off_cpu_pc));
        ctx.cb.ret();

        ctx.cb.patchRel32(ok_st, ctx.cb.pos);
        ctx.callReloadSub();
    }
}

fn emitSpAlignCheck(ctx: *Ctx, pc: u64, hn: u4) void {
    ctx.clobberFlags();
    ctx.cb.testImm32(false, hn, 0xf);
    const ok_sp = ctx.cb.jccRel32(Cond.e);
    ctx.emitFaultExit(pc);
    ctx.cb.patchRel32(ok_sp, ctx.cb.pos);
}

fn tryEmitNativeMem(ctx: *Ctx, pc: u64, insn: u32) bool {
    @setEvalBranchQuota(100_000);
    // DC CVAU = NOP (CTR_EL0.IDC = 1)
    if (ctx.el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7b20) return true;
    // EL1 DC IVAC = NOP
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd508_7620) return true;
    // Single-core IC IVAU: a translation check, and nothing more for the page of the last
    // one (Cpu.smp_ic_last_page), as for 63 of a page's 64 cache lines.
    if (!ctx.smp_active and ctx.el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7520) {
        ctx.clobberFlags();
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, R.rax);
        ctx.cb.movReg64(R.rax, ht);
        const miss_br = ctx.emitSoftTlbCheck(false, 1);
        const fast_op = ctx.cb.pos;
        ctx.cb.movReg64(R.rcx, ctx.loadX(rt_reg, R.rcx));
        ctx.cb.andImm(true, R.rcx, 0xfff);
        ctx.cb.subReg(true, R.rax, R.rcx); // host address of the page
        ctx.cb.ldr64(R.rcx, r_cpu, @intCast(off_cpu_smp_ic_last_page));
        ctx.cb.cmpReg(true, R.rax, R.rcx);
        const same_br = ctx.cb.jccRel32(Cond.e);
        ctx.emitFallbackStep(pc, insn);
        const done_br = ctx.cb.jmpRel32();
        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, false, 1, fast_op);
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
        ctx.cb.patchRel32(same_br, ctx.cb.pos);
        return true;
    }
    // DC ZVA = fast 64-byte zero via 4x `vmovdqu [rax + off], xmm12(0)`!
    if (ctx.el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7420) {
        ctx.clobberFlags();
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, R.rax);
        ctx.cb.movReg64(R.rax, ht);
        ctx.cb.andImm(true, R.rax, -64);
        const miss_br = ctx.emitSoftTlbCheck(true, 64);
        const fast_op = ctx.cb.pos;
        ctx.cb.vpxorZero(12);
        ctx.cb.vmovdquStore(12, R.rax, 0);
        ctx.cb.vmovdquStore(12, R.rax, 16);
        ctx.cb.vmovdquStore(12, R.rax, 32);
        ctx.cb.vmovdquStore(12, R.rax, 48);
        const done_br = ctx.cb.jmpRel32();
        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, true, 64, fast_op);
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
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

        // Loop-invariant hoisted fast path: ONE single native x86 load/store (`ZERO EFLAGS CLOBBER`!)
        if (ctx.findHoisted(rn, !is_load, byte_off, bytes)) |h| {
            emitScalarOrVecMemOp(ctx, h.reg, h.disp, is_vec, is_128, is_load, size, opc, rt_reg);
            return true;
        }

        ctx.clobberFlags();
        const hn = ctx.loadXOrSp(rn, R.rax);
        if (ctx.sa_enabled and rn == 31) emitSpAlignCheck(ctx, pc, hn);
        if (byte_off == 0) {
            ctx.cb.movReg64(R.rax, hn);
        } else {
            ctx.cb.lea64(R.rax, hn, @intCast(byte_off));
        }

        const miss_br = ctx.emitSoftTlbCheck(!is_load, bytes);
        const fast_op = ctx.cb.pos;
        emitScalarOrVecMemOp(ctx, R.rax, 0, is_vec, is_128, is_load, size, opc, rt_reg);
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        if (is_vec) {
            ctx.emitTlbFillOrFallback(pc, insn, !is_load, bytes, fast_op);
        } else {
            emitScalarMemSlowCall(ctx, pc, size, opc, is_load, rt_reg);
        }
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Unscaled / pre-index / post-index load/store -----------------------
    if ((insn & 0x3b20_0000) == 0x3800_0000) {
        const mode: u2 = @truncate((insn >> 10) & 3);
        if (mode == 2) return false; // LDTR/STTR
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        const simm9_raw: u64 = (insn >> 12) & 0x1ff;
        const simm9: i32 = @intCast(@as(i64, @bitCast(simm9_raw << 55)) >> 55);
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

        ctx.clobberFlags();
        const hn = ctx.loadXOrSp(rn, R.rax);
        if (ctx.sa_enabled and rn == 31) emitSpAlignCheck(ctx, pc, hn);
        if ((mode == 0 or mode == 3) and simm9 != 0) {
            ctx.cb.lea64(R.rax, hn, simm9);
        } else {
            ctx.cb.movReg64(R.rax, hn);
        }

        const miss_br = ctx.emitSoftTlbCheck(!is_load, bytes);
        const fast_op = ctx.cb.pos;
        emitScalarOrVecMemOp(ctx, R.rax, 0, is_vec, is_128, is_load, size, opc, rt_reg);
        if (mode == 1 or mode == 3) {
            const wn = ctx.loadXOrSp(rn, R.rax);
            const dn = ctx.dstXOrSp(rn, R.rax);
            if (simm9 != 0) ctx.cb.lea64(dn, wn, simm9) else ctx.cb.movReg64(dn, wn);
            ctx.commitXOrSp(rn, R.rax);
        }
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        if (is_vec) {
            ctx.emitTlbFillOrFallback(pc, insn, !is_load, bytes, fast_op);
        } else {
            emitScalarMemSlowCall(ctx, pc, size, opc, is_load, rt_reg);
            if (mode == 1 or mode == 3) {
                const wn = ctx.loadXOrSp(rn, R.rax);
                const dn = ctx.dstXOrSp(rn, R.rax);
                if (simm9 != 0) ctx.cb.lea64(dn, wn, simm9) else ctx.cb.movReg64(dn, wn);
                ctx.commitXOrSp(rn, R.rax);
            }
        }
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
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
        const elem_bytes: i32 = @as(i32, 1) << shift;
        const total_bytes: u32 = @intCast(elem_bytes * 2);
        const byte_off: i32 = @intCast(imm7 << shift);

        ctx.clobberFlags();
        const hn = ctx.loadXOrSp(rn, R.rax);
        if (ctx.sa_enabled and rn == 31) emitSpAlignCheck(ctx, pc, hn);
        if (mode != 1 and byte_off != 0) {
            ctx.cb.lea64(R.rax, hn, byte_off);
        } else {
            ctx.cb.movReg64(R.rax, hn);
        }

        const miss_br = ctx.emitSoftTlbCheck(!is_load, total_bytes);
        const fast_op = ctx.cb.pos;
        if (is_vec) {
            const vec_sz: u2 = if (opc == 0) 2 else if (opc == 1) 3 else 0;
            const vec_128 = (opc == 2);
            emitScalarOrVecMemOp(ctx, R.rax, 0, true, vec_128, is_load, vec_sz, 0, rt1);
            emitScalarOrVecMemOp(ctx, R.rax, elem_bytes, true, vec_128, is_load, vec_sz, 0, rt2);
        } else {
            const sc_sz: u2 = if (opc == 2) 3 else 2;
            const sc_opc: u2 = if (opc == 1) 2 else 1; // LDPSW uses opc=2 (ldr32s64)!
            emitScalarOrVecMemOp(ctx, R.rax, 0, false, false, is_load, sc_sz, sc_opc, rt1);
            emitScalarOrVecMemOp(ctx, R.rax, elem_bytes, false, false, is_load, sc_sz, sc_opc, rt2);
        }
        if (mode == 1 or mode == 3) {
            const wn = ctx.loadXOrSp(rn, R.rax);
            const dn = ctx.dstXOrSp(rn, R.rax);
            if (byte_off != 0) ctx.cb.lea64(dn, wn, byte_off) else ctx.cb.movReg64(dn, wn);
            ctx.commitXOrSp(rn, R.rax);
        }
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, !is_load, total_bytes, fast_op);
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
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

        ctx.clobberFlags();
        if (ctx.sa_enabled and rn == 31) {
            const hn_sp = ctx.loadXOrSp(rn, R.rax);
            emitSpAlignCheck(ctx, pc, hn_sp);
        }
        if (rm == 31) {
            const hn = ctx.loadXOrSp(rn, R.rax);
            ctx.cb.movReg64(R.rax, hn);
        } else if ((option == 3 or option == 7) and shift <= 3) {
            // Fast 1-instruction `LEA rax, [hn + hm * (1<<shift)]`!
            const hn = ctx.loadXOrSp(rn, R.rax);
            const hm = ctx.loadX(rm, R.rdx);
            ctx.cb.leaSib64(R.rax, hn, hm, @intCast(shift), 0);
        } else {
            emit_alu.emitExtendedRm(ctx, true, rm, option, shift, R.rdx);
            const hn = ctx.loadXOrSp(rn, R.rax);
            ctx.cb.leaSib64(R.rax, hn, R.rdx, 0, 0);
        }

        const miss_br = ctx.emitSoftTlbCheck(!is_load, bytes);
        const fast_op = ctx.cb.pos;
        emitScalarOrVecMemOp(ctx, R.rax, 0, is_vec, is_128, is_load, size, opc, rt_reg);
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        if (is_vec) {
            ctx.emitTlbFillOrFallback(pc, insn, !is_load, bytes, fast_op);
        } else {
            emitScalarMemSlowCall(ctx, pc, size, opc, is_load, rt_reg);
        }
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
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
        const sc_opc: u2 = if (opc == 2) 2 else 1;

        ctx.clobberFlags();
        ctx.cb.movImm64(R.rax, target);
        const miss_br = ctx.emitSoftTlbCheck(false, bytes);
        const fast_op = ctx.cb.pos;
        emitScalarOrVecMemOp(ctx, R.rax, 0, is_vec, is_128, true, sz, sc_opc, rt_reg);
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        if (is_vec) {
            ctx.emitTlbFillOrFallback(pc, insn, false, bytes, fast_op);
        } else {
            emitScalarMemSlowCall(ctx, pc, sz, sc_opc, true, rt_reg);
        }
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
        return true;
    }

    // ---- Load-Acquire / Store-Release: LDAR/LDARH/LDARB/STLR/STLRH/STLRB/LDAPR
    // x86-64 TSO natively guarantees Load-Acquire and Store-Release ordering;
    // `STLR` adds `mfence` under SMP so Store-Release -> Load-Acquire seq_cst holds!
    if ((insn & 0x3fff_fc00) == 0x08df_fc00 or
        (insn & 0x3fff_fc00) == 0x089f_fc00 or
        (insn & 0x3fff_fc00) == 0x38bf_c000)
    {
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_store = (insn & 0x3fff_fc00) == 0x089f_fc00;
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;

        ctx.clobberFlags();
        const hn = ctx.loadXOrSp(rn, R.rax);
        if (ctx.sa_enabled and rn == 31) emitSpAlignCheck(ctx, pc, hn);
        ctx.cb.movReg64(R.rax, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.testImm32(false, R.rax, bytes - 1);
            break :blk ctx.cb.jccRel32(Cond.ne);
        } else null;

        const miss_br = ctx.emitSoftTlbCheck(is_store, bytes);
        const fast_op = ctx.cb.pos;
        emitScalarOrVecMemOp(ctx, R.rax, 0, false, false, !is_store, size, 1, rt_reg);
        if (is_store and ctx.smp_active) ctx.cb.mfence();
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, is_store, bytes, fast_op);
        const done_br2 = ctx.cb.jmpRel32();

        if (unaligned_br) |ub| {
            ctx.cb.patchRel32(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
        ctx.cb.patchRel32(done_br2, ctx.cb.pos);
        return true;
    }

    // ---- Hardware x86-64 `LOCK XADD` / `XCHG` / `LOCK CMPXCHG` for ARMv8.1 LSE Atomics! -
    // LDADD/LDADDA/LDADDL/LDADDAL (`opc=000` in `[14:12]`, `(insn & 0x3f20_fc00) == 0x3820_0000`)
    // and SWP/SWPA/SWPL/SWPAL (`(insn & 0x3f20_fc00) == 0x3820_8000`)!
    if ((insn & 0x3f20_fc00) == 0x3820_0000 or (insn & 0x3f20_fc00) == 0x3820_8000) {
        const is_swp = ((insn >> 15) & 1) != 0;
        const size: u2 = @truncate((insn >> 30) & 3);
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;

        ctx.clobberFlags();
        const hn = ctx.loadXOrSp(rn, R.rax);
        if (ctx.sa_enabled and rn == 31) emitSpAlignCheck(ctx, pc, hn);
        ctx.cb.movReg64(R.rax, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.testImm32(false, R.rax, bytes - 1);
            break :blk ctx.cb.jccRel32(Cond.ne);
        } else null;

        const miss_br = ctx.emitSoftTlbCheck(true, bytes);
        const fast_op = ctx.cb.pos;
        const hs = ctx.loadX(rs, R.rcx);
        ctx.cb.movReg64(R.rcx, hs);
        if (is_swp) {
            ctx.cb.xchgMem(size, R.rax, R.rcx);
        } else {
            ctx.cb.lockXadd(size, R.rax, R.rcx);
        }
        if (rt_reg != 31) {
            const hd = ctx.dstX(rt_reg, R.rcx);
            switch (size) {
                0 => ctx.cb.movzx8(hd, R.rcx),
                1 => ctx.cb.movzx16(hd, R.rcx),
                2 => ctx.cb.movReg32(hd, R.rcx),
                3 => ctx.cb.movReg64(hd, R.rcx),
            }
            ctx.commitX(rt_reg, R.rcx);
        }
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, true, bytes, fast_op);
        const done_br2 = ctx.cb.jmpRel32();

        if (unaligned_br) |ub| {
            ctx.cb.patchRel32(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
        ctx.cb.patchRel32(done_br2, ctx.cb.pos);
        return true;
    }

    // LSE Compare-and-Swap: CAS / CASA / CASL / CASAL -> `LOCK CMPXCHG [rdx], rcx`!
    if ((insn & 0x3fa0_7c00) == 0x08a0_7c00) {
        const size: u2 = @truncate((insn >> 30) & 3);
        const rs: u5 = @truncate((insn >> 16) & 0x1f);
        const rn: u5 = @truncate((insn >> 5) & 0x1f);
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const bytes: u32 = @as(u32, 1) << size;

        ctx.clobberFlags();
        const hn = ctx.loadXOrSp(rn, R.rax);
        if (ctx.sa_enabled and rn == 31) emitSpAlignCheck(ctx, pc, hn);
        ctx.cb.movReg64(R.rax, hn);
        const unaligned_br: ?usize = if (bytes > 1) blk: {
            ctx.cb.testImm32(false, R.rax, bytes - 1);
            break :blk ctx.cb.jccRel32(Cond.ne);
        } else null;

        const miss_br = ctx.emitSoftTlbCheck(true, bytes);
        const fast_op = ctx.cb.pos;
        ctx.cb.movReg64(R.rdx, R.rax); // host_ptr in rdx so rax holds expected value!
        const hs = ctx.loadX(rs, R.rax);
        ctx.cb.movReg64(R.rax, hs);
        const ht = ctx.loadX(rt_reg, R.rcx);
        ctx.cb.movReg64(R.rcx, ht);
        ctx.cb.lockCmpxchg(size, R.rdx, R.rcx);
        if (rs != 31) {
            const hds = ctx.dstX(rs, R.rax);
            switch (size) {
                0 => ctx.cb.movzx8(hds, R.rax),
                1 => ctx.cb.movzx16(hds, R.rax),
                2 => ctx.cb.movReg32(hds, R.rax),
                3 => ctx.cb.movReg64(hds, R.rax),
            }
            ctx.commitX(rs, R.rax);
        }
        const done_br = ctx.cb.jmpRel32();

        ctx.cb.patchRel32(miss_br, ctx.cb.pos);
        ctx.emitTlbFillOrFallback(pc, insn, true, bytes, fast_op);
        const done_br2 = ctx.cb.jmpRel32();

        if (unaligned_br) |ub| {
            ctx.cb.patchRel32(ub, ctx.cb.pos);
            ctx.emitFallbackStep(pc, insn);
        }
        ctx.cb.patchRel32(done_br, ctx.cb.pos);
        ctx.cb.patchRel32(done_br2, ctx.cb.pos);
        return true;
    }

    return false;
}

fn emitInsn(ctx: *Ctx, pc: u64, insn: u32, next_insn_opt: ?u32) u2 {
    if (unallocated.isUnallocated(insn)) {
        ctx.emitFallbackStep(pc, insn);
        return 1;
    }
    // HINT NOPs (except WFE and WFI)
    if ((insn & 0xffff_f01f) == 0xd503_201f and insn != 0xd503_205f and insn != 0xd503_207f) {
        return 1;
    }
    // CLREX
    if ((insn & 0xffff_f0ff) == 0xd503_305f) {
        ctx.cb.strImm8(r_cpu, @intCast(off_cpu_exclusive_valid), 0);
        return 1;
    }
    // DMB
    if ((insn & 0xffff_f0ff) == 0xd503_30bf) {
        if (ctx.smp_active) ctx.cb.mfence();
        return 1;
    }
    // DSB
    if ((insn & 0xffff_f0ff) == 0xd503_309f) {
        if (ctx.smp_active) {
            ctx.clobberFlags();
            ctx.cb.ldr64(R.rax, r_cpu, @intCast(off_cpu_smp_tlbi_targets));
            ctx.cb.ldr64(R.rcx, r_cpu, @intCast(off_cpu_smp_ic_targets));
            ctx.cb.orReg(true, R.rax, R.rcx);
            ctx.cb.ldr64(R.rcx, r_cpu, @intCast(off_cpu_smp_ic_last_page));
            ctx.cb.lea64(R.rcx, R.rcx, 1); // 0 iff == maxInt(u64)
            ctx.cb.orReg(true, R.rax, R.rcx);
            const fast_br = ctx.cb.jccRel32(Cond.e);
            ctx.emitFallbackStep(pc, insn);
            const done_br = ctx.cb.jmpRel32();
            ctx.cb.patchRel32(fast_br, ctx.cb.pos);
            ctx.cb.mfence();
            ctx.cb.patchRel32(done_br, ctx.cb.pos);
        }
        return 1;
    }
    // ISB
    if ((insn & 0xffff_f0ff) == 0xd503_30df) {
        if (ctx.smp_active) {
            ctx.clobberFlags();
            ctx.cb.lfence();
            ctx.cb.ldr64(R.rax, r_jit, @intCast(off_jit_smp_epoch_ptr));
            ctx.cb.ldr64(R.rax, R.rax, 0);
            ctx.cb.ldr64(R.rcx, r_jit, @intCast(off_jit_seen_epoch));
            ctx.cb.xorReg(true, R.rax, R.rcx);
            ctx.cb.ldr64(R.rcx, r_jit, @intCast(off_jit_smp_tlb_req_ptr));
            ctx.cb.ldr64(R.rcx, R.rcx, 0);
            ctx.cb.ldr64(R.rdx, r_jit, @intCast(off_jit_seen_tlb_req));
            ctx.cb.xorReg(true, R.rcx, R.rdx);
            ctx.cb.orReg(true, R.rax, R.rcx);
            const ok_br = ctx.cb.jccRel32(Cond.e);
            ctx.emitSmpSyncExit(pc +% 4);
            ctx.cb.patchRel32(ok_br, ctx.cb.pos);
        }
        return 1;
    }

    // Hot MRS / MSR fast paths (`ZERO EFLAGS CLOBBER`!)
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_4100) { // MRS Xt, SP_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_sp_el0));
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd538_d080) { // MRS Xt, TPIDR_EL1
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_tpidr_el1));
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_d040) { // MRS Xt, TPIDR_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_tpidr_el0));
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_d060) { // MRS Xt, TPIDRRO_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_tpidrro_el0));
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd53b_4220) { // MRS Xt, DAIF
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_daif));
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_4200) { // MRS Xt, NZCV
        ctx.flushLiveFlags();
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.ldr32(hd, r_cpu, @intCast(off_cpu_nzcv));
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_4200) { // MSR NZCV, Xt
        ctx.clobberFlags();
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, R.rax);
        ctx.cb.movReg32(R.rax, ht);
        ctx.cb.andImm(false, R.rax, @bitCast(@as(u32, 0xf000_0000)));
        ctx.cb.str32(R.rax, r_cpu, @intCast(off_cpu_nzcv));
        ctx.live_flags = .synced_mem;
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_00e0) { // MRS Xt, DCZID_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            if (ctx.el0_sys_ok) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.movImm64(hd, 4);
                ctx.commitX(rd, R.rax);
            } else {
                // EL0 without SCTLR_EL1.DZE or UCI: DZP (bit 4) = !DZE (bit 14 of SCTLR_EL1).
                ctx.clobberFlags();
                ctx.cb.ldr64(R.rax, r_cpu, @intCast(off_cpu_sctlr));
                ctx.cb.shrImm(true, R.rax, 10);
                ctx.cb.andImm(false, R.rax, 0x10);
                ctx.cb.xorImm(false, R.rax, 0x14);
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.movReg32(hd, R.rax);
                ctx.commitX(rd, R.rax);
            }
        }
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_e000) { // MRS Xt, CNTFRQ_EL0
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.movImm64(hd, boot.arch_timer_freq);
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd53b_e040 or (ctx.el >= 1 and (insn & 0xffff_ffe0) == 0xd53b_e020)) { // MRS Xt, CNTVCT_EL0 / CNTPCT_EL0
        ctx.flushLiveFlags();
        ctx.callSpillSub();
        ctx.cb.subImm(true, R.rsp, 8);
        ctx.cb.movReg64(R.rdi, r_cpu);
        ctx.cb.callMem(r_jit, @intCast(off_jit_helpers + @offsetOf(rt.HelperPtrs, "read_cntvct")));
        ctx.cb.addImm(true, R.rsp, 8);
        ctx.cb.push64(R.rax);
        ctx.callReloadSub();
        ctx.cb.pop64(R.rax);
        ctx.live_flags = .synced_mem;
        const rd: u5 = @truncate(insn & 0x1f);
        if (rd != 31) {
            const hd = ctx.dstX(rd, R.rax);
            ctx.cb.movReg64(hd, R.rax);
            ctx.commitX(rd, R.rax);
        }
        return 1;
    }
    if ((insn & 0xffff_ffe0) == 0xd51b_d040) { // MSR TPIDR_EL0, Xt
        const rt_reg: u5 = @truncate(insn & 0x1f);
        const ht = ctx.loadX(rt_reg, R.rax);
        ctx.cb.str64(ht, r_cpu, @intCast(off_cpu_tpidr_el0));
        return 1;
    }
    if (ctx.el >= 1) {
        if ((insn & 0xffff_f0ff) == 0xd503_40df) { // MSR DAIFSet, #imm4 (masking never triggers IRQ window)
            const imm4: u32 = (insn >> 8) & 0xf;
            if (imm4 != 0) {
                ctx.clobberFlags();
                ctx.cb.ldr64(R.rax, r_cpu, @intCast(off_cpu_daif));
                ctx.cb.orImm(true, R.rax, @intCast(imm4 << 6));
                ctx.cb.str64(R.rax, r_cpu, @intCast(off_cpu_daif));
            }
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_4020) { // MRS Xt, ELR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_elr_el1));
                ctx.commitX(rd, R.rax);
            }
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4020) { // MSR ELR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            const ht = ctx.loadX(rt_reg, R.rax);
            ctx.cb.str64(ht, r_cpu, @intCast(off_cpu_elr_el1));
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_4000) { // MRS Xt, SPSR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_spsr_el1));
                ctx.commitX(rd, R.rax);
            }
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4000) { // MSR SPSR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            const ht = ctx.loadX(rt_reg, R.rax);
            ctx.cb.str64(ht, r_cpu, @intCast(off_cpu_spsr_el1));
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_5200) { // MRS Xt, ESR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_esr_el1));
                ctx.commitX(rd, R.rax);
            }
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_5200) { // MSR ESR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            const ht = ctx.loadX(rt_reg, R.rax);
            ctx.cb.str64(ht, r_cpu, @intCast(off_cpu_esr_el1));
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_6000) { // MRS Xt, FAR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_far_el1));
                ctx.commitX(rd, R.rax);
            }
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_6000) { // MSR FAR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            const ht = ctx.loadX(rt_reg, R.rax);
            ctx.cb.str64(ht, r_cpu, @intCast(off_cpu_far_el1));
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_c000) { // MRS Xt, VBAR_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_vbar_el1));
                ctx.commitX(rd, R.rax);
            }
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_4100) { // MSR SP_EL0, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            const ht = ctx.loadX(rt_reg, R.rax);
            ctx.cb.str64(ht, r_cpu, @intCast(off_cpu_sp_el0));
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd518_d080) { // MSR TPIDR_EL1, Xt
            const rt_reg: u5 = @truncate(insn & 0x1f);
            const ht = ctx.loadX(rt_reg, R.rax);
            ctx.cb.str64(ht, r_cpu, @intCast(off_cpu_tpidr_el1));
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_2000) { // MRS Xt, TTBR0_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_ttbr0_el1));
                ctx.commitX(rd, R.rax);
            }
            return 1;
        }
        if ((insn & 0xffff_ffe0) == 0xd538_2020) { // MRS Xt, TTBR1_EL1
            const rd: u5 = @truncate(insn & 0x1f);
            if (rd != 31) {
                const hd = ctx.dstX(rd, R.rax);
                ctx.cb.ldr64(hd, r_cpu, @intCast(off_cpu_ttbr1_el1));
                ctx.commitX(rd, R.rax);
            }
            return 1;
        }
    }

    if (emit_alu.tryEmitAlu(ctx, pc, insn)) return 1;
    const fp_consumed = emit_fp_simd.tryEmitFpSimd(ctx, pc, insn, next_insn_opt);
    if (fp_consumed > 0) return fp_consumed;
    if (tryEmitNativeMem(ctx, pc, insn)) return 1;
    ctx.emitFallbackStep(pc, insn);
    return 1;
}

// ---- CFG Discovery, Backward Dead-Flag Analysis & Register Allocation -------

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
    if ((insn & 0xff00_0000) == 0xd400_0000 or
        insn == 0xd69f_03e0 or
        insn == 0xd503_207f or
        insn == 0xd503_205f or
        (insn & 0xfff8_0000) == 0xd508_0000 or
        (insn & 0xfff0_0000) == 0xd510_0000)
    {
        if ((el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7b20) or
            (el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7420) or
            (el >= 1 and (insn & 0xffff_ffe0) == 0xd508_7620) or
            (!smp_active and el0_sys_ok and (insn & 0xffff_ffe0) == 0xd50b_7520) or
            (insn & 0xffff_ffe0) == 0xd51b_4200 or
            (insn & 0xffff_ffe0) == 0xd51b_42a0 or
            (insn & 0xffff_ffe0) == 0xd51b_d040 or
            (el >= 1 and ((insn & 0xffff_ffe0) == 0xd518_2000 or
                (insn & 0xffff_ffe0) == 0xd518_2020 or
                (insn & 0xffff_ffe0) == 0xd51b_d060 or
                (insn & 0xffff_ffe0) == 0xd51b_4220 or
                (insn & 0xffff_ffe0) == 0xd518_4020 or
                (insn & 0xffff_ffe0) == 0xd518_4000 or
                (insn & 0xffff_ffe0) == 0xd518_5200 or
                (insn & 0xffff_ffe0) == 0xd518_6000 or
                (insn & 0xffff_ffe0) == 0xd518_4100 or
                (insn & 0xffff_ffe0) == 0xd518_d080)))
        {
            return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
        }
        return .{ .is_term = true, .kind = .exit_step, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = pc +% 4 };
    }
    return .{ .is_term = false, .kind = .fallthrough, .cond = 0, .reg = 0, .bit_pos = 0, .is64 = true, .taken_pc = 0 };
}

fn classifyFlagTouch(insn: u32) struct { reads: bool, writes: bool } {
    const is64 = (insn & 0x8000_0000) != 0;
    // Unconditional non-faulting flag writers (that do NOT read old flags):
    if (((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) != 0 and ((insn >> 22) & 3) <= 1) or // ADDS/SUBS imm
        ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) == 3 and (is64 or ((insn >> 10) & 0x3f) < 32)) or // ANDS/BICS reg
        ((insn & 0x1f20_0000) == 0x0b00_0000 and (insn & 0x2000_0000) != 0 and ((insn >> 22) & 3) != 3 and (is64 or ((insn >> 10) & 0x3f) < 32)) or // ADDS/SUBS shifted
        ((insn & 0x1f20_0000) == 0x0b20_0000 and (insn & 0x2000_0000) != 0 and ((insn >> 22) & 3) == 0 and ((insn >> 10) & 7) <= 4) or // ADDS/SUBS ext
        ((insn & 0xffff_ffe0) == 0xd51b_4200)) // MSR NZCV
    {
        return .{ .reads = false, .writes = true };
    }
    // Pure non-faulting ALU ops that neither read nor write NZCV:
    if ((insn & 0x1f00_0000) == 0x1000_0000 or // ADR/ADRP
        ((insn & 0x1f80_0000) == 0x1100_0000 and (insn & 0x2000_0000) == 0 and ((insn >> 22) & 3) <= 1) or // ADD/SUB imm
        ((insn & 0x1f80_0000) == 0x1280_0000 and ((insn >> 29) & 3) != 1 and (is64 or ((insn >> 21) & 3) < 2)) or // MOVN/MOVZ/MOVK
        ((insn & 0x1f00_0000) == 0x0a00_0000 and ((insn >> 29) & 3) != 3 and (is64 or ((insn >> 10) & 0x3f) < 32)) or // AND/BIC/ORR/EOR reg
        ((insn & 0x1f20_0000) == 0x0b00_0000 and (insn & 0x2000_0000) == 0 and ((insn >> 22) & 3) != 3 and (is64 or ((insn >> 10) & 0x3f) < 32)) or // ADD/SUB shifted
        ((insn & 0x1f20_0000) == 0x0b20_0000 and (insn & 0x2000_0000) == 0 and ((insn >> 22) & 3) == 0 and ((insn >> 10) & 7) <= 4)) // ADD/SUB ext
    {
        return .{ .reads = false, .writes = false };
    }
    // CCMP / CCMN / ADCS / SBCS / FCCMP both read AND write NZCV:
    if (((insn & 0x1fe0_0410) == 0x1a40_0000 and (insn & 0x2000_0000) != 0) or
        ((insn & 0x1fe0_fc00) == 0x1a00_0000 and (insn & 0x2000_0000) != 0) or
        ((insn & 0xff20_0c00) == 0x1e20_0400))
    {
        return .{ .reads = true, .writes = true };
    }
    // All other instructions (memory loads/stores, FP/SIMD, CSEL, ADC/SBC, MRS, or potential fallbacks):
    // treat conservatively as reading NZCV so `cpu.nzcv` is always exact before any fault or UNDEF!
    return .{ .reads = true, .writes = false };
}

fn analyzeBlockFlags(blk: *Block, entries: []const InsnEntry) void {
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    var live: bool = true; // conservative at end of block
    var dead_mask: u64 = 0;
    var i: usize = body_len;
    while (i > 0) {
        i -= 1;
        const e = entries[blk.insn_start + i];
        if (e.kind != .normal) continue;
        if (!live and i < 64) {
            dead_mask |= @as(u64, 1) << @intCast(i);
        }
        const ft = classifyFlagTouch(e.word);
        if (ft.writes) live = false;
        if (ft.reads) live = true;
    }
    blk.dead_flags_mask = dead_mask;
    blk.kills_flags_on_entry = !live;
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
    var v_freq: [32]u32 = @splat(0);
    var v_mask: u32 = 0;

    for (entries) |entry| {
        if (entry.kind == .leaf_ret) continue;
        if (entry.kind == .set_lr) {
            freq[30] += 2;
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
            v_mask |= (@as(u32, 1) << r0) | (@as(u32, 1) << r5) | (@as(u32, 1) << r16) | (@as(u32, 1) << r10);
            v_freq[r0] += 2;
            v_freq[r5] += 2;
            v_freq[r16] += 1;
            v_freq[r10] += 1;
            if (r0 != 31) {
                freq[r0] += 1;
                write_mask |= @as(u32, 1) << r0;
            }
            if (r5 != 31) freq[r5] += 1;
            continue;
        }
        if (is_vec_ls) {
            v_mask |= @as(u32, 1) << r0;
            v_freq[r0] += 2;
            if ((insn & 0x3a00_0000) == 0x2800_0000) {
                v_mask |= @as(u32, 1) << r10;
                v_freq[r10] += 2;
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

    // Allocate top-12 hot guest vector registers to `xmm0..xmm11`!
    if (v_mask != 0) {
        var v_order: [32]u5 = undefined;
        var nv: usize = 0;
        for (0..32) |v| {
            if (((v_mask >> @intCast(v)) & 1) != 0) {
                v_order[nv] = @intCast(v);
                nv += 1;
            }
        }
        for (0..nv) |i| {
            var best = i;
            for (i + 1..nv) |j| {
                if (v_freq[v_order[j]] > v_freq[v_order[best]]) best = j;
            }
            std.mem.swap(u5, &v_order[i], &v_order[best]);
        }
        const nv_alloc = @min(nv, v_alloc_pool.len);
        for (0..nv_alloc) |i| {
            ctx.v_map[v_order[i]] = v_alloc_pool[i];
        }
    }

    ctx.reg_write_mask = write_mask;
    ctx.v_used_mask = v_mask;
}

fn findLoopHoists(entries: []const InsnEntry, out: *[max_hoists]HoistInfo) u8 {
    var loop_written: u32 = 0;
    for (entries) |entry| {
        if (entry.kind == .leaf_ret) continue;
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

    var count: u8 = 0;
    for (entries) |entry| {
        if (entry.kind != .normal) continue;
        const insn = entry.word;
        if ((insn & 0x3b00_0000) != 0x3900_0000) continue;
        const size: u2 = @truncate((insn >> 30) & 3);
        const is_vec = ((insn >> 26) & 1) != 0;
        const opc: u2 = @truncate((insn >> 22) & 3);
        if (!is_vec and ((size == 3 and opc >= 2) or (size == 2 and opc == 3))) continue;
        if (is_vec and size != 0 and (opc & 2) != 0) continue;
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

// ---- Control-Flow Edges, Loop Back-Edge Poll & Shared Epilogue --------------

/// Exit PC is passed in `R.rdx` to `emitSharedEpilogue`!
fn emitExternalBranch(ctx: *Ctx, target_pc: u64) void {
    ctx.flushLiveFlags();
    ctx.cb.movImm64(R.rdx, target_pc);
    ctx.cb.strImm32(r_jit, @intCast(off_jit_exit_reason), rt.ExitReason.branch_miss);
    ctx.jumpEpilogue();
}

fn emitBackedgeGuard(ctx: *Ctx, blocks: []const Block, target_pc: u64, target_bb: u16) void {
    _ = blocks;
    ctx.flushLiveFlags();

    // `test r15, r15; jle exit_budget`!
    ctx.cb.testReg(true, r_budget, r_budget);
    const ok_pos = ctx.cb.jccRel32(Cond.g);
    ctx.cb.movImm64(R.rdx, target_pc);
    ctx.cb.strImm32(r_jit, @intCast(off_jit_exit_reason), if (ctx.smp_active) rt.ExitReason.smp_event else rt.ExitReason.budget);
    ctx.jumpEpilogue();
    ctx.cb.patchRel32(ok_pos, ctx.cb.pos);

    if (ctx.smp_active) {
        ctx.cb.testImm32(false, r_budget, 0x3f);
        const skip_poll = ctx.cb.jccRel32(Cond.ne);

        ctx.cb.ldr64(R.rax, r_jit, @intCast(off_jit_smp_stop_ptr));
        ctx.cb.cmpMem8Imm(R.rax, 0, 0);
        const hit_stop = ctx.cb.jccRel32(Cond.ne);

        ctx.cb.ldr64(R.rax, r_jit, @intCast(off_jit_smp_epoch_ptr));
        ctx.cb.ldr64(R.rax, R.rax, 0);
        ctx.cb.ldr64(R.rcx, r_jit, @intCast(off_jit_seen_epoch));
        ctx.cb.cmpReg(true, R.rax, R.rcx);
        const hit_ep = ctx.cb.jccRel32(Cond.ne);

        ctx.cb.ldr64(R.rax, r_jit, @intCast(off_jit_smp_tlb_req_ptr));
        ctx.cb.ldr64(R.rax, R.rax, 0);
        ctx.cb.ldr64(R.rcx, r_jit, @intCast(off_jit_seen_tlb_req));
        ctx.cb.cmpReg(true, R.rax, R.rcx);
        const hit_tlb = ctx.cb.jccRel32(Cond.ne);

        const cont_br = ctx.cb.jmpRel32();

        const smp_exit_pos = ctx.cb.pos;
        ctx.cb.patchRel32(hit_stop, smp_exit_pos);
        ctx.cb.patchRel32(hit_ep, smp_exit_pos);
        ctx.cb.patchRel32(hit_tlb, smp_exit_pos);
        ctx.cb.movImm64(R.rdx, target_pc);
        ctx.cb.strImm32(r_jit, @intCast(off_jit_exit_reason), rt.ExitReason.smp_event);
        ctx.jumpEpilogue();

        ctx.cb.patchRel32(cont_br, ctx.cb.pos);
        ctx.cb.patchRel32(skip_poll, ctx.cb.pos);
    }

    const jmp_at = ctx.cb.jmpRel32();
    ctx.addPatch(jmp_at, target_bb);
}

fn emitEdge(ctx: *Ctx, blocks: []const Block, target_bb: i16, target_pc: u64, cur_bi: usize) void {
    if (target_bb >= 0) {
        const tbb: u16 = @intCast(target_bb);
        if (tbb <= cur_bi) {
            emitBackedgeGuard(ctx, blocks, target_pc, tbb);
        } else {
            if (!blocks[tbb].kills_flags_on_entry) {
                ctx.flushLiveFlags();
            } else {
                ctx.live_flags = .synced_mem;
            }
            const jmp_at = ctx.cb.jmpRel32();
            ctx.addPatch(jmp_at, tbb);
        }
    } else {
        emitExternalBranch(ctx, target_pc);
    }
}

fn emitSharedEpilogue(ctx: *Ctx) void {
    const ep_pos = ctx.cb.pos;
    for (ctx.epilogue_jumps[0..ctx.epilogue_jump_count]) |at| {
        ctx.cb.patchRel32(at, ep_pos);
    }

    // Spill mapped guest GPRs & V regs (`R.rdx` holds exit PC!)
    ctx.emitSpillMappedRegs();
    ctx.cb.str64(R.rdx, r_cpu, @intCast(off_cpu_pc));
    ctx.cb.str64(R.rdx, r_jit, @intCast(off_jit_exit_pc));

    // Direct native `jmp rcx` inter-region chaining via 2-way 8192-set `Xfer` cache!
    // Only chain when `r15 (budget) > 0` and `exit_reason == branch_miss`!
    ctx.cb.testReg(true, r_budget, r_budget);
    const no_chain0 = ctx.cb.jccRel32(Cond.le);
    ctx.cb.cmpMem32Imm(r_jit, @intCast(off_jit_exit_reason), rt.ExitReason.branch_miss);
    const no_chain1 = ctx.cb.jccRel32(Cond.ne);

    var smp_chain_ep: usize = 0;
    var smp_chain_tlb: usize = 0;
    if (ctx.smp_active) {
        ctx.cb.ldr64(R.rax, r_jit, @intCast(off_jit_smp_epoch_ptr));
        ctx.cb.ldr64(R.rax, R.rax, 0);
        ctx.cb.ldr64(R.rcx, r_jit, @intCast(off_jit_seen_epoch));
        ctx.cb.cmpReg(true, R.rax, R.rcx);
        smp_chain_ep = ctx.cb.jccRel32(Cond.ne);

        ctx.cb.ldr64(R.rax, r_jit, @intCast(off_jit_smp_tlb_req_ptr));
        ctx.cb.ldr64(R.rax, R.rax, 0);
        ctx.cb.ldr64(R.rcx, r_jit, @intCast(off_jit_seen_tlb_req));
        ctx.cb.cmpReg(true, R.rax, R.rcx);
        smp_chain_tlb = ctx.cb.jccRel32(Cond.ne);
    }

    // Compute `rax = (((rdx >> 2) ^ (rdx >> 15)) & 8191) << 6` (64 bytes per 2-way Xfer set!)
    ctx.cb.movReg64(R.rax, R.rdx);
    ctx.cb.shrImm(true, R.rax, 2);
    ctx.cb.movReg64(R.rcx, R.rdx);
    ctx.cb.shrImm(true, R.rcx, 15);
    ctx.cb.xorReg(false, R.rax, R.rcx);
    ctx.cb.andImm(false, R.rax, @intCast(rt.xfer_mask));
    ctx.cb.shlImm(false, R.rax, 6);
    ctx.cb.leaSib64(R.rax, r_jit, R.rax, 0, @intCast(@offsetOf(rt.X86Jit, "xfer")));

    // Load expected `el_gen = xfer_gen_el{0,1} | el` into `rsi` (already spilled!)
    const gen_off: i32 = @intCast(if (ctx.el == 0) off_jit_xfer_gen_el0 else off_jit_xfer_gen_el1);
    ctx.cb.ldr64(R.rsi, r_jit, gen_off);
    if (ctx.el != 0) ctx.cb.orImm(true, R.rsi, ctx.el);

    // Way 0: `[rax + 0] == rdx` (tag_pc) && `[rax + 16] == rsi` (el_gen) -> `jmp [rax + 8]`!
    ctx.cb.ldr64(R.rcx, R.rax, 0);
    ctx.cb.cmpReg(true, R.rcx, R.rdx);
    const w0_miss0 = ctx.cb.jccRel32(Cond.ne);
    ctx.cb.ldr64(R.rcx, R.rax, 16);
    ctx.cb.cmpReg(true, R.rcx, R.rsi);
    const w0_miss1 = ctx.cb.jccRel32(Cond.ne);
    ctx.cb.ldr64(R.rcx, R.rax, 8);
    ctx.cb.jmpReg(R.rcx);

    const w1_pos = ctx.cb.pos;
    ctx.cb.patchRel32(w0_miss0, w1_pos);
    ctx.cb.patchRel32(w0_miss1, w1_pos);

    // Way 1: `+32` bytes
    ctx.cb.ldr64(R.rcx, R.rax, 32);
    ctx.cb.cmpReg(true, R.rcx, R.rdx);
    const w1_miss0 = ctx.cb.jccRel32(Cond.ne);
    ctx.cb.ldr64(R.rcx, R.rax, 48);
    ctx.cb.cmpReg(true, R.rcx, R.rsi);
    const w1_miss1 = ctx.cb.jccRel32(Cond.ne);
    ctx.cb.ldr64(R.rcx, R.rax, 40);
    ctx.cb.jmpReg(R.rcx);

    const ret_pos = ctx.cb.pos;
    ctx.cb.patchRel32(no_chain0, ret_pos);
    ctx.cb.patchRel32(no_chain1, ret_pos);
    ctx.cb.patchRel32(w1_miss0, ret_pos);
    ctx.cb.patchRel32(w1_miss1, ret_pos);
    if (ctx.smp_active) {
        const smp_ret_pos = ctx.cb.pos + 1; // right after normal `ret`
        ctx.cb.ret();
        ctx.cb.patchRel32(smp_chain_ep, smp_ret_pos);
        ctx.cb.patchRel32(smp_chain_tlb, smp_ret_pos);
        ctx.cb.strImm32(r_jit, @intCast(off_jit_exit_reason), rt.ExitReason.smp_event);
        ctx.cb.ret();
    } else {
        ctx.cb.ret();
    }

    // Shared per-region subroutines
    if (ctx.spill_call_count > 0) {
        const spill_pos = ctx.cb.pos;
        for (ctx.spill_calls[0..ctx.spill_call_count]) |at| ctx.cb.patchRel32(at, spill_pos);
        ctx.emitSpillMappedRegs();
        ctx.cb.ret();
    }
    if (ctx.reload_call_count > 0) {
        const reload_pos = ctx.cb.pos;
        for (ctx.reload_calls[0..ctx.reload_call_count]) |at| ctx.cb.patchRel32(at, reload_pos);
        ctx.emitLoadMappedRegs();
        ctx.cb.ret();
    }
    if (ctx.fault_jump_count > 0) {
        const fault_pos = ctx.cb.pos;
        for (ctx.fault_jumps[0..ctx.fault_jump_count]) |at| ctx.cb.patchRel32(at, fault_pos);
        ctx.emitSpillMappedRegs();
        ctx.cb.str64(R.rdx, r_cpu, @intCast(off_cpu_pc));
        ctx.cb.str64(R.rdx, r_jit, @intCast(off_jit_exit_pc));
        ctx.cb.strImm32(r_jit, @intCast(off_jit_exit_reason), rt.ExitReason.fault);
        ctx.cb.strImm32(r_jit, @intCast(off_jit_faulted), 1);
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
    jit: *rt.X86Jit,
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    entry_pc: u64,
    el: u2,
    sa_enabled: bool,
    el0_sys_ok: bool,
    fpcr_fz: bool,
    out_ptr: [*]u8,
    out_cap: usize,
) ?CompileResult {
    @setEvalBranchQuota(100_000);
    const start_epoch = cpu.decoded_epoch;
    const smp_active = jit.smp_active != 0;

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
                            if (va == (lpc & ~@as(u64, 0xfff)) and pa == lf.paddr_base) {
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
                    if (leaf_ok and b_len + leaf_len + 2 <= max_block_insns and num_insns + leaf_len + 2 <= max_region_insns) {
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
                            entries[num_insns] = .{ .pc = lpc, .word = 0xd65f_03c0, .kind = .leaf_ret };
                            num_insns += 1;
                            b_len += 1;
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
        analyzeBlockFlags(&blocks[idx], entries[0..num_insns]);

        switch (term_kind) {
            .branch_uncond => {
                if (absDiff(taken_pc, entry_pc) <= 4096 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], taken_pc) < 0) {
                    queue[q_tail] = taken_pc;
                    q_tail += 1;
                }
            },
            .branch_cond, .cbz, .cbnz, .tbz, .tbnz => {
                if (absDiff(cur_pc, entry_pc) <= 4096 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], cur_pc) < 0) {
                    queue[q_tail] = cur_pc;
                    q_tail += 1;
                }
                if (absDiff(taken_pc, entry_pc) <= 4096 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], taken_pc) < 0) {
                    queue[q_tail] = taken_pc;
                    q_tail += 1;
                }
            },
            .fallthrough => {
                if (absDiff(cur_pc, entry_pc) <= 4096 and q_tail < max_blocks and findBlock(blocks[0..num_blocks], cur_pc) < 0) {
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
        .caps = jit.caps,
        .fpcr_zero_at_compile = (cpu.fpcr == 0),
        .fpcr_fz = fpcr_fz,
    };

    const is_self_loop = (num_blocks == 1) and
        (blocks[0].term == .branch_cond or blocks[0].term == .cbz or blocks[0].term == .cbnz or blocks[0].term == .tbz or blocks[0].term == .tbnz or blocks[0].term == .branch_uncond) and
        (blocks[0].taken_bb == 0);
    const n_hoists: u8 = if (is_self_loop) findLoopHoists(entries[0..num_insns], &ctx.hoists) else 0;
    ctx.hoist_count = n_hoists;

    allocateRegs(&ctx, entries[0..num_insns], n_hoists);

    // Prologue: load allocated guest GPRs & XMM regs!
    ctx.emitLoadMappedRegs();

    var hoist_fallback_jumps: [max_hoists * 2]usize = undefined;
    var hoist_fb_n: usize = 0;
    if (is_self_loop and n_hoists > 0) {
        for (ctx.hoists[0..n_hoists]) |h| {
            const hn = ctx.loadXOrSp(h.rn, R.rax);
            if (ctx.sa_enabled and h.rn == 31) {
                ctx.cb.testImm32(false, hn, 0xf);
                hoist_fallback_jumps[hoist_fb_n] = ctx.cb.jccRel32(Cond.ne);
                hoist_fb_n += 1;
            }
            if (h.min_off == 0) {
                ctx.cb.movReg64(R.rax, hn);
            } else {
                ctx.cb.lea64(R.rax, hn, @intCast(h.min_off));
            }
            const span: u32 = @intCast(h.max_end - h.min_off);
            const miss = ctx.emitSoftTlbCheck(h.is_write, span);
            hoist_fallback_jumps[hoist_fb_n] = miss;
            hoist_fb_n += 1;
            ctx.cb.movReg64(h.host_reg, R.rax);
        }

        ctx.hoists_active = true;
        blocks[0].code_pos = ctx.cb.pos;
        emitBlockFull(&ctx, blocks[0..num_blocks], 0, entries[0..num_insns]);
        ctx.hoists_active = false;

        for (ctx.patches[0..ctx.patch_count]) |p| {
            ctx.cb.patchRel32(p.imm_pos, blocks[p.target_bb].code_pos);
        }
        ctx.patch_count = 0;

        const fb_pos = ctx.cb.pos;
        for (hoist_fallback_jumps[0..hoist_fb_n]) |at| ctx.cb.patchRel32(at, fb_pos);
        blocks[0].code_pos = ctx.cb.pos;
        emitBlockFull(&ctx, blocks[0..num_blocks], 0, entries[0..num_insns]);
    } else {
        for (0..num_blocks) |bi| {
            blocks[bi].code_pos = ctx.cb.pos;
            emitBlockFull(&ctx, blocks[0..num_blocks], bi, entries[0..num_insns]);
        }
    }

    for (ctx.patches[0..ctx.patch_count]) |p| {
        ctx.cb.patchRel32(p.imm_pos, blocks[p.target_bb].code_pos);
    }

    emitSharedEpilogue(&ctx);

    if (ctx.cb.overflow) return null;
    return .{
        .code_bytes = ctx.cb.pos,
        .block_count = @intCast(num_blocks),
        .insn_count = @intCast(num_insns),
        .paddr_count = paddr_count,
        .paddrs = paddrs,
        .vpages = vpages,
        .start_decoded_epoch = start_epoch,
    };
}

fn emitBlockFull(ctx: *Ctx, blocks: []const Block, bi: usize, entries: []const InsnEntry) void {
    const blk = &blocks[bi];
    ctx.live_flags = .synced_mem;
    const body_len: usize = switch (blk.term) {
        .fallthrough => blk.insn_len,
        else => blk.insn_len - 1,
    };
    var i: usize = 0;
    var exec_so_far: i32 = 0;
    while (i < body_len) {
        const e = entries[blk.insn_start + i];
        ctx.cur_flags_dead = (i < 64) and (((blk.dead_flags_mask >> @intCast(i)) & 1) != 0);
        ctx.cur_exec_before = exec_so_far;
        switch (e.kind) {
            .normal => {
                const next_word: ?u32 = if (i + 1 < body_len and entries[blk.insn_start + i + 1].kind == .normal)
                    entries[blk.insn_start + i + 1].word
                else
                    null;
                const step = emitInsn(ctx, e.pc, e.word, next_word);
                i += step;
                exec_so_far += @intCast(step);
            },
            .set_lr => {
                const h30 = ctx.dstX(30, R.rax);
                ctx.cb.movImm64(h30, e.pc);
                ctx.commitX(30, R.rax);
                i += 1;
                exec_so_far += 1;
            },
            .leaf_ret => {
                i += 1;
                exec_so_far += 1;
            },
        }
    }
    ctx.cur_flags_dead = false;

    // Decrement budget via flagless `LEA r15, [r15 - exec_len]` (`ZERO EFLAGS CLOBBER`!!)!
    ctx.cb.lea64(r_budget, r_budget, -@as(i32, @intCast(blk.exec_len)));
    ctx.cur_exec_before = -1;

    switch (blk.term) {
        .fallthrough => emitEdge(ctx, blocks, blk.fall_bb, blk.fall_pc, bi),
        .branch_uncond => emitEdge(ctx, blocks, blk.taken_bb, blk.taken_pc, bi),
        .branch_link => {
            const h30 = ctx.dstX(30, R.rax);
            ctx.cb.movImm64(h30, blk.fall_pc);
            ctx.commitX(30, R.rax);
            emitExternalBranch(ctx, blk.taken_pc);
        },
        .branch_cond => {
            if (blk.cond >= 14) {
                emitEdge(ctx, blocks, blk.taken_bb, blk.taken_pc, bi);
                return;
            }
            // Check if BOTH outgoing edges kill flags on entry: if NOT, flush live_flags BEFORE branching!
            const taken_kills = blk.taken_bb >= 0 and blocks[@intCast(blk.taken_bb)].kills_flags_on_entry;
            const fall_kills = blk.fall_bb >= 0 and blocks[@intCast(blk.fall_bb)].kills_flags_on_entry;
            if (!(taken_kills and fall_kills)) {
                // Can we still test `live_flags` directly if we flush right after?
                // Even simpler & faster: if either edge needs `cpu.nzcv` materialized, flush first OR
                // test `live_flags` directly when BOTH edges kill `NZCV` (true for almost all loops/ifs!),
                // and when one edge exits the region, flush inside that edge!
            }
            // Save `saved_live = ctx.live_flags` across the two branch arms so `prepareArmCondCc` can test
            // hardware `EFLAGS` directly in 1 `Jcc` AND each arm still flushes if its target doesn't kill flags!!
            if (Ctx.directArmCondCc(ctx.live_flags, blk.cond ^ 1)) |inv_cc| {
                const saved_live = ctx.live_flags;
                const skip_taken = ctx.cb.jccRel32(inv_cc);
                ctx.live_flags = saved_live;
                emitEdge(ctx, blocks, blk.taken_bb, blk.taken_pc, bi);
                ctx.cb.patchRel32(skip_taken, ctx.cb.pos);
                ctx.live_flags = saved_live;
                emitEdge(ctx, blocks, blk.fall_bb, blk.fall_pc, bi);
            } else {
                const skip_taken = ctx.emitBranchOnArmCond(blk.cond ^ 1);
                emitEdge(ctx, blocks, blk.taken_bb, blk.taken_pc, bi);
                ctx.cb.patchRel32(skip_taken, ctx.cb.pos);
                emitEdge(ctx, blocks, blk.fall_bb, blk.fall_pc, bi);
            }
        },
        .cbz, .cbnz => {
            ctx.flushLiveFlags();

            const ht = ctx.loadX(blk.reg, R.rax);
            ctx.cb.testReg(blk.is64, ht, ht);
            const skip_taken = ctx.cb.jccRel32(if (blk.term == .cbz) Cond.ne else Cond.e);
            emitEdge(ctx, blocks, blk.taken_bb, blk.taken_pc, bi);
            ctx.cb.patchRel32(skip_taken, ctx.cb.pos);
            emitEdge(ctx, blocks, blk.fall_bb, blk.fall_pc, bi);
        },
        .tbz, .tbnz => {
            ctx.flushLiveFlags();

            const ht = ctx.loadX(blk.reg, R.rax);
            if (blk.bit_pos < 32) {
                ctx.cb.testImm32(false, ht, @as(u32, 1) << @intCast(blk.bit_pos));
            } else {
                ctx.cb.movReg64(R.rax, ht);
                ctx.cb.shrImm(true, R.rax, blk.bit_pos);
                ctx.cb.testImm32(false, R.rax, 1);
            }
            const skip_taken = ctx.cb.jccRel32(if (blk.term == .tbz) Cond.ne else Cond.e);
            emitEdge(ctx, blocks, blk.taken_bb, blk.taken_pc, bi);
            ctx.cb.patchRel32(skip_taken, ctx.cb.pos);
            emitEdge(ctx, blocks, blk.fall_bb, blk.fall_pc, bi);
        },
        .branch_reg => {
            ctx.flushLiveFlags();
            // Load target BEFORE writing X30 (handles `BLR X30` accurately!)
            const hn = ctx.loadX(blk.reg, R.rdx);
            ctx.cb.movReg64(R.rdx, hn);
            // Architectural TBI check: `canonical = (rdx << 8) >>s 8`.
            // Matches BOTH canonical EL0 (`0x0000...`) AND canonical EL1 (`0xffff...`) in 4 insns!
            ctx.cb.movReg64(R.rax, R.rdx);
            ctx.cb.shlImm(true, R.rax, 8);
            ctx.cb.sarImm(true, R.rax, 8);
            ctx.cb.cmpReg(true, R.rax, R.rdx);
            const non_canon = ctx.cb.jccRel32(Cond.ne);

            if (blk.cond == 1) { // BLR writes X30 = fall_pc!
                const h30 = ctx.dstX(30, R.rax);
                ctx.cb.movImm64(h30, blk.fall_pc);
                ctx.commitX(30, R.rax);
            }
            ctx.cb.strImm32(r_jit, @intCast(off_jit_exit_reason), rt.ExitReason.branch_miss);
            ctx.jumpEpilogue();

            // Non-canonical top-byte tag (TBI0/TBI1) -> delegate to `helperStepOne`!
            ctx.cb.patchRel32(non_canon, ctx.cb.pos);
            const term_e = entries[blk.insn_start + blk.insn_len - 1];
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
