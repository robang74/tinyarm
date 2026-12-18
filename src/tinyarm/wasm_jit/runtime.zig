//! Per-CPU Browser WebAssembly JIT runtime (`WasmJit`).
//!
//! Manages:
//! - Direct-mapped 16,384-entry read/write SoftTLBs (`tlb_r`, `tlb_w`) with
//!   O(dirty) fill-log flushing and code-page write exclusion for exact SMC.
//! - 2-way 1,024-set inter-module transfer cache (`xfer`) + 16-entry RAS for
//!   `return_call_indirect` region chaining without returning to Zig.
//! - 4-way compiled region directory backed by a pre-grown pool of 2,048 slots
//!   in `__indirect_function_table` (zero table growth, per-CPU isolated).
//! - Exact SMP compile windows (`per.running = 0` during JS/V8 compile) so
//!   compiling never blocks peer-core TLB/I-cache shootdowns.
//! - Exact slow-path & fallback helpers callable via `call_indirect` from
//!   compiled Wasm modules.
const std = @import("std");
const builtin = @import("builtin");
const cpu_profile_options = @import("cpu_profile_options");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const memory = @import("../memory.zig");
const smp = @import("../smp.zig");
const compiler = @import("compiler.zig");

pub const enabled = cpu_profile_options.wasm_jit_enabled and builtin.target.cpu.arch == .wasm32;

pub const cap_enabled: u32 = 1 << 0;
pub const cap_simd128: u32 = 1 << 1;
pub const cap_tail_call: u32 = 1 << 2;
pub const cap_relaxed_fma: u32 = 1 << 3;
pub const cap_wide_mul: u32 = 1 << 4;
pub const cap_shared_mem: u32 = 1 << 5;

pub const tlb_bits: u6 = 14;
pub const tlb_size: usize = 1 << tlb_bits;
pub const tlb_mask: u64 = tlb_size - 1;
pub const tlb_invalid_tag: u64 = std.math.maxInt(u64);
pub const dirty_log_cap: usize = 512;

pub const xfer_bits: u6 = 12;
pub const xfer_sets: usize = 1 << xfer_bits;
pub const xfer_mask: u64 = xfer_sets - 1;

pub const ras_size: usize = 16;
pub const block_sets: usize = 2048;
pub const block_ways: usize = 4;
pub const hot_table_size: usize = 4096;
pub const jit_slot_pool_size: u32 = 8192;

pub const hot_threshold_default: u16 = 32;

pub const ExitReason = struct {
    pub const budget: u32 = 0;
    pub const branch_miss: u32 = 1;
    pub const fallback_exit: u32 = 2;
    pub const fault: u32 = 3;
    pub const smp_event: u32 = 4;
    pub const uncompiled: u32 = 5;
};

pub const TlbEntry = extern struct {
    tag: u64 = tlb_invalid_tag,
    delta: i64 = 0,
};

pub const XferEntry = extern struct {
    tag_pc: u64 = tlb_invalid_tag,
    table_idx: u32 = 0,
    el_gen: u32 = 0,
};

pub const BlockEntry = struct {
    pc: u64 = tlb_invalid_tag,
    table_idx: u32 = 0,
    slot_offset: u16 = 0,
    mode_bits: u8 = 0, // [1:0]=el, [2]=sa, [3]=uci, [4]=uct, [5]=fpcr_zero
    valid: bool = false,
    cache_epoch: u64 = 0,
    decoded_epoch: u64 = 0,
    paddr_count: u8 = 0,
    paddrs: [compiler.max_code_pages]u64 = @splat(0),
};

pub const HelperIndices = extern struct {
    step_one: u32 = 0,
    load_slow: u32 = 0,
    store_slow: u32 = 0,
    ld128_slow: u32 = 0,
    st128_slow: u32 = 0,
    dc_zva_slow: u32 = 0,
    fill_tlb: u32 = 0,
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
    exits_budget: u64 = 0,
    exits_branch: u64 = 0,
    exits_fault: u64 = 0,
    exits_fallback: u64 = 0,
    exits_smp: u64 = 0,
    op_hist: [64]OpHistEntry = @splat(.{}),

    pub fn recordFallbackOp(self: *Stats, insn: u32) void {
        self.fallback_calls += 1;
        // Group by top 11 bits + bits 15..10 to distinguish A64 op families cleanly.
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

const host_api = if (enabled) struct {
    extern "tinyarm_host" fn tinyarm_jit_caps() u32;
    extern "tinyarm_host" fn tinyarm_jit_init_slots(count: u32) i32;
    extern "tinyarm_host" fn tinyarm_jit_compile(wasm_ptr: [*]const u8, wasm_len: u32, table_slot: u32) i32;
    extern "tinyarm_host" fn tinyarm_jit_free(table_slot: u32) void;
} else struct {
    fn tinyarm_jit_caps() u32 { return 0; }
    fn tinyarm_jit_init_slots(_: u32) i32 { return -1; }
    fn tinyarm_jit_compile(_: [*]const u8, _: u32, _: u32) i32 { return -1; }
    fn tinyarm_jit_free(_: u32) void {}
};

pub const RegionFn = *const fn (*aarch64_cpu.Cpu, *memory.MachineMemory, *WasmJit, i32) callconv(.c) i32;

pub const WasmJit = struct {
    // Hot fields placed first so Wasm load/store offsets from `jit` are small.
    exit_pc: u64 = 0,
    exit_reason: u32 = 0,
    exit_insn: u32 = 0,
    faulted: u32 = 0,
    xfer_gen: u32 = 1, // shifted left by 2; low 2 bits hold EL!
    ras_sp: u32 = 0,
    smp_active: u32 = 0,
    smp_epoch_ptr: u32 = 0,
    smp_tlb_req_ptr: u32 = 0,
    smp_irq_sig_ptr: u32 = 0,
    smp_stop_ptr: u32 = 0,
    seen_epoch: u64 = 1,
    seen_tlb_req: u64 = 0,
    seen_cache_epoch: u64 = 0,
    cur_el: u32 = 0,
    last_mode_bits: u8 = 0xff,
    helpers: HelperIndices = .{},
    temp_v128: [16]u8 align(16) = @splat(0),

    ras_pc: [ras_size]u64 = @splat(tlb_invalid_tag),
    ras_idx: [ras_size]u32 = @splat(0),

    xfer: [xfer_sets][2]XferEntry = @splat(@splat(.{})),
    tlb_r: [tlb_size]TlbEntry = @splat(.{}),
    tlb_w: [tlb_size]TlbEntry = @splat(.{}),

    dirty_r: [dirty_log_cap]u16 = @splat(0),
    dirty_r_len: u32 = 0,
    dirty_r_overflow: bool = false,
    dirty_w: [dirty_log_cap]u16 = @splat(0),
    dirty_w_len: u32 = 0,
    dirty_w_overflow: bool = false,

    caps: u32 = 0,
    base_slot: u32 = 0,
    slot_count: u32 = 0,
    next_slot_cursor: u32 = 0,
    slot_owner_set: [jit_slot_pool_size]u16 = @splat(0xffff),
    slot_owner_way: [jit_slot_pool_size]u8 = @splat(0),
    hot_threshold: u16 = hot_threshold_default,
    stats_enabled: bool = false,
    allocator: std.mem.Allocator = undefined,

    blocks: [block_sets][block_ways]BlockEntry = @splat(@splat(.{})),
    set_rr: [block_sets]u8 = @splat(0),
    hot_tags: [hot_table_size]u64 = @splat(tlb_invalid_tag),
    hot_counts: [hot_table_size]u16 = @splat(0),

    emit_buf: [196608]u8 = undefined,
    stats: Stats = .{},

    pub fn create(allocator: std.mem.Allocator) !*WasmJit {
        const self = try allocator.create(WasmJit);
        self.* = .{
            .allocator = allocator,
        };
        if (comptime enabled) {
            self.caps = host_api.tinyarm_jit_caps();
            if ((self.caps & cap_enabled) != 0) {
                const base = host_api.tinyarm_jit_init_slots(jit_slot_pool_size);
                if (base >= 0) {
                    self.base_slot = @intCast(base);
                    self.slot_count = jit_slot_pool_size;
                } else {
                    self.caps = 0;
                }
            }
            self.helpers = .{
                .step_one = @intCast(@intFromPtr(&helperStepOne)),
                .load_slow = @intCast(@intFromPtr(&helperLoadSlow)),
                .store_slow = @intCast(@intFromPtr(&helperStoreSlow)),
                .ld128_slow = @intCast(@intFromPtr(&helperLd128Slow)),
                .st128_slow = @intCast(@intFromPtr(&helperSt128Slow)),
                .dc_zva_slow = @intCast(@intFromPtr(&helperDcZvaSlow)),
                .fill_tlb = @intCast(@intFromPtr(&helperFillTlb)),
            };
        }
        return self;
    }

    pub fn destroy(self: *WasmJit) void {
        if (comptime enabled) {
            if (self.slot_count > 0) {
                for (0..self.slot_count) |i| {
                    if (self.slot_owner_set[i] != 0xffff) {
                        host_api.tinyarm_jit_free(self.base_slot + @as(u32, @intCast(i)));
                    }
                }
            }
        }
        self.allocator.destroy(self);
    }

    pub inline fn isAvailable(self: *const WasmJit) bool {
        return (self.caps & cap_enabled) != 0 and self.slot_count > 0;
    }

    pub fn flushTlb(self: *WasmJit) void {
        self.stats.tlb_flushes += 1;
        if (self.dirty_r_overflow) {
            for (&self.tlb_r) |*e| e.tag = tlb_invalid_tag;
            self.dirty_r_overflow = false;
            self.dirty_r_len = 0;
        } else {
            for (self.dirty_r[0..self.dirty_r_len]) |idx| {
                self.tlb_r[idx].tag = tlb_invalid_tag;
            }
            self.dirty_r_len = 0;
        }
        if (self.dirty_w_overflow) {
            for (&self.tlb_w) |*e| e.tag = tlb_invalid_tag;
            self.dirty_w_overflow = false;
            self.dirty_w_len = 0;
        } else {
            for (self.dirty_w[0..self.dirty_w_len]) |idx| {
                self.tlb_w[idx].tag = tlb_invalid_tag;
            }
            self.dirty_w_len = 0;
        }
        // Code mappings may have changed; bump xfer_gen so cross-region chains re-validate.
        self.bumpXferGen();
    }

    pub fn flushTlbPage(self: *WasmJit, vpage: u64) void {
        const idx: usize = @intCast((vpage >> 12) & tlb_mask);
        self.tlb_r[idx].tag = tlb_invalid_tag;
        self.tlb_w[idx].tag = tlb_invalid_tag;
        self.bumpXferGen();
    }

    pub fn flushWriteTlb(self: *WasmJit) void {
        if (self.dirty_w_overflow) {
            for (&self.tlb_w) |*e| e.tag = tlb_invalid_tag;
            self.dirty_w_overflow = false;
            self.dirty_w_len = 0;
        } else {
            for (self.dirty_w[0..self.dirty_w_len]) |idx| {
                self.tlb_w[idx].tag = tlb_invalid_tag;
            }
            self.dirty_w_len = 0;
        }
    }

    pub fn invalidateCode(self: *WasmJit) void {
        self.stats.code_flushes += 1;
        self.bumpXferGen();
        self.clearRas();
    }

    pub fn resetAll(self: *WasmJit) void {
        self.flushTlb();
        self.invalidateCode();
        for (&self.blocks) |*set| {
            for (set) |*b| {
                if (b.valid) {
                    const slot_off = b.slot_offset;
                    if (slot_off < self.slot_count and self.slot_owner_set[slot_off] != 0xffff) {
                        host_api.tinyarm_jit_free(self.base_slot + slot_off);
                        self.slot_owner_set[slot_off] = 0xffff;
                    }
                    b.valid = false;
                    b.pc = tlb_invalid_tag;
                }
            }
        }
        @memset(&self.hot_tags, tlb_invalid_tag);
        @memset(&self.hot_counts, 0);
    }

    inline fn clearRas(self: *WasmJit) void {
        @memset(&self.ras_pc, tlb_invalid_tag);
        self.ras_sp = 0;
    }

    inline fn bumpXferGen(self: *WasmJit) void {
        self.xfer_gen +%= 4;
        if (self.xfer_gen == 0) {
            self.xfer_gen = 4;
            for (&self.xfer) |*set| {
                set[0].tag_pc = tlb_invalid_tag;
                set[1].tag_pc = tlb_invalid_tag;
            }
        }
        self.clearRas();
    }

    inline fn installXfer(self: *WasmJit, pc: u64, el: u2, table_idx: u32) void {
        const set_idx: usize = @intCast(((pc >> 2) ^ (pc >> 14)) & xfer_mask);
        const set = &self.xfer[set_idx];
        const el_gen = self.xfer_gen | @as(u32, el);
        if (set[0].tag_pc == pc and set[0].el_gen == el_gen) {
            set[0].table_idx = table_idx;
            return;
        }
        if (set[1].tag_pc == pc and set[1].el_gen == el_gen) {
            set[1].table_idx = table_idx;
            return;
        }
        // Replace stale way first, else alternate way 0 / 1.
        const way: usize = if (set[0].el_gen != el_gen) 0 else if (set[1].el_gen != el_gen) 1 else @intCast((pc >> 12) & 1);
        set[way] = .{
            .tag_pc = pc,
            .table_idx = table_idx,
            .el_gen = el_gen,
        };
    }

    inline fn fillTlbR(self: *WasmJit, vpage: u64, el: u2, host_page: [*]u8) void {
        const idx: usize = @intCast((vpage >> 12) & tlb_mask);
        const tag = (vpage >> 12) | (@as(u64, el) << 52);
        const delta: i64 = @as(i64, @intCast(@intFromPtr(host_page))) -% @as(i64, @bitCast(vpage));
        if (self.tlb_r[idx].tag == tlb_invalid_tag) {
            if (self.dirty_r_len < dirty_log_cap) {
                self.dirty_r[self.dirty_r_len] = @intCast(idx);
                self.dirty_r_len += 1;
            } else {
                self.dirty_r_overflow = true;
            }
        }
        self.tlb_r[idx] = .{ .tag = tag, .delta = delta };
    }

    inline fn fillTlbW(self: *WasmJit, vpage: u64, el: u2, host_page: [*]u8) void {
        const idx: usize = @intCast((vpage >> 12) & tlb_mask);
        const tag = (vpage >> 12) | (@as(u64, el) << 52);
        const delta: i64 = @as(i64, @intCast(@intFromPtr(host_page))) -% @as(i64, @bitCast(vpage));
        if (self.tlb_w[idx].tag == tlb_invalid_tag) {
            if (self.dirty_w_len < dirty_log_cap) {
                self.dirty_w[self.dirty_w_len] = @intCast(idx);
                self.dirty_w_len += 1;
            } else {
                self.dirty_w_overflow = true;
            }
        }
        self.tlb_w[idx] = .{ .tag = tag, .delta = delta };
    }

    fn syncSmpPointers(self: *WasmJit, cpu: *aarch64_cpu.Cpu) void {
        self.seen_epoch = cpu.decoded_epoch;
        self.seen_cache_epoch = cpu.cache_epoch;
        self.cur_el = cpu.current_el;
        if (cpu.smpShared()) |shared| {
            const per = &shared.per_cpu[cpu.cpu_index];
            self.smp_active = 1;
            self.smp_epoch_ptr = @intCast(@intFromPtr(&shared.decoded_epoch.raw));
            self.smp_tlb_req_ptr = @intCast(@intFromPtr(&per.tlb_request.raw));
            self.smp_irq_sig_ptr = @intCast(@intFromPtr(&shared.gic.signal[cpu.cpu_index].raw));
            self.smp_stop_ptr = @intCast(@intFromPtr(&shared.stop.raw));
            self.seen_tlb_req = cpu.smp_tlb_done;
        } else {
            self.smp_active = 0;
        }
    }

    fn allocTableSlot(self: *WasmJit, owner_set: u16, owner_way: u8) u16 {
        const slot_off: u16 = @intCast(self.next_slot_cursor);
        self.next_slot_cursor = (self.next_slot_cursor + 1) % self.slot_count;
        const prev_set = self.slot_owner_set[slot_off];
        if (prev_set != 0xffff) {
            const prev_way = self.slot_owner_way[slot_off];
            const prev = &self.blocks[prev_set][prev_way];
            if (prev.valid and prev.slot_offset == slot_off) {
                prev.valid = false;
                prev.pc = tlb_invalid_tag;
                self.bumpXferGen();
            }
            host_api.tinyarm_jit_free(self.base_slot + slot_off);
        }
        self.slot_owner_set[slot_off] = owner_set;
        self.slot_owner_way[slot_off] = owner_way;
        return slot_off;
    }

    inline fn currentModeBits(cpu: *const aarch64_cpu.Cpu) u8 {
        const el: u8 = cpu.current_el;
        const sa: u8 = if (el == 0)
            @intFromBool((cpu.sctlr_el1 & (1 << 4)) != 0)
        else
            @intFromBool((cpu.sctlr_el1 & (1 << 3)) != 0);
        const uci: u8 = @intFromBool(el >= 1 or (cpu.sctlr_el1 & (1 << 26)) != 0);
        const uct: u8 = @intFromBool(el >= 1 or (cpu.sctlr_el1 & (1 << 15)) != 0);
        const fpcr_z: u8 = @intFromBool(cpu.fpcr == 0);
        return el | (sa << 2) | (uci << 3) | (uct << 4) | (fpcr_z << 5);
    }

    fn lookupOrCompile(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) ?u32 {
        const el = cpu.current_el;
        const mode_bits = currentModeBits(cpu);
        if (mode_bits != self.last_mode_bits) {
            self.last_mode_bits = mode_bits;
            self.bumpXferGen();
        }
        const sa_enabled = (mode_bits & (1 << 2)) != 0;
        const uci_enabled = (mode_bits & (1 << 3)) != 0;
        const uct_enabled = (mode_bits & (1 << 4)) != 0;
        const fpcr_zero = (mode_bits & (1 << 5)) != 0;
        const set_idx: usize = @intCast((pc >> 2) & (block_sets - 1));
        const set = &self.blocks[set_idx];

        // 1. Check compiled region directory (4-way set-associative).
        for (set) |*b| {
            if (!b.valid or b.pc != pc or b.mode_bits != mode_bits) continue;
            if (b.cache_epoch == cpu.cache_epoch and b.decoded_epoch == cpu.decoded_epoch) {
                self.installXfer(pc, el, b.table_idx);
                return b.table_idx;
            }
            // Revalidate across TLB/code epoch changes: check every physical page
            // still maps to the same VA with no newer code_write_epoch!
            if (revalidateBlock(self, cpu, mem, b)) {
                b.cache_epoch = cpu.cache_epoch;
                b.decoded_epoch = cpu.decoded_epoch;
                self.installXfer(pc, el, b.table_idx);
                return b.table_idx;
            }
            // Stale: invalidate this entry.
            const slot_off = b.slot_offset;
            if (slot_off < self.slot_count and self.slot_owner_set[slot_off] == set_idx) {
                host_api.tinyarm_jit_free(self.base_slot + slot_off);
                self.slot_owner_set[slot_off] = 0xffff;
            }
            b.valid = false;
            b.pc = tlb_invalid_tag;
        }

        // 2. Count hotness before compiling so cold one-shot code stays in interpreter.
        const hidx: usize = @intCast((pc >> 2) & (hot_table_size - 1));
        const htag = (pc & ~@as(u64, 3)) | @as(u64, el);
        if (self.hot_tags[hidx] == htag) {
            if (self.hot_counts[hidx] == 0xffff) return null; // sticky compile-failure blacklist
            self.hot_counts[hidx] +|= 1;
        } else {
            self.hot_tags[hidx] = htag;
            self.hot_counts[hidx] = 1;
        }
        if (self.hot_counts[hidx] < self.hot_threshold) return null;

        // 3. Compile multi-block AArch64 region to Wasm32!
        var compile_res = compiler.compileRegion(self, cpu, mem, pc, el, sa_enabled, uci_enabled, uct_enabled, fpcr_zero) orelse {
            self.stats.compiles_fail += 1;
            // Sticky blacklist this PC so we never waste CPU re-failing every N steps.
            self.hot_counts[hidx] = 0xffff;
            return null;
        };

        // Mark every physical code page touched by this region in `code_page_bits`
        // AND ONLY flush `tlb_w` when a genuinely NEW page is tracked (avoids 6,000+ redundant flushes!).
        var newly_tracked = false;
        for (compile_res.paddrs[0..compile_res.paddr_count]) |pa_page| {
            if (cpu.trackDecodedCodePage(pa_page)) newly_tracked = true;
        }
        if (newly_tracked) {
            self.flushWriteTlb();
        }

        // Choose victim way & table slot.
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
            const old = &set[way];
            if (old.valid) {
                const old_off = old.slot_offset;
                if (old_off < self.slot_count and self.slot_owner_set[old_off] == set_idx and self.slot_owner_way[old_off] == way) {
                    host_api.tinyarm_jit_free(self.base_slot + old_off);
                    self.slot_owner_set[old_off] = 0xffff;
                }
                old.valid = false;
                self.bumpXferGen();
            }
        }

        const slot_off = self.allocTableSlot(@intCast(set_idx), @intCast(way));
        const table_idx = self.base_slot + slot_off;

        // SMP compile window: mark core as not running guest code during JS/V8
        // compilation so peer cores' TLB/code shootdowns never stall on us!
        const shared = cpu.smpShared();
        if (shared) |sh| sh.beginHostWait(cpu.cpu_index);
        const rc = host_api.tinyarm_jit_compile(self.emit_buf[0..compile_res.wasm_len].ptr, @intCast(compile_res.wasm_len), table_idx);
        if (shared) |sh| {
            sh.endHostWait(cpu.cpu_index);
            cpu.smpServiceTlb();
            cpu.smpSyncDecodedEpoch();
        }
        if (rc < 0) {
            self.slot_owner_set[slot_off] = 0xffff;
            self.stats.compiles_fail += 1;
            self.hot_counts[hidx] = 0xffff;
            return null;
        }

        // If another core modified code while we compiled, discard cleanly.
        if (!compilePagesStillFresh(cpu, compile_res.paddrs[0..compile_res.paddr_count], compile_res.start_decoded_epoch)) {
            host_api.tinyarm_jit_free(table_idx);
            self.slot_owner_set[slot_off] = 0xffff;
            return null;
        }

        set[way] = .{
            .pc = pc,
            .table_idx = table_idx,
            .slot_offset = slot_off,
            .mode_bits = mode_bits,
            .valid = true,
            .cache_epoch = cpu.cache_epoch,
            .decoded_epoch = cpu.decoded_epoch,
            .paddr_count = compile_res.paddr_count,
            .paddrs = compile_res.paddrs,
        };
        self.installXfer(pc, el, table_idx);
        self.stats.compiles_ok += 1;
        self.stats.compile_bytes += compile_res.wasm_len;
        self.stats.compile_blocks += compile_res.block_count;
        self.stats.compile_insns += compile_res.insn_count;
        return table_idx;
    }

    /// Executes up to `budget` guest instructions, combining compiled Wasm
    /// regions (with `return_call_indirect` chaining) and interpreter warmup.
    pub fn runChunk(
        self: *WasmJit,
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        budget: u64,
    ) !u64 {
        if (comptime !enabled) return 0;
        var executed: u64 = 0;
        const max_chunk: u64 = if (cpu.smpShared() != null) 32768 else 262144;
        const limit: u64 = @min(budget, max_chunk);

        while (executed < limit and !cpu.power_down and !cpu.wfi_wait and !cpu.irq_window) {
            self.syncSmpPointers(cpu);
            // Only enter JIT when FP traps are not active (standard FPCR check is per-op).
            if (self.lookupOrCompile(cpu, mem, cpu.pc)) |table_idx| {
                const rem: i32 = @intCast(limit - executed);
                self.syncSmpPointers(cpu);
                self.faulted = 0;
                self.exit_reason = ExitReason.budget;
                self.exit_pc = cpu.pc;
                self.stats.jit_entries += 1;

                const func: RegionFn = @ptrFromInt(table_idx);
                const left = func(cpu, mem, self, rem);
                const ran: u64 = @intCast(@max(rem - left, 0));
                if (ran > 0) {
                    cpu.insn_counter +%= ran;
                    executed += ran;
                    self.stats.jit_insns += ran;
                }
                if (self.exit_reason == ExitReason.fault) {
                    self.stats.exits_fault += 1;
                    // Exact pre-instruction architectural state was spilled to
                    // `cpu` with `cpu.pc == faulting_pc`; re-execute that one
                    // instruction through the reference path for 100% exact
                    // Data Abort / Alignment / Permission / SMC handling.
                    cpu.pc = self.exit_pc;
                    try cpu.stepInstructionHot(mem);
                    executed += 1;
                    self.stats.interp_insns += 1;
                    break;
                }
                if (self.exit_reason == ExitReason.smp_event) {
                    self.stats.exits_smp += 1;
                    break;
                }
                if (self.exit_reason == ExitReason.fallback_exit) {
                    self.stats.exits_fallback += 1;
                    break;
                }
                if (self.exit_reason == ExitReason.budget) {
                    self.stats.exits_budget += 1;
                } else {
                    self.stats.exits_branch += 1;
                }
                // For `branch_miss` / `uncompiled`, continue the loop to look up
                // or interpret the target PC without leaving runChunk!
                continue;
            }

            // Cold block: run one decoded block or one instruction in interpreter.
            const rem_u32: u32 = @intCast(@min(limit - executed, 64));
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

    pub fn printStats(self: *const WasmJit, cpu_index: u32, writer: *std.Io.Writer) !void {
        const total = self.stats.jit_insns + self.stats.interp_insns;
        const pct = if (total > 0) 100.0 * @as(f64, @floatFromInt(self.stats.jit_insns)) / @as(f64, @floatFromInt(total)) else 0.0;
        try writer.print(
            "tinyarm-wasm-jit[cpu{d}]: caps=0x{x} compiled={d} (fail={d}, {d} B, {d} blks, {d} insns) jit={d} ({d:.1}%) interp={d} entries={d} exits(bud={d} br={d} flt={d} fb={d} smp={d}) fallback={d} ld_slow={d} st_slow={d} tlb_flush={d} code_flush={d}\n",
            .{
                cpu_index,
                self.caps,
                self.stats.compiles_ok,
                self.stats.compiles_fail,
                self.stats.compile_bytes,
                self.stats.compile_blocks,
                self.stats.compile_insns,
                self.stats.jit_insns,
                pct,
                self.stats.interp_insns,
                self.stats.jit_entries,
                self.stats.exits_budget,
                self.stats.exits_branch,
                self.stats.exits_fault,
                self.stats.exits_fallback,
                self.stats.exits_smp,
                self.stats.fallback_calls,
                self.stats.load_slow_calls,
                self.stats.store_slow_calls,
                self.stats.tlb_flushes,
                self.stats.code_flushes,
            },
        );
        // Print top 10 fallback opcodes for trace-driven optimization.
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

fn revalidateBlock(jit: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, b: *const BlockEntry) bool {
    // Check that none of the physical code pages have been written since compile.
    for (b.paddrs[0..b.paddr_count]) |pa| {
        if (cpu.codeWriteEpochFor(pa) > b.decoded_epoch) return false;
    }
    // Verify the entry PC still translates to the same physical page!
    const pa0 = cpu.translateExecutePageNoFault(mem, b.pc) orelse return false;
    if (b.paddr_count == 0 or pa0 != b.paddrs[0]) return false;
    // For multi-page regions, flush conservatively on TLB/cache_epoch change.
    if (b.paddr_count > 1 and b.cache_epoch != cpu.cache_epoch) return false;
    // Re-mark code pages in case a concurrent flush cleared the bit.
    var remarked = false;
    for (b.paddrs[0..b.paddr_count]) |pa| {
        if (cpu.trackDecodedCodePage(pa)) remarked = true;
    }
    if (remarked) jit.flushWriteTlb();
    return true;
}

// ---- Indirect-call helpers invoked directly from compiled Wasm regions ------

/// Meta word encoding for load/store slow helpers:
/// bits 1..0 = size log2 (0=1B, 1=2B, 2=4B, 3=8B)
/// bit  2    = signed extend (loads only)
/// bit  3    = atomic acquire/release (for loads/stores)
/// bits 31..4 = instruction PC offset from region entry? No, we pass exact `exit_pc` via jit!
fn helperStepOne(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64, insn: u32) callconv(.c) i32 {
    const jit = cpu.wasm_jit.?;
    const el_before = cpu.current_el;
    const cache_before = cpu.cache_epoch;
    const dec_before = cpu.decoded_epoch;
    const fpcr_before = cpu.fpcr;
    const sctlr_before = cpu.sctlr_el1;
    const cnt_before = cpu.insn_counter;
    jit.stats.recordFallbackOp(insn);
    cpu.pc = pc;
    cpu.stepInstructionHot(mem) catch |err| {
        cpu.insn_counter = cnt_before;
        if (!cpu.tryTakeSyncException(mem, pc, err)) {
            cpu.power_down = true;
        }
        jit.exit_pc = cpu.pc;
        jit.exit_reason = ExitReason.fallback_exit;
        return 1;
    };
    cpu.insn_counter = cnt_before;
    if (cpu.pc == pc +% 4 and
        !cpu.power_down and
        !cpu.wfi_wait and
        !cpu.irq_window and
        cpu.current_el == el_before and
        cpu.cache_epoch == cache_before and
        cpu.decoded_epoch == dec_before and
        cpu.fpcr == fpcr_before and
        cpu.sctlr_el1 == sctlr_before)
    {
        return 0;
    }
    jit.exit_pc = cpu.pc;
    jit.exit_reason = ExitReason.fallback_exit;
    return 1;
}

/// Populate `tlb_r` (`is_write == 0`) or `tlb_w` (`is_write != 0`) for the 4 KiB
/// page containing `addr`. Returns 1 if the page is now mapped in SoftTLB (RAM
/// and, for writes, not a tracked code page), or 0 if caller must fault-exit.
fn helperFillTlb(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, is_write: i32) callconv(.c) i32 {
    if (is_write == 0) {
        jit.stats.load_slow_calls += 1;
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlbR(addr & ~@as(u64, 0xfff), cpu.current_el, host_page);
            return 1;
        }
        return 0;
    } else {
        jit.stats.store_slow_calls += 1;
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlbW(addr & ~@as(u64, 0xfff), cpu.current_el, res.host_page);
                return 1;
            }
        }
        return 0;
    }
}

fn signalFaultToReexec(jit: *WasmJit, pc: u64) u64 {
    jit.exit_pc = pc;
    jit.exit_reason = ExitReason.fault;
    jit.faulted = 1;
    return 0;
}

fn helperLoadSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, meta: u32) callconv(.c) u64 {
    jit.stats.load_slow_calls += 1;
    const size_log2: u2 = @truncate(meta & 3);
    const signed: bool = (meta & 4) != 0;
    const pc = jit.exit_pc;

    // Fast RAM SoftTLB fill on single-page hit.
    const bytes: u64 = @as(u64, 1) << size_log2;
    if ((addr & 0xfff) + bytes <= 4096) {
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlbR(addr & ~@as(u64, 0xfff), cpu.current_el, host_page);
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

    // MMIO, page-crossing, or faulting load: delegate cleanly via exact re-exec
    // on fault so `cpu.regs`/`cpu.sp`/`cpu.nzcv` are spilled before exception entry.
    const val: u64 = switch (size_log2) {
        0 => blk: {
            const v = cpu.jitLoad(mem, u8, addr) catch return signalFaultToReexec(jit, pc);
            break :blk if (signed) @bitCast(@as(i64, @as(i8, @bitCast(@as(u8, @truncate(v)))))) else v;
        },
        1 => blk: {
            const v = cpu.jitLoad(mem, u16, addr) catch return signalFaultToReexec(jit, pc);
            break :blk if (signed) @bitCast(@as(i64, @as(i16, @bitCast(@as(u16, @truncate(v)))))) else v;
        },
        2 => blk: {
            const v = cpu.jitLoad(mem, u32, addr) catch return signalFaultToReexec(jit, pc);
            break :blk if (signed) @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v)))))) else v;
        },
        3 => cpu.jitLoad(mem, u64, addr) catch return signalFaultToReexec(jit, pc),
    };
    return val;
}

fn helperStoreSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, val: u64, meta: u32) callconv(.c) i32 {
    jit.stats.store_slow_calls += 1;
    const size_log2: u2 = @truncate(meta & 3);
    const pc = jit.exit_pc;

    const bytes: u64 = @as(u64, 1) << size_log2;
    if ((addr & 0xfff) + bytes <= 4096) {
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlbW(addr & ~@as(u64, 0xfff), cpu.current_el, res.host_page);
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

    // Code-page store, MMIO, page-crossing, or fault: re-execute through
    // exact reference step (ensures zero partial writeback and exact SMC/fault).
    _ = signalFaultToReexec(jit, pc);
    return 1;
}

fn helperLd128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, dst_ptr: u32, _: u32) callconv(.c) i32 {
    jit.stats.load_slow_calls += 1;
    const pc = jit.exit_pc;
    const dst: *[16]u8 = @ptrFromInt(dst_ptr);
    if ((addr & 0xfff) + 16 <= 4096) {
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlbR(addr & ~@as(u64, 0xfff), cpu.current_el, host_page);
            const off: usize = @intCast(addr & 0xfff);
            @memcpy(dst, host_page[off..][0..16]);
            return 0;
        }
    }
    const val = cpu.jitLoadU128(mem, addr) catch {
        _ = signalFaultToReexec(jit, pc);
        return 1;
    };
    std.mem.writeInt(u128, dst, val, .little);
    return 0;
}

fn helperSt128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, src_ptr: u32, _: u32) callconv(.c) i32 {
    jit.stats.store_slow_calls += 1;
    const pc = jit.exit_pc;
    const src: *const [16]u8 = @ptrFromInt(src_ptr);
    if ((addr & 0xfff) + 16 <= 4096) {
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlbW(addr & ~@as(u64, 0xfff), cpu.current_el, res.host_page);
                const off: usize = @intCast(addr & 0xfff);
                @memcpy(res.host_page[off..][0..16], src);
                return 0;
            }
        }
    }
    _ = signalFaultToReexec(jit, pc);
    return 1;
}

fn helperDcZvaSlow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64) callconv(.c) i32 {
    const pc = jit.exit_pc;
    const aligned = addr & ~@as(u64, 63);
    if (cpu.translateDataPageFastWithPaddr(mem, aligned, .write)) |res| {
        if (!cpu.isTrackedCodePage(res.paddr_base)) {
            jit.fillTlbW(aligned & ~@as(u64, 0xfff), cpu.current_el, res.host_page);
            const off: usize = @intCast(aligned & 0xfff);
            @memset(res.host_page[off..][0..64], 0);
            return 0;
        }
    }
    _ = signalFaultToReexec(jit, pc);
    return 1;
}
