const std = @import("std");
const boot = @import("boot.zig");
const devices = @import("devices.zig");
const memory = @import("memory.zig");
const profile = @import("profile.zig");

const flag_n: u32 = 1 << 31;
const flag_z: u32 = 1 << 30;
const flag_c: u32 = 1 << 29;
const flag_v: u32 = 1 << 28;
const hot_chunk_limit: u64 = 4096;
const sctlr_m: u64 = 1 << 0;
const pte_valid: u64 = 1 << 0;
const pte_table: u64 = 1 << 1;
const pte_ap_unprivileged: u64 = 1 << 6;
const pte_ap_read_only: u64 = 1 << 7;
const pte_af: u64 = 1 << 10;
const pte_uxn: u64 = 1 << 54;
const pte_pxn: u64 = 1 << 53;
const pte_addr_mask: u64 = 0x0000_ffff_ffff_f000;
const esr_ec_unknown: u64 = 0x00;
const esr_ec_svc64: u64 = 0x15;
const esr_ec_iabort_current_el: u64 = 0x21;
const esr_ec_iabort_lower_el: u64 = 0x20;
const esr_ec_dabort_current_el: u64 = 0x25;
const esr_ec_dabort_lower_el: u64 = 0x24;
const gic_default_irq_priority: u8 = 0xa0;
const gic_intid_phys_timer: u32 = 16 + 14;
const gic_intid_virt_timer: u32 = 16 + 11;
const sys_currentel: u16 = 0xc212;
const sys_midr_el1: u16 = 0xc000;
const sys_mpidr_el1: u16 = 0xc005;
const sys_id_aa64pfr0_el1: u16 = 0xc020;
const sys_id_aa64pfr1_el1: u16 = 0xc021;
const sys_id_aa64dfr0_el1: u16 = 0xc028;
const sys_id_aa64isar0_el1: u16 = 0xc030;
const sys_id_aa64isar1_el1: u16 = 0xc031;
const sys_id_aa64mmfr0_el1: u16 = 0xc038;
const sys_id_aa64mmfr1_el1: u16 = 0xc039;
const sys_spsr_el1: u16 = 0xc200;
const sys_elr_el1: u16 = 0xc201;
const sys_sp_el0: u16 = 0xc208;
const sys_sctlr_el1: u16 = 0xc080;
const sys_ttbr0_el1: u16 = 0xc100;
const sys_ttbr1_el1: u16 = 0xc101;
const sys_tcr_el1: u16 = 0xc102;
const sys_esr_el1: u16 = 0xc290;
const sys_far_el1: u16 = 0xc300;
const sys_par_el1: u16 = 0xc3a0;
const sys_mair_el1: u16 = 0xc288;
const sys_vbar_el1: u16 = 0xc600;
const sys_contextidr_el1: u16 = 0xc681;
const sys_tpidr_el1: u16 = 0xc684;
const sys_cpacr_el1: u16 = 0xc082;
const sys_csselr_el1: u16 = 0xd000;
const sys_ctr_el0: u16 = 0xd801;
const sys_dczid_el0: u16 = 0xd807;
const sys_nzcv: u16 = 0xda10;
const sys_daif: u16 = 0xda11;
const sys_icc_pmr_el1: u16 = 0xc230;
const sys_fpcr: u16 = 0xda20;
const sys_fpsr: u16 = 0xda21;
const sys_tpidr_el0: u16 = 0xde82;
const sys_tpidrro_el0: u16 = 0xde83;
const sys_cntfrq_el0: u16 = 0xdf00;
const sys_cntpct_el0: u16 = 0xdf01;
const sys_cntvct_el0: u16 = 0xdf02;
const sys_cntp_tval_el0: u16 = 0xdf10;
const sys_cntp_ctl_el0: u16 = 0xdf11;
const sys_cntp_cval_el0: u16 = 0xdf12;
const sys_cntv_tval_el0: u16 = 0xdf18;
const sys_cntv_ctl_el0: u16 = 0xdf19;
const sys_cntv_cval_el0: u16 = 0xdf1a;

pub const Cpu = struct {
    pc: u64 = boot.kernel_load_addr,
    regs: [31]u64 = [_]u64{0} ** 31,
    sp: u64 = 0,
    sp_el0: u64 = 0,
    nzcv: u32 = 0,
    daif: u64 = 0x3c0,
    current_el: u2 = 1,
    insn_counter: u64 = 0,
    power_down: bool = false,
    wfi_wait: bool = false,
    debug_insn: u32 = 0,
    debug_fault_addr: u64 = 0,
    debug_fault_access: memory.Access = .execute,
    debug_pt_addr: u64 = 0,
    debug_pt_desc: u64 = 0,
    debug_pt_level: u3 = 0,
    debug_watch_writes: u64 = 0,
    debug_last_watch_vaddr: u64 = 0,
    debug_last_watch_pc: u64 = 0,
    debug_last_watch_addr: u64 = 0,
    debug_last_watch_value: u64 = 0,
    debug_last_watch_size: u8 = 0,
    debug_sysreg: u16 = 0,
    debug_lower_sync_count: u64 = 0,
    debug_last_lower_sync_pc: u64 = 0,
    debug_last_lower_sync_insn: u32 = 0,
    debug_last_lower_sync_esr: u64 = 0,
    debug_last_lower_sync_far: u64 = 0,
    debug_last_lower_sync_regs: [31]u64 = [_]u64{0} ** 31,
    debug_last_lower_sync_sp: u64 = 0,
    sctlr_el1: u64 = 0,
    tcr_el1: u64 = 0,
    ttbr0_el1: u64 = 0,
    ttbr1_el1: u64 = 0,
    mair_el1: u64 = 0,
    vbar_el1: u64 = 0,
    spsr_el1: u64 = 0,
    elr_el1: u64 = 0,
    esr_el1: u64 = 0,
    far_el1: u64 = 0,
    par_el1: u64 = 0,
    cpacr_el1: u64 = 0,
    csselr_el1: u64 = 0,
    contextidr_el1: u64 = 0,
    tpidr_el0: u64 = 0,
    tpidrro_el0: u64 = 0,
    tpidr_el1: u64 = 0,
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    icc_pmr_el1: u64 = 0xff,
    cntp_tval_el0: u32 = 0,
    cntp_ctl_el0: u32 = 0,
    cntp_cval_el0: u64 = 0,
    cntv_tval_el0: u32 = 0,
    cntv_ctl_el0: u32 = 0,
    cntv_cval_el0: u64 = 0,
    vregs: [32]u128 = [_]u128{0} ** 32,
    timer_started: bool = false,
    timer_start_ns: i96 = 0,
    timer_last_ns: i96 = 0,
    timer_start_insn: u64 = 0,
    insn_profile: ?*profile.InsnProfile = null,

    pub const StepHooks = struct {
        context: *anyopaque,
        after_step: *const fn (*anyopaque, *Cpu, *memory.MachineMemory) anyerror!void,
        interval: u64 = 1,
    };

    pub fn init(kernel_addr: u64, fdt_addr: u64) Cpu {
        var cpu: Cpu = .{ .pc = kernel_addr };
        cpu.regs[0] = fdt_addr;
        return cpu;
    }

    pub fn runUntil(self: *Cpu, mem: *memory.MachineMemory, target_pc: u64, max_steps: u64) !void {
        var steps: u64 = 0;
        while (steps < max_steps) : (steps += 1) {
            if (self.pc == target_pc) return;
            try self.step(mem);
            if (self.pc == target_pc) return;
        }
        return error.TargetNotReached;
    }

    pub fn runFor(self: *Cpu, mem: *memory.MachineMemory, max_steps: u64) !void {
        try self.runForWithHooks(mem, max_steps, null);
    }

    pub fn debugReadCString(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64, out: []u8) usize {
        var len: usize = 0;
        while (len < out.len) : (len += 1) {
            const paddr = self.translateAddress(mem, vaddr + len, .read) catch return len;
            const byte = mem.readInt(u8, paddr, .read) catch return len;
            if (byte == 0) return len;
            out[len] = byte;
        }
        return len;
    }

    pub fn debugReadU64(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64) ?u64 {
        const paddr = self.translateAddress(mem, vaddr, .read) catch return null;
        return mem.readInt(u64, paddr, .read) catch null;
    }

    pub fn debugTranslateRead(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64) ?u64 {
        return self.translateAddress(mem, vaddr, .read) catch null;
    }

    pub fn updateTimer(self: *Cpu, io: std.Io) void {
        const now_ns = std.Io.Timestamp.now(io, .awake).toNanoseconds();
        if (!self.timer_started) {
            self.timer_started = true;
            self.timer_start_ns = now_ns;
            self.timer_start_insn = self.insn_counter;
        }
        self.timer_last_ns = now_ns;
    }

    pub fn runForWithHooks(self: *Cpu, mem: *memory.MachineMemory, max_steps: u64, hooks: ?StepHooks) !void {
        var steps: u64 = 0;
        var next_hook_step: u64 = if (hooks) |step_hooks|
            if (step_hooks.interval <= 1) 1 else step_hooks.interval
        else
            std.math.maxInt(u64);

        while (steps < max_steps) {
            if (self.power_down) return;
            if (self.wfi_wait) {
                if (hooks) |step_hooks| try step_hooks.after_step(step_hooks.context, self, mem);
                self.wfi_wait = false;
                steps +%= 1;
                continue;
            }

            var chunk_limit = max_steps - steps;
            if (hooks) |step_hooks| {
                if (step_hooks.interval > 1 and next_hook_step > steps) {
                    chunk_limit = @min(chunk_limit, next_hook_step - steps);
                }
            }
            chunk_limit = @min(chunk_limit, hot_chunk_limit);

            var chunk_steps: u64 = 0;
            while (chunk_steps < chunk_limit and !self.power_down) : (chunk_steps += 1) {
                try self.step(mem);
            }
            steps +%= chunk_steps;

            if (hooks) |step_hooks| {
                if (step_hooks.interval <= 1 or steps >= next_hook_step) {
                    try step_hooks.after_step(step_hooks.context, self, mem);
                    if (step_hooks.interval > 1) next_hook_step +|= step_hooks.interval;
                }
            }
        }
    }

    pub fn step(self: *Cpu, mem: *memory.MachineMemory) !void {
        if (self.tryTakeIrq(mem)) {
            self.insn_counter +%= 1;
            return;
        }
        const pc_before = self.pc;
        const insn_paddr = self.translateAddress(mem, pc_before, .execute) catch |err| {
            self.debug_fault_addr = pc_before;
            self.debug_fault_access = .execute;
            if (self.tryTakeSyncException(pc_before, err)) {
                self.insn_counter +%= 1;
                return;
            }
            return err;
        };
        const insn = mem.readInt(u32, insn_paddr, .execute) catch |err| {
            self.debug_fault_addr = insn_paddr;
            self.debug_fault_access = .execute;
            if (self.tryTakeSyncException(pc_before, err)) {
                self.insn_counter +%= 1;
                return;
            }
            return err;
        };
        self.debug_insn = insn;
        if (self.insn_profile) |insn_profile| insn_profile.record32(pc_before, insn);
        self.pc = pc_before +% 4;
        self.execute(mem, insn, pc_before) catch |err| {
            if (self.tryTakeSyncException(pc_before, err)) {
                self.insn_counter +%= 1;
                return;
            }
            return err;
        };
        self.insn_counter +%= 1;
    }

    fn execute(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !void {
        if (insn == 0xd503_201f or insn == 0xd503_203f or insn == 0xd503_205f) return;
        if (insn == 0xd503_207f) {
            self.wfi_wait = true;
            return;
        }
        if (isBarrier(insn)) return;
        if ((insn & 0xffe0_001f) == 0xd400_0002 or (insn & 0xffe0_001f) == 0xd400_0003) {
            try self.handlePsciCall();
            return;
        }
        if ((insn & 0xffe0_001f) == 0xd400_0001) return error.SupervisorCall;
        if ((insn & 0xffe0_001f) == 0xd420_0000) return error.Breakpoint;

        if ((insn & 0xffff_fc1f) == 0xd61f_0000) {
            self.pc = self.readReg(@intCast((insn >> 5) & 0x1f), 64);
            return;
        }
        if ((insn & 0xffff_fc1f) == 0xd63f_0000) {
            const target = self.readReg(@intCast((insn >> 5) & 0x1f), 64);
            self.writeReg(30, 64, self.pc);
            self.pc = target;
            return;
        }
        if ((insn & 0xffff_fc1f) == 0xd65f_0000) {
            self.pc = self.readReg(@intCast((insn >> 5) & 0x1f), 64);
            return;
        }
        if (insn == 0xd69f_03e0) {
            self.pc = self.elr_el1;
            self.nzcv = @truncate(self.spsr_el1 & (flag_n | flag_z | flag_c | flag_v));
            self.daif = self.spsr_el1 & 0x3c0;
            self.current_el = switch (self.spsr_el1 & 0xf) {
                0 => 0,
                else => 1,
            };
            return;
        }
        if ((insn & 0x7c00_0000) == 0x1400_0000) {
            const imm = signExtend(@as(u64, insn & 0x03ff_ffff) << 2, 28);
            if ((insn & 0x8000_0000) != 0) self.writeReg(30, 64, self.pc);
            self.pc = pc_before +% imm;
            return;
        }
        if ((insn & 0xff00_0010) == 0x5400_0000) {
            const imm = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
            const cond: u4 = @intCast(insn & 0xf);
            if (self.conditionHolds(cond)) self.pc = pc_before +% imm;
            return;
        }
        if ((insn & 0x7e00_0000) == 0x3400_0000) {
            const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
            const rt: u5 = @intCast(insn & 0x1f);
            const imm = signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
            const is_nonzero = (insn & 0x0100_0000) != 0;
            const value = self.readReg(rt, width);
            if ((value != 0) == is_nonzero) self.pc = pc_before +% imm;
            return;
        }
        if ((insn & 0x7e00_0000) == 0x3600_0000) {
            const rt: u5 = @intCast(insn & 0x1f);
            const bit_index: u6 = @intCast(((insn >> 19) & 0x1f) | ((insn >> 26) & 0x20));
            const imm = signExtend(@as(u64, (insn >> 5) & 0x3fff) << 2, 16);
            const is_nonzero = (insn & 0x0100_0000) != 0;
            const bit_set = ((self.readReg(rt, 64) >> bit_index) & 1) != 0;
            if (bit_set == is_nonzero) self.pc = pc_before +% imm;
            return;
        }
        if ((insn & 0x1f00_0000) == 0x1000_0000) {
            const rd: u5 = @intCast(insn & 0x1f);
            const immlo = (insn >> 29) & 0x3;
            const immhi = (insn >> 5) & 0x7_ffff;
            const imm = (immhi << 2) | immlo;
            if ((insn & 0x8000_0000) != 0) {
                self.writeReg(rd, 64, (pc_before & ~@as(u64, 0xfff)) +% (signExtend(imm, 21) << 12));
            } else {
                self.writeReg(rd, 64, pc_before +% signExtend(imm, 21));
            }
            return;
        }
        if ((insn & 0x1f80_0000) == 0x1280_0000) {
            try self.execMoveWide(insn);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x1100_0000) {
            try self.execAddSubImmediate(insn);
            return;
        }
        if ((insn & 0x1f80_0000) == 0x1200_0000) {
            try self.execLogicalImmediate(insn);
            return;
        }
        if ((insn & 0x1f80_0000) == 0x1300_0000) {
            try self.execBitfieldImmediate(insn);
            return;
        }
        if ((insn & 0x1fa0_0000) == 0x1380_0000) {
            try self.execExtractRegister(insn);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x0a00_0000) {
            try self.execLogicalShiftedRegister(insn);
            return;
        }
        if ((insn & 0x1f20_0000) == 0x0b20_0000) {
            try self.execAddSubExtendedRegister(insn);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x0b00_0000) {
            try self.execAddSubShiftedRegister(insn);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0x4f00_0400) {
            self.execVectorMoveImmediate(insn);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x4e00_0c00) {
            try self.execVectorDup(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x1e27_0000 or (insn & 0xffff_fc00) == 0x9e67_0000) {
            self.execFloatMoveGeneralToScalar(insn);
            return;
        }
        if ((insn & 0xff20_1fe0) == 0x1e20_1000) {
            try self.execFloatMoveImmediate(insn);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x4e00_3c00 or (insn & 0xffff_fc00) == 0x1e26_0000 or (insn & 0xffff_fc00) == 0x9e66_0000) {
            self.execVectorMoveToGeneral(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e22_0000) {
            self.execSignedConvertToFloat(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e23_0000) {
            self.execUnsignedConvertToFloat(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e38_0000) {
            self.execFloatConvertToSigned(insn);
            return;
        }
        if ((insn & 0x7fbf_fc00) == 0x1e39_0000) {
            self.execFloatConvertToUnsigned(insn);
            return;
        }
        if ((insn & 0xffe0_fc17) == 0x1e20_2000 or (insn & 0xffe0_fc17) == 0x1e60_2000) {
            self.execFloatCompare(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_0800) {
            self.execFloatMul(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_2800) {
            self.execFloatAdd(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x1e20_3800) {
            self.execFloatSub(insn);
            return;
        }
        if ((insn & 0xff20_8000) == 0x1f00_0000) {
            self.execFloatMulAdd(insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x1e20_c000 or (insn & 0xffff_fc00) == 0x1e60_c000) {
            self.execFloatAbs(insn);
            return;
        }
        if ((insn & 0xbf00_0000) == 0x0c00_0000) {
            try self.execVectorMultipleStructure(mem, insn);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4c40_7000) {
            try self.execVectorLd1(mem, insn, 1, false);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4c40_a000) {
            try self.execVectorLd1(mem, insn, 2, false);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x4d60_e800) {
            try self.execVectorLd4r(mem, insn, false);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x4d40_c800) {
            try self.execVectorLd1r(mem, insn);
            return;
        }
        if ((insn & 0xffff_fc00) == 0x4dff_e800) {
            try self.execVectorLd4r(mem, insn, true);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4cdf_7000) {
            try self.execVectorLd1(mem, insn, 1, true);
            return;
        }
        if ((insn & 0xffff_f000) == 0x4cdf_a000) {
            try self.execVectorLd1(mem, insn, 2, true);
            return;
        }
        if ((insn & 0xbf20_8c00) == 0x0e00_0000) {
            try self.execVectorTableLookup(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x4e20_1c00) {
            self.execVectorAnd(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x6e20_1c00) {
            self.execVectorEor(insn);
            return;
        }
        if ((insn & 0xffb0_fc00) == 0x6e20_0800) {
            self.execVectorRev32(insn);
            return;
        }
        if ((insn & 0xbfff_fc00) == 0x0e20_5800) {
            self.execVectorCountBits(insn);
            return;
        }
        if ((insn & 0x9f3f_fc00) == 0x0e30_3800) {
            try self.execVectorAddLongAcross(insn);
            return;
        }
        if ((insn & 0xbf80_f800) == 0x0f00_5000) {
            try self.execVectorShiftLeftImmediate(insn);
            return;
        }
        if ((insn & 0xbf80_f800) == 0x2f00_4000) {
            try self.execVectorShiftRightInsertImmediate(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x4e20_8400) {
            self.execVectorAddElements(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x4e20_bc00) {
            self.execVectorAddPairwise(insn);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x4e20_9800) {
            self.execVectorCompareEqualZero(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x6e20_8c00) {
            self.execVectorCompareEqual(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x6e20_3c00) {
            self.execVectorCompareHigherSame(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x6e20_a400) {
            self.execVectorUnsignedMaxPairwise(insn);
            return;
        }
        if ((insn & 0xff20_fc00) == 0x6e20_ac00) {
            self.execVectorUnsignedMinPairwise(insn);
            return;
        }
        if ((insn & 0xffe0_fc00) == 0x6ea0_1c00) {
            self.execVectorBit(insn);
            return;
        }
        if ((insn & 0xffff_ffe0) == 0x6f00_b5e0) {
            self.execVectorBicImmediate(insn);
            return;
        }
        if ((insn & 0x3f00_0000) == 0x3d00_0000) {
            try self.execVectorLoadStoreUnsigned(mem, insn);
            return;
        }
        if ((insn & 0x3f20_0000) == 0x3c00_0000) {
            try self.execVectorLoadStoreUnscaled(mem, insn);
            return;
        }
        if ((insn & 0x3f00_0000) == 0x0800_0000) {
            try self.execLoadStoreExclusive(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0000) {
            try self.execAtomicMemory(mem, insn);
            return;
        }
        if ((insn & 0x3b00_0000) == 0x1800_0000) {
            try self.execLoadLiteral(mem, insn, pc_before);
            return;
        }
        if ((insn & 0x3b00_0000) == 0x3900_0000) {
            try self.execLoadStoreUnsigned(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0000) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0400) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0c00) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3800_0800) {
            try self.execLoadStoreIndexed(mem, insn);
            return;
        }
        if ((insn & 0x3b20_0c00) == 0x3820_0800) {
            try self.execLoadStoreRegisterOffset(mem, insn);
            return;
        }
        if ((insn & 0x3a00_0000) == 0x2800_0000) {
            try self.execLoadStorePair(mem, insn);
            return;
        }
        if ((insn & 0x1e00_0000) == 0x1a00_0000) {
            try self.execDataProcessingRegister(insn);
            return;
        }
        if ((insn & 0xfff0_0000) == 0xd530_0000) {
            const rt: u5 = @intCast(insn & 0x1f);
            const sysreg: u16 = @intCast((insn >> 5) & 0xffff);
            self.debug_sysreg = sysreg;
            self.writeReg(rt, 64, self.readSysReg(sysreg));
            return;
        }
        if ((insn & 0xfff0_0000) == 0xd510_0000) {
            const rt: u5 = @intCast(insn & 0x1f);
            const sysreg: u16 = @intCast((insn >> 5) & 0xffff);
            self.debug_sysreg = sysreg;
            self.writeSysReg(sysreg, self.readReg(rt, 64));
            return;
        }
        if ((insn & 0xff00_0000) == 0xd500_0000) {
            try self.execSystemInstruction(mem, insn);
            return;
        }
        return error.UnsupportedInstruction;
    }

    fn tryTakeIrq(self: *Cpu, mem: *memory.MachineMemory) bool {
        const bus = mem.devices orelse return false;
        self.refreshTimerInterrupts(bus);
        if (self.vbar_el1 == 0 or !bus.hasPendingGicIrq() or !self.irqUnmasked()) return false;
        const vector_offset: u64 = if (self.current_el == 0) 0x480 else 0x280;
        self.elr_el1 = self.pc;
        self.spsr_el1 = self.currentPstate();
        self.daif |= 0x3c0;
        self.pc = self.vbar_el1 + vector_offset;
        self.current_el = 1;
        return true;
    }

    fn refreshTimerInterrupts(self: *Cpu, bus: anytype) void {
        bus.setGicIrq(gic_intid_phys_timer, self.timerDue(self.cntp_ctl_el0, self.cntp_cval_el0));
        bus.setGicIrq(gic_intid_virt_timer, self.timerDue(self.cntv_ctl_el0, self.cntv_cval_el0));
    }

    fn irqUnmasked(self: Cpu) bool {
        if (self.icc_pmr_el1 <= @as(u64, gic_default_irq_priority)) return false;
        return (self.daif & 0x80) == 0 or self.icc_pmr_el1 != 0xff;
    }

    fn execSystemInstruction(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const op0 = (insn >> 19) & 0x3;
        const op1 = (insn >> 16) & 0x7;
        const crn = (insn >> 12) & 0xf;
        const crm = (insn >> 8) & 0xf;
        const op2 = (insn >> 5) & 0x7;
        const rt: u5 = @intCast(insn & 0x1f);

        if (op0 == 0 and op1 == 3 and crn == 4 and rt == 31 and (op2 == 6 or op2 == 7)) {
            const mask = (crm << 6) & 0x3c0;
            if (op2 == 6) {
                self.daif |= mask;
            } else {
                self.daif &= ~mask;
            }
            return;
        }

        if (op0 == 1 and op1 == 0 and crn == 7 and crm == 8 and op2 <= 3) {
            const access: memory.Access = if ((op2 & 1) != 0) .write else .read;
            try self.addressTranslate(mem, self.readReg(rt, 64), access);
            return;
        }

        if (op0 == 1 and op1 == 3 and crn == 7 and crm == 4 and op2 == 1) {
            try self.dataCacheZeroByVa(mem, self.readReg(rt, 64));
            return;
        }
    }

    fn addressTranslate(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64, access: memory.Access) !void {
        const paddr = self.translateAddress(mem, vaddr, access) catch |err| {
            const status = switch (err) {
                error.AddressSizeFault => self.faultStatus(0x00),
                error.TranslationFault => self.faultStatus(0x04),
                error.PermissionFault => self.faultStatus(0x0c),
                error.UnmappedAddress => self.faultStatus(0x10),
                error.AccessCrossesRange => self.faultStatus(0x21),
            };
            self.par_el1 = (1 << 11) | 1 | (status << 1);
            return;
        };
        self.par_el1 = (1 << 11) | (paddr & ~@as(u64, 0xfff));
    }

    fn dataCacheZeroByVa(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64) !void {
        const block_size: u64 = 64;
        const base = vaddr & ~(block_size - 1);
        var offset: u64 = 0;
        while (offset < block_size) : (offset += @sizeOf(u64)) {
            try self.store(mem, u64, base + offset, 0);
        }
    }

    fn tryTakeSyncException(self: *Cpu, pc_before: u64, err: anyerror) bool {
        if (self.vbar_el1 == 0) return false;
        const from_el0 = self.current_el == 0;
        const vector_offset: u64 = if (from_el0) 0x400 else 0x200;
        const Syndrome = struct { ec: u64, iss: u64, elr: u64, far: u64 };
        const syndrome: Syndrome = switch (err) {
            error.SupervisorCall => .{
                .ec = esr_ec_svc64,
                .iss = @as(u64, (self.debug_insn >> 5) & 0xffff),
                .elr = self.pc,
                .far = self.far_el1,
            },
            error.AddressSizeFault, error.TranslationFault, error.AccessFlagFault, error.PermissionFault, error.UnmappedAddress, error.AccessCrossesRange => blk: {
                var iss = switch (err) {
                    error.AddressSizeFault => self.faultStatus(0x00),
                    error.TranslationFault => self.faultStatus(0x04),
                    error.AccessFlagFault => self.faultStatus(0x08),
                    error.PermissionFault => self.faultStatus(0x0c),
                    error.UnmappedAddress => self.faultStatus(0x10),
                    error.AccessCrossesRange => self.faultStatus(0x21),
                    else => unreachable,
                };
                const ec: u64 = switch (self.debug_fault_access) {
                    .execute => if (from_el0) esr_ec_iabort_lower_el else esr_ec_iabort_current_el,
                    .read, .write => if (from_el0) esr_ec_dabort_lower_el else esr_ec_dabort_current_el,
                };
                if (self.debug_fault_access == .write) iss |= 1 << 6;
                break :blk .{
                    .ec = ec,
                    .iss = iss,
                    .elr = pc_before,
                    .far = self.debug_fault_addr,
                };
            },
            else => return false,
        };
        self.esr_el1 = (syndrome.ec << 26) | syndrome.iss;
        self.far_el1 = syndrome.far;
        self.elr_el1 = syndrome.elr;
        if (from_el0 and syndrome.ec != esr_ec_svc64) {
            self.debug_lower_sync_count +|= 1;
            self.debug_last_lower_sync_pc = syndrome.elr;
            self.debug_last_lower_sync_insn = self.debug_insn;
            self.debug_last_lower_sync_esr = self.esr_el1;
            self.debug_last_lower_sync_far = self.far_el1;
            self.debug_last_lower_sync_regs = self.regs;
            self.debug_last_lower_sync_sp = self.currentSp();
        }
        self.spsr_el1 = self.currentPstate();
        self.daif |= 0x3c0;
        self.pc = self.vbar_el1 + vector_offset;
        self.current_el = 1;
        return true;
    }

    fn currentPstate(self: Cpu) u64 {
        const mode: u64 = if (self.current_el == 0) 0 else 0x5;
        return @as(u64, self.nzcv) | (self.daif & 0x3c0) | mode;
    }

    fn faultStatus(self: Cpu, base: u64) u64 {
        return base + @as(u64, self.debug_pt_level);
    }

    fn execMoveWide(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const hw = (insn >> 21) & 0x3;
        const shift: u6 = @intCast(hw * 16);
        if (width == 32 and hw >= 2) return error.UnsupportedInstruction;
        const rd: u5 = @intCast(insn & 0x1f);
        const imm = @as(u64, (insn >> 5) & 0xffff) << shift;
        const result = switch (opc) {
            0 => (~imm) & maskForWidth(width),
            2 => imm,
            3 => (self.readReg(rd, width) & ~(maskForBits(16) << shift)) | imm,
            else => return error.UnsupportedInstruction,
        };
        self.writeReg(rd, width, result);
    }

    fn execAddSubImmediate(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const shift: u6 = if (((insn >> 22) & 1) != 0) 12 else 0;
        const imm = @as(u64, (insn >> 10) & 0xfff) << shift;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const lhs = self.readRegOrSp(rn, width);
        const result = if (is_sub) (lhs -% imm) & maskForWidth(width) else (lhs +% imm) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, imm, result, width) else self.setAddFlags(lhs, imm, result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    fn execAddSubExtendedRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const option: u3 = @intCast((insn >> 13) & 0x7);
        const amount: u3 = @intCast((insn >> 10) & 0x7);
        if (amount > 4) return error.UnsupportedInstruction;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const lhs = self.readRegOrSp(rn, width);
        const rhs = (extendRegister(self.readReg(rm, 64), option, width) orelse return error.UnsupportedInstruction) << @intCast(amount);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
            self.writeReg(rd, width, result);
        } else {
            self.writeRegOrSp(rd, width, result);
        }
    }

    fn execAddSubShiftedRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const shift_type = (insn >> 22) & 0x3;
        if (shift_type == 3) return error.UnsupportedInstruction;
        const amount: u6 = @intCast((insn >> 10) & 0x3f);
        if (width == 32 and amount >= 32) return error.UnsupportedInstruction;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const lhs = self.readReg(rn, width);
        const rhs = shiftValue(self.readReg(rm, width), width, @intCast(shift_type), amount);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (set_flags) {
            if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
        }
        self.writeReg(rd, width, result);
    }

    fn execLogicalImmediate(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const n = (insn >> 22) & 1;
        const immr: u6 = @intCast((insn >> 16) & 0x3f);
        const imms: u6 = @intCast((insn >> 10) & 0x3f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const imm = decodeLogicalImmediate(width, @intCast(n), immr, imms) orelse return error.UnsupportedInstruction;
        const lhs = self.readReg(rn, width);
        const result = switch (opc) {
            0, 3 => lhs & imm,
            1 => lhs | imm,
            2 => lhs ^ imm,
            else => unreachable,
        };
        if (opc == 3) self.setNzFlags(result, width);
        self.writeReg(rd, width, result);
    }

    fn execBitfieldImmediate(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const n: u1 = @intCast((insn >> 22) & 1);
        const immr: u6 = @intCast((insn >> 16) & 0x3f);
        const imms: u6 = @intCast((insn >> 10) & 0x3f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        if ((width == 32 and (n != 0 or immr >= 32 or imms >= 32)) or
            (width == 64 and n != 1) or
            opc > 2)
        {
            return error.UnsupportedInstruction;
        }

        const source = self.readReg(rn, width);
        const result = if (imms >= immr) blk: {
            const len: u7 = @intCast(imms - immr + 1);
            const field = (source >> immr) & maskForBits(len);
            break :blk switch (opc) {
                0 => signExtend(field, len),
                1 => depositBits(self.readReg(rd, width), field, 0, len),
                2 => field,
                else => unreachable,
            };
        } else blk: {
            var len: u7 = @intCast(imms + 1);
            const bits: u7 = if (width == 64) 64 else 32;
            const pos: u6 = @intCast((bits - immr) & (bits - 1));
            var field = source & maskForBits(len);
            if (opc == 0 and len < immr) {
                field = signExtend(field, len);
                len = immr;
            }
            break :blk switch (opc) {
                0, 2 => (field & maskForBits(len)) << pos,
                1 => depositBits(self.readReg(rd, width), field, pos, len),
                else => unreachable,
            };
        };
        self.writeReg(rd, width, result);
    }

    fn execExtractRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const n = ((insn >> 22) & 1) != 0;
        const lsb: u6 = @intCast((insn >> 10) & 0x3f);
        if ((width == 64) != n) return error.UnsupportedInstruction;
        if (width == 32 and lsb >= 32) return error.UnsupportedInstruction;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const low = self.readReg(rm, width) >> lsb;
        const high = if (lsb == 0) 0 else self.readReg(rn, width) << @intCast(width - lsb);
        self.writeReg(rd, width, low | high);
    }

    fn execLogicalShiftedRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opc = (insn >> 29) & 0x3;
        const shift_type: u2 = @intCast((insn >> 22) & 0x3);
        const invert = ((insn >> 21) & 1) != 0;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const amount: u6 = @intCast((insn >> 10) & 0x3f);
        if (width == 32 and amount >= 32) return error.UnsupportedInstruction;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        var rhs = shiftValue(self.readReg(rm, width), width, shift_type, amount);
        if (invert) rhs = (~rhs) & maskForWidth(width);
        const lhs = self.readReg(rn, width);
        const result = switch (opc) {
            0, 3 => lhs & rhs,
            1 => lhs | rhs,
            2 => lhs ^ rhs,
            else => unreachable,
        };
        if (opc == 3) self.setNzFlags(result, width);
        self.writeReg(rd, width, result);
    }

    fn execDataProcessingRegister(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const opcode = (insn >> 10) & 0x3f;
        if ((insn & 0x1fe0_0410) == 0x1a40_0000) {
            try self.execConditionalCompare(insn);
            return;
        }
        if ((insn & 0x1fe0_fc00) == 0x1a00_0000) {
            self.execAddSubCarry(insn);
            return;
        }
        if ((insn & 0x1fe0_f000) == 0x1ac0_2000) {
            const amount: u6 = @intCast(self.readReg(rm, width) & (@as(u64, width) - 1));
            const shift_type: u2 = @intCast(opcode - 8);
            self.writeReg(rd, width, shiftValue(self.readReg(rn, width), width, shift_type, amount));
            return;
        }
        if ((insn & 0x1fe0_0800) == 0x1a80_0000) {
            const cond: u4 = @intCast((insn >> 12) & 0xf);
            const op = ((insn >> 30) & 1) != 0;
            const o2 = ((insn >> 10) & 1) != 0;
            const lhs = self.readReg(rn, width);
            const rhs = self.readReg(rm, width);
            const result = if (self.conditionHolds(cond))
                lhs
            else if (!op and !o2)
                rhs
            else if (!op and o2)
                (rhs +% 1) & maskForWidth(width)
            else if (op and !o2)
                ~rhs & maskForWidth(width)
            else
                (0 -% rhs) & maskForWidth(width);
            self.writeReg(rd, width, result);
            return;
        }
        if ((insn & 0x1f00_0000) == 0x1b00_0000) {
            try self.execDataProcessing3Source(insn);
            return;
        }
        if ((insn & 0x5fe0_0000) == 0x5ac0_0000) {
            try self.execDataProcessing1Source(insn);
            return;
        }
        if ((insn & 0x5fe0_0000) == 0x1ac0_0000 and (opcode == 2 or opcode == 3)) {
            const dividend = self.readReg(rn, width);
            const divisor = self.readReg(rm, width);
            const signed = opcode == 0x03;
            const result = if (divisor == 0)
                0
            else if (signed)
                signedDiv(dividend, divisor, width)
            else
                (dividend / divisor) & maskForWidth(width);
            self.writeReg(rd, width, result);
            return;
        }
        return error.UnsupportedInstruction;
    }

    fn execDataProcessing3Source(self: *Cpu, insn: u32) !void {
        const sf = ((insn >> 31) & 1) != 0;
        const width: u8 = if (sf) 64 else 32;
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const ra: u5 = @intCast((insn >> 10) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const op_id = (((insn >> 29) & 0x7) << 4) |
            (((insn >> 21) & 0x7) << 1) |
            ((insn >> 15) & 1);
        const is_sub = (op_id & 1) != 0;
        const is_high = ((op_id >> 2) & 1) != 0;
        const is_signed = op_id == 0x42 or op_id == 0x43 or op_id == 0x44;
        switch (op_id) {
            0x00, 0x01, 0x40, 0x41, 0x42, 0x43, 0x44, 0x4a, 0x4b, 0x4c => {},
            else => return error.UnsupportedInstruction,
        }

        if (is_high) {
            const result = if (is_signed) blk: {
                const product = signedInt(self.readReg(rn, 64), 64) * signedInt(self.readReg(rm, 64), 64);
                break :blk @as(u64, @bitCast(@as(i64, @intCast(product >> 64))));
            } else blk: {
                const product = @as(u128, self.readReg(rn, 64)) * @as(u128, self.readReg(rm, 64));
                break :blk @as(u64, @truncate(product >> 64));
            };
            self.writeReg(rd, 64, result);
            return;
        }

        const lhs = if (op_id < 0x42)
            self.readReg(rn, width)
        else if (is_signed)
            signExtend(self.readReg(rn, 32), 32)
        else
            self.readReg(rn, 32);
        const rhs = if (op_id < 0x42)
            self.readReg(rm, width)
        else if (is_signed)
            signExtend(self.readReg(rm, 32), 32)
        else
            self.readReg(rm, 32);
        const product = lhs *% rhs;
        const acc = self.readReg(ra, 64);
        const result = if (is_sub) acc -% product else acc +% product;
        self.writeReg(rd, width, result);
    }

    fn execDataProcessing1Source(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const opcode2 = (insn >> 16) & 0x1f;
        const opcode = (insn >> 10) & 0x3f;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        if (opcode2 != 0) return error.UnsupportedInstruction;
        const value = self.readReg(rn, width);
        const result = switch (opcode) {
            0x00 => reverseBits(value, width),
            0x01 => reverseBytes16(value, width),
            0x02 => if (width == 64) reverseBytes32(value) else reverseBytes(value, width),
            0x03 => if (width == 64) reverseBytes(value, width) else return error.UnsupportedInstruction,
            0x04 => @as(u64, @clz(value & maskForWidth(width))) - (64 - width),
            0x05 => countLeadingSignBits(value, width),
            else => return error.UnsupportedInstruction,
        };
        self.writeReg(rd, width, result);
    }

    fn execAddSubCarry(self: *Cpu, insn: u32) void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = (insn & 0x4000_0000) != 0;
        const set_flags = (insn & 0x2000_0000) != 0;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rd: u5 = @intCast(insn & 0x1f);
        const carry: u1 = if ((self.nzcv & flag_c) != 0) 1 else 0;
        const lhs = self.readReg(rn, width);
        const rhs = if (is_sub) ~self.readReg(rm, width) & maskForWidth(width) else self.readReg(rm, width);
        const result = self.addWithCarry(lhs, rhs, carry, width, set_flags);
        self.writeReg(rd, width, result);
    }

    fn execConditionalCompare(self: *Cpu, insn: u32) !void {
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const is_sub = ((insn >> 30) & 1) != 0;
        const immediate = ((insn >> 11) & 1) != 0;
        const cond: u4 = @intCast((insn >> 12) & 0xf);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const nzcv: u4 = @intCast(insn & 0xf);
        if (!self.conditionHolds(cond)) {
            self.nzcv = @as(u32, nzcv) << 28;
            return;
        }
        const lhs = self.readReg(rn, width);
        const rhs = if (immediate) @as(u64, (insn >> 16) & 0x1f) else self.readReg(@intCast((insn >> 16) & 0x1f), width);
        const result = if (is_sub) (lhs -% rhs) & maskForWidth(width) else (lhs +% rhs) & maskForWidth(width);
        if (is_sub) self.setSubFlags(lhs, rhs, result, width) else self.setAddFlags(lhs, rhs, result, width);
    }

    fn execLoadStoreExclusive(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const is_load = ((insn >> 22) & 1) != 0;
        const rs: u5 = @intCast((insn >> 16) & 0x1f);
        const rt2: u5 = @intCast((insn >> 10) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const addr = self.readRegOrSp(rn, 64);
        const is_pair = rt2 != 31;
        if (is_pair) {
            if (size != 2 and size != 3) return error.UnsupportedInstruction;
            const width: u8 = if (size == 3) 64 else 32;
            const stride: u64 = if (width == 64) 8 else 4;
            if (is_load) {
                const a = if (width == 64) try self.load(mem, u64, addr, .read) else try self.load(mem, u32, addr, .read);
                const b = if (width == 64) try self.load(mem, u64, addr +% stride, .read) else try self.load(mem, u32, addr +% stride, .read);
                self.writeReg(rt, width, a);
                self.writeReg(rt2, width, b);
            } else {
                if (width == 64) {
                    try self.store(mem, u64, addr, self.readReg(rt, width));
                    try self.store(mem, u64, addr +% stride, self.readReg(rt2, width));
                } else {
                    try self.store(mem, u32, addr, self.readReg(rt, width));
                    try self.store(mem, u32, addr +% stride, self.readReg(rt2, width));
                }
                self.writeReg(rs, 32, 0);
            }
            return;
        }
        try self.loadStore(mem, addr, rt, size, if (is_load) 1 else 0);
        if (!is_load) self.writeReg(rs, 32, 0);
    }

    fn execAtomicMemory(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        if (size != 2 and size != 3) return error.UnsupportedInstruction;
        const width: u8 = if (size == 3) 64 else 32;
        const rs: u5 = @intCast((insn >> 16) & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const op = (insn >> 12) & 0xf;
        const addr = self.readRegOrSp(rn, 64);
        const source = self.readReg(rs, width);
        const old = if (width == 64) try self.load(mem, u64, addr, .read) else try self.load(mem, u32, addr, .read);
        const new_value = switch (op) {
            0 => old +% source,
            8 => source,
            else => return error.UnsupportedInstruction,
        };
        if (width == 64) {
            try self.store(mem, u64, addr, new_value);
        } else {
            try self.store(mem, u32, addr, new_value);
        }
        self.writeReg(rt, width, old);
    }

    fn execLoadLiteral(self: *Cpu, mem: *memory.MachineMemory, insn: u32, pc_before: u64) !void {
        const opc = (insn >> 30) & 0x3;
        if (opc == 3) return;
        const rt: u5 = @intCast(insn & 0x1f);
        const addr = pc_before +% signExtend(@as(u64, (insn >> 5) & 0x7_ffff) << 2, 21);
        const value = switch (opc) {
            0 => try self.load(mem, u32, addr, .read),
            1 => try self.load(mem, u64, addr, .read),
            2 => signExtend(try self.load(mem, u32, addr, .read), 32),
            else => unreachable,
        };
        self.writeReg(rt, if (opc == 0) 32 else 64, value);
    }

    fn execLoadStoreUnsigned(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const imm12 = (insn >> 10) & 0xfff;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const addr = self.readRegOrSp(rn, 64) +% (@as(u64, imm12) << size);
        try self.loadStore(mem, addr, rt, size, opc);
    }

    fn execLoadStoreIndexed(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const offset = signExtend((insn >> 12) & 0x1ff, 9);
        const mode = (insn >> 10) & 0x3;
        const base = self.readRegOrSp(rn, 64);
        const writeback = mode == 1 or mode == 3;
        const addr = if (mode == 1) base else base +% offset;
        try self.loadStore(mem, addr, rt, size, opc);
        if (writeback) self.writeRegOrSp(rn, 64, base +% offset);
    }

    fn execLoadStoreRegisterOffset(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const option: u3 = @intCast((insn >> 13) & 0x7);
        const scaled = ((insn >> 12) & 1) != 0;
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt: u5 = @intCast(insn & 0x1f);
        const offset = extendRegOffset(self.readReg(rm, 64), option, if (scaled) size else 0) orelse return error.UnsupportedInstruction;
        const addr = self.readRegOrSp(rn, 64) +% offset;
        try self.loadStore(mem, addr, rt, size, opc);
    }

    fn execLoadStorePair(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        if ((insn & 0x0400_0000) != 0) return self.execVectorLoadStorePair(mem, insn);
        const opc = (insn >> 30) & 0x3;
        if (opc != 0 and opc != 2) return error.UnsupportedInstruction;
        const width: u8 = if (opc == 2) 64 else 32;
        const scale: u6 = if (width == 64) 3 else 2;
        const is_load = ((insn >> 22) & 1) != 0;
        const mode = (insn >> 23) & 0x3;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt2: u5 = @intCast((insn >> 10) & 0x1f);
        const imm = signExtend((insn >> 15) & 0x7f, 7) << scale;
        const base = self.readRegOrSp(rn, 64);
        const addr = if (mode == 1) base else base +% imm;
        if (is_load) {
            const a = if (width == 64) try self.load(mem, u64, addr, .read) else try self.load(mem, u32, addr, .read);
            const b = if (width == 64) try self.load(mem, u64, addr +% (width / 8), .read) else try self.load(mem, u32, addr +% (width / 8), .read);
            self.writeReg(rt, width, a);
            self.writeReg(rt2, width, b);
        } else {
            if (width == 64) {
                try self.store(mem, u64, addr, self.readReg(rt, width));
                try self.store(mem, u64, addr +% 8, self.readReg(rt2, width));
            } else {
                try self.store(mem, u32, addr, self.readReg(rt, width));
                try self.store(mem, u32, addr +% 4, self.readReg(rt2, width));
            }
        }
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% imm);
    }

    fn loadStore(self: *Cpu, mem: *memory.MachineMemory, addr: u64, rt: u5, size: u3, opc: u32) !void {
        if (opc == 0) {
            const value = self.readReg(rt, if (size == 3) 64 else 32);
            switch (size) {
                0 => try self.store(mem, u8, addr, value),
                1 => try self.store(mem, u16, addr, value),
                2 => try self.store(mem, u32, addr, value),
                3 => try self.store(mem, u64, addr, value),
                else => unreachable,
            }
            return;
        }
        if (size == 3 and opc != 1) return;
        if (size == 2 and opc == 3) return error.UnsupportedInstruction;
        var value: u64 = switch (size) {
            0 => try self.load(mem, u8, addr, .read),
            1 => try self.load(mem, u16, addr, .read),
            2 => try self.load(mem, u32, addr, .read),
            3 => try self.load(mem, u64, addr, .read),
            else => unreachable,
        };
        var width: u8 = if (size == 3 or (opc == 2 and size <= 2)) 64 else 32;
        if (opc == 2 or opc == 3) {
            value = signExtend(value, @as(u7, 8) << size);
        }
        if (opc == 2 and size == 2) {
            width = 64;
        }
        self.writeReg(rt, width, value);
    }

    fn execVectorDup(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const imm5: u5 = @intCast((insn >> 16) & 0x1f);
        if (imm5 == 0) return error.UnsupportedInstruction;
        const elem_shift: u3 = @intCast(@ctz(imm5));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        const elem_mask = maskForBits(elem_bits);
        const elem = self.readReg(rn, if (elem_bits == 64) 64 else 32) & elem_mask;
        var value: u128 = 0;
        const lanes: usize = 128 / @as(usize, elem_bits);
        for (0..lanes) |index| value |= @as(u128, elem) << @intCast(index * @as(usize, elem_bits));
        self.vregs[rd] = value;
    }

    fn execVectorMoveImmediate(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        self.vregs[rd] = 0;
    }

    fn execVectorMoveToGeneral(self: *Cpu, insn: u32) void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0xffff_fc00) == 0x1e26_0000) 32 else 64;
        self.writeReg(rt, width, @truncate(self.vregs[rn]));
    }

    fn execFloatMoveGeneralToScalar(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0xffff_fc00) == 0x1e27_0000) 32 else 64;
        self.vregs[rd] = self.readReg(rn, width);
    }

    fn execFloatMoveImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const ftype = (insn >> 22) & 0x3;
        if (ftype > 1) return error.UnsupportedInstruction;
        const imm8: u8 = @truncate((insn >> 13) & 0xff);
        if ((insn & 0x0040_0000) != 0) {
            self.vregs[rd] = vfpExpandImm64(imm8);
        } else {
            self.vregs[rd] = vfpExpandImm32(imm8);
        }
    }

    fn execSignedConvertToFloat(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        const is_64 = (insn & 0x8000_0000) != 0;
        if (is_double) {
            const value: f64 = if (is_64)
                @floatFromInt(@as(i64, @bitCast(self.readReg(rn, 64))))
            else
                @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32))))));
            self.vregs[rd] = @as(u64, @bitCast(value));
        } else {
            const value: f32 = if (is_64)
                @floatFromInt(@as(i64, @bitCast(self.readReg(rn, 64))))
            else
                @floatFromInt(@as(i32, @bitCast(@as(u32, @truncate(self.readReg(rn, 32))))));
            self.vregs[rd] = @as(u32, @bitCast(value));
        }
    }

    fn execUnsignedConvertToFloat(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const is_double = (insn & 0x0040_0000) != 0;
        const is_64 = (insn & 0x8000_0000) != 0;
        if (is_double) {
            const value: f64 = if (is_64)
                @floatFromInt(self.readReg(rn, 64))
            else
                @floatFromInt(@as(u32, @truncate(self.readReg(rn, 32))));
            self.vregs[rd] = @as(u64, @bitCast(value));
        } else {
            const value: f32 = if (is_64)
                @floatFromInt(self.readReg(rn, 64))
            else
                @floatFromInt(@as(u32, @truncate(self.readReg(rn, 32))));
            self.vregs[rd] = @as(u32, @bitCast(value));
        }
    }

    fn execFloatConvertToSigned(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const bits = if ((insn & 0x0040_0000) != 0) blk: {
            const value: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            break :blk signedIntFromFloat(f64, value, width);
        } else blk: {
            const value: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            break :blk signedIntFromFloat(f32, value, width);
        };
        self.writeReg(rd, width, bits);
    }

    fn execFloatConvertToUnsigned(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const width: u8 = if ((insn & 0x8000_0000) != 0) 64 else 32;
        const bits = if ((insn & 0x0040_0000) != 0) blk: {
            const value: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            break :blk unsignedIntFromFloat(f64, value, width);
        } else blk: {
            const value: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            break :blk unsignedIntFromFloat(f32, value, width);
        };
        self.writeReg(rd, width, bits);
    }

    fn execFloatCompare(self: *Cpu, insn: u32) void {
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const compare_zero = (insn & 0x1f) == 0x8;
        const is_double = (insn & 0x0040_0000) != 0;
        if (is_double) {
            const lhs_bits: u64 = @truncate(self.vregs[rn]);
            const rhs_bits: u64 = if (compare_zero) 0 else @truncate(self.vregs[rm]);
            if (float64IsNan(lhs_bits) or float64IsNan(rhs_bits)) {
                self.nzcv = flag_c | flag_v;
                return;
            }
            const lhs: f64 = @bitCast(lhs_bits);
            const rhs: f64 = @bitCast(rhs_bits);
            self.setFloatCompareFlags(lhs, rhs);
        } else {
            const lhs_bits: u32 = @truncate(self.vregs[rn]);
            const rhs_bits: u32 = if (compare_zero) 0 else @truncate(self.vregs[rm]);
            if (float32IsNan(lhs_bits) or float32IsNan(rhs_bits)) {
                self.nzcv = flag_c | flag_v;
                return;
            }
            const lhs: f32 = @bitCast(lhs_bits);
            const rhs: f32 = @bitCast(rhs_bits);
            self.setFloatCompareFlags(lhs, rhs);
        }
    }

    fn execFloatAdd(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(lhs + rhs));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(lhs + rhs));
        }
    }

    fn execFloatMul(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(lhs * rhs));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(lhs * rhs));
        }
    }

    fn execFloatSub(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const lhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const rhs: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u64, @bitCast(lhs - rhs));
        } else {
            const lhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const rhs: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            self.vregs[rd] = @as(u32, @bitCast(lhs - rhs));
        }
    }

    fn execFloatMulAdd(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const ra: u5 = @intCast((insn >> 10) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const n: f64 = @bitCast(@as(u64, @truncate(self.vregs[rn])));
            const m: f64 = @bitCast(@as(u64, @truncate(self.vregs[rm])));
            const a: f64 = @bitCast(@as(u64, @truncate(self.vregs[ra])));
            self.vregs[rd] = @as(u64, @bitCast(n * m + a));
        } else {
            const n: f32 = @bitCast(@as(u32, @truncate(self.vregs[rn])));
            const m: f32 = @bitCast(@as(u32, @truncate(self.vregs[rm])));
            const a: f32 = @bitCast(@as(u32, @truncate(self.vregs[ra])));
            self.vregs[rd] = @as(u32, @bitCast(n * m + a));
        }
    }

    fn execFloatAbs(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        if ((insn & 0x0040_0000) != 0) {
            const bits: u64 = @truncate(self.vregs[rn]);
            self.vregs[rd] = bits & 0x7fff_ffff_ffff_ffff;
        } else {
            const bits: u32 = @truncate(self.vregs[rn]);
            self.vregs[rd] = bits & 0x7fff_ffff;
        }
    }

    fn execVectorLd1(self: *Cpu, mem: *memory.MachineMemory, insn: u32, count: u8, post_index: bool) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const addr = self.readRegOrSp(rn, 64);
        var index: u8 = 0;
        while (index < count) : (index += 1) {
            const reg: u5 = @intCast((@as(u6, rt) + index) & 0x1f);
            self.vregs[reg] = try self.loadVector128(mem, addr +% (@as(u64, index) * 16));
        }
        if (post_index) self.writeRegOrSp(rn, 64, addr +% (@as(u64, count) * 16));
    }

    fn execVectorLd4r(self: *Cpu, mem: *memory.MachineMemory, insn: u32, post_index: bool) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 10) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_bytes: u64 = @as(u64, 1) << size;
        const addr = self.readRegOrSp(rn, 64);
        var index: u8 = 0;
        while (index < 4) : (index += 1) {
            const elem = switch (size) {
                0 => try self.load(mem, u8, addr +% (@as(u64, index) * elem_bytes), .read),
                1 => try self.load(mem, u16, addr +% (@as(u64, index) * elem_bytes), .read),
                2 => try self.load(mem, u32, addr +% (@as(u64, index) * elem_bytes), .read),
                3 => try self.load(mem, u64, addr +% (@as(u64, index) * elem_bytes), .read),
                else => unreachable,
            };
            const reg: u5 = @intCast((@as(u6, rt) + @as(u6, @intCast(index))) & 0x1f);
            self.vregs[reg] = replicateElement(elem, elem_bits);
        }
        if (post_index) self.writeRegOrSp(rn, 64, addr +% (4 * elem_bytes));
    }

    fn execVectorLd1r(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 10) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const addr = self.readRegOrSp(rn, 64);
        const elem = switch (size) {
            0 => try self.load(mem, u8, addr, .read),
            1 => try self.load(mem, u16, addr, .read),
            2 => try self.load(mem, u32, addr, .read),
            3 => try self.load(mem, u64, addr, .read),
            else => unreachable,
        };
        self.vregs[rt] = replicateElement(elem, elem_bits);
    }

    fn execVectorMultipleStructure(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        if (((insn >> 31) & 1) != 0 or ((insn >> 21) & 1) != 0) return error.UnsupportedInstruction;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 10) & 0x3);
        const opcode = (insn >> 12) & 0xf;
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const is_load = ((insn >> 22) & 1) != 0;
        const post_index = ((insn >> 23) & 1) != 0;
        const q = ((insn >> 30) & 1) != 0;
        if (!post_index and rm != 0) return error.UnsupportedInstruction;

        const Counts = struct { rpt: u8, selem: u8 };
        const counts = switch (opcode) {
            0x0 => Counts{ .rpt = 1, .selem = 4 },
            0x2 => Counts{ .rpt = 4, .selem = 1 },
            0x4 => Counts{ .rpt = 1, .selem = 3 },
            0x6 => Counts{ .rpt = 3, .selem = 1 },
            0x7 => Counts{ .rpt = 1, .selem = 1 },
            0x8 => Counts{ .rpt = 1, .selem = 2 },
            0xa => Counts{ .rpt = 2, .selem = 1 },
            else => return error.UnsupportedInstruction,
        };
        if (size == 3 and !q and counts.selem != 1) return error.UnsupportedInstruction;

        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_bytes: u64 = @as(u64, 1) << size;
        const vector_bytes: u8 = if (q) 16 else 8;
        const elements: u8 = vector_bytes / (@as(u8, 1) << size);
        const base = self.readRegOrSp(rn, 64);
        var addr = base;
        var r: u8 = 0;
        while (r < counts.rpt) : (r += 1) {
            var e: u8 = 0;
            while (e < elements) : (e += 1) {
                var xs: u8 = 0;
                while (xs < counts.selem) : (xs += 1) {
                    const reg: u5 = @intCast((@as(u6, rt) + @as(u6, @intCast(r)) + @as(u6, @intCast(xs))) & 0x1f);
                    if (is_load) {
                        const value = switch (size) {
                            0 => try self.load(mem, u8, addr, .read),
                            1 => try self.load(mem, u16, addr, .read),
                            2 => try self.load(mem, u32, addr, .read),
                            3 => try self.load(mem, u64, addr, .read),
                            else => unreachable,
                        };
                        setVectorElement(&self.vregs[reg], e, elem_bits, value);
                    } else {
                        const value = vectorElement(self.vregs[reg], e, elem_bits);
                        switch (size) {
                            0 => try self.store(mem, u8, addr, value),
                            1 => try self.store(mem, u16, addr, value),
                            2 => try self.store(mem, u32, addr, value),
                            3 => try self.store(mem, u64, addr, value),
                            else => unreachable,
                        }
                    }
                    addr +%= elem_bytes;
                }
            }
        }
        if (is_load and !q) {
            var index: u8 = 0;
            while (index < counts.rpt + counts.selem - 1) : (index += 1) {
                const reg: u5 = @intCast((@as(u6, rt) + @as(u6, @intCast(index))) & 0x1f);
                self.vregs[reg] &= std.math.maxInt(u64);
            }
        }
        if (post_index) {
            const writeback = if (rm == 31) addr -% base else self.readReg(rm, 64);
            self.writeRegOrSp(rn, 64, base +% writeback);
        }
    }

    fn execVectorTableLookup(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const op2 = (insn >> 22) & 0x3;
        if (op2 != 0) return error.UnsupportedInstruction;
        const len: u8 = @intCast((insn >> 13) & 0x3);
        const num_regs: u8 = len + 1;
        const table_bytes: u16 = @as(u16, num_regs) * 16;
        const is_tbx = ((insn >> 12) & 1) != 0;
        const lanes: usize = if (q) 16 else 8;
        var result: u128 = if (is_tbx) self.vregs[rd] & vectorActiveMask(q) else 0;

        for (0..lanes) |index| {
            const table_index = vectorByte(self.vregs[rm], index);
            if (table_index >= table_bytes) continue;
            const table_reg: u5 = @intCast((@as(u6, rn) + table_index / 16) & 0x1f);
            setVectorByte(&result, index, vectorByte(self.vregs[table_reg], table_index % 16));
        }
        self.vregs[rd] = result;
    }

    fn execVectorAnd(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        self.vregs[rd] = self.vregs[rn] & self.vregs[rm];
    }

    fn execVectorEor(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        self.vregs[rd] = self.vregs[rn] ^ self.vregs[rm];
    }

    fn execVectorRev32(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        if (elem_bits > 32) return;
        const elems_per_word: usize = 32 / @as(usize, elem_bits);
        var result: u128 = 0;
        for (0..4) |word| {
            for (0..elems_per_word) |elem_index| {
                const dst_index = word * elems_per_word + elem_index;
                const src_index = word * elems_per_word + (elems_per_word - 1 - elem_index);
                setVectorElement(&result, dst_index, elem_bits, vectorElement(self.vregs[rn], src_index, elem_bits));
            }
        }
        self.vregs[rd] = result;
    }

    fn execVectorCountBits(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const lanes: usize = if (q) 16 else 8;
        var result: u128 = 0;
        for (0..lanes) |index| {
            setVectorByte(&result, index, @popCount(vectorByte(self.vregs[rn], index)));
        }
        self.vregs[rd] = result;
    }

    fn execVectorAddLongAcross(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const q = ((insn >> 30) & 1) != 0;
        const unsigned = ((insn >> 29) & 1) != 0;
        if (size == 3 or (size == 2 and !q)) return error.UnsupportedInstruction;
        const elem_bits: u7 = @as(u7, 8) << size;
        const result_bits: u7 = elem_bits * 2;
        const lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
        var sum: u64 = 0;
        for (0..lanes) |index| {
            const elem = vectorElement(self.vregs[rn], index, elem_bits);
            const value = if (unsigned) elem else signExtend(elem, elem_bits);
            sum +%= value;
        }
        self.vregs[rd] = sum & maskForBits(result_bits);
    }

    fn execVectorAddElements(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const size: u3 = @intCast((insn >> 22) & 0x3);
        const elem_bits: u7 = @as(u7, 8) << size;
        const elem_mask = maskForBits(elem_bits);
        var result: u128 = 0;
        const lanes: usize = 128 / @as(usize, elem_bits);
        for (0..lanes) |index| {
            const sum = (vectorElement(self.vregs[rn], index, elem_bits) +% vectorElement(self.vregs[rm], index, elem_bits)) & elem_mask;
            setVectorElement(&result, index, elem_bits, sum);
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftLeftImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u6 = @intCast(imm - elem_bits);
        const lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
        const elem_mask = maskForBits(elem_bits);
        var result: u128 = 0;
        for (0..lanes) |index| {
            const elem = (vectorElement(self.vregs[rn], index, elem_bits) << shift) & elem_mask;
            setVectorElement(&result, index, elem_bits, elem);
        }
        self.vregs[rd] = result;
    }

    fn execVectorShiftRightInsertImmediate(self: *Cpu, insn: u32) !void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const q = ((insn >> 30) & 1) != 0;
        const immh: u4 = @intCast((insn >> 19) & 0xf);
        if (immh == 0) return error.UnsupportedInstruction;
        const immb: u3 = @intCast((insn >> 16) & 0x7);
        const elem_shift: u3 = @intCast(31 - @clz(@as(u32, immh)));
        const elem_bits: u7 = @as(u7, 8) << elem_shift;
        if (elem_bits == 64 and !q) return error.UnsupportedInstruction;
        const imm: u7 = (@as(u7, immh) << 3) | immb;
        const shift: u8 = @as(u8, elem_bits) * 2 - imm;
        const lanes: usize = (if (q) @as(usize, 128) else 64) / @as(usize, elem_bits);
        const low_mask = maskForBits(@intCast(@as(u8, elem_bits) - shift));
        var result: u128 = self.vregs[rd] & vectorActiveMask(q);
        for (0..lanes) |index| {
            const dst = vectorElement(result, index, elem_bits);
            const src = vectorElement(self.vregs[rn], index, elem_bits);
            const inserted = if (shift == elem_bits) 0 else src >> @intCast(shift);
            setVectorElement(&result, index, elem_bits, (dst & ~low_mask) | (inserted & low_mask));
        }
        self.vregs[rd] = result;
    }

    fn execVectorAddPairwise(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        var result: u128 = 0;
        for (0..8) |index| {
            const a = vectorByte(self.vregs[rn], index * 2);
            const b = vectorByte(self.vregs[rn], index * 2 + 1);
            const c = vectorByte(self.vregs[rm], index * 2);
            const d = vectorByte(self.vregs[rm], index * 2 + 1);
            setVectorByte(&result, index, a +% b);
            setVectorByte(&result, index + 8, c +% d);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareEqualZero(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        var result: u128 = 0;
        for (0..16) |index| setVectorByte(&result, index, if (vectorByte(self.vregs[rn], index) == 0) 0xff else 0);
        self.vregs[rd] = result;
    }

    fn execVectorCompareEqual(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        var result: u128 = 0;
        for (0..16) |index| {
            setVectorByte(&result, index, if (vectorByte(self.vregs[rn], index) == vectorByte(self.vregs[rm], index)) 0xff else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorCompareHigherSame(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        var result: u128 = 0;
        for (0..16) |index| {
            setVectorByte(&result, index, if (vectorByte(self.vregs[rn], index) >= vectorByte(self.vregs[rm], index)) 0xff else 0);
        }
        self.vregs[rd] = result;
    }

    fn execVectorUnsignedMaxPairwise(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        var result: u128 = 0;
        for (0..8) |index| {
            const a = @max(vectorByte(self.vregs[rn], index * 2), vectorByte(self.vregs[rn], index * 2 + 1));
            const b = @max(vectorByte(self.vregs[rm], index * 2), vectorByte(self.vregs[rm], index * 2 + 1));
            setVectorByte(&result, index, a);
            setVectorByte(&result, index + 8, b);
        }
        self.vregs[rd] = result;
    }

    fn execVectorUnsignedMinPairwise(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        var result: u128 = 0;
        for (0..8) |index| {
            const a = @min(vectorByte(self.vregs[rn], index * 2), vectorByte(self.vregs[rn], index * 2 + 1));
            const b = @min(vectorByte(self.vregs[rm], index * 2), vectorByte(self.vregs[rm], index * 2 + 1));
            setVectorByte(&result, index, a);
            setVectorByte(&result, index + 8, b);
        }
        self.vregs[rd] = result;
    }

    fn execVectorBit(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rm: u5 = @intCast((insn >> 16) & 0x1f);
        const mask = self.vregs[rm];
        self.vregs[rd] = (self.vregs[rd] & ~mask) | (self.vregs[rn] & mask);
    }

    fn execVectorBicImmediate(self: *Cpu, insn: u32) void {
        const rd: u5 = @intCast(insn & 0x1f);
        var result = self.vregs[rd];
        for (0..8) |index| {
            const shift: u7 = @intCast(index * 16);
            const lane: u16 = @truncate((result >> shift) & 0xffff);
            result &= ~(@as(u128, 0xffff) << shift);
            result |= @as(u128, lane & ~@as(u16, 0x0f00)) << shift;
        }
        self.vregs[rd] = result;
    }

    fn execVectorLoadStoreUnsigned(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const bytes = decodeVectorLoadStoreBytes(size, opc) orelse return error.UnsupportedInstruction;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const imm12 = (insn >> 10) & 0xfff;
        const scale: u6 = @intCast(std.math.log2_int(u8, bytes));
        const addr = self.readRegOrSp(rn, 64) +% (@as(u64, imm12) << scale);
        try self.vectorLoadStoreSized(mem, rt, addr, bytes, vectorLoadStoreIsLoad(size, opc));
    }

    fn execVectorLoadStoreUnscaled(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const size: u3 = @intCast((insn >> 30) & 0x3);
        const opc = (insn >> 22) & 0x3;
        const bytes = decodeVectorLoadStoreBytes(size, opc) orelse return error.UnsupportedInstruction;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const offset = signExtend((insn >> 12) & 0x1ff, 9);
        const mode = (insn >> 10) & 0x3;
        if (mode == 2) return error.UnsupportedInstruction;
        const base = self.readRegOrSp(rn, 64);
        const addr = if (mode == 1) base else base +% offset;
        try self.vectorLoadStoreSized(mem, rt, addr, bytes, vectorLoadStoreIsLoad(size, opc));
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% offset);
    }

    fn execVectorLoadStorePair(self: *Cpu, mem: *memory.MachineMemory, insn: u32) !void {
        const opc = (insn >> 30) & 0x3;
        if (opc != 1 and opc != 2) return error.UnsupportedInstruction;
        const width_bytes: u64 = if (opc == 2) 16 else 8;
        const scale: u6 = if (opc == 2) 4 else 3;
        const is_load = ((insn >> 22) & 1) != 0;
        const mode = (insn >> 23) & 0x3;
        const rt: u5 = @intCast(insn & 0x1f);
        const rn: u5 = @intCast((insn >> 5) & 0x1f);
        const rt2: u5 = @intCast((insn >> 10) & 0x1f);
        const imm = signExtend((insn >> 15) & 0x7f, 7) << scale;
        const base = self.readRegOrSp(rn, 64);
        const addr = if (mode == 1) base else base +% imm;
        if (opc == 2) {
            try self.vectorLoadStore(mem, rt, addr, is_load);
            try self.vectorLoadStore(mem, rt2, addr +% width_bytes, is_load);
        } else {
            try self.vectorLoadStore64(mem, rt, addr, is_load);
            try self.vectorLoadStore64(mem, rt2, addr +% width_bytes, is_load);
        }
        if (mode == 1 or mode == 3) self.writeRegOrSp(rn, 64, base +% imm);
    }

    fn vectorLoadStore(self: *Cpu, mem: *memory.MachineMemory, rt: u5, addr: u64, is_load: bool) !void {
        if (is_load) {
            self.vregs[rt] = try self.loadVector128(mem, addr);
        } else {
            try self.storeVector128(mem, addr, self.vregs[rt]);
        }
    }

    fn vectorLoadStore64(self: *Cpu, mem: *memory.MachineMemory, rt: u5, addr: u64, is_load: bool) !void {
        if (is_load) {
            self.vregs[rt] = try self.load(mem, u64, addr, .read);
        } else {
            try self.store(mem, u64, addr, @truncate(self.vregs[rt]));
        }
    }

    fn vectorLoadStoreSized(self: *Cpu, mem: *memory.MachineMemory, rt: u5, addr: u64, bytes: u8, is_load: bool) !void {
        switch (bytes) {
            1 => if (is_load) {
                self.vregs[rt] = try self.load(mem, u8, addr, .read);
            } else {
                try self.store(mem, u8, addr, @truncate(self.vregs[rt]));
            },
            2 => if (is_load) {
                self.vregs[rt] = try self.load(mem, u16, addr, .read);
            } else {
                try self.store(mem, u16, addr, @truncate(self.vregs[rt]));
            },
            4 => if (is_load) {
                self.vregs[rt] = try self.load(mem, u32, addr, .read);
            } else {
                try self.store(mem, u32, addr, @truncate(self.vregs[rt]));
            },
            8 => try self.vectorLoadStore64(mem, rt, addr, is_load),
            16 => try self.vectorLoadStore(mem, rt, addr, is_load),
            else => return error.UnsupportedInstruction,
        }
    }

    fn loadVector128(self: *Cpu, mem: *memory.MachineMemory, addr: u64) !u128 {
        const lo = try self.load(mem, u64, addr, .read);
        const hi = try self.load(mem, u64, addr +% 8, .read);
        return @as(u128, lo) | (@as(u128, hi) << 64);
    }

    fn storeVector128(self: *Cpu, mem: *memory.MachineMemory, addr: u64, value: u128) !void {
        try self.store(mem, u64, addr, @truncate(value));
        try self.store(mem, u64, addr +% 8, @truncate(value >> 64));
    }

    fn handlePsciCall(self: *Cpu) !void {
        const function_id: u32 = @truncate(self.regs[0]);
        switch (function_id) {
            0x8400_0000 => self.regs[0] = 0x0001_0000,
            0x8400_000a => self.regs[0] = 0,
            0x8400_0002, 0x8400_0008, 0x8400_0009 => {
                self.regs[0] = 0;
                self.power_down = true;
            },
            else => self.regs[0] = @bitCast(@as(i64, -1)),
        }
    }

    fn readSysReg(self: *Cpu, sysreg: u16) u64 {
        return switch (sysreg) {
            sys_midr_el1 => 0x410f_d034,
            sys_mpidr_el1 => 0,
            sys_id_aa64pfr0_el1 => 0x0000_0000_00ff_0011,
            sys_id_aa64pfr1_el1 => 0,
            sys_id_aa64dfr0_el1 => 0x0000_0000_0000_0006,
            sys_id_aa64isar0_el1 => 0,
            sys_id_aa64isar1_el1 => 0,
            sys_id_aa64mmfr0_el1 => 0x0000_0000_0000_0005,
            sys_id_aa64mmfr1_el1 => 0,
            sys_currentel => @as(u64, self.current_el) << 2,
            sys_spsr_el1 => self.spsr_el1,
            sys_elr_el1 => self.elr_el1,
            sys_sp_el0 => self.sp_el0,
            sys_sctlr_el1 => self.sctlr_el1,
            sys_ttbr0_el1 => self.ttbr0_el1,
            sys_ttbr1_el1 => self.ttbr1_el1,
            sys_tcr_el1 => self.tcr_el1,
            sys_esr_el1 => self.esr_el1,
            sys_far_el1 => self.far_el1,
            sys_par_el1 => self.par_el1,
            sys_mair_el1 => self.mair_el1,
            sys_vbar_el1 => self.vbar_el1,
            sys_contextidr_el1 => self.contextidr_el1,
            sys_tpidr_el1 => self.tpidr_el1,
            sys_cpacr_el1 => self.cpacr_el1,
            sys_csselr_el1 => self.csselr_el1,
            sys_ctr_el0 => 0x8444_c004,
            sys_dczid_el0 => 4,
            sys_nzcv => self.nzcv,
            sys_daif => self.daif,
            sys_icc_pmr_el1 => self.icc_pmr_el1,
            sys_fpcr => self.fpcr,
            sys_fpsr => self.fpsr,
            sys_tpidr_el0 => self.tpidr_el0,
            sys_tpidrro_el0 => self.tpidrro_el0,
            sys_cntfrq_el0 => boot.arch_timer_freq,
            sys_cntpct_el0 => self.genericTimerCounter(),
            sys_cntvct_el0 => self.genericTimerCounter(),
            sys_cntp_tval_el0 => self.cntp_tval_el0,
            sys_cntp_ctl_el0 => self.timerCtlValue(self.cntp_ctl_el0, self.cntp_cval_el0),
            sys_cntp_cval_el0 => self.cntp_cval_el0,
            sys_cntv_tval_el0 => self.cntv_tval_el0,
            sys_cntv_ctl_el0 => self.timerCtlValue(self.cntv_ctl_el0, self.cntv_cval_el0),
            sys_cntv_cval_el0 => self.cntv_cval_el0,
            else => 0,
        };
    }

    fn writeSysReg(self: *Cpu, sysreg: u16, value: u64) void {
        switch (sysreg) {
            sys_spsr_el1 => self.spsr_el1 = value,
            sys_elr_el1 => self.elr_el1 = value,
            sys_sp_el0 => self.sp_el0 = value,
            sys_sctlr_el1 => self.sctlr_el1 = value,
            sys_ttbr0_el1 => self.ttbr0_el1 = value,
            sys_ttbr1_el1 => self.ttbr1_el1 = value,
            sys_tcr_el1 => self.tcr_el1 = value,
            sys_esr_el1 => self.esr_el1 = value,
            sys_far_el1 => self.far_el1 = value,
            sys_par_el1 => self.par_el1 = value,
            sys_mair_el1 => self.mair_el1 = value,
            sys_vbar_el1 => self.vbar_el1 = value,
            sys_contextidr_el1 => self.contextidr_el1 = value,
            sys_tpidr_el1 => self.tpidr_el1 = value,
            sys_cpacr_el1 => self.cpacr_el1 = value,
            sys_csselr_el1 => self.csselr_el1 = value,
            sys_nzcv => self.nzcv = @truncate(value & (flag_n | flag_z | flag_c | flag_v)),
            sys_daif => self.daif = value & 0x3c0,
            sys_icc_pmr_el1 => self.icc_pmr_el1 = value & 0xff,
            sys_fpcr => self.fpcr = value,
            sys_fpsr => self.fpsr = value,
            sys_tpidr_el0 => self.tpidr_el0 = value,
            sys_tpidrro_el0 => self.tpidrro_el0 = value,
            sys_cntp_tval_el0 => {
                self.cntp_tval_el0 = @truncate(value);
                self.cntp_cval_el0 = self.genericTimerCounter() +% signExtend(value, 32);
            },
            sys_cntp_ctl_el0 => self.cntp_ctl_el0 = @truncate(value & 0x3),
            sys_cntp_cval_el0 => self.cntp_cval_el0 = value,
            sys_cntv_tval_el0 => {
                self.cntv_tval_el0 = @truncate(value);
                self.cntv_cval_el0 = self.genericTimerCounter() +% signExtend(value, 32);
            },
            sys_cntv_ctl_el0 => self.cntv_ctl_el0 = @truncate(value & 0x3),
            sys_cntv_cval_el0 => self.cntv_cval_el0 = value,
            else => {},
        }
    }

    fn timerCtlValue(self: *Cpu, ctl: u32, cval: u64) u64 {
        return @as(u64, ctl & 0x3) | if (self.timerDue(ctl, cval)) @as(u64, 1 << 2) else 0;
    }

    fn timerDue(self: *Cpu, ctl: u32, cval: u64) bool {
        return (ctl & 0x3) == 0x1 and self.genericTimerCounter() >= cval;
    }

    fn genericTimerCounter(self: *Cpu) u64 {
        if (!self.timer_started) return self.insn_counter;
        const elapsed_ns_signed = self.timer_last_ns - self.timer_start_ns;
        if (elapsed_ns_signed <= 0) return self.insn_counter;

        const elapsed_ns: u128 = @intCast(elapsed_ns_signed);
        const host_ticks = (elapsed_ns * boot.arch_timer_freq) / std.time.ns_per_s;
        const insn_ticks: u128 = self.insn_counter -% self.timer_start_insn;
        const elapsed_ticks = @max(host_ticks, insn_ticks);
        const capped_elapsed: u64 = @intCast(@min(elapsed_ticks, std.math.maxInt(u64)));
        return self.timer_start_insn +| capped_elapsed;
    }

    fn load(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64, access: memory.Access) !u64 {
        const paddr = self.translateAddress(mem, addr, access) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = access;
            return err;
        };
        return mem.readInt(T, paddr, access) catch |err| {
            self.debug_fault_addr = paddr;
            self.debug_fault_access = access;
            return err;
        };
    }

    fn store(self: *Cpu, mem: *memory.MachineMemory, comptime T: type, addr: u64, value: u64) !void {
        const paddr = self.translateAddress(mem, addr, .write) catch |err| {
            self.debug_fault_addr = addr;
            self.debug_fault_access = .write;
            return err;
        };
        mem.writeInt(T, paddr, @truncate(value)) catch |err| {
            self.debug_fault_addr = paddr;
            self.debug_fault_access = .write;
            return err;
        };
        self.recordWatchedStore(T, addr, paddr, value);
    }

    fn recordWatchedStore(self: *Cpu, comptime T: type, vaddr: u64, paddr: u64, value: u64) void {
        const watch_page_tables = paddr >= 0x406a_0000 and paddr < 0x4071_0000;
        const watch_user_exit_list = vaddr >= 0x49f3c8 and vaddr < 0x49f420;
        const watch_user_exit_page = paddr >= 0x4086_5000 and paddr < 0x4086_6000;
        if (!watch_page_tables and !watch_user_exit_list and !watch_user_exit_page) return;
        self.debug_watch_writes +|= 1;
        self.debug_last_watch_vaddr = vaddr;
        self.debug_last_watch_pc = self.pc -% 4;
        self.debug_last_watch_addr = paddr;
        self.debug_last_watch_value = value;
        self.debug_last_watch_size = @sizeOf(T);
    }

    fn translateAddress(self: *Cpu, mem: *memory.MachineMemory, vaddr: u64, access: memory.Access) !u64 {
        if ((self.sctlr_el1 & sctlr_m) == 0) return vaddr;
        const params = self.translationParams(vaddr, access) orelse return error.AddressSizeFault;
        if (params.epd) return error.TranslationFault;
        if (!validVaForRegion(vaddr, params.input_bits, params.addr_bits, params.select)) {
            return error.TranslationFault;
        }

        var level = translationStartLevel(params.input_bits, params.stride) orelse return error.TranslationFault;
        const grain_index_mask = maskForBits(@intCast(params.stride + 3));
        var index_mask = maskForBits(@intCast(params.input_bits - params.stride * (4 - level)));
        var table_addr = (params.ttbr & maskForBits(48)) & ~index_mask;
        const desc_addr_mask = maskForBits(48) & ~grain_index_mask;

        while (level <= 3) {
            const shift: u6 = @intCast(params.stride * (4 - level));
            const desc_addr = (table_addr | ((vaddr >> shift) & index_mask)) & ~@as(u64, 7);
            self.debug_pt_addr = desc_addr;
            self.debug_pt_level = @intCast(level);
            var desc = mem.readInt(u64, desc_addr, .read) catch |err| {
                self.debug_fault_addr = desc_addr;
                self.debug_fault_access = .read;
                return err;
            };
            self.debug_pt_desc = desc;
            if ((desc & pte_valid) == 0 or ((desc & pte_table) == 0 and level == 3)) {
                return error.TranslationFault;
            }
            const table_or_page = (desc & pte_table) != 0;
            if (table_or_page and level < 3) {
                table_addr = desc & desc_addr_mask;
                level += 1;
                index_mask = grain_index_mask;
                continue;
            }

            {
                try self.markAccessFlag(mem, desc_addr, &desc);
                try self.checkDescriptorPermissions(desc, access);
                const page_shift: u6 = @intCast(params.stride * (4 - level) + 3);
                const offset_mask = maskForBits(page_shift);
                return (desc & desc_addr_mask) | (vaddr & offset_mask);
            }
        }
        return error.TranslationFault;
    }

    fn translationParams(self: Cpu, vaddr: u64, access: memory.Access) ?TranslationParams {
        const select: u1 = @intCast((vaddr >> 55) & 1);
        var tbi = @as(u2, @intCast((self.tcr_el1 >> 37) & 0x3));
        if (access == .execute) {
            const tbid: u2 = @intCast((self.tcr_el1 >> 51) & 0x3);
            tbi &= ~tbid;
        }

        if (select == 0) {
            const tsz: u6 = @intCast(self.tcr_el1 & 0x3f);
            return .{
                .ttbr = self.ttbr0_el1,
                .input_bits = inputBitsFromTsz(tsz),
                .addr_bits = if (((tbi >> 0) & 1) != 0) 56 else 64,
                .select = 0,
                .epd = ((self.tcr_el1 >> 7) & 1) != 0,
                .stride = translationStride(((self.tcr_el1 >> 14) & 1) != 0, ((self.tcr_el1 >> 15) & 1) != 0),
            };
        }

        const tg1 = (self.tcr_el1 >> 30) & 0x3;
        const tsz: u6 = @intCast((self.tcr_el1 >> 16) & 0x3f);
        return .{
            .ttbr = self.ttbr1_el1,
            .input_bits = inputBitsFromTsz(tsz),
            .addr_bits = if (((tbi >> 1) & 1) != 0) 56 else 64,
            .select = 1,
            .epd = ((self.tcr_el1 >> 23) & 1) != 0,
            .stride = translationStride(tg1 == 3, tg1 == 1),
        };
    }

    fn markAccessFlag(self: *Cpu, mem: *memory.MachineMemory, desc_addr: u64, desc: *u64) !void {
        if ((desc.* & pte_af) != 0) return;
        desc.* |= pte_af;
        mem.writeInt(u64, desc_addr, desc.*) catch |err| {
            self.debug_fault_addr = desc_addr;
            self.debug_fault_access = .write;
            return err;
        };
    }

    fn checkDescriptorPermissions(self: *Cpu, desc: u64, access: memory.Access) !void {
        if (self.current_el == 0 and (desc & pte_ap_unprivileged) == 0) return error.PermissionFault;
        if (access == .write and (desc & pte_ap_read_only) != 0) return error.PermissionFault;
        if (access == .execute) {
            if (self.current_el == 0 and (desc & pte_uxn) != 0) return error.PermissionFault;
            if (self.current_el != 0 and (desc & pte_pxn) != 0) return error.PermissionFault;
        }
    }

    fn readReg(self: *Cpu, reg: u5, width: u8) u64 {
        if (reg == 31) return 0;
        return self.regs[reg] & maskForWidth(width);
    }

    fn readRegOrSp(self: *Cpu, reg: u5, width: u8) u64 {
        const value = if (reg == 31) self.currentSp() else self.regs[reg];
        return value & maskForWidth(width);
    }

    fn writeReg(self: *Cpu, reg: u5, width: u8, value: u64) void {
        if (reg == 31) return;
        self.regs[reg] = value & maskForWidth(width);
    }

    fn writeRegOrSp(self: *Cpu, reg: u5, width: u8, value: u64) void {
        const masked = value & maskForWidth(width);
        if (reg == 31) {
            self.setCurrentSp(masked);
        } else {
            self.regs[reg] = masked;
        }
    }

    fn currentSp(self: Cpu) u64 {
        return if (self.current_el == 0) self.sp_el0 else self.sp;
    }

    fn setCurrentSp(self: *Cpu, value: u64) void {
        if (self.current_el == 0) {
            self.sp_el0 = value;
        } else {
            self.sp = value;
        }
    }

    fn setNzFlags(self: *Cpu, result: u64, width: u8) void {
        const masked = result & maskForWidth(width);
        self.nzcv = 0;
        if ((masked & signBit(width)) != 0) self.nzcv |= flag_n;
        if (masked == 0) self.nzcv |= flag_z;
    }

    fn setAddFlags(self: *Cpu, lhs: u64, rhs: u64, result: u64, width: u8) void {
        const mask = maskForWidth(width);
        const a = lhs & mask;
        const b = rhs & mask;
        const r = result & mask;
        self.setNzFlags(r, width);
        if (@as(u128, a) + @as(u128, b) > @as(u128, mask)) self.nzcv |= flag_c;
        if (((~(a ^ b) & (a ^ r)) & signBit(width)) != 0) self.nzcv |= flag_v;
    }

    fn setSubFlags(self: *Cpu, lhs: u64, rhs: u64, result: u64, width: u8) void {
        const mask = maskForWidth(width);
        const a = lhs & mask;
        const b = rhs & mask;
        const r = result & mask;
        self.setNzFlags(r, width);
        if (a >= b) self.nzcv |= flag_c;
        if (((a ^ b) & (a ^ r) & signBit(width)) != 0) self.nzcv |= flag_v;
    }

    fn setFloatCompareFlags(self: *Cpu, lhs: anytype, rhs: @TypeOf(lhs)) void {
        if (lhs == rhs) {
            self.nzcv = flag_z | flag_c;
        } else if (lhs < rhs) {
            self.nzcv = flag_n;
        } else {
            self.nzcv = flag_c;
        }
    }

    fn addWithCarry(self: *Cpu, lhs: u64, rhs: u64, carry: u1, width: u8, set_flags: bool) u64 {
        const mask = maskForWidth(width);
        const a = lhs & mask;
        const b = rhs & mask;
        const unsigned_sum = @as(u128, a) + @as(u128, b) + carry;
        const result = @as(u64, @truncate(unsigned_sum)) & mask;
        if (set_flags) {
            const signed_sum = signedInt(a, width) + signedInt(b, width) + carry;
            self.setNzFlags(result, width);
            if (unsigned_sum > mask) self.nzcv |= flag_c;
            if (signed_sum != signedInt(result, width)) self.nzcv |= flag_v;
        }
        return result;
    }

    fn conditionHolds(self: Cpu, cond: u4) bool {
        const n = (self.nzcv & flag_n) != 0;
        const z = (self.nzcv & flag_z) != 0;
        const c = (self.nzcv & flag_c) != 0;
        const v = (self.nzcv & flag_v) != 0;
        return switch (cond) {
            0x0 => z,
            0x1 => !z,
            0x2 => c,
            0x3 => !c,
            0x4 => n,
            0x5 => !n,
            0x6 => v,
            0x7 => !v,
            0x8 => c and !z,
            0x9 => !c or z,
            0xa => n == v,
            0xb => n != v,
            0xc => !z and n == v,
            0xd => z or n != v,
            0xe => true,
            0xf => false,
        };
    }
};

fn isBarrier(insn: u32) bool {
    return (insn & 0xffff_f0ff) == 0xd503_309f or
        (insn & 0xffff_f0ff) == 0xd503_30bf or
        (insn & 0xffff_f0ff) == 0xd503_30df;
}

fn maskForWidth(width: u8) u64 {
    return if (width == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width)) - 1;
}

fn maskForBits(bits: u7) u64 {
    return if (bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}

fn signBit(width: u8) u64 {
    return @as(u64, 1) << @intCast(width - 1);
}

fn signExtend(value: u64, bits: u7) u64 {
    if (bits == 64) return value;
    const mask = maskForBits(bits);
    const sign = @as(u64, 1) << @intCast(bits - 1);
    const masked = value & mask;
    return if ((masked & sign) != 0) masked | ~mask else masked;
}

fn vectorByte(value: u128, index: usize) u8 {
    return @truncate((value >> @intCast(index * 8)) & 0xff);
}

fn setVectorByte(value: *u128, index: usize, byte: u8) void {
    const shift: u7 = @intCast(index * 8);
    value.* &= ~(@as(u128, 0xff) << shift);
    value.* |= @as(u128, byte) << shift;
}

fn vectorElement(value: u128, index: usize, elem_bits: u7) u64 {
    return @truncate((value >> @intCast(index * @as(usize, elem_bits))) & maskForBits(elem_bits));
}

fn setVectorElement(value: *u128, index: usize, elem_bits: u7, elem: u64) void {
    const shift: u7 = @intCast(index * @as(usize, elem_bits));
    const mask = @as(u128, maskForBits(elem_bits)) << shift;
    value.* = (value.* & ~mask) | ((@as(u128, elem) << shift) & mask);
}

fn vectorActiveMask(q: bool) u128 {
    return if (q) std.math.maxInt(u128) else std.math.maxInt(u64);
}

fn replicateElement(elem: u64, elem_bits: u7) u128 {
    const elem_mask = maskForBits(elem_bits);
    const masked = elem & elem_mask;
    var value: u128 = 0;
    const lanes: usize = 128 / @as(usize, elem_bits);
    for (0..lanes) |index| value |= @as(u128, masked) << @intCast(index * @as(usize, elem_bits));
    return value;
}

fn decodeVectorLoadStoreBytes(size: u3, opc: u32) ?u8 {
    if (size == 0 and (opc == 2 or opc == 3)) return 16;
    if (opc == 0 or opc == 1) return @as(u8, 1) << size;
    return null;
}

fn vectorLoadStoreIsLoad(size: u3, opc: u32) bool {
    return if (size == 0 and (opc == 2 or opc == 3)) opc == 3 else opc == 1;
}

fn float64IsNan(bits: u64) bool {
    return (bits & 0x7ff0_0000_0000_0000) == 0x7ff0_0000_0000_0000 and (bits & 0x000f_ffff_ffff_ffff) != 0;
}

fn float32IsNan(bits: u32) bool {
    return (bits & 0x7f80_0000) == 0x7f80_0000 and (bits & 0x007f_ffff) != 0;
}

fn vfpExpandImm64(imm8: u8) u64 {
    const sign = @as(u64, (imm8 >> 7) & 1) << 63;
    const b = (imm8 >> 6) & 1;
    const exp = (@as(u64, 1 - b) << 10) | (if (b != 0) @as(u64, 0xff) << 2 else 0) | @as(u64, (imm8 >> 4) & 0x3);
    const frac = @as(u64, imm8 & 0xf) << 48;
    return sign | (exp << 52) | frac;
}

fn vfpExpandImm32(imm8: u8) u32 {
    const sign = @as(u32, (imm8 >> 7) & 1) << 31;
    const b = (imm8 >> 6) & 1;
    const exp = (@as(u32, 1 - b) << 7) | (if (b != 0) @as(u32, 0x1f) << 2 else 0) | @as(u32, (imm8 >> 4) & 0x3);
    const frac = @as(u32, imm8 & 0xf) << 19;
    return sign | (exp << 23) | frac;
}

fn signedIntFromFloat(comptime Float: type, value: Float, width: u8) u64 {
    if (std.math.isNan(value)) return 0;
    if (width == 64) {
        const min_value: Float = @floatFromInt(std.math.minInt(i64));
        const max_value: Float = @floatFromInt(std.math.maxInt(i64));
        if (value <= min_value) return @bitCast(@as(i64, std.math.minInt(i64)));
        if (value >= max_value) return @bitCast(@as(i64, std.math.maxInt(i64)));
        return @bitCast(@as(i64, @intFromFloat(value)));
    }
    const min_value: Float = @floatFromInt(std.math.minInt(i32));
    const max_value: Float = @floatFromInt(std.math.maxInt(i32));
    if (value <= min_value) return @as(u32, @bitCast(@as(i32, std.math.minInt(i32))));
    if (value >= max_value) return @as(u32, @bitCast(@as(i32, std.math.maxInt(i32))));
    return @as(u32, @bitCast(@as(i32, @intFromFloat(value))));
}

fn unsignedIntFromFloat(comptime Float: type, value: Float, width: u8) u64 {
    if (std.math.isNan(value) or value <= 0) return 0;
    if (width == 64) {
        const max_value: Float = @floatFromInt(std.math.maxInt(u64));
        if (value >= max_value) return std.math.maxInt(u64);
        return @intFromFloat(value);
    }
    const max_value: Float = @floatFromInt(std.math.maxInt(u32));
    if (value >= max_value) return std.math.maxInt(u32);
    return @intFromFloat(value);
}

fn depositBits(original: u64, field: u64, pos: u6, len: u7) u64 {
    const mask = maskForBits(len) << pos;
    return (original & ~mask) | ((field << pos) & mask);
}

fn signedInt(value: u64, width: u8) i128 {
    const masked = value & maskForWidth(width);
    const positive: i128 = @intCast(masked);
    if ((masked & signBit(width)) == 0) return positive;
    return positive - (@as(i128, 1) << @intCast(width));
}

const TranslationParams = struct {
    ttbr: u64,
    input_bits: u7,
    addr_bits: u7,
    select: u1,
    epd: bool,
    stride: u7,
};

fn inputBitsFromTsz(raw_tsz: u6) u7 {
    const tsz = @max(@as(u6, 16), @min(raw_tsz, @as(u6, 39)));
    return 64 - @as(u7, tsz);
}

fn translationStride(using64k: bool, using16k: bool) u7 {
    if (using64k) return 13;
    if (using16k) return 11;
    return 9;
}

fn validVaForRegion(vaddr: u64, input_bits: u7, addr_bits: u7, select: u1) bool {
    if (input_bits >= addr_bits) return true;
    const top_width: u7 = addr_bits - input_bits;
    const top = (vaddr >> @intCast(input_bits)) & maskForBits(top_width);
    return if (select == 0) top == 0 else top == maskForBits(top_width);
}

fn translationStartLevel(input_bits: u7, stride: u7) ?u3 {
    if (input_bits < 4) return null;
    const raw = 4 - @divTrunc(@as(i16, input_bits) - 4, @as(i16, stride));
    if (raw < 0 or raw > 3) return null;
    return @intCast(raw);
}

fn shiftValue(value: u64, width: u8, shift_type: u2, amount: u6) u64 {
    const masked = value & maskForWidth(width);
    if (amount == 0) return masked;
    return switch (shift_type) {
        0 => (masked << amount) & maskForWidth(width),
        1 => masked >> amount,
        2 => @bitCast(@as(i64, @bitCast(masked << @intCast(64 - width))) >> @intCast(@as(u8, amount) + 64 - width)),
        3 => rotateRight(masked, amount, width),
    };
}

fn rotateRight(value: u64, amount: u6, width: u8) u64 {
    const mask = maskForWidth(width);
    const rot: u6 = @intCast(@as(u7, amount) % @as(u7, @intCast(width)));
    if (rot == 0) return value & mask;
    const left: u6 = @intCast(width - rot);
    return ((value >> rot) | (value << left)) & mask;
}

fn decodeLogicalImmediate(width: u8, n: u1, immr: u6, imms: u6) ?u64 {
    if (width == 32 and n != 0) return null;
    const selector = (@as(u32, n) << 6) | (~@as(u32, imms) & 0x3f);
    const len = highestSetBit7(selector) orelse return null;
    if (len == 0) return null;
    const levels = (@as(u32, 1) << @intCast(len)) - 1;
    const s = @as(u32, imms) & levels;
    const r = @as(u32, immr) & levels;
    if (s == levels) return null;
    const esize: u8 = @as(u8, 1) << @intCast(len);
    const pattern = rotateRight(maskForBits(@intCast(s + 1)), @intCast(r), esize);
    var out: u64 = 0;
    var pos: u8 = 0;
    while (pos < width) : (pos += esize) {
        out |= pattern << @intCast(pos);
    }
    return out & maskForWidth(width);
}

const BitfieldMasks = struct {
    wmask: u64,
    tmask: u64,
};

fn decodeBitfieldMasks(width: u8, n: u1, immr: u6, imms: u6) ?BitfieldMasks {
    if (width == 32 and (n != 0 or immr >= 32 or imms >= 32)) return null;
    if (width == 64 and n != 1) return null;
    const selector = (@as(u32, n) << 6) | (~@as(u32, imms) & 0x3f);
    const len = highestSetBit7(selector) orelse return null;
    const levels = (@as(u32, 1) << @intCast(len)) - 1;
    const s = @as(u32, imms) & levels;
    const r = @as(u32, immr) & levels;
    const diff = (s -% r) & levels;
    const esize: u8 = @as(u8, 1) << @intCast(len);
    const wmask = replicatePattern(rotateRight(maskForBits(@intCast(s + 1)), @intCast(r), esize), esize, width);
    const tmask = replicatePattern(maskForBits(@intCast(diff + 1)), esize, width);
    return .{
        .wmask = wmask,
        .tmask = tmask,
    };
}

fn replicatePattern(pattern: u64, esize: u8, width: u8) u64 {
    const masked = pattern & maskForBits(@intCast(esize));
    var out: u64 = 0;
    var pos: u8 = 0;
    while (pos < width) : (pos += esize) {
        out |= masked << @intCast(pos);
    }
    return out & maskForWidth(width);
}

fn extendRegister(value: u64, option: u3, width: u8) ?u64 {
    return switch (option) {
        0 => value & 0xff,
        1 => value & 0xffff,
        2 => value & 0xffff_ffff,
        3 => value & maskForWidth(width),
        4 => signExtend(value, 8),
        5 => signExtend(value, 16),
        6 => signExtend(value, 32),
        7 => signExtend(value, @intCast(width)),
    };
}

fn extendRegOffset(value: u64, option: u3, shift: u3) ?u64 {
    if (option != 2 and option != 3 and option != 6 and option != 7) return null;
    const extended = extendRegister(value, option, 64).?;
    return extended << @intCast(shift);
}

fn highestSetBit7(value: u32) ?u4 {
    var i: u4 = 7;
    while (i > 0) {
        i -= 1;
        if (((value >> i) & 1) != 0) return i;
    }
    return null;
}

fn signedDiv(dividend: u64, divisor: u64, width: u8) u64 {
    if (width == 32) {
        const a: i32 = @bitCast(@as(u32, @truncate(dividend)));
        const b: i32 = @bitCast(@as(u32, @truncate(divisor)));
        if (a == std.math.minInt(i32) and b == -1) return @as(u32, @bitCast(a));
        return @as(u32, @bitCast(@divTrunc(a, b)));
    }
    const a: i64 = @bitCast(dividend);
    const b: i64 = @bitCast(divisor);
    if (a == std.math.minInt(i64) and b == -1) return @bitCast(a);
    return @bitCast(@divTrunc(a, b));
}

fn reverseBits(value: u64, width: u8) u64 {
    return @bitReverse(value) >> @intCast(64 - width);
}

fn reverseBytes(value: u64, width: u8) u64 {
    const reversed = @byteSwap(value);
    return if (width == 64) reversed else (reversed >> 32) & maskForWidth(width);
}

fn reverseBytes16(value: u64, width: u8) u64 {
    var out: u64 = 0;
    var pos: u8 = 0;
    while (pos < width) : (pos += 16) {
        const half = (value >> @intCast(pos)) & 0xffff;
        out |= (((half & 0xff) << 8) | (half >> 8)) << @intCast(pos);
    }
    return out & maskForWidth(width);
}

fn reverseBytes32(value: u64) u64 {
    const lo = @as(u64, @byteSwap(@as(u32, @truncate(value))));
    const hi = @as(u64, @byteSwap(@as(u32, @truncate(value >> 32))));
    return (hi << 32) | lo;
}

fn countLeadingSignBits(value: u64, width: u8) u64 {
    const shifted = (value & maskForWidth(width)) << @intCast(64 - width);
    const signed: i64 = @bitCast(shifted);
    const normalized: u64 = @bitCast(if (signed < 0) ~shifted else shifted);
    return @as(u64, @clz(normalized)) - 1;
}

fn writeInsn(ram: []u8, addr: u64, insn: u32) void {
    const offset: usize = @intCast(addr - boot.ram_base_addr);
    std.mem.writeInt(u32, ram[offset..][0..4], insn, .little);
}

fn testMemory() !struct { low: []u8, ram: []u8, mem: memory.MachineMemory } {
    const allocator = std.testing.allocator;
    const low = try allocator.alloc(u8, @intCast(boot.low_ram_size));
    errdefer allocator.free(low);
    const ram = try allocator.alloc(u8, 16 * 1024);
    errdefer allocator.free(ram);
    @memset(low, 0);
    @memset(ram, 0);
    return .{
        .low = low,
        .ram = ram,
        .mem = .{ .low_ram = low, .ram = ram },
    };
}

test "aarch64 move add sub and flags" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd282_4680);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf2b5_79a0);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9100_1401);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xf100_1422);
    try cpu.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(@as(u64, 0xabcd_1234), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0xabcd_1239), cpu.regs[1]);
    try std.testing.expectEqual(@as(u64, 0xabcd_1234), cpu.regs[2]);
    try std.testing.expect((cpu.nzcv & flag_z) == 0);
    try std.testing.expect((cpu.nzcv & flag_c) != 0);
}

test "aarch64 branches and compare branch" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1400_0002);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd280_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd280_0040);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xb400_0040);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xd280_0061);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xd280_0081);
    try cpu.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(@as(u64, 2), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 3), cpu.regs[1]);
}

test "aarch64 load store register and pair" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[2] = 0x1122_3344_5566_7788;
    cpu.regs[5] = boot.ram_base_addr + 128;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xf900_04a2);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf940_04a6);
    cpu.regs[0] = 0xaa;
    cpu.regs[1] = 0xbb;
    cpu.sp = boot.ram_base_addr + 256;
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xa9bf_07e0);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xa8c1_0fe4);
    try cpu.runFor(&fixture.mem, 4);
    try std.testing.expectEqual(cpu.regs[2], cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0xaa), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0xbb), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, boot.ram_base_addr + 256), cpu.sp);
}

test "aarch64 load store indexed and register offset" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x400;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    cpu.regs[2] = 24;
    try fixture.mem.writeInt(u64, data + 24, 0x1111_2222_3333_4444);
    cpu.regs[4] = data;
    cpu.regs[5] = 4;
    try fixture.mem.writeInt(u64, data + 32, 0x5555_6666_7777_8888);
    cpu.regs[11] = data;
    cpu.regs[12] = 3;
    try fixture.mem.writeInt(u32, data + 12, 0xaabb_ccdd);
    cpu.regs[14] = data + 64;
    cpu.regs[15] = @as(u32, @bitCast(@as(i32, -2)));
    try fixture.mem.writeInt(u64, data + 48, 0x9999_aaaa_bbbb_cccc);
    cpu.regs[6] = 0x1234_5678_9abc_def0;
    cpu.regs[7] = data + 80;
    cpu.regs[9] = data + 88;
    try fixture.mem.writeInt(u64, data + 104, 0x0102_0304_0506_0708);
    cpu.regs[16] = 0xfeed_beef;
    cpu.regs[17] = data + 120;
    cpu.regs[19] = data + 124;
    try fixture.mem.writeInt(u8, data + 124, 0x7e);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xf862_6820);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf865_7883);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xb86c_596a);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xf86f_d9cd);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xf800_84e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xf841_0d28);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0xb81f_ce30);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0x3840_1672);

    try cpu.runFor(&fixture.mem, 8);
    try std.testing.expectEqual(@as(u64, 0x1111_2222_3333_4444), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0xaabb_ccdd), cpu.regs[10]);
    try std.testing.expectEqual(@as(u64, 0x9999_aaaa_bbbb_cccc), cpu.regs[13]);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), try fixture.mem.readInt(u64, data + 80, .read));
    try std.testing.expectEqual(@as(u64, data + 88), cpu.regs[7]);
    try std.testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), cpu.regs[8]);
    try std.testing.expectEqual(@as(u64, data + 104), cpu.regs[9]);
    try std.testing.expectEqual(@as(u32, 0xfeed_beef), try fixture.mem.readInt(u32, data + 116, .read));
    try std.testing.expectEqual(@as(u64, data + 116), cpu.regs[17]);
    try std.testing.expectEqual(@as(u64, 0x7e), cpu.regs[18]);
    try std.testing.expectEqual(@as(u64, data + 125), cpu.regs[19]);
}

test "aarch64 load store unprivileged immediate" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x500;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    cpu.regs[1] = data + 32;
    cpu.regs[2] = data + 64;
    try fixture.mem.writeInt(u64, data, 0xffff_ffff_ffff_ffff);
    try fixture.mem.writeInt(u64, data + 32, 0x1122_3344_5566_7788);
    try fixture.mem.writeInt(u64, data + 56, 0x9999_aaaa_bbbb_cccc);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xf800_081f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xf840_0823);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xb840_0824);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x7840_0825);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x3840_0826);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xf81f_885f);
    try cpu.runFor(&fixture.mem, 6);

    try std.testing.expectEqual(@as(u64, 0), try fixture.mem.readInt(u64, data, .read));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0x5566_7788), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0x7788), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 0x88), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0), try fixture.mem.readInt(u64, data + 56, .read));
}

test "aarch64 minimal vector memset operations" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x600;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    cpu.regs[1] = 0xab;
    cpu.regs[4] = data + 0x20;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4e01_0c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4e08_3c01);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x3d80_0000);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x3c9f_0080);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xad01_0000);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(@as(u64, 0xabab_abab_abab_abab), cpu.regs[1]);
    for (0..64) |index| {
        try std.testing.expectEqual(@as(u8, 0xab), fixture.ram[0x600 + index]);
    }
}

test "aarch64 vector move immediate zero" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = std.math.maxInt(u128);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4f00_0400);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0), cpu.vregs[0]);
}

test "aarch64 fmov between general and scalar fp registers" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 0xffff_ffff_89ab_cdef;
    cpu.vregs[2] = 0x1122_3344_5566_7788;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x1e27_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e26_0043);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e27_03e4);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e67_5005);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u128, 0x89ab_cdef), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u64, 0x5566_7788), cpu.regs[3]);
    try std.testing.expectEqual(@as(u128, 0), cpu.vregs[4]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 26.0))), @as(u64, @truncate(cpu.vregs[5])));
}

test "aarch64 fmov scalar immediate double small value" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e6d_1001);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 0.75))), @as(u64, @truncate(cpu.vregs[1])));
}

test "aarch64 scalar fp load abs compare and store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x740;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = data;
    try fixture.mem.writeInt(u64, data, 0xbff8_0000_0000_0000);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xfd40_0000);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e60_c001);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e61_2020);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1e60_2008);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xfd00_0001);
    try cpu.runFor(&fixture.mem, 5);

    try std.testing.expectEqual(data, cpu.regs[0]);
    try std.testing.expectEqual(@as(u128, 0xbff8_0000_0000_0000), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 0x3ff8_0000_0000_0000), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u32, flag_n), cpu.nzcv);
    try std.testing.expectEqual(@as(u64, 0x3ff8_0000_0000_0000), try fixture.mem.readInt(u64, data, .read));
}

test "aarch64 signed integer convert to scalar fp" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[3] = @bitCast(@as(i64, -42));
    cpu.regs[6] = 24;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x9e62_0060);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9e63_00c1);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, -42.0))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 24.0))), @as(u64, @truncate(cpu.vregs[1])));
}

test "aarch64 scalar fp convert to signed integer" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, -42.75)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e78_0001);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 0xffff_ffd6), cpu.regs[1]);
}

test "aarch64 scalar fp convert to unsigned integer" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 123.75)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x9e79_0000);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 123), cpu.regs[0]);
}

test "aarch64 scalar fp add" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = @as(u64, @bitCast(@as(f64, 1.25)));
    cpu.vregs[1] = @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[2] = @as(u64, @bitCast(@as(f64, 2.5)));
    cpu.vregs[3] = @as(u64, @bitCast(@as(f64, 8.0)));

    writeInsn(fixture.ram, boot.ram_base_addr, 0x1e62_2800);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x1e62_3862);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x1e62_0821);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x1f42_0023);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 3.75))), @as(u64, @truncate(cpu.vregs[0])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 5.5))), @as(u64, @truncate(cpu.vregs[2])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 13.75))), @as(u64, @truncate(cpu.vregs[1])));
    try std.testing.expectEqual(@as(u64, @bitCast(@as(f64, 79.375))), @as(u64, @truncate(cpu.vregs[3])));
}

test "aarch64 vector ld1 and pre-index q load" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x700;
    const first_lo: u64 = 0x0706_0504_0302_0100;
    const first_hi: u64 = 0x0f0e_0d0c_0b0a_0908;
    const second_lo: u64 = 0x1716_1514_1312_1110;
    const second_hi: u64 = 0x1f1e_1d1c_1b1a_1918;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[2] = data + 0x10;
    try fixture.mem.writeInt(u64, data + 0x10, first_lo);
    try fixture.mem.writeInt(u64, data + 0x18, first_hi);
    try fixture.mem.writeInt(u64, data + 0x20, second_lo);
    try fixture.mem.writeInt(u64, data + 0x28, second_hi);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x4c40_7041);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x3cc1_0c42);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u128, first_lo) | (@as(u128, first_hi) << 64), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, second_lo) | (@as(u128, second_hi) << 64), cpu.vregs[2]);
    try std.testing.expectEqual(data + 0x20, cpu.regs[2]);
}

test "aarch64 vector ld1 two registers post-index" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x780;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[3] = data;
    try fixture.mem.writeInt(u64, data + 0x00, 0x0706_0504_0302_0100);
    try fixture.mem.writeInt(u64, data + 0x08, 0x0f0e_0d0c_0b0a_0908);
    try fixture.mem.writeInt(u64, data + 0x10, 0x1716_1514_1312_1110);
    try fixture.mem.writeInt(u64, data + 0x18, 0x1f1e_1d1c_1b1a_1918);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4cdf_a061);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0f0e_0d0c_0b0a_0908) << 64 | 0x0706_0504_0302_0100, cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 0x1f1e_1d1c_1b1a_1918) << 64 | 0x1716_1514_1312_1110, cpu.vregs[2]);
    try std.testing.expectEqual(data + 32, cpu.regs[3]);
}

test "aarch64 vector ld1 two registers four s arrangement" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x7a0;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[11] = data;
    try fixture.mem.writeInt(u64, data + 0x00, 0x0706_0504_0302_0100);
    try fixture.mem.writeInt(u64, data + 0x08, 0x0f0e_0d0c_0b0a_0908);
    try fixture.mem.writeInt(u64, data + 0x10, 0x1716_1514_1312_1110);
    try fixture.mem.writeInt(u64, data + 0x18, 0x1f1e_1d1c_1b1a_1918);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4c40_a97e);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0f0e_0d0c_0b0a_0908) << 64 | 0x0706_0504_0302_0100, cpu.vregs[30]);
    try std.testing.expectEqual(@as(u128, 0x1f1e_1d1c_1b1a_1918) << 64 | 0x1716_1514_1312_1110, cpu.vregs[31]);
}

test "aarch64 vector st1 four registers post-index" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x8c0;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    cpu.vregs[0] = 0x0f0e_0d0c_0b0a_0908_0706_0504_0302_0100;
    cpu.vregs[1] = 0x1f1e_1d1c_1b1a_1918_1716_1514_1312_1110;
    cpu.vregs[2] = 0x2f2e_2d2c_2b2a_2928_2726_2524_2322_2120;
    cpu.vregs[3] = 0x3f3e_3d3c_3b3a_3938_3736_3534_3332_3130;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4c9f_2020);
    try cpu.runFor(&fixture.mem, 1);

    for (0..64) |index| {
        try std.testing.expectEqual(@as(u8, @intCast(index)), fixture.ram[0x8c0 + index]);
    }
    try std.testing.expectEqual(data + 64, cpu.regs[1]);
}

test "aarch64 vector ld4r four replicated words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x7c0;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[10] = data;
    try fixture.mem.writeInt(u32, data + 0, 0x1111_1111);
    try fixture.mem.writeInt(u32, data + 4, 0x2222_2222);
    try fixture.mem.writeInt(u32, data + 8, 0x3333_3333);
    try fixture.mem.writeInt(u32, data + 12, 0x4444_4444);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4d60_e940);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x1111_1111_1111_1111_1111_1111_1111_1111), cpu.vregs[0]);
    try std.testing.expectEqual(@as(u128, 0x2222_2222_2222_2222_2222_2222_2222_2222), cpu.vregs[1]);
    try std.testing.expectEqual(@as(u128, 0x3333_3333_3333_3333_3333_3333_3333_3333), cpu.vregs[2]);
    try std.testing.expectEqual(@as(u128, 0x4444_4444_4444_4444_4444_4444_4444_4444), cpu.vregs[3]);

    cpu.regs[0] = data;
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x4dff_e804);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u128, 0x1111_1111_1111_1111_1111_1111_1111_1111), cpu.vregs[4]);
    try std.testing.expectEqual(@as(u128, 0x4444_4444_4444_4444_4444_4444_4444_4444), cpu.vregs[7]);
    try std.testing.expectEqual(data + 16, cpu.regs[0]);
}

test "aarch64 vector ld1r replicated word from sp" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x800;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.sp = data;
    try fixture.mem.writeInt(u32, data, 0xaabb_ccdd);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4d40_cbec);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0xaabb_ccdd_aabb_ccdd_aabb_ccdd_aabb_ccdd), cpu.vregs[12]);
}

test "aarch64 vector unsigned min pairwise" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[1] = 0x70_01_80_02_90_03_a0_04_b0_05_c0_06_d0_07_e0_08;
    cpu.vregs[2] = 0x08_e0_07_d0_06_c0_05_b0_04_a0_03_90_02_80_01_70;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6e22_ac20);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x08_07_06_05_04_03_02_01_01_02_03_04_05_06_07_08), cpu.vregs[0]);
}

test "aarch64 vector add elements" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[12] = 0x0000_0004_0000_0003_0000_0002_0000_0001;
    cpu.vregs[30] = 0x0000_0040_0000_0030_0000_0020_0000_0010;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4ebe_858c);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0000_0044_0000_0033_0000_0022_0000_0011), cpu.vregs[12]);
}

test "aarch64 vector eor" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[13] = std.math.maxInt(u128);

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6e2d_1dad);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0), cpu.vregs[13]);
}

test "aarch64 vector rev32 halfwords" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[12] = 0x0008_0007_0006_0005_0004_0003_0002_0001;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6e60_098c);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0007_0008_0005_0006_0003_0004_0001_0002), cpu.vregs[12]);
}

test "aarch64 vector count bits bytes" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0xffff_ffff_ffff_ffff_80_7f_55_33_0f_03_01_00;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x0e20_5800);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x01_07_04_04_04_02_01_00), cpu.vregs[0]);
}

test "aarch64 vector unsigned add long across bytes" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[0] = 0xffff_ffff_ffff_ffff_01_07_04_04_04_02_01_00;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x2e30_3800);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x17), cpu.vregs[0]);
}

test "aarch64 vector shift left immediate words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[30] = 0x0000_0004_8000_0003_0000_0002_0000_0001;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4f2c_57c4);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0x0000_4000_0000_3000_0000_2000_0000_1000), cpu.vregs[4]);
}

test "aarch64 vector shift right insert immediate words" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.vregs[4] = 0xaaaa_aaaa_bbbb_bbbb_cccc_cccc_dddd_dddd;
    cpu.vregs[30] = 0x1234_5678_89ab_cdef_0bad_f00d_fedc_ba98;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x6f2c_47c4);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u128, 0xaaaa_a123_bbbb_b89a_cccc_c0ba_dddd_dfed), cpu.vregs[4]);
}

test "aarch64 vector table lookup single register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    var table: u128 = 0;
    var indices: u128 = 0;
    for (0..16) |index| {
        setVectorByte(&table, index, @intCast(0xa0 + index));
        setVectorByte(&indices, index, @intCast(if (index < 8) 15 - index else 16 + index));
    }
    cpu.vregs[12] = table;
    cpu.vregs[31] = indices;

    writeInsn(fixture.ram, boot.ram_base_addr, 0x4e1f_018c);
    try cpu.runFor(&fixture.mem, 1);

    var expected: u128 = 0;
    for (0..16) |index| {
        const value: u8 = if (index < 8) @intCast(0xa0 + 15 - index) else 0;
        setVectorByte(&expected, index, value);
    }
    try std.testing.expectEqual(expected, cpu.vregs[12]);
}

test "aarch64 bitfield and extract aliases" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 0xb0;
    cpu.regs[3] = 0x0123_4567_89ab_cdef;
    cpu.regs[5] = 0xfedc_ba98_7654_3210;
    cpu.regs[7] = 0xffff_ffff_ffff_fe00;
    cpu.regs[21] = 0x8000;
    cpu.regs[22] = 0xffff_0000_0000_ff00;
    cpu.regs[23] = 0x0ab0;
    cpu.regs[25] = 0x0123_4567_89ab_cdef;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd343_1c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd37c_ec62);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd348_fca4);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9349_fce6);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x9348_3eb4);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xb344_2ef6);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0x93d9_3738);
    try cpu.runFor(&fixture.mem, 7);
    try std.testing.expectEqual(@as(u64, 0x16), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc_def0), cpu.regs[2]);
    try std.testing.expectEqual(@as(u64, 0x00fe_dcba_9876_5432), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffff), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ff80), cpu.regs[20]);
    try std.testing.expectEqual(@as(u64, 0xffff_0000_0000_ffab), cpu.regs[22]);
    try std.testing.expectEqual(rotateRight(0x0123_4567_89ab_cdef, 13, 64), cpu.regs[24]);
}

test "aarch64 bfm preserves destination outside inserted mask" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[5] = 5;
    cpu.regs[9] = 25;
    cpu.regs[16] = 0x0050_0070_b559_3519;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xb340_1530);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xb360_08b0);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, 0x0050_0075_b559_3519), cpu.regs[16]);
}

test "aarch64 data processing one source clz" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[9] = 0x7f_ffff_ffff;

    writeInsn(fixture.ram, boot.ram_base_addr, 0xdac0_1129);
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(@as(u64, 25), cpu.regs[9]);
}

test "aarch64 conditional select variants" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 11;
    cpu.regs[2] = 22;
    cpu.regs[4] = 33;
    cpu.regs[5] = 40;
    cpu.regs[7] = 55;
    cpu.regs[8] = 0x00ff_00ff_00ff_00ff;
    cpu.regs[10] = 66;
    cpu.regs[11] = 77;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9a82_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9a85_1483);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xda88_a0e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xda8b_b549);

    cpu.nzcv = flag_z | flag_n;
    try cpu.step(&fixture.mem);
    cpu.nzcv = flag_z;
    try cpu.step(&fixture.mem);
    cpu.nzcv = flag_n;
    try cpu.step(&fixture.mem);
    cpu.nzcv = 0;
    try cpu.step(&fixture.mem);

    try std.testing.expectEqual(@as(u64, 11), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 41), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 0xff00_ff00_ff00_ff00), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ffb3), cpu.regs[9]);
}

test "aarch64 add sub extended register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 100;
    cpu.regs[2] = 3;
    cpu.sp = 1000;
    cpu.regs[4] = 24;
    cpu.regs[6] = 100;
    cpu.regs[7] = @as(u32, @bitCast(@as(i32, -5)));
    cpu.regs[11] = std.math.maxInt(u64);
    cpu.regs[12] = 1;
    cpu.regs[13] = 10;
    cpu.regs[14] = 20;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x8b22_4c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x8b24_63e3);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xcb27_c8c5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xab2c_616a);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xeb2e_c1bf);
    try cpu.runFor(&fixture.mem, 5);
    try std.testing.expectEqual(@as(u64, 124), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 1024), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 120), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[10]);
    try std.testing.expect((cpu.nzcv & flag_n) != 0);
    try std.testing.expect((cpu.nzcv & flag_z) == 0);
    try std.testing.expect((cpu.nzcv & flag_c) == 0);
}

test "aarch64 variable shift register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[16] = 3;
    cpu.regs[17] = 4;
    cpu.regs[19] = 0x1000;
    cpu.regs[20] = 8;
    cpu.regs[22] = 0xffff_ffff_ffff_f000;
    cpu.regs[23] = 8;
    cpu.regs[25] = 0x0123_4567_89ab_cdef;
    cpu.regs[26] = 8;
    cpu.regs[1] = 3;
    cpu.regs[2] = 4;
    cpu.regs[4] = 0xffff_f000;
    cpu.regs[5] = 8;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9ad1_220f);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9ad4_2672);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9ad7_2ad5);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9ada_2f38);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x1ac2_2020);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0x1ac5_2883);
    try cpu.runFor(&fixture.mem, 6);
    try std.testing.expectEqual(@as(u64, 48), cpu.regs[15]);
    try std.testing.expectEqual(@as(u64, 0x10), cpu.regs[18]);
    try std.testing.expectEqual(@as(u64, 0xffff_ffff_ffff_fff0), cpu.regs[21]);
    try std.testing.expectEqual(rotateRight(0x0123_4567_89ab_cdef, 8, 64), cpu.regs[24]);
    try std.testing.expectEqual(@as(u64, 48), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0xffff_fff0), cpu.regs[3]);
}

test "aarch64 divide register" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 52;
    cpu.regs[1] = @as(u64, @bitCast(@as(i64, -45)));
    cpu.regs[24] = 8;
    cpu.regs[25] = 4;

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9ad8_0800);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9ad9_0c21);
    try cpu.runFor(&fixture.mem, 2);

    try std.testing.expectEqual(@as(u64, 6), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -11))), cpu.regs[1]);
}

test "aarch64 add sub with carry" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.nzcv = flag_c;
    cpu.regs[1] = 10;
    cpu.regs[2] = 20;
    cpu.regs[4] = std.math.maxInt(u64);
    cpu.regs[5] = 0;
    cpu.regs[7] = 50;
    cpu.regs[8] = 8;
    cpu.regs[10] = 0;
    cpu.regs[11] = 1;
    cpu.regs[13] = 1;
    cpu.regs[14] = 2;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9a02_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xba05_0083);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xda08_00e6);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xfa0b_0149);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0x1a0e_01ac);
    try cpu.runFor(&fixture.mem, 5);
    try std.testing.expectEqual(@as(u64, 31), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[3]);
    try std.testing.expectEqual(@as(u64, 42), cpu.regs[6]);
    try std.testing.expectEqual(std.math.maxInt(u64), cpu.regs[9]);
    try std.testing.expectEqual(@as(u64, 3), cpu.regs[12]);
    try std.testing.expect((cpu.nzcv & flag_n) != 0);
    try std.testing.expect((cpu.nzcv & flag_c) == 0);
}

test "aarch64 multiply aliases" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 7;
    cpu.regs[4] = 6;
    cpu.regs[7] = 5;
    cpu.regs[8] = 3;
    cpu.regs[9] = 40;
    cpu.regs[11] = 4;
    cpu.regs[23] = @as(u32, @bitCast(@as(i32, -2)));

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0x9b04_7c25);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0x9b08_1ce6);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x9b0b_252a);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x9b24_06e4);
    try cpu.runFor(&fixture.mem, 4);

    try std.testing.expectEqual(@as(u64, 42), cpu.regs[5]);
    try std.testing.expectEqual(@as(u64, 20), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 200), cpu.regs[10]);
    try std.testing.expectEqual(@as(u64, @bitCast(@as(i64, -5))), cpu.regs[4]);
}

test "aarch64 conditional compare register and immediate" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = 5;
    cpu.regs[2] = 5;
    cpu.regs[4] = 1;
    cpu.regs[5] = 2;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xfa42_0020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xba45_1864);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0x7a45_b088);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0x3a47_a8c2);

    cpu.nzcv = flag_z;
    try cpu.step(&fixture.mem);
    try std.testing.expect((cpu.nzcv & flag_z) != 0);
    try std.testing.expect((cpu.nzcv & flag_c) != 0);

    cpu.nzcv = flag_z;
    try cpu.step(&fixture.mem);
    try std.testing.expectEqual(@as(u32, flag_z), cpu.nzcv);

    cpu.nzcv = flag_n;
    try cpu.step(&fixture.mem);
    try std.testing.expect((cpu.nzcv & flag_n) != 0);
    try std.testing.expect((cpu.nzcv & flag_c) == 0);

    cpu.nzcv = flag_n;
    try cpu.step(&fixture.mem);
    try std.testing.expectEqual(@as(u32, flag_c), cpu.nzcv);
}

test "aarch64 exclusive acquire release load store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x500;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[1] = data;
    try fixture.mem.writeInt(u64, data, 0x1111_2222_3333_4444);
    cpu.regs[5] = data + 16;
    try fixture.mem.writeInt(u64, data + 16, 0x5555_6666_7777_8888);
    cpu.regs[7] = 0x9999_aaaa_bbbb_cccc;
    cpu.regs[8] = data + 32;
    cpu.regs[13] = 0xdddd_eeee_ffff_0001;
    cpu.regs[14] = data + 40;
    cpu.regs[17] = data + 48;
    try fixture.mem.writeInt(u64, data + 48, 0x1234);
    try fixture.mem.writeInt(u64, data + 56, 0x5678);
    cpu.regs[22] = 0xabcd;
    cpu.regs[23] = 0xef01;
    cpu.regs[24] = data + 64;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xc85f_7c20);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xc85f_fca4);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xc806_7d07);
    writeInsn(fixture.ram, boot.ram_base_addr + 12, 0xc80c_fdcd);
    writeInsn(fixture.ram, boot.ram_base_addr + 16, 0xc87f_422f);
    writeInsn(fixture.ram, boot.ram_base_addr + 20, 0xc835_5f16);
    writeInsn(fixture.ram, boot.ram_base_addr + 24, 0xc8df_fc20);
    writeInsn(fixture.ram, boot.ram_base_addr + 28, 0xc89f_fca4);
    try cpu.runFor(&fixture.mem, 8);
    try std.testing.expectEqual(@as(u64, 0x1111_2222_3333_4444), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), cpu.regs[4]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[6]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[12]);
    try std.testing.expectEqual(@as(u64, 0), cpu.regs[21]);
    try std.testing.expectEqual(@as(u64, 0x9999_aaaa_bbbb_cccc), try fixture.mem.readInt(u64, data + 32, .read));
    try std.testing.expectEqual(@as(u64, 0xdddd_eeee_ffff_0001), try fixture.mem.readInt(u64, data + 40, .read));
    try std.testing.expectEqual(@as(u64, 0x1234), cpu.regs[15]);
    try std.testing.expectEqual(@as(u64, 0x5678), cpu.regs[16]);
    try std.testing.expectEqual(@as(u64, 0xabcd), try fixture.mem.readInt(u64, data + 64, .read));
    try std.testing.expectEqual(@as(u64, 0xef01), try fixture.mem.readInt(u64, data + 72, .read));
    try std.testing.expectEqual(@as(u64, 0x5555_6666_7777_8888), try fixture.mem.readInt(u64, data + 16, .read));
}

test "aarch64 lse atomic swap and add" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const data = boot.ram_base_addr + 0x700;
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 0x1234_5678;
    cpu.regs[1] = data;
    try fixture.mem.writeInt(u64, data, 0xdead_beef);

    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xb860_8020);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd280_00a0);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xf8a0_0020);
    try cpu.runFor(&fixture.mem, 3);

    try std.testing.expectEqual(@as(u64, 0x1234_5678), cpu.regs[0]);
    try std.testing.expectEqual(@as(u64, 0x1234_567d), try fixture.mem.readInt(u64, data, .read));
}

test "aarch64 logical immediate and psci hvc" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 0x8400_0000;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd400_0002);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 0x0001_0000), cpu.regs[0]);
}

test "aarch64 system daif immediate and dc zva" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.daif = 0;
    cpu.regs[0] = boot.ram_base_addr + 0x123;
    for (0..64) |index| fixture.ram[0x100 + index] = 0xaa;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd503_43df);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd503_43ff);
    writeInsn(fixture.ram, boot.ram_base_addr + 8, 0xd50b_7420);
    try cpu.runFor(&fixture.mem, 3);
    try std.testing.expectEqual(@as(u64, 0), cpu.daif & 0xc0);
    try std.testing.expectEqualSlices(u8, &([_]u8{0} ** 64), fixture.ram[0x100..0x140]);
}

test "aarch64 icc pmr sysreg and timer irq entry" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var bus = try devices.DeviceBus.init(std.testing.allocator, &.{}, &.{});
    defer bus.deinit(std.testing.allocator);
    fixture.mem.devices = &bus;

    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = 0xe0;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd518_4600);
    writeInsn(fixture.ram, boot.ram_base_addr + 4, 0xd538_4602);
    try cpu.runFor(&fixture.mem, 2);
    try std.testing.expectEqual(@as(u64, 0xe0), cpu.icc_pmr_el1);
    try std.testing.expectEqual(@as(u64, 0xe0), cpu.regs[2]);

    cpu.pc = boot.ram_base_addr + 0x100;
    cpu.vbar_el1 = boot.ram_base_addr + 0x1000;
    cpu.daif = 0x80;
    cpu.cntv_ctl_el0 = 1;
    cpu.cntv_cval_el0 = 0;
    bus.gic.dist_ctlr = 1;
    bus.gic.cpu_ctlr = 1;
    bus.gic.enabled[0] = @as(u32, 1) << @intCast(gic_intid_virt_timer);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0x1000 + 0x280, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr + 0x100, cpu.elr_el1);
    try std.testing.expectEqual(@as(u64, 0x3c0), cpu.daif);
}

test "aarch64 address translate instruction updates par_el1" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xd508_7800);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x204, 0xd538_7401);

    var cpu = Cpu.init(0x200, 0);
    cpu.regs[0] = 0x234;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 2);
    try std.testing.expectEqual(@as(u64, (1 << 11) | boot.ram_base_addr), cpu.regs[1]);
}

test "aarch64 eret returns to elr_el1" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.elr_el1 = boot.ram_base_addr + 0x100;
    cpu.spsr_el1 = 0;
    writeInsn(fixture.ram, boot.ram_base_addr + 0, 0xd69f_03e0);
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, boot.ram_base_addr + 0x100), cpu.pc);
    try std.testing.expectEqual(@as(u2, 0), cpu.current_el);
}

test "aarch64 svc from el0 vectors to lower-el sync slot" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    writeInsn(fixture.ram, boot.ram_base_addr, 0xd400_0001);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr + 4, cpu.elr_el1);
    try std.testing.expectEqual(@as(u64, esr_ec_svc64 << 26), cpu.esr_el1);
    try std.testing.expectEqual(@as(u64, 0), cpu.spsr_el1 & 0xf);
    try std.testing.expectEqual(@as(u2, 1), cpu.current_el);
}

test "aarch64 synchronous data abort vectors to vbar" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    var cpu = Cpu.init(boot.ram_base_addr, 0);
    cpu.regs[0] = boot.ram_base_addr - 8;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    writeInsn(fixture.ram, boot.ram_base_addr, 0xf940_0001);

    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(boot.ram_base_addr + 0xa00, cpu.pc);
    try std.testing.expectEqual(boot.ram_base_addr, cpu.elr_el1);
    try std.testing.expectEqual(boot.ram_base_addr - 8, cpu.far_el1);
    try std.testing.expectEqual(@as(u64, esr_ec_dabort_current_el << 26 | 0x10), cpu.esr_el1);
}

test "aarch64 el0 write to readonly user page faults" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const desc = boot.ram_base_addr | pte_valid | pte_af | pte_ap_unprivileged | pte_ap_read_only;
    try fixture.mem.writeInt(u64, table, desc);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xf900_0001);

    var cpu = Cpu.init(0x200, 0);
    cpu.current_el = 0;
    cpu.vbar_el1 = boot.ram_base_addr + 0x800;
    cpu.regs[0] = 0x300;
    cpu.regs[1] = 0x1234;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);

    try std.testing.expectEqual(boot.ram_base_addr + 0xc00, cpu.pc);
    try std.testing.expectEqual(@as(u64, 0x300), cpu.far_el1);
    try std.testing.expectEqual(@as(u64, esr_ec_dabort_lower_el << 26 | 0x4c), cpu.esr_el1);
}

test "aarch64 stage1 ttbr0 block translation for fetch load and store" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const va = boot.ram_base_addr + 0x200;
    try fixture.mem.writeInt(u64, table + 8, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, va, 0xf940_0001);
    try fixture.mem.writeInt(u64, boot.ram_base_addr + 0x208, 0xfeed_face_cafe_beef);

    var cpu = Cpu.init(va, 0);
    cpu.regs[0] = boot.ram_base_addr + 0x208;
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 25;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 0xfeed_face_cafe_beef), cpu.regs[1]);
}

test "aarch64 stage1 ttbr0 level0 block translation" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xd280_0540);

    var cpu = Cpu.init(0x200, 0);
    cpu.ttbr0_el1 = table;
    cpu.tcr_el1 = 0;
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 42), cpu.regs[0]);
}

test "aarch64 stage1 ttbr1 high-half block translation" {
    var fixture = try testMemory();
    defer std.testing.allocator.free(fixture.low);
    defer std.testing.allocator.free(fixture.ram);
    const table = boot.ram_base_addr + 0x1000;
    const high_base: u64 = 0xffff_ff80_0000_0000;
    try fixture.mem.writeInt(u64, table, boot.ram_base_addr | pte_valid | pte_af);
    writeInsn(fixture.ram, boot.ram_base_addr + 0x200, 0xd280_0540);

    var cpu = Cpu.init(high_base + 0x200, 0);
    cpu.ttbr1_el1 = table;
    cpu.tcr_el1 = 25 | (@as(u64, 25) << 16);
    cpu.sctlr_el1 = sctlr_m;
    try cpu.runFor(&fixture.mem, 1);
    try std.testing.expectEqual(@as(u64, 42), cpu.regs[0]);
}
