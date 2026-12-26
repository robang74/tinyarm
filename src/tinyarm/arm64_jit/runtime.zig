//! Per-CPU Native AArch64-on-AArch64 JIT runtime (`Arm64Jit`).
//!
//! Compiles hot AArch64 regions directly to native AArch64 machine code in a
//! per-CPU executable buffer (`MAP_JIT` + W^X on Darwin, RWX + icache flush on
//! Linux ARM64). Disabled by default on iOS (`-Djit=false`) so App Store builds
//! link zero `MAP_JIT` / `pthread_jit_write_protect_np` symbols.
const std = @import("std");
const builtin = @import("builtin");
const cpu_profile_options = @import("cpu_profile_options");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const host_clock = @import("../host_clock.zig");
const fast_engine = @import("../aarch64_fast.zig");
const memory = @import("../memory.zig");
const enc = @import("enc.zig");
const compiler = @import("compiler.zig");

pub const enabled = builtin.target.cpu.arch == .aarch64 and cpu_profile_options.native_jit_enabled;

pub const tlb_bits: u6 = 13;
pub const tlb_size: usize = 1 << tlb_bits;
pub const tlb_mask: u64 = tlb_size - 1;
pub const tlb_invalid_tag: u64 = std.math.maxInt(u64);
pub const dirty_log_cap: usize = 512;

pub const xfer_bits: u6 = 11;
pub const xfer_sets: usize = 1 << xfer_bits;
pub const xfer_mask: u64 = xfer_sets - 1;

pub const block_sets: usize = 2048;
pub const block_ways: usize = 4;
pub const hot_table_size: usize = 8192;
pub const code_buf_bytes: usize = 48 * 1024 * 1024;
pub const hot_threshold_default: u16 = 16;

pub const ExitReason = struct {
    pub const budget: u32 = 0;
    pub const branch_miss: u32 = 1;
    pub const fallback_exit: u32 = 2;
    pub const fault: u32 = 3;
    pub const smp_event: u32 = 4;
};

pub const TlbEntry = extern struct {
    tag: u64 = tlb_invalid_tag,
    delta: i64 = 0,
};

pub const XferEntry = extern struct {
    tag_pc: u64 = tlb_invalid_tag,
    code_ptr: usize = 0,
    el_gen: u64 = 0,
    _pad: u64 = 0,
};

pub const BlockEntry = struct {
    pc: u64 = tlb_invalid_tag,
    code_ptr: usize = 0,
    el: u2 = 0,
    sa_enabled: bool = false,
    el0_sys_ok: bool = false,
    valid: bool = false,
    cache_epoch: u64 = 0,
    decoded_epoch: u64 = 0,
    paddr_count: u8 = 0,
    paddrs: [compiler.max_code_pages]u64 = @splat(0),
    vpages: [compiler.max_code_pages]u64 = @splat(0),
};

pub const HelperPtrs = extern struct {
    step_one: usize = 0,
    load_slow: usize = 0,
    store_slow: usize = 0,
    ld128_slow: usize = 0,
    st128_slow: usize = 0,
    dc_zva_slow: usize = 0,
    tlb_fill: usize = 0,
    write_ttbr0: usize = 0,
};

pub const OpHistEntry = struct {
    key: u32 = 0,
    sample_insn: u32 = 0,
    count: u64 = 0,
};

pub const Stats = struct {
    compiles_ok: u64 = 0,
    compiles_fail: u64 = 0,
    compile_bytes: u64 = 0,
    compile_blocks: u64 = 0,
    compile_insns: u64 = 0,
    jit_entries: u64 = 0,
    jit_insns: u64 = 0,
    interp_insns: u64 = 0,
    fallback_calls: u64 = 0,
    load_slow_calls: u64 = 0,
    store_slow_calls: u64 = 0,
    tlb_flushes: u64 = 0,
    code_flushes: u64 = 0,
    code_resets: u64 = 0,
    op_hist: [64]OpHistEntry = @splat(.{}),

    pub fn recordFallbackOp(self: *Stats, insn: u32) void {
        self.fallback_calls += 1;
        const key = (insn & 0xffe0_0000) | ((insn >> 10) & 0x3f);
        var free_idx: ?usize = null;
        var min_idx: usize = 0;
        for (&self.op_hist, 0..) |*e, i| {
            if (e.count != 0 and e.key == key) {
                e.count += 1;
                return;
            }
            if (e.count == 0 and free_idx == null) free_idx = i;
            if (e.count < self.op_hist[min_idx].count) min_idx = i;
        }
        const idx = free_idx orelse min_idx;
        self.op_hist[idx] = .{ .key = key, .sample_insn = insn, .count = 1 };
    }
};

/// Signature of our native JIT entry trampoline:
///   enter(cpu: *Cpu, mem: *MachineMemory, jit: *Arm64Jit, budget: i64, entry_ptr: usize) -> i64
pub const EnterFn = *const fn (*aarch64_cpu.Cpu, *memory.MachineMemory, *Arm64Jit, i64, usize) callconv(.c) i64;

/// The clock's window and this guest's place in its time, for compiled reads of the counter,
/// which load these as pairs (Arm64Jit.syncTimer).
pub const Timer = extern struct {
    /// Where the clock has the number of its window, and that of this one.
    current_number: *const u64 = host_clock.current_number,
    number: u64 = host_clock.no_window,
    opened_cnt: u64 = 0,
    base_cnt: u64 = 0,
    bias_ns: i64 = 0,
    start_insn: u64 = 0,
};

pub const Arm64Jit = struct {
    // Hot fields accessed directly via small positive offsets from `x25` (`*Arm64Jit`)!
    exit_pc: u64 = 0,
    exit_reason: u32 = 0,
    faulted: u32 = 0,
    xfer_gen_el0: u64 = 4,
    xfer_gen_el1: u64 = 4,
    smp_active: u64 = 0,
    smp_epoch_ptr: usize = 0,
    smp_tlb_req_ptr: usize = 0,
    smp_stop_ptr: usize = 0,
    smp_irq_sig_ptr: usize = 0,
    up_irq_pending: u32 = 0,
    seen_epoch: u64 = 1,
    seen_tlb_req: u64 = 0,
    cur_el: u64 = 0,
    mem_ptr: usize = 0,
    /// Aligned so that it comes first, within reach of an LDP.
    timer: Timer align(16) = .{},
    helpers: HelperPtrs = .{},
    temp_v128: [16]u8 align(16) = @splat(0),
    /// Saved trampoline return slot (holds callee-saved frame + return address to Zig).
    trampoline_ptr: usize = 0,

    // 4-bank SoftTLB: [0]=EL0_R, [1]=EL0_W, [2]=EL1_R, [3]=EL1_W
    tlb: [4][tlb_size]TlbEntry = @splat(@splat(.{})),
    dirty: [4][dirty_log_cap]u16 = @splat(@splat(0)),
    dirty_len: [4]u32 = @splat(0),
    dirty_overflow: [4]bool = @splat(false),
    tlb_w_ppages: [64]u64 = @splat(0),
    el1_has_user_tlb: [2]bool = .{ false, false },

    // 2-way 2048-set Xfer transfer cache for direct native `br x16` chaining!
    xfer: [xfer_sets][2]XferEntry = @splat(@splat(.{})),

    code_region: enc.CodeRegion = undefined,
    code_cursor: usize = 0, // byte offset into code_region
    available: bool = false,
    has_lse: bool = false,
    simd_caps: fast_engine.HostSimdCaps = .{},
    hot_threshold: u16 = hot_threshold_default,
    allocator: std.mem.Allocator = undefined,

    blocks: [block_sets][block_ways]BlockEntry = @splat(@splat(.{})),
    set_rr: [block_sets]u8 = @splat(0),
    hot_tags: [hot_table_size]u64 = @splat(tlb_invalid_tag),
    hot_counts: [hot_table_size]u16 = @splat(0),

    stats: Stats = .{},

    pub fn create(allocator: std.mem.Allocator) !*Arm64Jit {
        const self = try allocator.create(Arm64Jit);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
        };
        if (comptime enabled) {
            self.code_region = enc.CodeRegion.alloc(code_buf_bytes) catch {
                self.available = false;
                return self;
            };
            self.helpers = .{
                .step_one = @intFromPtr(&helperStepOne),
                .load_slow = @intFromPtr(&helperLoadSlow),
                .store_slow = @intFromPtr(&helperStoreSlow),
                .ld128_slow = @intFromPtr(&helperLd128Slow),
                .st128_slow = @intFromPtr(&helperSt128Slow),
                .dc_zva_slow = @intFromPtr(&helperDcZvaSlow),
                .tlb_fill = @intFromPtr(&helperTlbFill),
                .write_ttbr0 = @intFromPtr(&helperWriteTtbr0),
            };
            const host_caps = detectHostCaps();
            self.has_lse = host_caps.has_lse;
            self.simd_caps = host_caps.simd_caps;
            self.emitTrampoline();
            self.available = true;
        }
        return self;
    }

    pub fn destroy(self: *Arm64Jit) void {
        if (comptime enabled) {
            if (self.available) {
                self.code_region.free();
                self.available = false;
            }
        }
        self.allocator.destroy(self);
    }

    /// Emits the entry/exit trampoline at offset 0 of `code_region`:
    ///   x0 = *Cpu, x1 = *MachineMemory, x2 = *Arm64Jit, x3 = budget, x4 = target_code_ptr
    /// Saves callee-saved GPRs x19..x30 + d8..d15, loads host fixed regs:
    ///   x19 = *Cpu, x25 = *Arm64Jit, x22 = budget, x20 = tlb_r, x21 = tlb_w
    /// Loads guest `v0..v31` from `cpu.vregs`, loads host `NZCV` from `cpu.nzcv`,
    /// calls `blr x4` (compiled regions chain via `br x16` and return with `ret`!),
    /// saves host `NZCV` & `v0..v31` back to `cpu`, restores host callee-saved regs, returns `x0 = budget`.
    fn emitTrampoline(self: *Arm64Jit) void {
        enc.CodeRegion.beginWrite();
        var cb = enc.CodeBuf.init(self.code_region.ptr, 4096);
        const start_ptr = self.code_region.ptr;
        self.trampoline_ptr = @intFromPtr(start_ptr);

        // Save host callee-saved GPRs (x19..x30), FP callee-saved (d8..d15), and host FPCR on stack (176 bytes)
        cb.stp64Pre(29, 30, 31, -176);
        cb.movReg64(29, 31);
        cb.stp64(19, 20, 31, 16);
        cb.stp64(21, 22, 31, 32);
        cb.stp64(23, 24, 31, 48);
        cb.stp64(25, 26, 31, 64);
        cb.stp64(27, 28, 31, 80);
        // Save host d8..d15 (64 bytes at sp+96..159): STP Dt1, Dt2, [sp, #off] = 0x6d00_0000
        inline for (0..4) |p| {
            const d1: u5 = @intCast(8 + p * 2);
            const d2: u5 = @intCast(9 + p * 2);
            const imm7: u32 = @intCast((96 + p * 16) >> 3);
            cb.emit(0x6d00_0000 | (imm7 << 15) | (@as(u32, d2) << 10) | (@as(u32, 31) << 5) | d1);
        }
        // Save host FPCR at [sp, #160]
        cb.emit(0xd53b_4411); // mrs x17, fpcr
        cb.str64(17, 31, 160);

        // Fixed JIT host registers:
        // x19 = *Cpu, x25 = *Arm64Jit, x22 = budget, x16 = target_code_ptr
        cb.movReg64(19, 0);
        cb.movReg64(25, 2);
        cb.movReg64(22, 3);
        cb.movReg64(16, 4);

        // Sync hardware FPCR to guest `cpu.fpcr & 0x07c0_0000` (AHP, DN, FZ, RMode)
        cb.ldr64(9, 19, @offsetOf(aarch64_cpu.Cpu, "fpcr"));
        cb.movz(17, 0x07c0, 1);
        cb.andReg64(9, 9, 17);
        cb.ldr64(17, 31, 160);
        cb.eorReg64(17, 9, 17);
        const skip_fpcr_in = cb.pos;
        cb.cbz64(17, 0);
        cb.emit(0xd51b_4409); // msr fpcr, x9
        cb.patchImm19(skip_fpcr_in, cb.pos);

        // Store mem pointer in jit.mem_ptr
        cb.str64(1, 25, @offsetOf(Arm64Jit, "mem_ptr"));

        // Compute x20 = &jit.tlb[el*2], x21 = &jit.tlb[el*2 + 1]
        // el is in jit.cur_el (0 or 1); bank size = tlb_size * 16 = 131072 bytes (1 << 17)
        const off_tlb: u64 = @offsetOf(Arm64Jit, "tlb");
        cb.movImm64(20, off_tlb);
        cb.addReg64(20, 25, 20, 0);
        cb.ldr64(17, 25, @offsetOf(Arm64Jit, "cur_el"));
        const skip_el1 = cb.pos;
        cb.cbz64(17, 0); // if el == 0, keep bank 0/1
        cb.movImm64(17, tlb_size * 16 * 2);
        cb.addReg64(20, 20, 17, 0);
        cb.patchImm19(skip_el1, cb.pos);
        cb.movImm64(21, tlb_size * 16);
        cb.addReg64(21, 20, 21, 0);

        // Load guest NZCV into hardware PSTATE.NZCV!
        cb.ldr32(17, 19, @offsetOf(aarch64_cpu.Cpu, "nzcv"));
        cb.msrNzcv(17);

        // Call into compiled region! (Regions chain via `br x16` and return here via `ret`!)
        cb.blr(16);

        // Save hardware PSTATE.NZCV back into cpu.nzcv!
        cb.mrsNzcv(17);
        cb.str32(17, 19, @offsetOf(aarch64_cpu.Cpu, "nzcv"));

        // Restore host FPCR from [sp, #160] if changed
        cb.emit(0xd53b_4411); // mrs x17, fpcr
        cb.ldr64(9, 31, 160);
        cb.eorReg64(17, 9, 17);
        const skip_fpcr_out = cb.pos;
        cb.cbz64(17, 0);
        cb.emit(0xd51b_4409); // msr fpcr, x9
        cb.patchImm19(skip_fpcr_out, cb.pos);

        // Return remaining budget in x0
        cb.movReg64(0, 22);

        // Restore host d8..d15 + callee-saved GPRs + return
        inline for (0..4) |p| {
            const d1: u5 = @intCast(8 + p * 2);
            const d2: u5 = @intCast(9 + p * 2);
            const imm7: u32 = @intCast((96 + p * 16) >> 3);
            cb.emit(0x6d40_0000 | (imm7 << 15) | (@as(u32, d2) << 10) | (@as(u32, 31) << 5) | d1);
        }
        cb.ldp64(19, 20, 31, 16);
        cb.ldp64(21, 22, 31, 32);
        cb.ldp64(23, 24, 31, 48);
        cb.ldp64(25, 26, 31, 64);
        cb.ldp64(27, 28, 31, 80);
        cb.ldp64Post(29, 30, 31, 176);
        cb.ret();

        const used = std.mem.alignForward(usize, cb.pos * 4, 64);
        enc.CodeRegion.endWrite(start_ptr, used);
        self.code_cursor = used;
    }

    pub inline fn isAvailable(self: *const Arm64Jit) bool {
        return self.available;
    }

    pub fn flushTlb(self: *Arm64Jit) void {
        self.stats.tlb_flushes += 1;
        inline for (0..4) |bank| {
            if (self.dirty_overflow[bank]) {
                for (&self.tlb[bank]) |*e| e.tag = tlb_invalid_tag;
                self.dirty_overflow[bank] = false;
                self.dirty_len[bank] = 0;
            } else {
                for (self.dirty[bank][0..self.dirty_len[bank]]) |idx| {
                    self.tlb[bank][idx].tag = tlb_invalid_tag;
                }
                self.dirty_len[bank] = 0;
            }
        }
        @memset(&self.tlb_w_ppages, 0);
        self.el1_has_user_tlb = .{ false, false };
        self.bumpXferGenBoth();
    }

    pub fn flushUserTlb(self: *Arm64Jit) void {
        self.stats.tlb_flushes += 1;
        inline for (0..2) |bank| {
            if (self.dirty_overflow[bank]) {
                for (&self.tlb[bank]) |*e| e.tag = tlb_invalid_tag;
                self.dirty_overflow[bank] = false;
                self.dirty_len[bank] = 0;
            } else {
                for (self.dirty[bank][0..self.dirty_len[bank]]) |idx| {
                    self.tlb[bank][idx].tag = tlb_invalid_tag;
                }
                self.dirty_len[bank] = 0;
            }
        }
        inline for (2..4) |bank| {
            if (self.el1_has_user_tlb[bank - 2]) {
                if (self.dirty_overflow[bank]) {
                    var rebuilt: u32 = 0;
                    var still_over = false;
                    for (&self.tlb[bank], 0..) |*e, idx| {
                        const tag = e.tag;
                        if (tag != tlb_invalid_tag) {
                            if (((tag >> 43) & 1) == 0) {
                                e.tag = tlb_invalid_tag;
                            } else if (rebuilt < dirty_log_cap) {
                                self.dirty[bank][rebuilt] = @intCast(idx);
                                rebuilt += 1;
                            } else {
                                still_over = true;
                            }
                        }
                    }
                    if (!still_over) {
                        self.dirty_overflow[bank] = false;
                        self.dirty_len[bank] = rebuilt;
                    }
                } else {
                    var kept: u32 = 0;
                    for (self.dirty[bank][0..self.dirty_len[bank]]) |idx| {
                        const tag = self.tlb[bank][idx].tag;
                        if (tag != tlb_invalid_tag) {
                            if (((tag >> 43) & 1) == 0) {
                                self.tlb[bank][idx].tag = tlb_invalid_tag;
                            } else {
                                self.dirty[bank][kept] = idx;
                                kept += 1;
                            }
                        }
                    }
                    self.dirty_len[bank] = kept;
                }
                self.el1_has_user_tlb[bank - 2] = false;
            }
        }
        if (self.dirty_len[3] == 0 and !self.dirty_overflow[3]) @memset(&self.tlb_w_ppages, 0);
        self.bumpXferGenEl0();
    }

    pub fn flushTlbPage(self: *Arm64Jit, vpage: u64, el1_user_code: bool) void {
        const idx: usize = @intCast((vpage >> 12) & tlb_mask);
        inline for (0..4) |bank| {
            self.tlb[bank][idx].tag = tlb_invalid_tag;
        }
        if (((vpage >> 55) & 1) == 0 and !el1_user_code) {
            self.bumpXferGenEl0();
        } else {
            self.bumpXferGenBoth();
        }
    }

    pub fn flushWriteTlb(self: *Arm64Jit) void {
        inline for (.{ 1, 3 }) |bank| {
            if (self.dirty_overflow[bank]) {
                for (&self.tlb[bank]) |*e| e.tag = tlb_invalid_tag;
                self.dirty_overflow[bank] = false;
                self.dirty_len[bank] = 0;
            } else {
                for (self.dirty[bank][0..self.dirty_len[bank]]) |idx| {
                    self.tlb[bank][idx].tag = tlb_invalid_tag;
                }
                self.dirty_len[bank] = 0;
            }
        }
        @memset(&self.tlb_w_ppages, 0);
        self.el1_has_user_tlb[1] = false;
    }

    pub inline fn flushWriteTlbIfCached(self: *Arm64Jit, pa_base: u64) void {
        const pfn = pa_base >> 12;
        if ((self.tlb_w_ppages[@intCast((pfn >> 6) & 63)] & (@as(u64, 1) << @intCast(pfn & 63))) != 0) {
            self.flushWriteTlb();
        }
    }

    pub fn invalidateCode(self: *Arm64Jit) void {
        self.stats.code_flushes += 1;
        self.bumpXferGenBoth();
    }

    pub fn resetAll(self: *Arm64Jit) void {
        self.flushTlb();
        self.resetCodeBuffer();
        @memset(&self.hot_tags, tlb_invalid_tag);
        @memset(&self.hot_counts, 0);
    }

    fn resetCodeBuffer(self: *Arm64Jit) void {
        self.stats.code_resets += 1;
        self.bumpXferGenBoth();
        for (&self.blocks) |*set| {
            for (set) |*b| {
                b.valid = false;
                b.pc = tlb_invalid_tag;
            }
        }
        // Keep the trampoline at offset 0; reset cursor right after it!
        self.code_cursor = 512;
        if (self.available) self.emitTrampoline();
    }

    inline fn bumpXferGenEl0(self: *Arm64Jit) void {
        self.xfer_gen_el0 +%= 4;
        if (self.xfer_gen_el0 == 0) {
            self.xfer_gen_el0 = 4;
            for (&self.xfer) |*set| {
                set[0].tag_pc = tlb_invalid_tag;
                set[1].tag_pc = tlb_invalid_tag;
            }
        }
    }

    inline fn bumpXferGenBoth(self: *Arm64Jit) void {
        self.bumpXferGenEl0();
        self.xfer_gen_el1 +%= 4;
        if (self.xfer_gen_el1 == 0) {
            self.xfer_gen_el1 = 4;
            for (&self.xfer) |*set| {
                set[0].tag_pc = tlb_invalid_tag;
                set[1].tag_pc = tlb_invalid_tag;
            }
        }
    }

    inline fn installXfer(self: *Arm64Jit, pc: u64, el: u2, code_ptr: usize) void {
        const set_idx: usize = @intCast((pc >> 2) & xfer_mask);
        const set = &self.xfer[set_idx];
        const gen = if (el == 0) self.xfer_gen_el0 else self.xfer_gen_el1;
        const el_gen = gen | @as(u64, el);
        if (set[0].tag_pc == pc and set[0].el_gen == el_gen) {
            set[0].code_ptr = code_ptr;
            return;
        }
        if (set[1].tag_pc == pc and set[1].el_gen == el_gen) {
            set[1].code_ptr = code_ptr;
            return;
        }
        const way: usize = if (set[0].el_gen != el_gen) 0 else if (set[1].el_gen != el_gen) 1 else @intCast((pc >> 12) & 1);
        set[way] = .{
            .tag_pc = pc,
            .code_ptr = code_ptr,
            .el_gen = el_gen,
        };
    }

    inline fn fillTlb(self: *Arm64Jit, bank: usize, vpage: u64, pa_base: u64, host_page: [*]u8) void {
        const idx: usize = @intCast((vpage >> 12) & tlb_mask);
        const tag: u64 = vpage >> 12;
        const delta: i64 = @as(i64, @intCast(@intFromPtr(host_page))) -% @as(i64, @bitCast(vpage));
        if (self.tlb[bank][idx].tag == tlb_invalid_tag) {
            if (self.dirty_len[bank] < dirty_log_cap) {
                self.dirty[bank][self.dirty_len[bank]] = @intCast(idx);
                self.dirty_len[bank] += 1;
            } else {
                self.dirty_overflow[bank] = true;
            }
        }
        self.tlb[bank][idx] = .{ .tag = tag, .delta = delta };
        if ((bank & 1) != 0) {
            const pfn = pa_base >> 12;
            self.tlb_w_ppages[@intCast((pfn >> 6) & 63)] |= @as(u64, 1) << @intCast(pfn & 63);
        }
        if (bank >= 2 and ((vpage >> 55) & 1) == 0) {
            self.el1_has_user_tlb[bank - 2] = true;
        }
    }

    fn syncSmpPointers(self: *Arm64Jit, cpu: *aarch64_cpu.Cpu) void {
        self.seen_epoch = cpu.decoded_epoch;
        self.cur_el = cpu.current_el;
        if (cpu.smpShared()) |shared| {
            const per = &shared.per_cpu[cpu.cpu_index];
            self.smp_active = 1;
            self.smp_epoch_ptr = @intFromPtr(&shared.decoded_epoch.raw);
            self.smp_tlb_req_ptr = @intFromPtr(&per.tlb_request.raw);
            self.smp_stop_ptr = @intFromPtr(&shared.stop.raw);
            self.smp_irq_sig_ptr = @intFromPtr(&shared.gic.signal[cpu.cpu_index].val.raw);
            self.up_irq_pending = 0;
            self.seen_tlb_req = cpu.smp_tlb_done;
        } else {
            self.smp_active = 0;
            self.smp_irq_sig_ptr = 0;
            self.up_irq_pending = @intFromBool(cpu.irqPendingNow());
        }
    }

    /// Gives compiled code the window the clock has now. It does not use an older one.
    inline fn syncTimer(self: *Arm64Jit, cpu: *const aarch64_cpu.Cpu) void {
        self.timer = if (cpu.hostTimerFastParams()) |params| .{
            .number = params.window.number,
            .opened_cnt = params.window.opened_cnt,
            .base_cnt = params.window.base_cnt,
            .bias_ns = params.bias_ns,
            .start_insn = params.start_insn,
        } else .{};
    }

    fn lookupOrCompile(self: *Arm64Jit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) ?usize {
        const el = cpu.current_el;
        const sa_enabled = if (el == 0) ((cpu.sctlr_el1 & (1 << 4)) != 0) else ((cpu.sctlr_el1 & (1 << 3)) != 0);
        const el0_sys_ok = (el >= 1) or ((cpu.sctlr_el1 & ((1 << 14) | (1 << 26))) == ((1 << 14) | (1 << 26)));
        const set_idx: usize = @intCast((pc >> 2) & (block_sets - 1));
        const set = &self.blocks[set_idx];

        const translation_epoch = cpu.translationEpoch(el);
        for (set) |*b| {
            if (!b.valid or b.pc != pc or b.el != el or b.sa_enabled != sa_enabled or b.el0_sys_ok != el0_sys_ok) continue;
            if (b.cache_epoch != translation_epoch or b.decoded_epoch != cpu.decoded_epoch) {
                switch (revalidateBlock(self, cpu, mem, b)) {
                    .current => {
                        b.cache_epoch = translation_epoch;
                        b.decoded_epoch = cpu.decoded_epoch;
                    },
                    // Programs of different address spaces may be linked at
                    // the same address: keep their blocks for the next switch.
                    .other_mapping => continue,
                    .stale => {
                        b.valid = false;
                        b.pc = tlb_invalid_tag;
                        continue;
                    },
                }
            }
            self.installXfer(pc, el, b.code_ptr);
            return b.code_ptr;
        }

        const hidx: usize = @intCast((pc >> 2) & (hot_table_size - 1));
        const htag = (pc & ~@as(u64, 3)) | @as(u64, el);
        if (self.hot_tags[hidx] == htag) {
            if (self.hot_counts[hidx] == 0xffff) return null;
            if (self.hot_counts[hidx] < 0xfffe) self.hot_counts[hidx] += 1;
        } else {
            self.hot_tags[hidx] = htag;
            self.hot_counts[hidx] = 1;
        }
        const threshold: u16 = if (cpu.jit_threshold != 0) @intCast(@min(cpu.jit_threshold, 0xfffe)) else self.hot_threshold;
        if (self.hot_counts[hidx] < threshold) return null;
        if (cpu.fetchCodeWordNoFault(mem, pc) == null) return null;

        // If < 64 KiB left in code buffer, reset cleanly!
        if (self.code_cursor + 65536 > self.code_region.len) {
            self.resetCodeBuffer();
        }

        const start_ptr = self.code_region.ptr + self.code_cursor;
        const avail_bytes = self.code_region.len - self.code_cursor;

        enc.CodeRegion.beginWrite();
        const compile_res = compiler.compileRegion(self, cpu, mem, pc, el, sa_enabled, el0_sys_ok, start_ptr, avail_bytes) orelse {
            enc.CodeRegion.endWrite(start_ptr, 0);
            if (avail_bytes >= 65536) {
                self.hot_counts[hidx] = 0xffff;
            } else {
                self.stats.compiles_fail += 1;
                self.hot_counts[hidx] = 0;
            }
            return null;
        };
        const aligned_bytes = std.mem.alignForward(usize, compile_res.code_bytes, 16);
        enc.CodeRegion.endWrite(start_ptr, aligned_bytes);

        for (compile_res.vpages[0..compile_res.paddr_count], compile_res.paddrs[0..compile_res.paddr_count]) |va_page, pa_page| {
            cpu.noteCompiledCodePage(el, va_page);
            if (cpu.trackDecodedCodePageWasNew(pa_page)) self.flushWriteTlbIfCached(pa_page);
        }
        if (!compilePagesStillFresh(cpu, compile_res.paddrs[0..compile_res.paddr_count], compile_res.start_decoded_epoch)) {
            return null;
        }

        self.code_cursor += aligned_bytes;
        const code_ptr = @intFromPtr(start_ptr);

        var way: usize = 0;
        var found_empty = false;
        for (set, 0..) |*b, i| {
            if (!b.valid) {
                way = i;
                found_empty = true;
                break;
            }
        }
        if (!found_empty) {
            way = self.set_rr[set_idx] % block_ways;
            self.set_rr[set_idx] +%= 1;
            self.bumpXferGenBoth();
        }

        set[way] = .{
            .pc = pc,
            .code_ptr = code_ptr,
            .el = el,
            .sa_enabled = sa_enabled,
            .el0_sys_ok = el0_sys_ok,
            .valid = true,
            .cache_epoch = translation_epoch,
            .decoded_epoch = cpu.decoded_epoch,
            .paddr_count = compile_res.paddr_count,
            .paddrs = compile_res.paddrs,
            .vpages = compile_res.vpages,
        };
        self.installXfer(pc, el, code_ptr);
        self.stats.compiles_ok += 1;
        self.stats.compile_bytes += compile_res.code_bytes;
        self.stats.compile_blocks += compile_res.block_count;
        self.stats.compile_insns += compile_res.insn_count;
        return code_ptr;
    }

    pub fn runChunk(
        self: *Arm64Jit,
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        budget: u64,
        exact: bool,
    ) !u64 {
        @setEvalBranchQuota(100_000);
        if (comptime !enabled) return 0;
        var executed: u64 = 0;
        defer if (executed > 0 and cpu.timer_started) {
            if (cpu.timer_io) |io| {
                cpu.timer_last_ns = @max(cpu.timer_last_ns, host_clock.awakeNs(io));
            }
        };
        const max_chunk: u64 = if (cpu.smpShared() != null) 4096 else 65536;
        const limit: u64 = @min(budget, max_chunk);
        const enter: EnterFn = @ptrFromInt(self.trampoline_ptr);
        const exact_margin: u64 = 96;

        while (executed < limit and !cpu.power_down and !cpu.wfi_wait and !cpu.irq_window) {
            // The kernel may have returned to EL0 with FP access off.
            if (cpu.el0FpTrapped()) break;
            if ((cpu.fpcr & 0x0000_9f00) != 0) break;
            self.syncSmpPointers(cpu);
            const left_in_limit = limit - executed;
            const can_enter_jit = !exact or left_in_limit > exact_margin;
            if (can_enter_jit) {
                if (self.lookupOrCompile(cpu, mem, cpu.pc)) |code_ptr| {
                    self.syncSmpPointers(cpu);
                    self.syncTimer(cpu);
                    const rem: i64 = @intCast(if (exact) left_in_limit - exact_margin else left_in_limit);
                    self.faulted = 0;
                    self.exit_reason = ExitReason.budget;
                    self.exit_pc = cpu.pc;
                    self.stats.jit_entries += 1;

                    const left = enter(cpu, mem, self, rem, code_ptr);
                    const ran: u64 = @intCast(@max(rem - left, 0));
                    if (ran > 0) {
                        cpu.insn_counter +%= ran;
                        executed += ran;
                        self.stats.jit_insns += ran;
                    }
                    if (self.exit_reason == ExitReason.fault) {
                        cpu.pc = self.exit_pc;
                        try cpu.stepInstructionHot(mem);
                        executed += 1;
                        self.stats.interp_insns += 1;
                        break;
                    }
                    if (self.exit_reason == ExitReason.smp_event or
                        self.exit_reason == ExitReason.fallback_exit)
                    {
                        break;
                    }
                    continue;
                }
            }

            if (exact and left_in_limit <= exact_margin) {
                try cpu.stepInstructionHot(mem);
                executed += 1;
                self.stats.interp_insns += 1;
                continue;
            }

            // Tier-1 cold/startup execution: run FastEngine (1,100-1,400 MIPS)
            // in short bursts until a PC reaches `hot_threshold` for Tier-2 native JIT!
            if (comptime fast_engine.enabled) {
                const fast_ok = !exact and cpu.fast_enabled and
                    (cpu.fpcr & 0x0000_9f00) == 0 and
                    mem.profile == null;
                if (fast_ok) {
                    const fe = cpu.fast_engine orelse blk: {
                        const shared_pool = if (cpu.smpShared()) |sh| sh.fast_pages else null;
                        const created = try fast_engine.FastEngine.createWithPool(cpu.decoded_cache_allocator orelse std.heap.page_allocator, shared_pool);
                        cpu.fast_engine = created;
                        break :blk created;
                    };
                    const branch_budget: i32 = if (cpu.smpShared() != null) 48 else 64;
                    const ran = try fe.runBurst(cpu, mem, branch_budget);
                    if (ran != 0) {
                        executed += ran;
                        self.stats.interp_insns += ran;
                        continue;
                    }
                }
            }

            const rem_u32: u32 = @intCast(@min(left_in_limit, 64));
            const decoded = try cpu.runDecodedBlockHot(mem, rem_u32, null);
            if (decoded != 0) {
                executed += decoded;
                self.stats.interp_insns += decoded;
            } else {
                try cpu.stepInstructionHot(mem);
                executed += 1;
                self.stats.interp_insns += 1;
            }
        }
        return executed;
    }

    pub fn printStats(self: *const Arm64Jit, cpu_index: u32, writer: *std.Io.Writer) !void {
        const total = self.stats.jit_insns + self.stats.interp_insns;
        const pct = if (total > 0) 100.0 * @as(f64, @floatFromInt(self.stats.jit_insns)) / @as(f64, @floatFromInt(total)) else 0.0;
        try writer.print(
            "tinyarm-arm64-jit[cpu{d}]: compiled={d} (fail={d}, {d} B, {d} blks, {d} insns, resets={d}) jit={d} ({d:.1}%) interp={d} entries={d} fallback={d} ld_slow={d} st_slow={d} tlb_flush={d} code_flush={d}\n",
            .{
                cpu_index,
                self.stats.compiles_ok,
                self.stats.compiles_fail,
                self.stats.compile_bytes,
                self.stats.compile_blocks,
                self.stats.compile_insns,
                self.stats.code_resets,
                self.stats.jit_insns,
                pct,
                self.stats.interp_insns,
                self.stats.jit_entries,
                self.stats.fallback_calls,
                self.stats.load_slow_calls,
                self.stats.store_slow_calls,
                self.stats.tlb_flushes,
                self.stats.code_flushes,
            },
        );
        var sorted = self.stats.op_hist;
        std.mem.sort(OpHistEntry, &sorted, {}, struct {
            fn gt(_: void, a: OpHistEntry, b: OpHistEntry) bool {
                return a.count > b.count;
            }
        }.gt);
        var printed: usize = 0;
        for (sorted) |e| {
            if (e.count == 0 or printed >= 10) break;
            if (printed == 0) try writer.writeAll("  top fallback insns:");
            try writer.print(" 0x{x:0>8}({d})", .{ e.sample_insn, e.count });
            printed += 1;
        }
        if (printed > 0) try writer.writeByte('\n');
    }
};

fn compilePagesStillFresh(cpu: *const aarch64_cpu.Cpu, paddrs: []const u64, start_epoch: u64) bool {
    for (paddrs) |pa| {
        if (cpu.codeWriteEpochFor(pa) > start_epoch) return false;
    }
    return true;
}

const Revalidation = enum { current, other_mapping, stale };

/// A block is keyed by its virtual address. After a translation change it is
/// this block only if every page it was compiled from is still mapped there.
fn revalidateBlock(jit: *Arm64Jit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, b: *const BlockEntry) Revalidation {
    if (b.paddr_count == 0) return .stale;
    for (b.paddrs[0..b.paddr_count]) |pa| {
        if (cpu.codeWriteEpochFor(pa) > b.decoded_epoch) return .stale;
    }
    if (b.cache_epoch != cpu.translationEpoch(b.el)) {
        for (b.vpages[0..b.paddr_count], b.paddrs[0..b.paddr_count]) |va, pa| {
            const mapped = cpu.translateExecutePageNoFault(mem, va) orelse return .other_mapping;
            if (mapped != pa) return .other_mapping;
        }
        for (b.vpages[0..b.paddr_count]) |va| cpu.noteCompiledCodePage(b.el, va);
    }
    for (b.paddrs[0..b.paddr_count]) |pa| {
        if (cpu.trackDecodedCodePageWasNew(pa)) jit.flushWriteTlbIfCached(pa);
    }
    return .current;
}

fn signalFault(jit: *Arm64Jit, pc: u64) u64 {
    jit.exit_pc = pc;
    jit.exit_reason = ExitReason.fault;
    jit.faulted = 1;
    return 0;
}

fn helperStepOne(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *Arm64Jit, pc: u64, insn: u32) callconv(.c) i64 {
    defer if (jit.smp_active == 0) {
        jit.up_irq_pending = @intFromBool(cpu.irqPendingNow());
    };
    const el_before = cpu.current_el;
    const cache_before = cpu.cache_epoch;
    const user_cache_before = cpu.user_cache_epoch;
    const dec_before = cpu.decoded_epoch;
    const cnt_before = cpu.insn_counter;
    jit.stats.recordFallbackOp(insn);
    cpu.pc = pc;
    cpu.stepInstructionHot(mem) catch |err| {
        cpu.insn_counter = cnt_before;
        // Nobody takes it: the chunk steps it again and returns the error.
        const taken = cpu.tryTakeSyncException(mem, pc, err);
        jit.exit_pc = if (taken) cpu.pc else pc;
        jit.exit_reason = if (taken) ExitReason.fallback_exit else ExitReason.fault;
        return 1;
    };
    cpu.insn_counter = cnt_before;
    // MRS of the counter: compiled code could not use its window, and the clock has a new one.
    if (insn & 0xffff_ff80 == 0xd53b_e000) jit.syncTimer(cpu);
    if (cpu.pc == pc +% 4 and
        !cpu.power_down and
        !cpu.wfi_wait and
        !cpu.irq_window and
        cpu.current_el == el_before and
        cpu.cache_epoch == cache_before and
        (el_before != 0 or cpu.user_cache_epoch == user_cache_before) and
        cpu.decoded_epoch == dec_before)
    {
        return 0;
    }
    jit.exit_pc = cpu.pc;
    jit.exit_reason = ExitReason.fallback_exit;
    return 1;
}

fn helperLoadSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *Arm64Jit, addr: u64, meta: u64) callconv(.c) u64 {
    defer if (jit.smp_active == 0) {
        jit.up_irq_pending = @intFromBool(cpu.irqPendingNow());
    };
    jit.stats.load_slow_calls += 1;
    const size_log2: u2 = @truncate(meta & 3);
    const signed: bool = (meta & 4) != 0;
    const pc = jit.exit_pc;
    const bank: usize = @as(usize, @intFromBool(cpu.current_el != 0)) * 2;
    const bytes: u64 = @as(u64, 1) << size_log2;

    if ((addr & 0xfff) + bytes <= 4096) {
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlb(bank, addr & ~@as(u64, 0xfff), 0, host_page);
            const off: usize = @intCast(addr & 0xfff);
            return switch (size_log2) {
                0 => if (signed) @bitCast(@as(i64, @as(i8, @bitCast(host_page[off])))) else host_page[off],
                1 => blk: {
                    const v = std.mem.readInt(u16, host_page[off..][0..2], .little);
                    break :blk if (signed) @bitCast(@as(i64, @as(i16, @bitCast(v)))) else v;
                },
                2 => blk: {
                    const v = std.mem.readInt(u32, host_page[off..][0..4], .little);
                    break :blk if (signed) @bitCast(@as(i64, @as(i32, @bitCast(v)))) else v;
                },
                3 => std.mem.readInt(u64, host_page[off..][0..8], .little),
            };
        }
    }

    return switch (size_log2) {
        0 => blk: {
            const v = cpu.jitLoad(mem, u8, addr) catch return signalFault(jit, pc);
            break :blk if (signed) @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(v)))))) else v;
        },
        1 => blk: {
            const v = cpu.jitLoad(mem, u16, addr) catch return signalFault(jit, pc);
            break :blk if (signed) @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(v)))))) else v;
        },
        2 => blk: {
            const v = cpu.jitLoad(mem, u32, addr) catch return signalFault(jit, pc);
            break :blk if (signed) @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v)))))) else v;
        },
        3 => cpu.jitLoad(mem, u64, addr) catch return signalFault(jit, pc),
    };
}

fn helperStoreSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *Arm64Jit, addr: u64, val: u64, meta: u64) callconv(.c) i64 {
    jit.stats.store_slow_calls += 1;
    const size_log2: u2 = @truncate(meta & 3);
    const pc = jit.exit_pc;
    const bank: usize = @as(usize, @intFromBool(cpu.current_el != 0)) * 2 + 1;
    const bytes: u64 = @as(u64, 1) << size_log2;

    if ((addr & 0xfff) + bytes <= 4096) {
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlb(bank, addr & ~@as(u64, 0xfff), res.paddr_base, res.host_page);
                const off: usize = @intCast(addr & 0xfff);
                switch (size_log2) {
                    0 => res.host_page[off] = @truncate(val),
                    1 => std.mem.writeInt(u16, res.host_page[off..][0..2], @truncate(val), .little),
                    2 => std.mem.writeInt(u32, res.host_page[off..][0..4], @truncate(val), .little),
                    3 => std.mem.writeInt(u64, res.host_page[off..][0..8], val, .little),
                }
                return 0;
            }
        }
    }
    _ = signalFault(jit, pc);
    return 1;
}

fn helperLd128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *Arm64Jit, addr: u64, dst_ptr: usize) callconv(.c) i64 {
    jit.stats.load_slow_calls += 1;
    const pc = jit.exit_pc;
    const bank: usize = @as(usize, @intFromBool(cpu.current_el != 0)) * 2;
    const dst: *[16]u8 = @ptrFromInt(dst_ptr);
    if ((addr & 0xfff) + 16 <= 4096) {
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlb(bank, addr & ~@as(u64, 0xfff), 0, host_page);
            const off: usize = @intCast(addr & 0xfff);
            @memcpy(dst, host_page[off..][0..16]);
            return 0;
        }
    }
    const val = cpu.jitLoadU128(mem, addr) catch {
        _ = signalFault(jit, pc);
        return 1;
    };
    std.mem.writeInt(u128, dst, val, .little);
    return 0;
}

fn helperSt128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *Arm64Jit, addr: u64, src_ptr: usize) callconv(.c) i64 {
    jit.stats.store_slow_calls += 1;
    const pc = jit.exit_pc;
    const bank: usize = @as(usize, @intFromBool(cpu.current_el != 0)) * 2 + 1;
    const src: *const [16]u8 = @ptrFromInt(src_ptr);
    if ((addr & 0xfff) + 16 <= 4096) {
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlb(bank, addr & ~@as(u64, 0xfff), res.paddr_base, res.host_page);
                const off: usize = @intCast(addr & 0xfff);
                @memcpy(res.host_page[off..][0..16], src);
                return 0;
            }
        }
    }
    _ = signalFault(jit, pc);
    return 1;
}

fn helperDcZvaSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *Arm64Jit, addr: u64) callconv(.c) i64 {
    const pc = jit.exit_pc;
    const bank: usize = @as(usize, @intFromBool(cpu.current_el != 0)) * 2 + 1;
    const aligned = addr & ~@as(u64, 63);
    if (cpu.translateDataPageFastWithPaddr(mem, aligned, .write)) |res| {
        if (!cpu.isTrackedCodePage(res.paddr_base)) {
            jit.fillTlb(bank, aligned & ~@as(u64, 0xfff), res.paddr_base, res.host_page);
            const off: usize = @intCast(aligned & 0xfff);
            @memset(res.host_page[off..][0..64], 0);
            return 0;
        }
    }
    _ = signalFault(jit, pc);
    return 1;
}

/// Fast SoftTLB refill helper for LDP/STP, LDTR/STTR, vector loads/stores, DC ZVA, LDAR/STLR, and LSE atomics!
/// `meta`: bit 0 = is_write, bit 1 = force_el0 (unprivileged LDTR/STTR), bits 31..2 = access size in bytes.
/// Returns non-zero host pointer on single-page RAM hit (having filled `jit.tlb`),
/// or `0` when caller must delegate to `helperStepOne` (cross-page, MMIO, code-page store, or fault).
fn helperTlbFill(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *Arm64Jit, addr: u64, meta: u64) callconv(.c) usize {
    const is_write = (meta & 1) != 0;
    const force_el0 = (meta & 2) != 0;
    const bytes = meta >> 2;
    if (is_write) jit.stats.store_slow_calls += 1 else jit.stats.load_slow_calls += 1;
    if ((addr & 0xfff) + bytes > 4096) return 0;
    const el_idx: usize = if (force_el0) 0 else @intFromBool(cpu.current_el != 0);
    const vpage = addr & ~@as(u64, 0xfff);
    const off: usize = @intCast(addr & 0xfff);
    if (is_write) {
        const maybe_res = if (force_el0 and cpu.current_el != 0)
            cpu.translateDataPageUnprivFast(mem, addr, .write)
        else
            cpu.translateDataPageFastWithPaddr(mem, addr, .write);
        if (maybe_res) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlb(el_idx * 2 + 1, vpage, res.paddr_base, res.host_page);
                return @intFromPtr(res.host_page) + off;
            }
        }
    } else {
        if (force_el0 and cpu.current_el != 0) {
            if (cpu.translateDataPageUnprivFast(mem, addr, .read)) |res| {
                jit.fillTlb(el_idx * 2, vpage, 0, res.host_page);
                return @intFromPtr(res.host_page) + off;
            }
        } else if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlb(el_idx * 2, vpage, 0, host_page);
            return @intFromPtr(host_page) + off;
        }
    }
    return 0;
}

fn helperWriteTtbr0(cpu: *aarch64_cpu.Cpu, jit: *Arm64Jit, val: u64, next_pc_and_sel: u64) callconv(.c) i64 {
    const select = (next_pc_and_sel & 1) != 0;
    const next_pc = next_pc_and_sel & ~@as(u64, 3);
    const flushed_all = if (select) cpu.writeTtbr1Fast(val) else cpu.writeTtbr0Fast(val);
    if (flushed_all) {
        cpu.pc = next_pc;
        jit.exit_pc = next_pc;
        jit.exit_reason = ExitReason.fallback_exit;
        return 1;
    }
    return 0;
}

const HostCaps = struct {
    has_lse: bool = false,
    simd_caps: fast_engine.HostSimdCaps = .{},
};

fn detectHostCaps() HostCaps {
    if (comptime builtin.target.os.tag.isDarwin()) {
        // All Apple Silicon (M1+) implements LSE, AES/PMULL/SHA1/SHA2/SHA512/SHA3, RDM, DotProd, FCMA, JSCVT.
        return .{
            .has_lse = true,
            .simd_caps = .{
                .aes = true,
                .pmull = true,
                .sha1 = true,
                .sha2 = true,
                .sha3 = true,
                .sha512 = true,
                .rdm = true,
                .dotprod = true,
                .fcma = true,
                .jscvt = true,
            },
        };
    }
    if (comptime builtin.target.os.tag == .linux and builtin.target.cpu.arch == .aarch64) {
        var res: HostCaps = .{
            .has_lse = builtin.cpu.has(.aarch64, .lse),
            .simd_caps = .{
                .aes = builtin.cpu.has(.aarch64, .aes),
                .pmull = builtin.cpu.has(.aarch64, .aes),
                .sha1 = builtin.cpu.has(.aarch64, .sha2),
                .sha2 = builtin.cpu.has(.aarch64, .sha2),
                .sha3 = builtin.cpu.has(.aarch64, .sha3),
                .sha512 = builtin.cpu.has(.aarch64, .sha3),
                .rdm = builtin.cpu.has(.aarch64, .rdm),
                .dotprod = builtin.cpu.has(.aarch64, .dotprod),
                .fcma = builtin.cpu.has(.aarch64, .complxnum),
                .jscvt = builtin.cpu.has(.aarch64, .jsconv),
            },
        };
        // Read AT_HWCAP (key 16) from /proc/self/auxv at runtime so generic binaries get full host features.
        const fd = std.os.linux.open("/proc/self/auxv", .{ .ACCMODE = .RDONLY }, 0);
        if (@as(isize, @bitCast(fd)) >= 0) {
            defer _ = std.os.linux.close(@intCast(fd));
            var buf: [512]u8 align(8) = undefined;
            const n = std.os.linux.read(@intCast(fd), &buf, buf.len);
            if (@as(isize, @bitCast(n)) > 0) {
                const pairs = n / 16;
                const words: [*]const u64 = @ptrCast(&buf);
                for (0..pairs) |i| {
                    const key = words[i * 2];
                    const val = words[i * 2 + 1];
                    if (key == 0) break;
                    if (key == 16) { // AT_HWCAP
                        res.has_lse = res.has_lse or ((val & (1 << 8)) != 0); // HWCAP_ATOMICS
                        res.simd_caps.aes = res.simd_caps.aes or ((val & (1 << 3)) != 0); // HWCAP_AES
                        res.simd_caps.pmull = res.simd_caps.pmull or ((val & (1 << 4)) != 0); // HWCAP_PMULL
                        res.simd_caps.sha1 = res.simd_caps.sha1 or ((val & (1 << 5)) != 0); // HWCAP_SHA1
                        res.simd_caps.sha2 = res.simd_caps.sha2 or ((val & (1 << 6)) != 0); // HWCAP_SHA2
                        res.simd_caps.rdm = res.simd_caps.rdm or ((val & (1 << 12)) != 0); // HWCAP_ASIMDRDM
                        res.simd_caps.jscvt = res.simd_caps.jscvt or ((val & (1 << 13)) != 0); // HWCAP_JSCVT
                        res.simd_caps.fcma = res.simd_caps.fcma or ((val & (1 << 14)) != 0); // HWCAP_FCMA
                        res.simd_caps.sha3 = res.simd_caps.sha3 or ((val & (1 << 17)) != 0); // HWCAP_SHA3
                        res.simd_caps.dotprod = res.simd_caps.dotprod or ((val & (1 << 20)) != 0); // HWCAP_ASIMDDP
                        res.simd_caps.sha512 = res.simd_caps.sha512 or ((val & (1 << 21)) != 0); // HWCAP_SHA512
                        break;
                    }
                }
            }
        }
        return res;
    }
    return .{};
}
