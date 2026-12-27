//! Per-CPU Native AArch64-on-x86_64 JIT runtime (`X86Jit`).
//!
//! Compiles hot AArch64 regions directly to native x86-64 + AVX/AVX2/FMA/BMI/AES-NI
//! machine code in a per-CPU executable buffer, with:
//! - 64K-entry 4-bank SoftTLB (`256 MiB` direct-mapped reach per bank + exact-page flush)
//! - 2-way 8192-set `Xfer` cache with split `xfer_gen_el0` / `xfer_gen_el1` for direct `jmp` chaining
//! - SysV AMD64 ABI entry/exit trampoline and fast C helpers (`helperTlbFill`, `helperCrc32Ieee`, etc.)
const std = @import("std");
const builtin = @import("builtin");
const cpu_profile_options = @import("cpu_profile_options");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const memory = @import("../memory.zig");
const enc = @import("enc.zig");
const compiler = @import("compiler.zig");

pub const enabled = builtin.target.cpu.arch == .x86_64 and cpu_profile_options.native_jit_enabled;

pub const tlb_bits: u6 = 16;
pub const tlb_size: usize = 1 << tlb_bits; // 65,536 entries = 256 MiB reach per bank
pub const tlb_mask: u64 = tlb_size - 1;
pub const tlb_invalid_tag: u64 = std.math.maxInt(u64);
pub const dirty_log_cap: usize = 2048;

pub const xfer_bits: u6 = 13;
pub const xfer_sets: usize = 1 << xfer_bits; // 8,192 sets x 2 ways = 16,384 entries
pub const xfer_mask: u64 = xfer_sets - 1;

pub const block_sets: usize = 4096;
pub const block_ways: usize = 4;
pub const hot_table_size: usize = 16384;
pub const code_buf_bytes: usize = 64 * 1024 * 1024;
pub const hot_threshold_default: u16 = 8;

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
    fpcr_fz: bool = false,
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
    crc32_ieee: usize = 0,
    fp_simd: usize = 0,
    read_cntvct: usize = 0,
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
    fp_helper_calls: u64 = 0,
    load_slow_calls: u64 = 0,
    store_slow_calls: u64 = 0,
    tlb_flushes: u64 = 0,
    tlb_page_flushes: u64 = 0,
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

/// Signature of our native x86-64 JIT entry trampoline (SysV AMD64 ABI):
///   enter(rdi=cpu, rsi=mem, rdx=jit, rcx=budget, r8=entry_ptr) -> rax=remaining_budget
pub const EnterFn = *const fn (*aarch64_cpu.Cpu, *memory.MachineMemory, *X86Jit, i64, usize) callconv(.c) i64;

pub const X86Jit = struct {
    // Hot fields accessed directly via small disp8/disp32 offsets from `r12` (`*X86Jit`)!
    exit_pc: u64 = 0,
    exit_reason: u32 = 0,
    faulted: u32 = 0,
    xfer_gen_el0: u64 = 4,
    xfer_gen_el1: u64 = 4,
    smp_active: u64 = 0,
    smp_epoch_ptr: usize = 0,
    smp_tlb_req_ptr: usize = 0,
    smp_stop_ptr: usize = 0,
    seen_epoch: u64 = 1,
    seen_tlb_req: u64 = 0,
    cur_el: u64 = 0,
    mem_ptr: usize = 0,
    helpers: HelperPtrs = .{},
    temp_v128: [16]u8 align(16) = @splat(0),
    const_pool: ConstPool align(16) = .{},
    trampoline_ptr: usize = 0,

    // 4-bank 64K SoftTLB: [0]=EL0_R, [1]=EL0_W, [2]=EL1_R, [3]=EL1_W (1 MiB per bank)
    tlb: [4][tlb_size]TlbEntry = @splat(@splat(.{})),
    dirty: [4][dirty_log_cap]u16 = @splat(@splat(0)),
    dirty_len: [4]u32 = @splat(0),
    dirty_overflow: [4]bool = @splat(false),
    tlb_w_ppages: [64]u64 = @splat(0),
    el1_has_user_tlb: [2]bool = .{ false, false },

    // 2-way 8192-set Xfer transfer cache for direct native `jmp` chaining!
    xfer: [xfer_sets][2]XferEntry = @splat(@splat(.{})),

    code_region: enc.CodeRegion = undefined,
    code_cursor: usize = 0,
    available: bool = false,
    caps: enc.CpuCaps = .{},
    hot_threshold: u16 = hot_threshold_default,
    allocator: std.mem.Allocator = undefined,

    blocks: [block_sets][block_ways]BlockEntry = @splat(@splat(.{})),
    set_rr: [block_sets]u8 = @splat(0),
    hot_tags: [hot_table_size]u64 = @splat(tlb_invalid_tag),
    hot_counts: [hot_table_size]u16 = @splat(0),

    stats: Stats = .{},

    pub const ConstPool = extern struct {
        f32_abs_mask: [4]u32 align(16) = .{ 0x7fff_ffff, 0x7fff_ffff, 0x7fff_ffff, 0x7fff_ffff },
        f32_sign_mask: [4]u32 align(16) = .{ 0x8000_0000, 0x8000_0000, 0x8000_0000, 0x8000_0000 },
        f64_abs_mask: [2]u64 align(16) = .{ 0x7fff_ffff_ffff_ffff, 0x7fff_ffff_ffff_ffff },
        f64_sign_mask: [2]u64 align(16) = .{ 0x8000_0000_0000_0000, 0x8000_0000_0000_0000 },
        rev64_b: [16]u8 align(16) = .{ 7, 6, 5, 4, 3, 2, 1, 0, 15, 14, 13, 12, 11, 10, 9, 8 },
        rev32_b: [16]u8 align(16) = .{ 3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8, 15, 14, 13, 12 },
        rev16_b: [16]u8 align(16) = .{ 1, 0, 3, 2, 5, 4, 7, 6, 9, 8, 11, 10, 13, 12, 15, 14 },
        rev64_h: [16]u8 align(16) = .{ 6, 7, 4, 5, 2, 3, 0, 1, 14, 15, 12, 13, 10, 11, 8, 9 },
        rev32_h: [16]u8 align(16) = .{ 2, 3, 0, 1, 6, 7, 4, 5, 10, 11, 8, 9, 14, 15, 12, 13 },
        rev64_s: [16]u8 align(16) = .{ 4, 5, 6, 7, 0, 1, 2, 3, 12, 13, 14, 15, 8, 9, 10, 11 },
        uzp1_b: [16]u8 align(16) = .{ 0, 2, 4, 6, 8, 10, 12, 14, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 },
        uzp2_b: [16]u8 align(16) = .{ 1, 3, 5, 7, 9, 11, 13, 15, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 },
        uzp1_h: [16]u8 align(16) = .{ 0, 1, 4, 5, 8, 9, 12, 13, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 },
        uzp2_h: [16]u8 align(16) = .{ 2, 3, 6, 7, 10, 11, 14, 15, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 },
        xtn_h: [16]u8 align(16) = .{ 0, 2, 4, 6, 8, 10, 12, 14, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 },
        xtn_s: [16]u8 align(16) = .{ 0, 1, 4, 5, 8, 9, 12, 13, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 },
        xtn_d: [16]u8 align(16) = .{ 0, 1, 2, 3, 8, 9, 10, 11, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80 },
        cnt_lo: [16]u8 align(16) = .{ 0, 1, 1, 2, 1, 2, 2, 3, 1, 2, 2, 3, 2, 3, 3, 4 },
        nibble_mask: [16]u8 align(16) = @splat(0x0f),
        sign8_flip: [16]u8 align(16) = @splat(0x80),
        sign16_flip: [8]u16 align(16) = @splat(0x8000),
        sign32_flip: [4]u32 align(16) = @splat(0x8000_0000),
        sign64_flip: [2]u64 align(16) = @splat(0x8000_0000_0000_0000),
    };

    pub fn create(allocator: std.mem.Allocator) !*X86Jit {
        const self = try allocator.create(X86Jit);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
        };
        if (comptime enabled) {
            self.caps = enc.detectHostCaps();
            if (!self.caps.avx or !self.caps.sse4_1) {
                self.available = false;
                return self;
            }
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
                .crc32_ieee = @intFromPtr(&helperCrc32Ieee),
                .fp_simd = @intFromPtr(&helperFpSimd),
                .read_cntvct = @intFromPtr(&helperReadCntvct),
            };
            self.emitTrampoline();
            self.available = true;
        }
        return self;
    }

    pub fn destroy(self: *X86Jit) void {
        if (comptime enabled) {
            if (self.available) {
                self.code_region.free();
                self.available = false;
            }
        }
        self.allocator.destroy(self);
    }

    /// Emits the SysV AMD64 entry/exit trampoline at offset 0 of `code_region`:
    ///   rdi = *Cpu, rsi = *MachineMemory, rdx = *X86Jit, rcx = budget, r8 = target_code_ptr
    /// Fixed registers inside JIT code:
    ///   rbx = *Cpu, r12 = *X86Jit, r13 = tlb_r, r14 = tlb_w, r15 = budget
    fn emitTrampoline(self: *X86Jit) void {
        const R = enc.Reg;
        enc.CodeRegion.beginWrite();
        var cb = enc.CodeBuf.init(self.code_region.ptr, 4096);
        const start_ptr = self.code_region.ptr;
        self.trampoline_ptr = @intFromPtr(start_ptr);

        // Save SysV callee-saved GPRs (6 * 8 = 48 bytes) + 8-byte alignment pad -> rsp % 16 == 0!
        cb.push64(R.rbp);
        cb.push64(R.rbx);
        cb.push64(R.r12);
        cb.push64(R.r13);
        cb.push64(R.r14);
        cb.push64(R.r15);
        cb.subImm(true, R.rsp, 8);

        // Fixed host registers
        cb.movReg64(R.rbx, R.rdi); // rbx = *Cpu
        cb.movReg64(R.r12, R.rdx); // r12 = *X86Jit
        cb.movReg64(R.r15, R.rcx); // r15 = budget
        cb.str64(R.rsi, R.r12, @intCast(@offsetOf(X86Jit, "mem_ptr")));

        // Compute r13 = &jit.tlb[el*2][0], r14 = &jit.tlb[el*2 + 1][0]
        // Each bank = tlb_size * 16 = 65536 * 16 = 1,048,576 bytes (1 MiB)
        const bank_bytes: i32 = @intCast(tlb_size * @sizeOf(TlbEntry));
        const off_tlb: i32 = @intCast(@offsetOf(X86Jit, "tlb"));
        cb.lea64(R.r13, R.r12, off_tlb);
        cb.ldr64(R.rax, R.r12, @intCast(@offsetOf(X86Jit, "cur_el")));
        cb.testReg(true, R.rax, R.rax);
        const skip_el1 = cb.jccRel32(enc.Cond.e);
        cb.addImm(true, R.r13, bank_bytes * 2);
        cb.patchRel32(skip_el1, cb.pos);
        cb.lea64(R.r14, R.r13, bank_bytes);

        // Call target compiled region (`r8`)! Regions chain via `jmp` and return via `ret`!
        cb.callReg(R.r8);

        // Return remaining budget in `rax`
        cb.movReg64(R.rax, R.r15);
        cb.addImm(true, R.rsp, 8);
        cb.pop64(R.r15);
        cb.pop64(R.r14);
        cb.pop64(R.r13);
        cb.pop64(R.r12);
        cb.pop64(R.rbx);
        cb.pop64(R.rbp);
        cb.ret();

        const used = std.mem.alignForward(usize, cb.pos, 64);
        enc.CodeRegion.endWrite(start_ptr, used);
        self.code_cursor = used;
    }

    pub inline fn isAvailable(self: *const X86Jit) bool {
        return self.available;
    }

    pub fn flushTlb(self: *X86Jit) void {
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

    pub fn flushUserTlb(self: *X86Jit) void {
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

    pub fn flushTlbPage(self: *X86Jit, vpage: u64, el1_user_code: bool) void {
        self.stats.tlb_page_flushes += 1;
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

    pub fn flushWriteTlb(self: *X86Jit) void {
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

    pub inline fn flushWriteTlbIfCached(self: *X86Jit, pa_base: u64) void {
        const pfn = pa_base >> 12;
        if ((self.tlb_w_ppages[@intCast((pfn >> 6) & 63)] & (@as(u64, 1) << @intCast(pfn & 63))) != 0) {
            self.flushWriteTlb();
        }
    }

    pub fn invalidateCode(self: *X86Jit) void {
        self.stats.code_flushes += 1;
        self.bumpXferGenBoth();
    }

    pub fn resetAll(self: *X86Jit) void {
        self.flushTlb();
        self.resetCodeBuffer();
        @memset(&self.hot_tags, tlb_invalid_tag);
        @memset(&self.hot_counts, 0);
    }

    fn resetCodeBuffer(self: *X86Jit) void {
        self.stats.code_resets += 1;
        self.bumpXferGenBoth();
        for (&self.blocks) |*set| {
            for (set) |*b| {
                b.valid = false;
                b.pc = tlb_invalid_tag;
            }
        }
        self.code_cursor = 512;
        if (self.available) self.emitTrampoline();
    }

    inline fn bumpXferGenEl0(self: *X86Jit) void {
        self.xfer_gen_el0 +%= 4;
        if (self.xfer_gen_el0 == 0) {
            self.xfer_gen_el0 = 4;
            for (&self.xfer) |*set| {
                set[0].tag_pc = tlb_invalid_tag;
                set[1].tag_pc = tlb_invalid_tag;
            }
        }
    }

    inline fn bumpXferGenBoth(self: *X86Jit) void {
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

    pub inline fn xferIndex(pc: u64) usize {
        return @intCast(((pc >> 2) ^ (pc >> 15)) & xfer_mask);
    }

    inline fn installXfer(self: *X86Jit, pc: u64, el: u2, code_ptr: usize) void {
        const set_idx = xferIndex(pc);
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

    inline fn fillTlb(self: *X86Jit, bank: usize, vpage: u64, pa_base: u64, host_page: [*]u8) void {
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

    fn syncSmpPointers(self: *X86Jit, cpu: *aarch64_cpu.Cpu) void {
        self.seen_epoch = cpu.decoded_epoch;
        self.cur_el = cpu.current_el;
        if (cpu.smpShared()) |shared| {
            const per = &shared.per_cpu[cpu.cpu_index];
            self.smp_active = 1;
            self.smp_epoch_ptr = @intFromPtr(&shared.decoded_epoch.raw);
            self.smp_tlb_req_ptr = @intFromPtr(&per.tlb_request.raw);
            self.smp_stop_ptr = @intFromPtr(&shared.stop.raw);
            self.seen_tlb_req = cpu.smp_tlb_done;
        } else {
            self.smp_active = 0;
        }
    }

    fn lookupOrCompile(self: *X86Jit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) ?usize {
        const el = cpu.current_el;
        const sa_enabled = if (el == 0) ((cpu.sctlr_el1 & (1 << 4)) != 0) else ((cpu.sctlr_el1 & (1 << 3)) != 0);
        const el0_sys_ok = (el >= 1) or ((cpu.sctlr_el1 & ((1 << 14) | (1 << 26))) == ((1 << 14) | (1 << 26)));
        const fpcr_fz = ((cpu.fpcr >> 24) & 1) != 0;
        // Require round-to-nearest (RMode == 0) and DN == 0 when compiling FP inline
        const set_idx: usize = @intCast(((pc >> 2) ^ (pc >> 14)) & (block_sets - 1));
        const set = &self.blocks[set_idx];

        const translation_epoch = cpu.translationEpoch(el);
        for (set) |*b| {
            if (!b.valid or b.pc != pc or b.el != el or b.sa_enabled != sa_enabled or b.el0_sys_ok != el0_sys_ok or b.fpcr_fz != fpcr_fz) continue;
            if (b.cache_epoch != translation_epoch or b.decoded_epoch != cpu.decoded_epoch) {
                switch (revalidateBlock(self, cpu, mem, b)) {
                    .current => {
                        b.cache_epoch = translation_epoch;
                        b.decoded_epoch = cpu.decoded_epoch;
                    },
                    // Keep blocks from other address spaces (e.g. seL4 servers at the same VA).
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

        const hidx: usize = @intCast(((pc >> 2) ^ (pc >> 16)) & (hot_table_size - 1));
        const htag = (pc & ~@as(u64, 3)) | @as(u64, el);
        if (self.hot_tags[hidx] == htag) {
            if (self.hot_counts[hidx] == 0xffff) return null;
            if (self.hot_counts[hidx] < 0xfffe) self.hot_counts[hidx] += 1;
        } else {
            self.hot_tags[hidx] = htag;
            self.hot_counts[hidx] = 1;
        }
        if (self.hot_counts[hidx] < self.hot_threshold) return null;

        if (self.code_cursor + 131072 > self.code_region.len) {
            self.resetCodeBuffer();
        }

        const start_ptr = self.code_region.ptr + self.code_cursor;
        const avail_bytes = self.code_region.len - self.code_cursor;

        enc.CodeRegion.beginWrite();
        const compile_res = compiler.compileRegion(self, cpu, mem, pc, el, sa_enabled, el0_sys_ok, fpcr_fz, start_ptr, avail_bytes) orelse {
            enc.CodeRegion.endWrite(start_ptr, 0);
            if (avail_bytes >= 131072) {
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
        const post_epoch = cpu.translationEpoch(el);
        if (post_epoch != translation_epoch) {
            for (compile_res.vpages[0..compile_res.paddr_count], compile_res.paddrs[0..compile_res.paddr_count]) |va, pa| {
                const mapped = cpu.translateExecutePageNoFault(mem, va) orelse return null;
                if (mapped != pa) return null;
            }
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
            .fpcr_fz = fpcr_fz,
            .valid = true,
            .cache_epoch = post_epoch,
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
        self: *X86Jit,
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        budget: u64,
        exact: bool,
    ) !u64 {
        @setEvalBranchQuota(100_000);
        if (comptime !enabled) return 0;
        var executed: u64 = 0;
        const max_chunk: u64 = if (cpu.smpShared() != null) 16384 else 65536;
        const limit: u64 = @min(budget, max_chunk);
        const enter: EnterFn = @ptrFromInt(self.trampoline_ptr);
        const exact_margin: u64 = 128;

        while (executed < limit and !cpu.power_down and !cpu.wfi_wait and !cpu.irq_window) {
            // The kernel may have returned to EL0 with FP access off.
            if (cpu.el0FpTrapped()) break;
            self.syncSmpPointers(cpu);
            const left_in_limit = limit - executed;
            const can_enter_jit = !exact or left_in_limit > exact_margin;
            if (can_enter_jit) {
                if (self.lookupOrCompile(cpu, mem, cpu.pc)) |code_ptr| {
                    self.syncSmpPointers(cpu);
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
            // Compiled code looks at this itself. A fetch that faults again and again
            // never gets there.
            if (cpu.smpAsked()) break;
        }
        return executed;
    }

    pub fn printStats(self: *const X86Jit, cpu_index: u32, writer: *std.Io.Writer) !void {
        const total = self.stats.jit_insns + self.stats.interp_insns;
        const pct = if (total > 0) 100.0 * @as(f64, @floatFromInt(self.stats.jit_insns)) / @as(f64, @floatFromInt(total)) else 0.0;
        try writer.print(
            "tinyarm-x86-jit[cpu{d}]: caps=0x{x} compiled={d} (fail={d}, {d} B, {d} blks, {d} insns, resets={d}) jit={d} ({d:.1}%) interp={d} entries={d} fallback={d} fp_hlp={d} ld_slow={d} st_slow={d} tlb_flush={d}(pg={d}) code_flush={d}\n",
            .{
                cpu_index,
                @as(u16, @bitCast(self.caps)),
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
                self.stats.fp_helper_calls,
                self.stats.load_slow_calls,
                self.stats.store_slow_calls,
                self.stats.tlb_flushes,
                self.stats.tlb_page_flushes,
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
            if (e.count == 0 or printed >= 12) break;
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

fn revalidateBlock(jit: *X86Jit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, b: *const BlockEntry) Revalidation {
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

fn signalFault(jit: *X86Jit, pc: u64) u64 {
    jit.exit_pc = pc;
    jit.exit_reason = ExitReason.fault;
    jit.faulted = 1;
    return 0;
}

fn helperStepOne(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *X86Jit, pc: u64, insn: u32) callconv(.c) i64 {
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
        return if (taken) 1 else 2;
    };
    cpu.insn_counter = cnt_before;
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

/// Fast zero-fetch FP/AdvSIMD helper for rare/complex NEON or SHA instructions:
/// skips instruction fetch & I-TLB entirely!
fn helperFpSimd(cpu: *aarch64_cpu.Cpu, jit: *X86Jit, pc: u64, insn: u32) callconv(.c) i64 {
    jit.stats.fp_helper_calls += 1;
    const mem: *memory.MachineMemory = @ptrFromInt(jit.mem_ptr);
    cpu.pc = pc +% 4;
    if (cpu.execFpSimdDirect(mem, insn, pc)) {
        return 0;
    }
    return helperStepOne(cpu, mem, jit, pc, insn);
}

fn helperReadCntvct(cpu: *aarch64_cpu.Cpu) callconv(.c) u64 {
    return cpu.readGenericTimerCounter();
}

fn helperLoadSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *X86Jit, addr: u64, meta: u64) callconv(.c) u64 {
    jit.stats.load_slow_calls += 1;
    const size_log2: u2 = @truncate(meta & 3);
    const signed: bool = (meta & 4) != 0;
    const is64: bool = (meta & 8) != 0;
    const pc = jit.exit_pc;
    const bank: usize = @as(usize, @intFromBool(cpu.current_el != 0)) * 2;
    const bytes: u64 = @as(u64, 1) << size_log2;

    if ((addr & 0xfff) + bytes <= 4096) {
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlb(bank, addr & ~@as(u64, 0xfff), 0, host_page);
            const off: usize = @intCast(addr & 0xfff);
            return switch (size_log2) {
                0 => if (!signed) host_page[off] else if (is64) @bitCast(@as(i64, @as(i8, @bitCast(host_page[off])))) else @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(host_page[off]))))),
                1 => blk: {
                    const v = std.mem.readInt(u16, host_page[off..][0..2], .little);
                    break :blk if (!signed) v else if (is64) @bitCast(@as(i64, @as(i16, @bitCast(v)))) else @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(v)))));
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
            const b8: u8 = @truncate(v);
            break :blk if (!signed) v else if (is64) @bitCast(@as(i64, @as(i8, @bitCast(b8)))) else @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(b8)))));
        },
        1 => blk: {
            const v = cpu.jitLoad(mem, u16, addr) catch return signalFault(jit, pc);
            const h16: u16 = @truncate(v);
            break :blk if (!signed) v else if (is64) @bitCast(@as(i64, @as(i16, @bitCast(h16)))) else @as(u32, @bitCast(@as(i32, @as(i16, @bitCast(h16)))));
        },
        2 => blk: {
            const v = cpu.jitLoad(mem, u32, addr) catch return signalFault(jit, pc);
            break :blk if (signed) @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v)))))) else v;
        },
        3 => cpu.jitLoad(mem, u64, addr) catch return signalFault(jit, pc),
    };
}

fn helperStoreSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *X86Jit, addr: u64, val: u64, meta: u64) callconv(.c) i64 {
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

fn helperLd128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *X86Jit, addr: u64, dst_ptr: usize) callconv(.c) i64 {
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

fn helperSt128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *X86Jit, addr: u64, src_ptr: usize) callconv(.c) i64 {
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

fn helperDcZvaSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *X86Jit, addr: u64) callconv(.c) i64 {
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

fn helperTlbFill(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *X86Jit, addr: u64, meta: u64) callconv(.c) usize {
    const is_write = (meta & 1) != 0;
    const bytes = meta >> 1;
    if (is_write) jit.stats.store_slow_calls += 1 else jit.stats.load_slow_calls += 1;
    if ((addr & 0xfff) + bytes > 4096) return 0;
    const el_idx: usize = @intFromBool(cpu.current_el != 0);
    const vpage = addr & ~@as(u64, 0xfff);
    const off: usize = @intCast(addr & 0xfff);
    if (is_write) {
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlb(el_idx * 2 + 1, vpage, res.paddr_base, res.host_page);
                return @intFromPtr(res.host_page) + off;
            }
        }
    } else {
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlb(el_idx * 2, vpage, 0, host_page);
            return @intFromPtr(host_page) + off;
        }
    }
    return 0;
}

const crc32_ieee_table: [8][256]u32 = blk: {
    @setEvalBranchQuota(100_000);
    const poly: u32 = 0xEDB8_8320;
    var t: [8][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| {
            c = if ((c & 1) != 0) (c >> 1) ^ poly else (c >> 1);
        }
        t[0][i] = c;
    }
    for (1..8) |s| {
        for (0..256) |i| {
            t[s][i] = (t[s - 1][i] >> 8) ^ t[0][t[s - 1][i] & 0xff];
        }
    }
    break :blk t;
};

/// Slicing-by-8 IEEE 802.3 CRC32 (`CRC32B/H/W/X` - polynomial `0x04C11DB7`, bit-reflected `0xEDB88320`).
fn helperCrc32Ieee(acc: u32, val: u64, size_log2: u32) callconv(.c) u64 {
    return switch (@as(u2, @truncate(size_log2))) {
        0 => (acc >> 8) ^ crc32_ieee_table[0][(acc ^ @as(u32, @truncate(val))) & 0xff],
        1 => blk: {
            const c = acc ^ (@as(u32, @truncate(val)) & 0xffff);
            break :blk (c >> 16) ^ crc32_ieee_table[1][c & 0xff] ^ crc32_ieee_table[0][(c >> 8) & 0xff];
        },
        2 => blk: {
            const c = acc ^ @as(u32, @truncate(val));
            break :blk crc32_ieee_table[3][c & 0xff] ^
                crc32_ieee_table[2][(c >> 8) & 0xff] ^
                crc32_ieee_table[1][(c >> 16) & 0xff] ^
                crc32_ieee_table[0][(c >> 24) & 0xff];
        },
        3 => blk: {
            const lo: u32 = acc ^ @as(u32, @truncate(val));
            const hi: u32 = @truncate(val >> 32);
            break :blk crc32_ieee_table[7][lo & 0xff] ^
                crc32_ieee_table[6][(lo >> 8) & 0xff] ^
                crc32_ieee_table[5][(lo >> 16) & 0xff] ^
                crc32_ieee_table[4][(lo >> 24) & 0xff] ^
                crc32_ieee_table[3][hi & 0xff] ^
                crc32_ieee_table[2][(hi >> 8) & 0xff] ^
                crc32_ieee_table[1][(hi >> 16) & 0xff] ^
                crc32_ieee_table[0][(hi >> 24) & 0xff];
        },
    };
}
