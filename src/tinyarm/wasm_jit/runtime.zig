//! Per-CPU Browser WebAssembly JIT runtime (`WasmJit`).
//!
//! Manages:
//! - L1/L2-friendly 4,096-entry read/write SoftTLBs (`tlb_r`, `tlb_w`) with
//!   O(dirty) fill-log flushing and code-page write exclusion for exact SMC.
//! - 2-way 4,096-set inter-module transfer cache (`xfer`) with packed
//!   multi-entry `entry_pos` + 1024-bit `xfer_vpages` Bloom filter.
//! - 4-way 4,096-set compiled block directory backed by a pre-grown pool of
//!   up to 16,384 Wasm table slots (2,048 on mobile WebKit), sharing ONE Wasm
//!   instance across all cluster-0 entry PCs of each compiled region.
//! - Zero-overhead instruction-count hotness on `DecodedBlock.jit_st` with
//!   host compile-cost feedback (`costShift`) and rolling eviction-rate backoff.
//! - Exact SMP compile windows (`per.running = 0` during JS/V8 compile) and a
//!   single cache-line-isolated per-CPU `poll_flags` word for loop back-edges.
const std = @import("std");
const builtin = @import("builtin");
const cpu_profile_options = @import("cpu_profile_options");
const aarch64_cpu = @import("../aarch64_cpu.zig");
const memory = @import("../memory.zig");
const soft_tlb = @import("../soft_tlb.zig");
const smp = @import("../smp.zig");
const compiler = @import("compiler.zig");

pub const enabled = cpu_profile_options.wasm_jit_enabled and builtin.target.cpu.arch == .wasm32;

pub const cap_enabled: u32 = 1 << 0;
pub const cap_simd128: u32 = 1 << 1;
pub const cap_tail_call: u32 = 1 << 2;
pub const cap_relaxed_fma: u32 = 1 << 3;
pub const cap_wide_mul: u32 = 1 << 4;
pub const cap_shared_mem: u32 = 1 << 5;
pub const cap_mobile_webkit: u32 = 1 << 6;
pub const cap_webkit_desktop: u32 = 1 << 7;
pub const cap_spidermonkey: u32 = 1 << 8;
pub const cap_android_v8: u32 = 1 << 9;

// Split 32K read + 32K write SoftTLBs (512 KiB + 512 KiB = 1 MiB total per core,
// placed right after the hot header so `off_tlb_r < 256` fits in ARM64 imm12!).
// 128 MiB direct-mapped span breaks 64 MiB mmap/heap aliasing with ZERO XOR-fold
// overhead — saving 5 Wasm ops on every uncoalesced load & store!
pub const tlb_bits: u6 = 16;
pub const tlb_size: usize = 1 << tlb_bits;
pub const tlb_mask: u64 = tlb_size - 1;
pub const tlb_invalid_tag = soft_tlb.invalid_tag;
pub const dirty_log_cap: usize = 4096;

/// Direct-mapped 64K SoftTLB index matching `emit_mem.zig:emitTlbProbeCore`.
pub inline fn tlbIndex(va: u64) usize {
    return @intCast((va >> 12) & tlb_mask);
}

pub const xfer_bits: u6 = 13;
pub const xfer_ways: usize = 4;
pub const xfer_sets: usize = 1 << xfer_bits;
pub const xfer_mask: u64 = xfer_sets - 1;
pub const xfer_hash_mul: u32 = 0x9e37_79b1;

pub inline fn xferSetIndex(pc: u64) usize {
    const h: u32 = @as(u32, @truncate(pc)) *% xfer_hash_mul;
    return @intCast(h >> (32 - xfer_bits));
}

pub const ras_size: usize = 16;
pub const block_sets: usize = 16384;
pub const block_ways: usize = 4;
pub const jit_slot_pool_desktop: u32 = 16384;
/// V8 enforces a hard per-process `WasmCodeManager` ceiling (`1,024 MiB` on
/// ARM64 macOS / Android where each `NativeModule` + TurboFan tier-up commits
/// ~32–64 KiB of code space, `4,096 MiB` on x86_64) shared across all Worker
/// Isolates. Dividing a 12,288-slot process-wide V8 SMP pool across `smp_cpus`
/// (`1,536`/core on 8c, `3,072`/core on 4c, `16,384` on 1c) leaves ~500 MiB of
/// `WasmCodeManager` headroom on 8-core ARM64 Chrome so multi-core Clang never
/// stalls waiting on cross-isolate Wasm code GC.
pub const jit_slot_pool_v8_smp_total: u32 = 12288;
pub const jit_slot_pool_v8_smp_min: u32 = 1024;
pub const jit_slot_pool_webkit: u32 = 3072;
pub const jit_slot_pool_mobile: u32 = 2048;
/// WebKit JSC allocates all Wasm BBQ/OMG machine code across the entire
/// `WebContent` process out of a fixed `FixedVMPoolExecutableAllocator`
/// (`512 MiB` on macOS ARM64; an iPad M4 with iPadOS 27.3 still compiled natively
/// with more than 300 MiB in it). `tinyarm-jit.js`
/// compiles initial regions (including multi-cluster modules) as 100%
/// synchronously GC-reclaimable BBQ code (~3–9 KiB/slot) and selectively promotes
/// proven hot regions (`webkitOmgThreshold`) to pinned B3/Air OMG code
/// (`compile_flag_allow_omg`).
/// Divide an 8,192-slot mobile BBQ pool (12,288 on desktop Safari) across `smp_cpus`.
pub const jit_slot_pool_mobile_webkit_total: u32 = 8192;
pub const jit_slot_pool_mobile_webkit_min: u32 = 384;
pub const jit_slot_pool_webkit_total: u32 = 12288;
pub const jit_slot_pool_webkit_min: u32 = 768;
/// Per-core JSC `FixedVMPoolExecutableAllocator` OMG promotion budgets. Keeping
/// budgets per-core prevents Single-Core migration across 3–4 cores from starving
/// remaining cores before Multi-Core begins. On mobile WebKit half of the slots may
/// be promoted: up to v1.7.7 all 2,048 slots of a core (2,560 on an iPad) could
/// reach OMG, so this stays below what iPhones and iPads have run with.
pub const webkit_omg_pool_mobile_total: u32 = 4096;
pub const webkit_omg_pool_mobile_max: u32 = 1024;
pub const webkit_omg_pool_mobile_min: u32 = 128;
pub const webkit_omg_pool_desktop_total: u32 = 6144;
pub const webkit_omg_pool_desktop_max: u32 = 1536;
pub const webkit_omg_pool_desktop_min: u32 = 384;
pub const compile_flag_allow_omg: u32 = 0x8000_0000;
/// SpiderMonkey (`ProcessExecutableMemory`) enforces a 2,044 MiB per-process
/// executable ceiling shared across all Web Workers + the main-thread JS JIT,
/// rounds every Wasm `CodeSegment` up to `ExecutableCodePageSize = 64 KiB`, and
/// pins executed modules in background `TaskController` Tier-2 Ion queues until
/// Tier-2 compilation finishes. Divide a process-wide 2,048-slot budget
/// (~384-600 MiB across all cores) across `smp_cpus` alongside bounded-pool
/// compile pacing (`hasBoundedCodePool`) so background Tier-2 queues never
/// backlog or approach the 2,044 MiB process ceiling.
pub const jit_slot_pool_spidermonkey_total: u32 = 2048;
pub const jit_slot_pool_spidermonkey_max: u32 = 1536;
pub const jit_slot_pool_spidermonkey_min: u32 = 64;
/// Android V8 (`SandboxedProcessService` renderer on Chrome / Brave / WebView)
/// shares V8 ARM64's fixed `1,024 MiB` per-process `WasmCodeManager` virtual
/// code range (~12,000 tiered-up `NativeModule`s max) across all Worker Isolates.
/// Dividing a 6,144-slot process-wide pool across `smp_cpus` (`2,048` on 1c–3c,
/// `1,536` on 4c, `768`/core on 8c) paired with sticky eviction backoff keeps
/// total live modules <= 50% of `WasmCodeManager` even across 8 active cores.
pub const jit_slot_pool_android_v8_total: u32 = 6144;
pub const jit_slot_pool_android_v8_max: u32 = 2048;
pub const jit_slot_pool_android_v8_min: u32 = 512;
pub const jit_slot_pool_max: usize = jit_slot_pool_desktop;

pub inline fn mobileWebkitSlotsForSmp(smp_cpus: u32) u32 {
    const n = @max(smp_cpus, 1);
    return std.math.clamp(
        jit_slot_pool_mobile_webkit_total / n,
        jit_slot_pool_mobile_webkit_min,
        jit_slot_pool_mobile,
    );
}

pub inline fn desktopWebkitSlotsForSmp(smp_cpus: u32) u32 {
    const n = @max(smp_cpus, 1);
    return std.math.clamp(
        jit_slot_pool_webkit_total / n,
        jit_slot_pool_webkit_min,
        jit_slot_pool_webkit,
    );
}

pub inline fn mobileWebkitOmgBudgetForSmp(smp_cpus: u32) u32 {
    const n = @max(smp_cpus, 1);
    return std.math.clamp(
        webkit_omg_pool_mobile_total / n,
        webkit_omg_pool_mobile_min,
        webkit_omg_pool_mobile_max,
    );
}

/// Retired guest instructions after which a region is worth OMG. The loopless
/// DAGs (`shape_code` 2) are where an interpreter such as CPython's spends nearly
/// all its time: in BBQ alone it ran at about a third of its speed.
pub inline fn webkitOmgThreshold(shape_code: u32) u32 {
    return if (shape_code == 2) 4_194_304 else 16_777_216;
}

/// A DAG must retire its threshold within this time. The budget is never given
/// back, and code that is only lukewarm would use it up within minutes.
pub const webkit_omg_dag_window_ns: u64 = 4_000_000_000;

/// New promotions of DAGs use at most a quarter of the OMG budget (CPython +
/// `_json.c` need ~76 slots), keeping three quarters reserved for loops across
/// long multi-stage workloads. Recompiles of regions already promoted may still
/// draw on the full budget.
pub inline fn webkitOmgBudgetForShape(budget: u32, shape_code: u32) u32 {
    return if (shape_code == 2) budget / 4 else budget;
}

pub inline fn webkitOmgHotEnough(shape_code: u32, elapsed_ns: u64) bool {
    return shape_code != 2 or elapsed_ns <= webkit_omg_dag_window_ns;
}

pub inline fn desktopWebkitOmgBudgetForSmp(smp_cpus: u32) u32 {
    const n = @max(smp_cpus, 1);
    return std.math.clamp(
        webkit_omg_pool_desktop_total / n,
        webkit_omg_pool_desktop_min,
        webkit_omg_pool_desktop_max,
    );
}

/// Scale per-core `SlotEntry` array size across `smp_cpus` on V8 so multi-core
/// `wasm32` guests fit `>= 3,864 MiB` guest RAM inside 4 GiB AND stay well
/// inside V8 ARM64's 1,024 MiB per-process `WasmCodeManager` ceiling.
pub inline fn desktopSlotsForSmp(smp_cpus: u32) u32 {
    const n = @max(smp_cpus, 1);
    if (n == 1) return jit_slot_pool_desktop;
    return std.math.clamp(
        jit_slot_pool_v8_smp_total / n,
        jit_slot_pool_v8_smp_min,
        8192,
    );
}

pub inline fn spidermonkeySlotsForSmp(smp_cpus: u32) u32 {
    const n = @max(smp_cpus, 1);
    return std.math.clamp(
        jit_slot_pool_spidermonkey_total / n,
        jit_slot_pool_spidermonkey_min,
        jit_slot_pool_spidermonkey_max,
    );
}

pub inline fn androidV8SlotsForSmp(smp_cpus: u32) u32 {
    const n = @max(smp_cpus, 1);
    return std.math.clamp(
        jit_slot_pool_android_v8_total / n,
        jit_slot_pool_android_v8_min,
        jit_slot_pool_android_v8_max,
    );
}

/// Compiled blocks are keyed by virtual PC and by the physical page behind it:
/// programs of different address spaces may be linked at the same address (all
/// of a microkernel's services are), and processes that map the same code still
/// share its blocks.
pub inline fn blockSetIndex(pc: u64, pa_page: u64) usize {
    const pfn = pa_page >> 12;
    return @intCast(((pc >> 2) ^ (pc >> 16) ^ pfn ^ (pfn << 7)) & (block_sets - 1));
}

pub inline fn blockFingerprint(pc: u64, pa_page: u64, mode_bits: u8) u8 {
    return @as(u8, @truncate((pc >> 17) ^ (pc >> 25) ^ (pa_page >> 11) ^ mode_bits)) | 1;
}

/// Retired guest instructions a basic block must execute before compiling.
/// Default 24,576 on desktop V8/Chrome (exact instruction charge).
/// On WebKit/Safari (`is_webkit`), starts at 16,384 (stepping up to 65,536 under
/// eviction pressure) with non-loop charge capped at 8 so multi-block loops in
/// gcc/g++/sqlite/node stay hot while giant cold superblocks stay well inside
/// JSC's fixed executable pool (~215 MB total across 4 workers).
pub const base_threshold_default: u32 = 8192;
pub const base_threshold_webkit: u32 = 16384;
pub const max_cost_shift: u32 = 2;
pub const max_evict_backoff: u32 = 4;
pub const max_evict_backoff_webkit: u32 = 4;
pub const max_total_shift: u32 = 5;
pub const evict_window: u32 = 128;

/// `DecodedBlock.jit_st` sentinel values:
///   0                 = blacklisted (never compile)
///   1 .. 0x3fff_ffff  = remaining interpreted instructions before compile
///   0x4000_0000       = reached 0, trigger compile now
///   0x8000_0000       = compiled (present in `WasmJit.blocks`)
pub const jit_st_never: u32 = 0;
pub const jit_st_trigger: u32 = 0x4000_0000;
pub const jit_st_compiled: u32 = 0x8000_0000;

pub const ColdAction = enum(u8) {
    none,
    enter_compiled,
    compile_now,
};

pub const ExitReason = struct {
    pub const budget: u32 = 0;
    pub const branch_miss: u32 = 1;
    pub const fallback_exit: u32 = 2;
    pub const fault: u32 = 3;
    pub const smp_event: u32 = 4;
    pub const uncompiled: u32 = 5;
    pub const tlb_miss_r: u32 = 6;
    pub const tlb_miss_w: u32 = 7;
    pub const tlb_miss_coal_r: u32 = 8;
    pub const tlb_miss_coal_w: u32 = 9;
    pub const step_one: u32 = 10;
};

pub const TlbEntry = extern struct {
    /// Bits [51:0] = vpn (va >> 12), bits [53:52] = el (0..3).
    /// For EL0 (`el == 0`), `tag == va >> 12` directly!
    tag: u64 = tlb_invalid_tag,
    delta: u32 = 0,
    /// tlb_w only: the physical page.
    pfn: u32 = 0,
};

/// What a user address space had in the SoftTLBs and in `xfer` when the guest
/// left it (switchUserSpace).
const UserSpace = extern struct {
    /// Names its EL0 transfers; void once `xfer_era` is over.
    xfer_era: u64 = 0,
    xfer_gen: u32 = 0,
    /// Times the guest came back to it.
    returns: u32 = 0,
    r_len: u32 = 0,
    w_len: u32 = 0,
    /// In the order in which they came. Those of tlb_w carry their physical page.
    r: [user_space_entries]TlbEntry = undefined,
    w: [user_space_entries]TlbEntry = undefined,
};

/// Enough for a program that draws: a picture of 720 x 1600 is 1,125 pages.
const user_space_entries = 2048;

/// Entries are put away and back at every switch, used or not, and nothing tells
/// which are. To move one takes much less than to find it again, but a service
/// that now and then goes through a large buffer would move all of its pages
/// thousands of times a second. So a space may keep one for each so many
/// instructions of its stay, and always the first few, which it uses most.
const user_space_insns_per_entry = 256;
const user_space_first_entries = 128;

/// When a space has come back this often it starts with none, so that the first
/// ones are again those that it uses.
const user_space_returns = 64;

pub const XferEntry = extern struct {
    tag_pc: u64 = tlb_invalid_tag,
    /// Bits [23:0] = table_idx, bits [30:24] = cluster-0 entry block pos!
    table_idx: u32 = 0,
    el_gen: u32 = 0,
};

/// Compact 16-byte directory entry (131,072 entries = 2 MiB per core).
pub const BlockEntry = extern struct {
    pc: u64 = tlb_invalid_tag,
    slot_offset: u16 = 0,
    entry_pos: u8 = 0,
    mode_bits: u8 = 0, // [1:0]=el, [2]=sa, [3]=uci, [4]=uct, [5]=fpcr_rn, [6]=fpcr_fz
    valid: bool = false,
    /// Low bits of the physical page number behind `pc`. A filter: whether the
    /// whole region is mapped as compiled is up to revalidateSlot.
    pfn_low: u16 = 0,

    inline fn matches(self: *const BlockEntry, pc: u64, pa_page: u64, mode_bits: u8) bool {
        return self.pc == pc and self.mode_bits == mode_bits and self.valid and self.pfn_low == @as(u16, @truncate(pa_page >> 12));
    }
};

/// Per-Wasm-slot metadata shared by all enterable member blocks of a region.
pub const SlotEntry = extern struct {
    entry_pc: u64 = tlb_invalid_tag,
    cache_epoch: u64 = 0,
    decoded_epoch: u64 = 0,
    code_gen: u64 = 0,
    no_coal_pcs: [4]u64 = @splat(0),
    straddle_pcs: [12]u64 = @splat(0),
    tlb_fill_pcs: [8]u64 = @splat(0),
    extra_seeds: [4]u64 = @splat(0),
    hot_dst_pc: u64 = tlb_invalid_tag,
    hot_tlb_pcs: [4]u64 = @splat(tlb_invalid_tag),
    prof_insns: u64 = 0,
    prof_time_ns: u64 = 0,
    prof_entries: u64 = 0,
    /// When `hot_retired` last started from 0 (WebKit only).
    hot_since_ns: u64 = 0,
    paddrs: [compiler.max_code_pages]u64 = @splat(0),
    vpages: [compiler.max_code_pages]u64 = @splat(0),
    table_idx: u32 = 0,
    slot_gen: u32 = 0,
    marked_xfer_gen: u32 = 0,
    prof_meta: u32 = 0,
    hot_retired: u32 = 0,
    prof_tlb_exits: u32 = 0,
    prof_br_exits: u32 = 0,
    prof_wasm_len: u16 = 0,
    faults: u16 = 0,
    straddles: u16 = 0,
    tlb_misses: u16 = 0,
    hot_tlb_cnts: [4]u16 = @splat(0),
    hot_dst_hits: u16 = 0,
    member_sets: [compiler.max_blocks]u16 = @splat(0),
    member_ways: [compiler.max_blocks]u8 = @splat(0),
    mode_bits: u8 = 0,
    valid: bool = false,
    ref: u8 = 0,
    no_coalesce: bool = false,
    inline_slow_mem: bool = false,
    is_self_loop: bool = false,
    omg_promoted: bool = false,
    no_coal_pc_count: u8 = 0,
    straddle_pc_count: u8 = 0,
    tlb_fill_pc_count: u8 = 0,
    extra_seed_count: u8 = 0,
    paddr_count: u8 = 0,
    member_count: u8 = 0,
};

pub const CompiledTarget = struct {
    table_idx: u32,
    slot_offset: u16,
    entry_pos: u8,
};

pub const CompiledHint = struct {
    slot_offset: u16 = 0,
    entry_pos: u8 = 0,
    mode_bits: u8 = 0,
    slot_gen: u32 = 0,
};

pub const HelperIndices = extern struct {
    step_one: u32 = 0,
    load_slow: u32 = 0,
    store_slow: u32 = 0,
    ld128_slow: u32 = 0,
    st128_slow: u32 = 0,
    dc_zva_slow: u32 = 0,
    fill_tlb: u32 = 0,
    crypto: u32 = 0,
    float_est: u32 = 0,
    ic_ivau: u32 = 0,
    read_cntvct: u32 = 0,
    write_ttbr0: u32 = 0,
    aes_sbox_ptr: u32 = 0,
    aes_inv_sbox_ptr: u32 = 0,
    recip_est_ptr: u32 = 0,
    crc32_table_ptr: u32 = 0,
    crc32c_table_ptr: u32 = 0,
};

pub const OpHistEntry = extern struct {
    count: u64 = 0,
    key: u32 = 0,
    sample_insn: u32 = 0,
};

pub const PcHistEntry = extern struct {
    pc: u64 = 0,
    count: u64 = 0,
};

pub const Stats = extern struct {
    compiles_ok: u64 = 0,
    compiles_fail: u64 = 0,
    compiles_refused: u64 = 0,
    evictions: u64 = 0,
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
    exits_br_hit: u64 = 0,
    exits_fault: u64 = 0,
    exits_tlb_miss: u64 = 0,
    exits_fallback: u64 = 0,
    exits_smp: u64 = 0,
    el0_jit_insns: u64 = 0,
    el1_jit_insns: u64 = 0,
    el0_interp_insns: u64 = 0,
    el1_interp_insns: u64 = 0,
    xfer_bumps_tlb: u64 = 0,
    xfer_bumps_tlbp: u64 = 0,
    xfer_bumps_code: u64 = 0,
    xfer_bumps_codep: u64 = 0,
    reval_slot_ok: u64 = 0,
    reval_slot_fail: u64 = 0,
    lookup_miss: u64 = 0,
    recomp_coal: u64 = 0,
    recomp_straddle: u64 = 0,
    recomp_notehot: u64 = 0,
    t_jit_ns: u64 = 0,
    t_lookup_ns: u64 = 0,
    t_interp_ns: u64 = 0,
    t_tlb_flt_ns: u64 = 0,
    t_compile_zig_ns: u64 = 0,
    t_compile_js_ns: u64 = 0,
    sample_ctr: u32 = 0,
    op_hist: [64]OpHistEntry = @splat(.{}),
    budget_hist: [16]PcHistEntry = @splat(.{}),
    fault_hist: [16]PcHistEntry = @splat(.{}),
    br_hist: [16]PcHistEntry = @splat(.{}),

    pub fn recordPc(hist: *[16]PcHistEntry, pc: u64) void {
        var free_idx: ?usize = null;
        var min_idx: usize = 0;
        for (hist, 0..) |*e, i| {
            if (e.count != 0 and e.pc == pc) {
                e.count += 1;
                return;
            }
            if (e.count == 0 and free_idx == null) free_idx = i;
            if (e.count < hist[min_idx].count) min_idx = i;
        }
        const idx = free_idx orelse min_idx;
        hist[idx] = .{ .pc = pc, .count = 1 };
    }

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

const host_api = if (enabled) struct {
    extern "tinyarm_host" fn tinyarm_jit_caps() u32;
    extern "tinyarm_host" fn tinyarm_jit_init_slots(count: u32) i32;
    extern "tinyarm_host" fn tinyarm_jit_compile(wasm_ptr: [*]const u8, wasm_len: u32, table_slot: u32) i32;
    extern "tinyarm_host" fn tinyarm_jit_free(table_slot: u32) void;
} else struct {
    fn tinyarm_jit_caps() u32 {
        return 0;
    }
    fn tinyarm_jit_init_slots(_: u32) i32 {
        return -1;
    }
    fn tinyarm_jit_compile(_: [*]const u8, _: u32, _: u32) i32 {
        return -1;
    }
    fn tinyarm_jit_free(_: u32) void {}
};

pub const RegionFn = *const fn (*aarch64_cpu.Cpu, *memory.MachineMemory, *WasmJit, i32) callconv(.c) i32;

/// Lockless cross-core physical instruction hint table for page-straddling loads/stores.
/// Stores `paddr >> 2` as `u32` (covers 16 GiB physical RAM with zero collisions and native
/// wasm32 `i32.atomic.load`/`store`). When any core promotes a straddling PC, all cores
/// (and post-eviction recompiles) emit inline 2-page straddle codegen on first compile.
/// Pure codegen hint: identical architectural semantics.
var shared_straddle_paddrs: [32768]u32 = @splat(0);

pub inline fn recordSharedStraddlePaddr(paddr: u64) void {
    if (paddr == 0 or (paddr >> 34) != 0) return;
    const tag: u32 = @truncate(paddr >> 2);
    if (tag == 0) return;
    const idx: usize = @truncate((tag *% xfer_hash_mul) >> 17);
    @atomicStore(u32, &shared_straddle_paddrs[idx], tag, .monotonic);
}

pub inline fn isSharedStraddlePaddr(paddr: u64) bool {
    if (paddr == 0 or (paddr >> 34) != 0) return false;
    const tag: u32 = @truncate(paddr >> 2);
    if (tag == 0) return false;
    const idx: usize = @truncate((tag *% xfer_hash_mul) >> 17);
    return @atomicLoad(u32, &shared_straddle_paddrs[idx], .monotonic) == tag;
}

/// Lockless cross-core physical instruction hint table for streaming vector loads/stores
/// (e.g. SHA-1 `ldp q5, q6, [x20]`) that trigger inline `helperFillTlb` on miss while
/// keeping every other memory op in the slot pure-leaf.
var shared_tlb_fill_paddrs: [8192]u32 = @splat(0);

pub inline fn recordSharedTlbFillPaddr(paddr: u64) void {
    if (paddr == 0 or (paddr >> 34) != 0) return;
    const tag: u32 = @truncate(paddr >> 2);
    if (tag == 0) return;
    const idx: usize = @truncate((tag *% xfer_hash_mul) >> 19);
    @atomicStore(u32, &shared_tlb_fill_paddrs[idx], tag, .monotonic);
}

pub inline fn isSharedTlbFillPaddr(paddr: u64) bool {
    if (paddr == 0 or (paddr >> 34) != 0) return false;
    const tag: u32 = @truncate(paddr >> 2);
    if (tag == 0) return false;
    const idx: usize = @truncate((tag *% xfer_hash_mul) >> 19);
    return @atomicLoad(u32, &shared_tlb_fill_paddrs[idx], .monotonic) == tag;
}

/// Lockless cross-core `noteHot` edge table (`entry_paddr >> 2` -> up to 4 signed
/// PC deltas for hot indirect `BR`/`BLR` targets) so sibling cores and post-eviction
/// recompiles merge hot bytecode/switch handlers immediately on compile #1!
const SharedNoteHotEntry = struct {
    tag: u32 = 0,
    deltas: [4]i32 = @splat(0),
};
var shared_notehot_edges: [2048]SharedNoteHotEntry = @splat(.{});

pub fn recordSharedNoteHotEdge(entry_paddr: u64, entry_pc: u64, dst_pc: u64) void {
    if (entry_paddr == 0 or (entry_paddr >> 34) != 0) return;
    const tag: u32 = @truncate(entry_paddr >> 2);
    if (tag == 0) return;
    const diff_i64: i64 = @bitCast(dst_pc -% entry_pc);
    if (diff_i64 == 0 or diff_i64 < -0x0fff_ffff or diff_i64 > 0x0fff_ffff) return;
    const delta: i32 = @intCast(diff_i64);
    const idx: usize = @truncate((tag *% xfer_hash_mul) >> 21);
    const e = &shared_notehot_edges[idx];
    if (@atomicLoad(u32, &e.tag, .monotonic) != tag) {
        @atomicStore(i32, &e.deltas[1], 0, .monotonic);
        @atomicStore(i32, &e.deltas[2], 0, .monotonic);
        @atomicStore(i32, &e.deltas[3], 0, .monotonic);
        @atomicStore(i32, &e.deltas[0], delta, .monotonic);
        @atomicStore(u32, &e.tag, tag, .monotonic);
        return;
    }
    for (0..4) |i| {
        const cur = @atomicLoad(i32, &e.deltas[i], .monotonic);
        if (cur == delta) return;
        if (cur == 0) {
            @atomicStore(i32, &e.deltas[i], delta, .monotonic);
            return;
        }
    }
}

fn loadSharedNoteHotSeeds(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, entry_paddr: u64, entry_pc: u64, max_seeds: usize, out: *[4]u64) usize {
    if (entry_paddr == 0 or (entry_paddr >> 34) != 0 or max_seeds == 0) return 0;
    const tag: u32 = @truncate(entry_paddr >> 2);
    if (tag == 0) return 0;
    const idx: usize = @truncate((tag *% xfer_hash_mul) >> 21);
    const e = &shared_notehot_edges[idx];
    if (@atomicLoad(u32, &e.tag, .monotonic) != tag) return 0;
    var count: usize = 0;
    const lim = @min(max_seeds, 4);
    for (0..4) |i| {
        if (count >= lim) break;
        const delta = @atomicLoad(i32, &e.deltas[i], .monotonic);
        if (delta == 0) continue;
        const spc = entry_pc +% @as(u64, @bitCast(@as(i64, delta)));
        if (spc == entry_pc or (spc & 3) != 0) continue;
        var dup = false;
        for (out[0..count]) |prev| {
            if (prev == spc) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (cpu.fetchCodeWordNoFault(mem, spc) != null) {
            out[count] = spc;
            count += 1;
        }
    }
    return count;
}

/// Lockless cross-core physical entry-PC hint table for streaming/random-miss slots
/// (`memset`/`memcpy`/hash tables) promoted to `inline_slow_mem = true` so sibling
/// cores handle SoftTLB misses inline on compile #1 without exiting to the interpreter.
var shared_inline_mem_paddrs: [2048]u32 = @splat(0);

pub inline fn recordSharedInlineMemPaddr(paddr: u64) void {
    if (paddr == 0 or (paddr >> 34) != 0) return;
    const tag: u32 = @truncate(paddr >> 2);
    if (tag == 0) return;
    const idx: usize = @truncate((tag ^ (tag >> 11)) & (shared_inline_mem_paddrs.len - 1));
    @atomicStore(u32, &shared_inline_mem_paddrs[idx], tag, .monotonic);
}

pub inline fn isSharedInlineMemPaddr(paddr: u64) bool {
    if (paddr == 0 or (paddr >> 34) != 0) return false;
    const tag: u32 = @truncate(paddr >> 2);
    if (tag == 0) return false;
    const idx: usize = @truncate((tag ^ (tag >> 11)) & (shared_inline_mem_paddrs.len - 1));
    return @atomicLoad(u32, &shared_inline_mem_paddrs[idx], .monotonic) == tag;
}

pub fn resetSharedStraddlePaddrs() void {
    for (&shared_straddle_paddrs) |*e| {
        @atomicStore(u32, e, 0, .monotonic);
    }
    for (&shared_tlb_fill_paddrs) |*e| {
        @atomicStore(u32, e, 0, .monotonic);
    }
    for (&shared_notehot_edges) |*e| {
        @atomicStore(u32, &e.tag, 0, .monotonic);
        for (&e.deltas) |*d| @atomicStore(i32, d, 0, .monotonic);
    }
    for (&shared_inline_mem_paddrs) |*e| {
        @atomicStore(u32, e, 0, .monotonic);
    }
}

pub const WasmJit = extern struct {
    // Hot fields placed first in `extern struct` so `@offsetOf(WasmJit, "tlb_r") < 256`
    // fits in ARM64 imm12 and 2-byte LEB128 (instead of Zig reordering `blocks`/`slots` ahead!).
    exit_pc: u64 = 0,
    exit_va: u64 = 0,
    fault_entry_pc: u64 = 0,
    seen_epoch: u64 = 1,
    seen_tlb_req: u64 = 0,
    seen_cache_epoch: u64 = 0,
    last_ic_vpage: u64 = tlb_invalid_tag,
    exit_reason: u32 = 0,
    exit_insn: u32 = 0,
    faulted: u32 = 0,
    xfer_gen_el0: u32 = 128, // shifted left by 7; low 7 bits hold full mode_bits!
    xfer_gen_el1: u32 = 128, // separate EL1 gen so MSR TTBR0_EL1 never wipes kernel xfer!
    ras_sp: u32 = 0,
    smp_active: u32 = 0,
    smp_epoch_ptr: u32 = 0,
    smp_tlb_req_ptr: u32 = 0,
    smp_irq_sig_ptr: u32 = 0,
    smp_stop_ptr: u32 = 0,
    smp_poll_ptr: u32 = 0,
    up_irq_pending: u32 = 0,
    cur_el: u32 = 0,
    entry_budget: i32 = 0,
    live_budget: i32 = 0,
    last_mode_bits: u8 = 0xff,
    _pad_hdr: [3]u8 = @splat(0),
    /// Where what crosses a page is put together: LDP Q (32 bytes) and LD1..LD4, ST1..ST4 (64).
    temp_v128: [64]u8 align(16) = @splat(0),

    /// Split 16K read + 16K write SoftTLBs placed right after the hot header so
    /// `off_tlb_r < 256` fits in ARM64 imm12 and 2-byte LEB128!
    tlb_r: [tlb_size]TlbEntry = undefined,
    tlb_w: [tlb_size]TlbEntry = undefined,

    xfer: [xfer_sets][xfer_ways]XferEntry = undefined,

    helpers: HelperIndices = .{},
    ras_pc: [ras_size]u64 = undefined,
    ras_idx: [ras_size]u32 = undefined,
    /// Exact 4-way per-EL virtual code-page hash sets (+ 2-hash Bloom overflow
    /// fallback) for pages installed in `xfer`, cleared on `bumpXferGenEl{0,1}`.
    /// Gives 0.000% false positives on data/heap/stack `TLBI VALE1IS`!
    xfer_el0_vpages: [1024][4]u64 = @splat(@splat(0)),
    xfer_el1_vpages: [256][4]u64 = @splat(@splat(0)),
    xfer_el0_bloom: [256]u64 = @splat(0),
    xfer_el1_bloom: [64]u64 = @splat(0),
    xfer_el0_overflow: bool = false,
    xfer_el1_overflow: bool = false,
    /// 16384-bit XOR-folded PFN Bloom filter of physical code pages installed in `xfer`
    /// so `invalidateCodePage` skips `bumpXferGen()` when Linux zeroes unrelated pages!
    xfer_ppages: [256]u64 = @splat(0),
    /// 32768-bit XOR-folded PFN Bloom filter of physical code pages referenced by ANY
    /// live `SlotEntry` so `invalidateCodePage` skips bumping `code_gen` on unrelated pages.
    slot_ppages: [512]u64 = @splat(0),
    /// 4096-bit PFN Bloom filter of physical pages currently cached in `tlb_w`
    /// so newly tracked read-only `.text` pages never spuriously flush `tlb_w`!
    tlb_w_ppages: [64]u64 = @splat(0),
    code_gen: u64 = 1,

    used_r: soft_tlb.UsedEntries(dirty_log_cap) = .{},
    used_w: soft_tlb.UsedEntries(dirty_log_cap) = .{},

    /// Address spaces that are not running, by the slot the Cpu gave them.
    user_spaces: [aarch64_cpu.user_space_slots]UserSpace = undefined,
    /// The newest EL0 generation handed out: a space gets its old one back, so
    /// the next new one is not `xfer_gen_el0 + 128`.
    xfer_gen_el0_last: u32 = 128,
    /// Counts what ended every EL0 generation at once (bumpXferGenEl0).
    xfer_era: u64 = 1,

    caps: u32 = 0,
    base_slot: u32 = 0,
    slot_count: u32 = 0,
    slots_cap: u32 = 0,
    next_slot_cursor: u32 = 0,
    next_slot_gen: u32 = 1,
    block_gen: u32 = 1,
    base_threshold: u32 = base_threshold_default,
    cur_threshold: u32 = base_threshold_default,
    host_cost_shift: u32 = 0,
    evict_backoff: u32 = 0,
    evict_grace: u32 = 0,
    evict_win_compiles: u32 = 0,
    evict_win_evictions: u32 = 0,
    evict_win_start_insns: u64 = 0,
    evict_last_ns: u64 = 0,
    pending_compile_pc: u64 = 0,
    omg_promote_slot: u32 = 0,
    omg_budget: u32 = 0,
    omg_count: u32 = 0,
    js_poll_ctr: u32 = 0,
    stats_enabled: bool = false,
    profile_enabled: bool = false,
    is_webkit: bool = false,
    is_spidermonkey: bool = false,
    is_android_v8: bool = false,
    allocator_ptr: *anyopaque = undefined,
    allocator_vtable: *const std.mem.Allocator.VTable = undefined,

    /// 128 KiB 4-way SWAR 8-bit fingerprint filter (0 = empty, 1..255 = live) so
    /// 98.5%+ of `lookupCompiled` / `findCompiledHint` misses reject in ONE 32-bit
    /// load without ever touching the 2 MiB `blocks` table!
    block_fp: [block_sets]u32 = @splat(0),
    blocks: [block_sets][block_ways]BlockEntry = undefined,
    set_rr: [block_sets]u8 = @splat(0),
    slots: [*]SlotEntry = undefined,

    emit_buf: [196608]u8 = undefined,
    stats: Stats = .{},

    comptime {
        if (@offsetOf(WasmJit, "tlb_r") >= 512) {
            @compileError("WasmJit.tlb_r offset must stay < 512 bytes for ARM64 imm12 / 2-byte LEB128!");
        }
    }

    pub fn create(allocator: std.mem.Allocator, base_threshold: u32, init_jit_slots: bool, smp_cpus: u32) !*WasmJit {
        const self = try allocator.create(WasmJit);
        errdefer allocator.destroy(self);
        const eff_base: u32 = if (base_threshold > 0) base_threshold else base_threshold_default;
        self.* = .{
            .allocator_ptr = allocator.ptr,
            .allocator_vtable = allocator.vtable,
            .base_threshold = eff_base,
            .cur_threshold = eff_base,
        };
        for (&self.tlb_r) |*e| e.* = .{};
        for (&self.tlb_w) |*e| e.* = .{};
        @memset(&self.ras_pc, tlb_invalid_tag);
        @memset(&self.ras_idx, 0);
        for (&self.xfer) |*set| {
            for (set) |*e| e.* = .{};
        }
        for (&self.blocks) |*set| {
            for (set) |*b| b.* = .{};
        }
        for (&self.user_spaces) |*space| space.* = .{};
        var alloc_slots: u32 = 8;
        if (comptime enabled) {
            if (init_jit_slots) {
                self.caps = host_api.tinyarm_jit_caps();
                if ((self.caps & cap_enabled) != 0) {
                    const want_slots: u32 = if ((self.caps & cap_mobile_webkit) != 0)
                        mobileWebkitSlotsForSmp(smp_cpus)
                    else if ((self.caps & cap_webkit_desktop) != 0)
                        desktopWebkitSlotsForSmp(smp_cpus)
                    else if ((self.caps & cap_spidermonkey) != 0)
                        spidermonkeySlotsForSmp(smp_cpus)
                    else if ((self.caps & cap_android_v8) != 0)
                        androidV8SlotsForSmp(smp_cpus)
                    else
                        desktopSlotsForSmp(smp_cpus);
                    const base = host_api.tinyarm_jit_init_slots(want_slots);
                    if (base >= 0) {
                        alloc_slots = want_slots;
                        self.base_slot = @intCast(base);
                        self.slot_count = want_slots;
                        if ((self.caps & (cap_mobile_webkit | cap_webkit_desktop)) != 0) {
                            self.is_webkit = true;
                            self.omg_budget = if ((self.caps & cap_mobile_webkit) != 0)
                                mobileWebkitOmgBudgetForSmp(smp_cpus)
                            else
                                desktopWebkitOmgBudgetForSmp(smp_cpus);
                            if (base_threshold == 0) {
                                self.base_threshold = base_threshold_webkit;
                                self.recomputeThreshold();
                            }
                        } else if ((self.caps & cap_spidermonkey) != 0) {
                            self.is_spidermonkey = true;
                            if (base_threshold == 0) {
                                self.base_threshold = base_threshold_webkit;
                                self.recomputeThreshold();
                            }
                        } else if ((self.caps & cap_android_v8) != 0) {
                            self.is_android_v8 = true;
                        }
                    } else {
                        self.caps = 0;
                    }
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
                .crypto = @intCast(@intFromPtr(&helperCrypto)),
                .float_est = @intCast(@intFromPtr(&helperFloatEst)),
                .ic_ivau = @intCast(@intFromPtr(&helperIcIvau)),
                .read_cntvct = @intCast(@intFromPtr(&helperReadCntvct)),
                .write_ttbr0 = @intCast(@intFromPtr(&helperWriteTtbr0)),
                .aes_sbox_ptr = @intCast(@intFromPtr(&aarch64_cpu.aes_sbox_table)),
                .aes_inv_sbox_ptr = @intCast(@intFromPtr(&aarch64_cpu.aes_inv_sbox_table)),
                .recip_est_ptr = @intCast(@intFromPtr(&aarch64_cpu.recip_est_table)),
                .crc32_table_ptr = @intCast(@intFromPtr(&aarch64_cpu.crc32_s8_table)),
                .crc32c_table_ptr = @intCast(@intFromPtr(&aarch64_cpu.crc32c_s8_table)),
            };
        }
        const slot_slice = try allocator.alloc(SlotEntry, alloc_slots);
        for (slot_slice) |*s| s.* = .{};
        self.slots = slot_slice.ptr;
        self.slots_cap = alloc_slots;
        return self;
    }

    pub fn destroy(self: *WasmJit) void {
        if (comptime enabled) {
            if (self.slot_count > 0) {
                for (0..self.slot_count) |i| {
                    if (self.slots[i].valid) {
                        host_api.tinyarm_jit_free(self.base_slot + @as(u32, @intCast(i)));
                    }
                }
            }
        }
        const alloc = std.mem.Allocator{ .ptr = self.allocator_ptr, .vtable = self.allocator_vtable };
        if (self.slots_cap > 0) {
            alloc.free(self.slots[0..self.slots_cap]);
        }
        alloc.destroy(self);
    }

    pub inline fn isAvailable(self: *const WasmJit) bool {
        return (self.caps & cap_enabled) != 0 and self.slot_count > 0;
    }

    pub inline fn inFlightInstructions(self: *const WasmJit) u64 {
        if (self.entry_budget <= 0) return 0;
        const rem = self.live_budget & 0x00ff_ffff;
        return if (self.entry_budget > rem) @intCast(self.entry_budget - rem) else 0;
    }

    /// Engines with a fixed per-process executable pool (WebKit JSC and Firefox
    /// SpiderMonkey `ProcessExecutableMemory`): cap non-loop block hotness
    /// charge, keep regions compact, and hold sticky eviction backoff under
    /// pool churn so cold code never starves the process executable pool.
    pub inline fn hasBoundedCodePool(self: *const WasmJit) bool {
        return self.is_webkit or self.is_spidermonkey;
    }

    inline fn recomputeThreshold(self: *WasmJit) void {
        const shift: u5 = @intCast(@min(self.host_cost_shift + self.evict_backoff, max_total_shift));
        const val: u64 = @as(u64, self.base_threshold) << shift;
        self.cur_threshold = @intCast(@min(val, jit_st_trigger - 1));
    }

    inline fn nowNs() u64 {
        if (comptime builtin.target.os.tag == .wasi) {
            var ts: std.os.wasi.timestamp_t = 0;
            _ = std.os.wasi.clock_time_get(.MONOTONIC, 0, &ts);
            return @intCast(ts);
        }
        return 0;
    }

    pub fn flushTlb(self: *WasmJit) void {
        self.stats.tlb_flushes += 1;
        self.used_r.dropAll(&self.tlb_r);
        self.used_w.dropAll(&self.tlb_w);
        @memset(&self.tlb_w_ppages, 0);
        self.last_ic_vpage = tlb_invalid_tag;
        self.stats.xfer_bumps_tlb += 1;
        self.bumpXferGenAll();
    }

    /// Drops the user (VA[55] == 0) SoftTLB and EL0 `xfer` entries of the current
    /// address space; the kernel's stay.
    pub fn flushUserTlb(self: *WasmJit) void {
        self.stats.tlb_flushes += 1;
        self.used_r.drop(&self.tlb_r, .user);
        self.used_w.drop(&self.tlb_w, .user);
        self.forgetUserIcPage();
        self.stats.xfer_bumps_tlb += 1;
        self.newXferGenEl0();
    }

    /// `MSR TTBR0_EL1`: user entries of the space in slot `from` make room for
    /// those that the space in slot `to` had when it was left, if `kept`. Walking
    /// its page tables again for each would cost more: a microkernel's services
    /// run for some thousand instructions at a time, `ran` this time.
    pub fn switchUserSpace(self: *WasmJit, cpu: *const aarch64_cpu.Cpu, from: usize, to: usize, kept: bool, ran: u64) void {
        self.stats.tlb_flushes += 1;
        const left = &self.user_spaces[from];
        left.xfer_gen = self.xfer_gen_el0;
        left.xfer_era = self.xfer_era;
        const most: usize = @intCast(std.math.clamp(ran / user_space_insns_per_entry, user_space_first_entries, user_space_entries));
        left.r_len = @intCast(self.used_r.takeUser(&self.tlb_r, left.r[0..most]));
        left.w_len = @intCast(self.used_w.takeUser(&self.tlb_w, left.w[0..most]));
        self.forgetUserIcPage();

        const next = &self.user_spaces[to];
        if (kept and next.xfer_era == self.xfer_era) {
            self.xfer_gen_el0 = next.xfer_gen;
            self.clearRas();
        } else {
            self.newXferGenEl0();
        }
        next.returns = if (kept) next.returns +% 1 else 0;
        if (!kept or next.returns % user_space_returns == 0) return;
        for (next.r[0..next.r_len]) |entry| self.putTlbR(entry);
        for (next.w[0..next.w_len]) |entry| {
            // Its page may hold compiled code by now, whose stores must be seen.
            if (!cpu.isTrackedCodePage(@as(u64, entry.pfn) << 12)) self.putTlbW(entry);
        }
    }

    inline fn forgetUserIcPage(self: *WasmJit) void {
        if ((self.last_ic_vpage >> 55) & 1 == 0) self.last_ic_vpage = tlb_invalid_tag;
    }

    inline fn markXferVpage(self: *WasmJit, vaddr: u64) void {
        const vp = vaddr & ~@as(u64, 0xfff);
        const tag = vp | 1;
        const vpn = vp >> 12;
        if (((vp >> 55) & 1) == 0) {
            const set = &self.xfer_el0_vpages[@intCast((vpn ^ (vpn >> 10) ^ (vpn >> 20)) & 1023)];
            inline for (0..4) |w| {
                if (set[w] == tag) return;
                if (set[w] == 0) {
                    set[w] = tag;
                    return;
                }
            }
            self.xfer_el0_overflow = true;
            const h1: usize = @intCast((vpn ^ (vpn >> 14) ^ (vpn >> 28)) & 16383);
            const h2: usize = @intCast(((vpn *% 0x9e37_79b9_7f4a_7c15) >> 50) & 16383);
            self.xfer_el0_bloom[h1 >> 6] |= @as(u64, 1) << @intCast(h1 & 63);
            self.xfer_el0_bloom[h2 >> 6] |= @as(u64, 1) << @intCast(h2 & 63);
        } else {
            const set = &self.xfer_el1_vpages[@intCast((vpn ^ (vpn >> 8) ^ (vpn >> 16)) & 255)];
            inline for (0..4) |w| {
                if (set[w] == tag) return;
                if (set[w] == 0) {
                    set[w] = tag;
                    return;
                }
            }
            self.xfer_el1_overflow = true;
            const h1: usize = @intCast((vpn ^ (vpn >> 12) ^ (vpn >> 24)) & 4095);
            const h2: usize = @intCast(((vpn *% 0x9e37_79b9_7f4a_7c15) >> 52) & 4095);
            self.xfer_el1_bloom[h1 >> 6] |= @as(u64, 1) << @intCast(h1 & 63);
            self.xfer_el1_bloom[h2 >> 6] |= @as(u64, 1) << @intCast(h2 & 63);
        }
    }

    inline fn hasXferVpage(self: *const WasmJit, vaddr: u64) bool {
        const vp = vaddr & ~@as(u64, 0xfff);
        const tag = vp | 1;
        const vpn = vp >> 12;
        if (((vp >> 55) & 1) == 0) {
            const set = &self.xfer_el0_vpages[@intCast((vpn ^ (vpn >> 10) ^ (vpn >> 20)) & 1023)];
            if (set[0] == tag or set[1] == tag or set[2] == tag or set[3] == tag) return true;
            if (!self.xfer_el0_overflow) return false;
            const h1: usize = @intCast((vpn ^ (vpn >> 14) ^ (vpn >> 28)) & 16383);
            const h2: usize = @intCast(((vpn *% 0x9e37_79b9_7f4a_7c15) >> 50) & 16383);
            return ((self.xfer_el0_bloom[h1 >> 6] >> @intCast(h1 & 63)) & 1) != 0 and
                ((self.xfer_el0_bloom[h2 >> 6] >> @intCast(h2 & 63)) & 1) != 0;
        } else {
            const set = &self.xfer_el1_vpages[@intCast((vpn ^ (vpn >> 8) ^ (vpn >> 16)) & 255)];
            if (set[0] == tag or set[1] == tag or set[2] == tag or set[3] == tag) return true;
            if (!self.xfer_el1_overflow) return false;
            const h1: usize = @intCast((vpn ^ (vpn >> 12) ^ (vpn >> 24)) & 4095);
            const h2: usize = @intCast(((vpn *% 0x9e37_79b9_7f4a_7c15) >> 52) & 4095);
            return ((self.xfer_el1_bloom[h1 >> 6] >> @intCast(h1 & 63)) & 1) != 0 and
                ((self.xfer_el1_bloom[h2 >> 6] >> @intCast(h2 & 63)) & 1) != 0;
        }
    }

    /// `el1_user_code`: EL1 may have run code from user addresses. Transfers
    /// to it are EL1's, but its pages are not in EL1's page set.
    pub fn flushTlbPage(self: *WasmJit, vpage: u64, el1_user_code: bool) void {
        const idx = tlbIndex(vpage);
        // Tags hold VA[63:12], and TBI programs put anything into VA[63:56].
        const vpn_bits: u64 = 0x0000_0fff_ffff_ffff;
        const vpn = (vpage >> 12) & vpn_bits;
        if ((self.tlb_r[idx].tag & vpn_bits) == vpn) self.tlb_r[idx].tag = tlb_invalid_tag;
        if ((self.tlb_w[idx].tag & vpn_bits) == vpn) self.tlb_w[idx].tag = tlb_invalid_tag;
        if (self.last_ic_vpage == (vpage & ~@as(u64, 0xfff))) {
            self.last_ic_vpage = tlb_invalid_tag;
        }
        const user_half = ((vpage >> 55) & 1) == 0;
        if (self.hasXferVpage(vpage)) {
            self.stats.xfer_bumps_tlbp += 1;
            if (user_half) self.bumpXferGenEl0() else self.bumpXferGenEl1();
        }
        if (user_half and el1_user_code) self.bumpXferGenEl1();
    }

    /// Clear ONLY `tlb_w` when a new code page is tracked, preserving all `tlb_r`!
    pub fn flushWriteTlb(self: *WasmJit) void {
        self.used_w.dropAll(&self.tlb_w);
        @memset(&self.tlb_w_ppages, 0);
    }

    /// Flush `tlb_w` ONLY if physical page `pa_base` might be cached in `tlb_w`.
    pub inline fn flushWriteTlbIfCached(self: *WasmJit, pa_base: u64) void {
        const pfn = pa_base >> 12;
        if ((self.tlb_w_ppages[@intCast((pfn >> 6) & 63)] & (@as(u64, 1) << @intCast(pfn & 63))) != 0) {
            self.flushWriteTlb();
        }
    }

    pub fn invalidateCode(self: *WasmJit) void {
        self.stats.code_flushes += 1;
        self.last_ic_vpage = tlb_invalid_tag;
        self.code_gen +%= 1;
        if (self.code_gen == 0) self.code_gen = 1;
        self.stats.xfer_bumps_code += 1;
        self.bumpXferGenAll();
    }

    pub fn invalidateCodePage(self: *WasmJit, pa_page: u64) void {
        self.stats.code_flushes += 1;
        self.last_ic_vpage = tlb_invalid_tag;
        const pfn = pa_page >> 12;
        const sb: usize = @intCast((pfn ^ (pfn >> 15)) & 32767);
        if ((self.slot_ppages[sb >> 6] & (@as(u64, 1) << @intCast(sb & 63))) != 0) {
            self.code_gen +%= 1;
            if (self.code_gen == 0) self.code_gen = 1;
        }
        const xb: usize = @intCast((pfn ^ (pfn >> 14)) & 16383);
        if ((self.xfer_ppages[xb >> 6] & (@as(u64, 1) << @intCast(xb & 63))) != 0) {
            self.stats.xfer_bumps_codep += 1;
            self.bumpXferGenAll();
        }
    }

    inline fn markSlotPages(self: *WasmJit, slot: *const SlotEntry) void {
        for (slot.paddrs[0..slot.paddr_count]) |pa| {
            const pfn = pa >> 12;
            const sb: usize = @intCast((pfn ^ (pfn >> 15)) & 32767);
            self.slot_ppages[sb >> 6] |= @as(u64, 1) << @intCast(sb & 63);
        }
    }

    pub fn resetAll(self: *WasmJit) void {
        if (self.smp_active == 0) resetSharedStraddlePaddrs();
        self.flushTlb();
        self.invalidateCode();
        for (0..self.slot_count) |i| {
            if (self.slots[i].valid) {
                host_api.tinyarm_jit_free(self.base_slot + @as(u32, @intCast(i)));
                self.slots[i].valid = false;
                self.slots[i].member_count = 0;
                self.slots[i].ref = 0;
            }
        }
        for (&self.blocks) |*set| {
            for (set) |*b| {
                b.valid = false;
                b.pc = tlb_invalid_tag;
            }
        }
        @memset(&self.block_fp, 0);
        self.evict_backoff = 0;
        self.evict_grace = 0;
        self.evict_win_compiles = 0;
        self.evict_win_evictions = 0;
        self.evict_win_start_insns = self.stats.jit_insns;
        self.evict_last_ns = 0;
        self.omg_promote_slot = 0;
        self.recomputeThreshold();
        @memset(&self.slot_ppages, 0);
        self.block_gen +%= 1;
        if (self.block_gen == 0) self.block_gen = 1;
    }

    inline fn clearRas(self: *WasmJit) void {
        @memset(&self.ras_pc, tlb_invalid_tag);
        self.ras_sp = 0;
    }

    /// The current address space starts without EL0 transfers.
    inline fn newXferGenEl0(self: *WasmJit) void {
        self.xfer_gen_el0_last +%= 128;
        if (self.xfer_gen_el0_last == 0) {
            self.xfer_gen_el0_last = 128;
            self.xfer_era +%= 1;
            self.forgetXferMarks();
            for (&self.xfer) |*set| {
                inline for (0..xfer_ways) |w| {
                    if ((set[w].el_gen & 3) == 0) set[w].tag_pc = tlb_invalid_tag;
                }
            }
        }
        self.xfer_gen_el0 = self.xfer_gen_el0_last;
        self.clearRas();
    }

    /// Ends the EL0 transfers of every address space, and with them the marks of
    /// their pages.
    inline fn bumpXferGenEl0(self: *WasmJit) void {
        self.newXferGenEl0();
        self.xfer_era +%= 1;
        @memset(&self.xfer_el0_vpages, @splat(0));
        if (self.xfer_el0_overflow) {
            @memset(&self.xfer_el0_bloom, 0);
            self.xfer_el0_overflow = false;
        }
    }

    /// Generations come again from here on: none may be taken for one in which
    /// the pages of a slot were marked, as those marks may be gone.
    fn forgetXferMarks(self: *WasmJit) void {
        for (self.slots[0..self.slot_count]) |*slot| slot.marked_xfer_gen = 0;
    }

    inline fn bumpXferGenEl1(self: *WasmJit) void {
        self.xfer_gen_el1 +%= 128;
        if (self.xfer_gen_el1 == 0) {
            self.xfer_gen_el1 = 128;
            self.forgetXferMarks();
            for (&self.xfer) |*set| {
                inline for (0..xfer_ways) |w| {
                    if ((set[w].el_gen & 3) != 0) set[w].tag_pc = tlb_invalid_tag;
                }
            }
        }
        self.clearRas();
        @memset(&self.xfer_el1_vpages, @splat(0));
        if (self.xfer_el1_overflow) {
            @memset(&self.xfer_el1_bloom, 0);
            self.xfer_el1_overflow = false;
        }
    }

    inline fn bumpXferGenAll(self: *WasmJit) void {
        self.bumpXferGenEl0();
        self.bumpXferGenEl1();
        @memset(&self.xfer_ppages, 0);
    }

    inline fn markXferSlotPages(self: *WasmJit, slot: *const SlotEntry) void {
        for (0..slot.paddr_count) |i| {
            const pfn = slot.paddrs[i] >> 12;
            const xb: usize = @intCast((pfn ^ (pfn >> 14)) & 16383);
            self.xfer_ppages[xb >> 6] |= @as(u64, 1) << @intCast(xb & 63);
            self.markXferVpage(slot.vpages[i]);
        }
    }

    inline fn evictXferPc(self: *WasmJit, pc: u64) void {
        const set_idx = xferSetIndex(pc);
        const set = &self.xfer[set_idx];
        inline for (0..xfer_ways) |w| {
            if (set[w].tag_pc == pc) set[w].tag_pc = tlb_invalid_tag;
        }
        for (&self.ras_pc) |*r| {
            if (r.* == pc) r.* = tlb_invalid_tag;
        }
    }

    inline fn installXfer(self: *WasmJit, pc: u64, mode_bits: u8, entry_pos: u8, table_idx: u32) void {
        self.markXferVpage(pc);
        const set_idx = xferSetIndex(pc);
        const set = &self.xfer[set_idx];
        const gen = if ((mode_bits & 3) == 0) self.xfer_gen_el0 else self.xfer_gen_el1;
        const el_gen = gen | @as(u32, mode_bits);
        const packed_idx: u32 = (@as(u32, entry_pos) << 24) | (table_idx & 0x00ff_ffff);
        inline for (0..xfer_ways) |w| {
            if (set[w].tag_pc == pc and set[w].el_gen == el_gen) {
                set[w].table_idx = packed_idx;
                if (w > 0) {
                    const hit = set[w];
                    var k: usize = w;
                    while (k > 0) : (k -= 1) set[k] = set[k - 1];
                    set[0] = hit;
                }
                return;
            }
        }
        // True 4-way MRU shift: insert at way 0 and push valid entries down so
        // 3-way and 4-way hot call cycles never conflict-thrash out to `runChunk`!
        set[3] = set[2];
        set[2] = set[1];
        set[1] = set[0];
        set[0] = .{
            .tag_pc = pc,
            .table_idx = packed_idx,
            .el_gen = el_gen,
        };
    }

    pub inline fn fillTlbR(self: *WasmJit, vpage: u64, el: u2, host_page: [*]u8) void {
        self.putTlbR(tlbEntryFor(vpage, el, host_page));
    }

    pub inline fn fillTlbW(self: *WasmJit, vpage: u64, pa_base: u64, el: u2, host_page: [*]u8) void {
        var entry = tlbEntryFor(vpage, el, host_page);
        entry.pfn = @truncate(pa_base >> 12);
        self.putTlbW(entry);
        // Also warm tlb_r on write miss so subsequent reads never miss!
        if (self.tlb_r[tlbIndex(vpage)].tag != entry.tag) {
            self.fillTlbR(vpage, el, host_page);
        }
    }

    inline fn tlbEntryFor(vpage: u64, el: u2, host_page: [*]u8) TlbEntry {
        return .{
            .tag = (vpage >> 12) | (@as(u64, el) << 52),
            .delta = @truncate(@as(u64, @intFromPtr(host_page)) -% vpage),
        };
    }

    inline fn putTlbR(self: *WasmJit, entry: TlbEntry) void {
        const idx: usize = @intCast(entry.tag & tlb_mask);
        self.used_r.note(&self.tlb_r, idx, entry.tag);
        self.tlb_r[idx] = entry;
    }

    inline fn putTlbW(self: *WasmJit, entry: TlbEntry) void {
        const idx: usize = @intCast(entry.tag & tlb_mask);
        self.used_w.note(&self.tlb_w, idx, entry.tag);
        self.tlb_w[idx] = entry;
        self.tlb_w_ppages[(entry.pfn >> 6) & 63] |= @as(u64, 1) << @intCast(entry.pfn & 63);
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
            self.smp_irq_sig_ptr = @intCast(@intFromPtr(&shared.gic.signal[cpu.cpu_index].val.raw));
            self.smp_stop_ptr = @intCast(@intFromPtr(&shared.stop.raw));
            self.smp_poll_ptr = @intCast(@intFromPtr(&per.poll_flags.raw));
            self.seen_tlb_req = cpu.smp_tlb_done;
        } else {
            self.smp_active = 0;
            self.up_irq_pending = @intFromBool(cpu.irqPendingNow());
        }
    }

    inline fn setBlockFp(self: *WasmJit, set_idx: usize, way: usize, fp: u8) void {
        const shift: u5 = @intCast(way * 8);
        const mask: u32 = @as(u32, 0xff) << shift;
        self.block_fp[set_idx] = (self.block_fp[set_idx] & ~mask) | (@as(u32, fp) << shift);
    }

    inline fn clearBlockFp(self: *WasmJit, set_idx: usize, way: usize) void {
        const shift: u5 = @intCast(way * 8);
        self.block_fp[set_idx] &= ~(@as(u32, 0xff) << shift);
    }

    /// Free a slot cleanly: unlink ALL cluster-0 member entries from `blocks`,
    /// evict them from `xfer`, reset their `DecodedBlock.jit_st`, and release the
    /// Wasm table slot back to the stub function so JS GC can collect the module.
    /// The physical page a region was compiled from at `pc`.
    inline fn slotPhysicalPage(slot: *const SlotEntry, pc: u64) ?u64 {
        const vpage = pc & ~@as(u64, 0xfff);
        for (slot.vpages[0..slot.paddr_count], slot.paddrs[0..slot.paddr_count]) |va, pa| {
            if (va == vpage) return pa;
        }
        return null;
    }

    fn freeSlot(self: *WasmJit, cpu: *aarch64_cpu.Cpu, slot_off: u16) void {
        const slot = &self.slots[slot_off];
        if (!slot.valid) return;
        for (0..slot.member_count) |m| {
            const mset = slot.member_sets[m];
            const mway = slot.member_ways[m];
            const b = &self.blocks[mset][mway];
            if (b.valid and b.slot_offset == slot_off) {
                const old_pc = b.pc;
                b.valid = false;
                b.pc = tlb_invalid_tag;
                self.clearBlockFp(mset, mway);
                self.evictXferPc(old_pc);
                cpu.setDecodedBlockJitState(old_pc, slotPhysicalPage(slot, old_pc), self.cur_threshold, self.block_gen);
            }
        }
        host_api.tinyarm_jit_free(self.base_slot + slot_off);
        slot.valid = false;
        slot.member_count = 0;
        slot.ref = 0;
    }

    fn allocSlot(self: *WasmJit, cpu: *aarch64_cpu.Cpu) struct { slot_off: u16, evicted: bool } {
        // 2nd-chance clock eviction over the per-CPU slot pool.
        // Keep `omg_promoted` regions permanently resident (`omg_budget` is at most
        // half of `slot_count`, which leaves the others freely rotating for Clang):
        // JSC pins OMG code in `FixedVMPoolExecutableAllocator` for the Worker's
        // lifetime anyway, so keeping promoted loops resident guarantees Clang can
        // never evict earlier subtests' OMG loops or force duplicate OMG compiles.
        var scanned: u32 = 0;
        while (scanned < self.slot_count * 4) : (scanned += 1) {
            const cand: u16 = @intCast(self.next_slot_cursor);
            self.next_slot_cursor = (self.next_slot_cursor + 1) % self.slot_count;
            const slot = &self.slots[cand];
            if (!slot.valid) {
                return .{ .slot_off = cand, .evicted = false };
            }
            if (slot.omg_promoted) continue;
            if (slot.ref != 0) {
                slot.ref -= 1;
                continue;
            }
            self.freeSlot(cpu, cand);
            self.stats.evictions += 1;
            return .{ .slot_off = cand, .evicted = true };
        }
        const fallback: u16 = @intCast(self.next_slot_cursor);
        self.next_slot_cursor = (self.next_slot_cursor + 1) % self.slot_count;
        if (self.slots[fallback].valid) {
            if (self.slots[fallback].omg_promoted and self.omg_count > 0) self.omg_count -= 1;
            self.freeSlot(cpu, fallback);
            self.stats.evictions += 1;
            return .{ .slot_off = fallback, .evicted = true };
        }
        return .{ .slot_off = fallback, .evicted = false };
    }

    inline fn currentModeBits(cpu: *const aarch64_cpu.Cpu) u8 {
        const el: u8 = cpu.current_el;
        const sa: u8 = if (el == 0)
            @intFromBool((cpu.sctlr_el1 & (1 << 4)) != 0)
        else
            @intFromBool((cpu.sctlr_el1 & (1 << 3)) != 0);
        const uci: u8 = @intFromBool(el >= 1 or (cpu.sctlr_el1 & (1 << 26)) != 0);
        const uct: u8 = @intFromBool(el >= 1 or (cpu.sctlr_el1 & (1 << 15)) != 0);
        const fpcr_rn: u8 = @intFromBool((cpu.fpcr & (3 << 22)) == 0);
        const fpcr_fz: u8 = @intFromBool((cpu.fpcr & (1 << 24)) != 0);
        return el | (sa << 2) | (uci << 3) | (uct << 4) | (fpcr_rn << 5) | (fpcr_fz << 6);
    }

    /// Fast O(1) lookup returning a validated `CompiledHint` for `DecodedBlock` caching.
    pub fn findCompiledHint(self: *const WasmJit, cpu: *const aarch64_cpu.Cpu, pc: u64, pa_page: u64) ?CompiledHint {
        const mode_bits = currentModeBits(cpu);
        const set_idx = blockSetIndex(pc, pa_page);
        const fp = blockFingerprint(pc, pa_page, mode_bits);
        const packed_fp = self.block_fp[set_idx];
        const diff = packed_fp ^ (@as(u32, fp) *% 0x0101_0101);
        var match_mask = (diff -% 0x0101_0101) & ~diff & 0x8080_8080;
        if (match_mask == 0) return null;
        const set = &self.blocks[set_idx];
        while (match_mask != 0) {
            const bit: u5 = @intCast(@ctz(match_mask));
            match_mask &= match_mask - 1;
            const b = &set[bit >> 3];
            if (b.matches(pc, pa_page, mode_bits)) {
                const slot = &self.slots[b.slot_offset];
                if (slot.valid) {
                    return .{
                        .slot_offset = b.slot_offset,
                        .entry_pos = b.entry_pos,
                        .mode_bits = mode_bits,
                        .slot_gen = slot.slot_gen,
                    };
                }
            }
        }
        return null;
    }

    /// `findCompiledHint` for the page `pc` is mapped to now.
    pub fn compiledHintAt(self: *const WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) ?CompiledHint {
        const pa_page = cpu.codePhysicalPage(mem, pc) orelse return null;
        return self.findCompiledHint(cpu, pc, pa_page);
    }

    /// Fast O(1) check used by `fillDecodedBlock` / `runDecodedBlockOnceHot`.
    pub fn hasCompiledPc(self: *const WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) bool {
        return self.compiledHintAt(cpu, mem, pc) != null;
    }

    /// Fast O(1) handoff from `DecodedBlock` cached hint directly to a compiled slot,
    /// avoiding a 4-way probe into the 2 MiB `WasmJit.blocks` table on every cold->JIT return!
    inline fn directCompiledTarget(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64, hint: CompiledHint) ?CompiledTarget {
        const mode_bits = currentModeBits(cpu);
        if (hint.mode_bits == mode_bits and hint.slot_offset < self.slot_count) {
            const slot = &self.slots[hint.slot_offset];
            if (slot.valid and slot.slot_gen == hint.slot_gen and slot.mode_bits == mode_bits) {
                const cur_cache_epoch = if ((mode_bits & 3) == 0) cpu.user_cache_epoch else cpu.cache_epoch;
                if (slot.cache_epoch == cur_cache_epoch and slot.code_gen == self.code_gen) {
                    slot.ref = if (slot.omg_promoted) 7 else 1;
                    const cur_xfer_gen = if ((mode_bits & 3) == 0) self.xfer_gen_el0 else self.xfer_gen_el1;
                    if (slot.marked_xfer_gen != cur_xfer_gen) {
                        self.markXferSlotPages(slot);
                        slot.marked_xfer_gen = cur_xfer_gen;
                    }
                    self.installXfer(pc, mode_bits, hint.entry_pos, slot.table_idx);
                    return .{ .table_idx = slot.table_idx, .slot_offset = hint.slot_offset, .entry_pos = hint.entry_pos };
                }
            }
        }
        return self.lookupCompiled(cpu, mem, pc);
    }

    /// Look up an already-compiled block (with lazy epoch revalidation) without compiling.
    inline fn lookupCompiled(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) ?CompiledTarget {
        const mode_bits = currentModeBits(cpu);
        const pa_page = cpu.codePhysicalPage(mem, pc) orelse {
            self.stats.lookup_miss += 1;
            return null;
        };
        const set_idx = blockSetIndex(pc, pa_page);
        const fp = blockFingerprint(pc, pa_page, mode_bits);
        const packed_fp = self.block_fp[set_idx];
        const diff = packed_fp ^ (@as(u32, fp) *% 0x0101_0101);
        var match_mask = (diff -% 0x0101_0101) & ~diff & 0x8080_8080;
        if (match_mask == 0) {
            self.stats.lookup_miss += 1;
            return null;
        }
        const set = &self.blocks[set_idx];

        while (match_mask != 0) {
            const bit: u5 = @intCast(@ctz(match_mask));
            match_mask &= match_mask - 1;
            const way: usize = bit >> 3;
            const b = &set[way];
            if (!b.matches(pc, pa_page, mode_bits)) continue;
            const slot = &self.slots[b.slot_offset];
            if (!slot.valid) {
                b.valid = false;
                b.pc = tlb_invalid_tag;
                self.clearBlockFp(set_idx, way);
                continue;
            }
            const cur_cache_epoch = if ((mode_bits & 3) == 0) cpu.user_cache_epoch else cpu.cache_epoch;
            const cur_xfer_gen = if ((mode_bits & 3) == 0) self.xfer_gen_el0 else self.xfer_gen_el1;
            if (slot.cache_epoch == cur_cache_epoch and slot.code_gen == self.code_gen) {
                slot.ref = if (slot.omg_promoted) 7 else 1;
                if (slot.marked_xfer_gen != cur_xfer_gen) {
                    self.markXferSlotPages(slot);
                    slot.marked_xfer_gen = cur_xfer_gen;
                }
                self.installXfer(pc, mode_bits, b.entry_pos, slot.table_idx);
                return .{ .table_idx = slot.table_idx, .slot_offset = b.slot_offset, .entry_pos = b.entry_pos };
            }
            const revalidation = revalidateSlot(self, cpu, mem, slot);
            if (revalidation == .current) {
                self.stats.reval_slot_ok += 1;
                slot.cache_epoch = cur_cache_epoch;
                slot.decoded_epoch = cpu.decoded_epoch;
                slot.code_gen = self.code_gen;
                slot.ref = 1;
                self.markSlotPages(slot);
                if (slot.marked_xfer_gen != cur_xfer_gen) {
                    self.markXferSlotPages(slot);
                    slot.marked_xfer_gen = cur_xfer_gen;
                }
                self.installXfer(pc, mode_bits, b.entry_pos, slot.table_idx);
                return .{ .table_idx = slot.table_idx, .slot_offset = b.slot_offset, .entry_pos = b.entry_pos };
            }
            self.stats.reval_slot_fail += 1;
            // Another page of the region is mapped differently here: the slot
            // still belongs to the address space it was compiled in.
            if (revalidation == .other_mapping) continue;
            // Stale slot: free slot and all of its member entries at once.
            self.freeSlot(cpu, b.slot_offset);
        }
        self.stats.lookup_miss += 1;
        return null;
    }

    /// Compile a multi-block region at `pc` and register ALL cluster-0 member PCs
    /// against one shared Wasm table slot.
    fn compileAt(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) ?CompiledTarget {
        const el = cpu.current_el;
        const mode_bits = currentModeBits(cpu);
        const sa_enabled = (mode_bits & (1 << 2)) != 0;
        const uci_enabled = (mode_bits & (1 << 3)) != 0;
        const uct_enabled = (mode_bits & (1 << 4)) != 0;
        const fpcr_rn = (mode_bits & (1 << 5)) != 0;
        const fpcr_fz = (mode_bits & (1 << 6)) != 0;

        const pa_page = cpu.codePhysicalPage(mem, pc);
        // The region holds for the translations of this epoch. Another core's
        // TLBI can end it while the host compiles.
        const translation_epoch = cpu.translationEpoch(el);
        const entry_fw = cpu.fetchCodeWordNoFault(mem, pc) orelse {
            // Transient `tlb_execute` miss (e.g. right after `TLBI` or `mode_bits` change):
            // do NOT permanently blacklist `pc` with `jit_st_never`; `stepSingleCold` will fill `tlb_execute`.
            return null;
        };
        const entry_paddr: u64 = entry_fw.paddr_base | (pc & 0xfff);
        const init_inline_slow: bool = isSharedInlineMemPaddr(entry_paddr);
        var init_extra_seeds: [4]u64 = @splat(0);
        const init_max_seeds: usize = if (self.is_spidermonkey or self.is_android_v8) 2 else 4;
        const init_extra_seed_count = loadSharedNoteHotSeeds(cpu, mem, entry_paddr, pc, init_max_seeds, &init_extra_seeds);
        const alloc = self.allocSlot(cpu);
        const slot_off = alloc.slot_off;
        const table_idx = self.base_slot + slot_off;

        const t_zig0 = if (self.profile_enabled) nowNs() else 0;
        const compile_res = compiler.compileRegion(self, cpu, mem, pc, el, sa_enabled, uci_enabled, uct_enabled, fpcr_rn, fpcr_fz, true, init_inline_slow, &.{}, &.{}, &.{}, init_extra_seeds[0..init_extra_seed_count], slot_off, false) orelse {
            if (self.profile_enabled) self.stats.t_compile_zig_ns += nowNs() -| t_zig0;
            self.stats.compiles_fail += 1;
            cpu.setDecodedBlockJitState(pc, pa_page, jit_st_never, self.block_gen);
            return null;
        };
        if (self.profile_enabled) self.stats.t_compile_zig_ns += nowNs() -| t_zig0;

        // Mark every physical & virtual code page touched by this region; flush `tlb_w`
        // ONLY when a genuinely new page transitioned 0 -> 1 AND was cached in `tlb_w`!
        for (compile_res.vpages[0..compile_res.paddr_count], compile_res.paddrs[0..compile_res.paddr_count]) |va, pa| {
            cpu.noteCompiledCodePage(el, va);
            if (cpu.trackDecodedCodePageWasNew(pa)) self.flushWriteTlbIfCached(pa);
        }

        // Rolling eviction-rate backoff:
        // - Desktop V8 & WebKit (with synchronous BBQ GC reclamation): gate on
        //   true thrashing rate (evictions per retired JIT instructions) so
        //   full-pool steady state never locks backoff at max (131K).
        // - SpiderMonkey & Android V8: step threshold up on slot-eviction pressure
        //   so giant multi-TU compilers (`Clang`/`cc1`/`cc1plus`) keep hot loops
        //   resident instead of churning the process-wide executable code pool.
        const sticky_pool = self.is_spidermonkey or self.is_android_v8;
        if (!sticky_pool) {
            const now_c = nowNs();
            if (self.evict_backoff > 0 and self.evict_last_ns != 0 and (now_c -| self.evict_last_ns) >= 1_000_000_000) {
                self.evict_backoff = 0;
                self.evict_grace = 512;
                self.evict_win_compiles = 0;
                self.evict_win_evictions = 0;
                self.evict_win_start_insns = self.stats.jit_insns;
                self.recomputeThreshold();
            }
            self.evict_last_ns = now_c;
            if (self.evict_grace > 0) self.evict_grace -= 1;
        }
        self.evict_win_compiles += 1;
        if (alloc.evicted) self.evict_win_evictions += 1;
        if (self.evict_win_compiles >= evict_window) {
            const retired = self.stats.jit_insns -| self.evict_win_start_insns;
            const max_eb: u32 = if (self.is_webkit) max_evict_backoff_webkit else max_evict_backoff;
            const high_pressure = if (sticky_pool)
                (self.evict_win_evictions >= evict_window / 2)
            else
                (self.evict_grace == 0 and self.evict_win_evictions >= (evict_window * 3) / 4 and retired < 4_096_000_000);
            const low_pressure = if (sticky_pool)
                (self.evict_win_evictions < evict_window / 8)
            else
                (self.evict_win_evictions < evict_window / 4 or retired >= 8_192_000_000);
            if (high_pressure and self.evict_backoff < max_eb) {
                self.evict_backoff += 1;
                self.recomputeThreshold();
            } else if (low_pressure and self.evict_backoff > 0) {
                self.evict_backoff -= 1;
                self.recomputeThreshold();
            }
            self.evict_win_compiles = 0;
            self.evict_win_evictions = 0;
            self.evict_win_start_insns = self.stats.jit_insns;
        }

        // SMP compile window: mark core as not running guest code during JS/V8 compile.
        const shared = cpu.smpShared();
        if (shared) |sh| sh.beginHostWait(cpu.cpu_index);
        const t_js0 = if (self.profile_enabled) nowNs() else 0;
        const rc = host_api.tinyarm_jit_compile(self.emit_buf[0..compile_res.wasm_len].ptr, @intCast(compile_res.wasm_len), table_idx);
        if (self.profile_enabled) self.stats.t_compile_js_ns += nowNs() -| t_js0;
        if (shared) |sh| {
            sh.endHostWait(cpu.cpu_index);
            cpu.smpServiceTlb();
            cpu.smpSyncDecodedEpoch();
        }
        if (rc == -2) {
            // Transient GC backpressure: do NOT blacklist; retry once GC catches up.
            self.stats.compiles_refused += 1;
            cpu.setDecodedBlockJitState(pc, pa_page, self.cur_threshold, self.block_gen);
            return null;
        }
        if (rc < 0) {
            self.stats.compiles_fail += 1;
            cpu.setDecodedBlockJitState(pc, pa_page, jit_st_never, self.block_gen);
            return null;
        }
        if (rc > 0) {
            const new_shift: u32 = @min(@as(u32, @intCast(rc - 1)), max_cost_shift);
            if (new_shift != self.host_cost_shift) {
                self.host_cost_shift = new_shift;
                self.recomputeThreshold();
            }
        }

        // If another core modified code while we compiled, discard cleanly.
        if (!compilePagesStillFresh(cpu, compile_res.paddrs[0..compile_res.paddr_count], compile_res.start_decoded_epoch)) {
            host_api.tinyarm_jit_free(table_idx);
            cpu.setDecodedBlockJitState(pc, pa_page, self.cur_threshold, self.block_gen);
            return null;
        }

        self.next_slot_gen +%= 1;
        if (self.next_slot_gen == 0) self.next_slot_gen = 1;
        const slot = &self.slots[slot_off];
        slot.* = .{
            .entry_pc = pc,
            .table_idx = table_idx,
            .slot_gen = self.next_slot_gen,
            .marked_xfer_gen = 0,
            .cache_epoch = translation_epoch,
            .decoded_epoch = cpu.decoded_epoch,
            .code_gen = self.code_gen,
            .mode_bits = mode_bits,
            .valid = true,
            .ref = 1,
            .hot_since_ns = if (self.is_webkit) nowNs() else 0,
            .no_coalesce = false,
            .inline_slow_mem = init_inline_slow,
            .is_self_loop = compile_res.is_self_loop,
            .prof_meta = compile_res.prof_meta,
            .prof_wasm_len = @intCast(@min(compile_res.wasm_len, 65535)),
            .faults = 0,
            .straddles = 0,
            .tlb_misses = 0,
            .hot_tlb_cnts = @splat(0),
            .hot_tlb_pcs = @splat(tlb_invalid_tag),
            .hot_dst_hits = 0,
            .hot_dst_pc = tlb_invalid_tag,
            .no_coal_pc_count = 0,
            .straddle_pc_count = 0,
            .tlb_fill_pc_count = 0,
            .extra_seeds = init_extra_seeds,
            .extra_seed_count = @intCast(init_extra_seed_count),
            .paddr_count = compile_res.paddr_count,
            .member_count = 0,
            .paddrs = compile_res.paddrs,
            .vpages = compile_res.vpages,
        };
        if (!self.keepsMapping(cpu, mem, slot)) {
            host_api.tinyarm_jit_free(table_idx);
            slot.valid = false;
            cpu.setDecodedBlockJitState(pc, pa_page, self.cur_threshold, self.block_gen);
            return null;
        }
        self.markSlotPages(slot);

        // Register ALL enterable member PCs of this region against `slot_off`!
        const primary_pos = self.registerSlotMembers(cpu, slot_off, mode_bits, table_idx, &compile_res);

        self.stats.compiles_ok += 1;
        self.stats.compile_bytes += compile_res.wasm_len;
        self.stats.compile_blocks += compile_res.block_count;
        self.stats.compile_insns += compile_res.insn_count;
        return .{ .table_idx = table_idx, .slot_offset = slot_off, .entry_pos = primary_pos };
    }

    /// Whether a slot just compiled still matches the page tables, which may
    /// have changed since its epoch; brings it up to the current epoch if so.
    fn keepsMapping(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, slot: *SlotEntry) bool {
        const el: u2 = @truncate(slot.mode_bits & 3);
        if (slot.cache_epoch == cpu.translationEpoch(el)) return true;
        if (revalidateSlot(self, cpu, mem, slot) != .current) return false;
        slot.cache_epoch = cpu.translationEpoch(el);
        return true;
    }

    fn registerSlotMembers(
        self: *WasmJit,
        cpu: *aarch64_cpu.Cpu,
        slot_off: u16,
        mode_bits: u8,
        table_idx: u32,
        compile_res: *const compiler.CompileResult,
    ) u8 {
        const slot = &self.slots[slot_off];
        var primary_pos: u8 = 0;
        for (0..compile_res.entry_count) |mi| {
            const mpc = compile_res.entry_pcs[mi];
            const mpos = compile_res.entry_pos[mi];
            const pa_page = slotPhysicalPage(slot, mpc) orelse continue;
            const set_idx = blockSetIndex(mpc, pa_page);
            const set = &self.blocks[set_idx];

            // Skip secondary member if already registered in `blocks` for this mode_bits.
            var already_exists = false;
            for (set) |*b| {
                if (b.matches(mpc, pa_page, mode_bits) and self.slots[b.slot_offset].valid) {
                    already_exists = true;
                    break;
                }
            }
            if (already_exists and mi > 0) continue;

            var way: usize = 0;
            var found_empty = false;
            for (set, 0..) |*b, i| {
                if (!b.valid or !self.slots[b.slot_offset].valid) {
                    way = i;
                    found_empty = true;
                    break;
                }
            }
            if (!found_empty) {
                way = self.set_rr[set_idx] % block_ways;
                var picked = false;
                for (0..block_ways) |k| {
                    const cand_way = (way + k) % block_ways;
                    const cand_slot = set[cand_way].slot_offset;
                    if (cand_slot != slot_off and !self.slots[cand_slot].omg_promoted and self.slots[cand_slot].ref == 0) {
                        way = cand_way;
                        picked = true;
                        break;
                    }
                }
                if (!picked) {
                    for (0..block_ways) |k| {
                        const cand_way = (way + k) % block_ways;
                        const cand_slot = set[cand_way].slot_offset;
                        if (cand_slot != slot_off and !self.slots[cand_slot].omg_promoted) {
                            way = cand_way;
                            break;
                        }
                    }
                }
                // Never clobber an entry belonging to the slot we are currently installing.
                if (set[way].slot_offset == slot_off) {
                    if (mi > 0) continue;
                }
                self.set_rr[set_idx] = @intCast((way + 1) % block_ways);
                const old = &set[way];
                if (old.valid) {
                    const old_pc = old.pc;
                    const old_pa = slotPhysicalPage(&self.slots[old.slot_offset], old_pc);
                    old.valid = false;
                    old.pc = tlb_invalid_tag;
                    self.clearBlockFp(set_idx, way);
                    self.evictXferPc(old_pc);
                    cpu.setDecodedBlockJitState(old_pc, old_pa, self.cur_threshold, self.block_gen);
                }
            }

            set[way] = .{
                .pc = mpc,
                .slot_offset = slot_off,
                .entry_pos = mpos,
                .mode_bits = mode_bits,
                .valid = true,
                .pfn_low = @truncate(pa_page >> 12),
            };
            self.setBlockFp(set_idx, way, blockFingerprint(mpc, pa_page, mode_bits));
            slot.member_sets[slot.member_count] = @intCast(set_idx);
            slot.member_ways[slot.member_count] = @intCast(way);
            slot.member_count += 1;

            const cur_xfer_gen = if ((mode_bits & 3) == 0) self.xfer_gen_el0 else self.xfer_gen_el1;
            if (slot.marked_xfer_gen != cur_xfer_gen) {
                self.markXferSlotPages(slot);
                slot.marked_xfer_gen = cur_xfer_gen;
            }
            self.installXfer(mpc, mode_bits, mpos, table_idx);
            cpu.setDecodedBlockCompiled(mpc, pa_page, self.block_gen, .{
                .slot_offset = slot_off,
                .entry_pos = mpos,
                .mode_bits = mode_bits,
                .slot_gen = slot.slot_gen,
            });
            if (mi == 0) primary_pos = mpos;
        }
        return primary_pos;
    }

    fn findSlotByEntryPc(self: *const WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, entry_pc: u64) ?u16 {
        const mode_bits = currentModeBits(cpu);
        const pa_page = cpu.codePhysicalPage(mem, entry_pc) orelse return null;
        const set_idx = blockSetIndex(entry_pc, pa_page);
        for (&self.blocks[set_idx]) |*b| {
            if (b.matches(entry_pc, pa_page, mode_bits)) {
                if (self.slots[b.slot_offset].valid and self.slots[b.slot_offset].entry_pc == entry_pc) {
                    return b.slot_offset;
                }
            }
        }
        return null;
    }

    inline fn checkTlbAlreadyCached(self: *const WasmJit, va: u64, el: u2, is_write: bool) bool {
        const vpn = va >> 12;
        const idx = tlbIndex(va);
        const want = vpn | (@as(u64, el) << 52);
        return if (is_write) (self.tlb_w[idx].tag == want) else (self.tlb_r[idx].tag == want);
    }

    /// Recompile a slot in-place with updated coalescing / targeted straddle-PC
    /// inline slow-mem flags after repeated true page-straddle exits.
    /// Detaches old member entries and bumps `xfer_gen` before re-registering so
    /// changed CFGs / `entry_pos` layouts (e.g. newly demand-paged code pages)
    /// can never leave stale `entry_pos` pointers in `blocks` or `xfer`.
    fn recompileSlot(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, slot_off: u16, allow_coalesce: bool, inline_slow_mem: bool, is_omg_promotion: bool) void {
        const slot = &self.slots[slot_off];
        if (!slot.valid) return;
        const pc = slot.entry_pc;
        const mode_bits = slot.mode_bits;
        if (mode_bits != currentModeBits(cpu)) return;
        if (slot.omg_promoted and !is_omg_promotion) {
            if (self.omg_count < self.omg_budget) {
                self.omg_count += 1;
            } else {
                slot.omg_promoted = false;
            }
        }
        const el: u2 = @truncate(mode_bits & 3);
        const sa_enabled = (mode_bits & (1 << 2)) != 0;
        const uci_enabled = (mode_bits & (1 << 3)) != 0;
        const uct_enabled = (mode_bits & (1 << 4)) != 0;
        const fpcr_rn = (mode_bits & (1 << 5)) != 0;
        const fpcr_fz = (mode_bits & (1 << 6)) != 0;

        const translation_epoch = cpu.translationEpoch(el);
        const compile_res = compiler.compileRegion(
            self,
            cpu,
            mem,
            pc,
            el,
            sa_enabled,
            uci_enabled,
            uct_enabled,
            fpcr_rn,
            fpcr_fz,
            allow_coalesce,
            inline_slow_mem,
            slot.no_coal_pcs[0..slot.no_coal_pc_count],
            slot.straddle_pcs[0..slot.straddle_pc_count],
            slot.tlb_fill_pcs[0..slot.tlb_fill_pc_count],
            slot.extra_seeds[0..slot.extra_seed_count],
            slot_off,
            slot.omg_promoted,
        ) orelse {
            slot.no_coalesce = !allow_coalesce;
            slot.inline_slow_mem = inline_slow_mem;
            return;
        };

        // Track any newly discovered physical & virtual code pages from the recompiled CFG.
        for (compile_res.vpages[0..compile_res.paddr_count], compile_res.paddrs[0..compile_res.paddr_count]) |va, pa| {
            cpu.noteCompiledCodePage(el, va);
            if (cpu.trackDecodedCodePageWasNew(pa)) self.flushWriteTlbIfCached(pa);
        }

        const shared = cpu.smpShared();
        if (shared) |sh| sh.beginHostWait(cpu.cpu_index);
        const compile_slot_arg: u32 = if (slot.omg_promoted) (slot.table_idx | compile_flag_allow_omg) else slot.table_idx;
        const rc = host_api.tinyarm_jit_compile(self.emit_buf[0..compile_res.wasm_len].ptr, @intCast(compile_res.wasm_len), compile_slot_arg);
        if (shared) |sh| {
            sh.endHostWait(cpu.cpu_index);
            cpu.smpServiceTlb();
            cpu.smpSyncDecodedEpoch();
        }
        if (rc == -2) {
            // Transient GC backpressure: preserve existing compiled slot & retry later.
            self.stats.compiles_refused += 1;
            return;
        }
        if (rc < 0) {
            slot.no_coalesce = !allow_coalesce;
            slot.inline_slow_mem = inline_slow_mem;
            slot.faults = 0;
            slot.straddles = 0;
            return;
        }

        // If another core modified code during recompile, discard the slot cleanly.
        if (!compilePagesStillFresh(cpu, compile_res.paddrs[0..compile_res.paddr_count], compile_res.start_decoded_epoch)) {
            self.freeSlot(cpu, slot_off);
            self.bumpXferGenAll();
            return;
        }

        // Detach all previous `blocks` members & evict ONLY their `xfer` entries
        // (avoids global `bumpXferGen()` wiping 32K cached transfers on a single recompile!).
        for (0..slot.member_count) |m| {
            const mset = slot.member_sets[m];
            const mway = slot.member_ways[m];
            const b = &self.blocks[mset][mway];
            if (b.valid and b.slot_offset == slot_off) {
                const old_pc = b.pc;
                b.valid = false;
                b.pc = tlb_invalid_tag;
                self.clearBlockFp(mset, mway);
                self.evictXferPc(old_pc);
                cpu.setDecodedBlockJitState(old_pc, slotPhysicalPage(slot, old_pc), self.cur_threshold, self.block_gen);
            }
        }

        self.next_slot_gen +%= 1;
        if (self.next_slot_gen == 0) self.next_slot_gen = 1;
        slot.slot_gen = self.next_slot_gen;
        slot.marked_xfer_gen = 0;
        slot.cache_epoch = translation_epoch;
        slot.decoded_epoch = cpu.decoded_epoch;
        slot.code_gen = self.code_gen;
        slot.no_coalesce = !allow_coalesce;
        slot.inline_slow_mem = inline_slow_mem;
        slot.faults = 0;
        slot.straddles = 0;
        slot.tlb_misses = 0;
        slot.hot_tlb_cnts = @splat(0);
        slot.hot_tlb_pcs = @splat(tlb_invalid_tag);
        slot.hot_dst_hits = 0;
        slot.hot_dst_pc = tlb_invalid_tag;
        slot.is_self_loop = compile_res.is_self_loop;
        slot.paddr_count = compile_res.paddr_count;
        slot.paddrs = compile_res.paddrs;
        slot.vpages = compile_res.vpages;
        slot.prof_meta = compile_res.prof_meta;
        if (self.is_webkit and !slot.omg_promoted) {
            // The new code may have another threshold, and asks only when it crosses it.
            slot.hot_retired = 0;
            slot.hot_since_ns = nowNs();
        }
        slot.prof_wasm_len = @intCast(@min(compile_res.wasm_len, 65535));
        slot.member_count = 0;
        if (!self.keepsMapping(cpu, mem, slot)) {
            self.freeSlot(cpu, slot_off);
            self.bumpXferGenAll();
            return;
        }
        self.markSlotPages(slot);

        _ = self.registerSlotMembers(cpu, slot_off, mode_bits, slot.table_idx, &compile_res);
        self.stats.compiles_ok += 1;
        self.stats.compile_bytes += compile_res.wasm_len;
    }

    noinline fn stepSingleCold(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) !void {
        @setEvalBranchQuota(20000);
        try cpu.stepInstructionHot(mem);
    }

    /// Executes up to `budget` guest instructions, combining compiled Wasm
    /// regions (with multi-entry `return_call_indirect` chaining) and zero-overhead
    /// `DecodedBlock` cold interpretation.
    pub fn runChunk(
        self: *WasmJit,
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        budget: u64,
    ) !u64 {
        if (comptime !enabled) return 0;
        if (!self.is_webkit and !self.is_spidermonkey) {
            self.js_poll_ctr +%= 1;
            if ((self.js_poll_ctr & 15) == 0) {
                if (cpu.smpShared()) |sh| {
                    // Busy secondary cores (`hooks == null`) otherwise stay in pure Wasm
                    // across billions of instructions, preventing V8 from servicing
                    // cross-isolate `WasmEngine::TriggerGC` `StackGuard` interrupts.
                    sh.beginHostWait(cpu.cpu_index);
                    _ = host_api.tinyarm_jit_caps();
                    sh.endHostWait(cpu.cpu_index);
                    cpu.smpServiceTlb();
                    cpu.smpSyncDecodedEpoch();
                }
            }
        }
        var executed: u64 = 0;
        const max_chunk: u64 = if (cpu.smpShared() != null) 131072 else 262144;
        const limit: u64 = @min(budget, max_chunk);

        self.syncSmpPointers(cpu);
        var prev_was_br = false;
        var pending_target: ?CompiledTarget = null;
        var last_tlb_retry_pc: u64 = tlb_invalid_tag;

        while (executed < limit and !cpu.power_down and !cpu.wfi_wait and !cpu.irq_window) {
            // The kernel may have returned to EL0 with FP access off.
            if (cpu.el0FpTrapped()) break;
            const do_sample = self.profile_enabled and ((self.stats.sample_ctr & 255) == 0);
            if (self.profile_enabled) self.stats.sample_ctr +%= 1;
            const maybe_target = if (pending_target) |pt| blk: {
                pending_target = null;
                break :blk pt;
            } else blk: {
                const t_lk0 = if (do_sample) nowNs() else 0;
                const found = self.lookupCompiled(cpu, mem, cpu.pc);
                if (do_sample) self.stats.t_lookup_ns += (nowNs() -| t_lk0) * 256;
                break :blk found;
            };
            if (maybe_target) |target| {
                if (prev_was_br) {
                    self.stats.exits_br_hit += 1;
                    prev_was_br = false;
                }
                const entry_el = cpu.current_el;
                const rem: i32 = @intCast(limit - executed);
                const arg_budget: i32 = rem | (@as(i32, target.entry_pos) << 24);
                self.faulted = 0;
                self.exit_reason = ExitReason.budget;
                self.exit_pc = cpu.pc;
                self.stats.jit_entries += 1;

                const func: RegionFn = @ptrFromInt(target.table_idx);
                self.entry_budget = rem;
                self.live_budget = rem;
                const t_j0 = if (do_sample) nowNs() else 0;
                const left = func(cpu, mem, self, arg_budget);
                self.entry_budget = 0;
                const dt_j_ns: u64 = if (do_sample) (nowNs() -| t_j0) * 256 else 0;
                if (do_sample) self.stats.t_jit_ns += dt_j_ns;
                const ran: u64 = @intCast(@max(rem - left, 0));
                if (ran > 0) {
                    last_tlb_retry_pc = tlb_invalid_tag;
                    cpu.insn_counter +%= ran;
                    executed += ran;
                    self.stats.jit_insns += ran;
                    if (entry_el == 0) self.stats.el0_jit_insns += ran else self.stats.el1_jit_insns += ran;
                    if (self.profile_enabled) {
                        const s = &self.slots[target.slot_offset];
                        s.prof_insns += ran;
                        s.prof_time_ns += dt_j_ns;
                        s.prof_entries += 1;
                    }
                }
                if (self.is_webkit and self.omg_promote_slot != 0) {
                    const promo_off_u32 = self.omg_promote_slot - 1;
                    self.omg_promote_slot = 0;
                    if (promo_off_u32 < self.slot_count) {
                        const promo_off: u16 = @intCast(promo_off_u32);
                        const ps = &self.slots[promo_off];
                        const shape = ps.prof_meta & 0x3;
                        if (ps.valid and !ps.omg_promoted and self.omg_count < webkitOmgBudgetForShape(self.omg_budget, shape)) {
                            const now = nowNs();
                            if (ps.mode_bits == currentModeBits(cpu) and webkitOmgHotEnough(shape, now -% ps.hot_since_ns)) {
                                ps.omg_promoted = true;
                                ps.ref = 7;
                                self.omg_count += 1;
                                self.recompileSlot(cpu, mem, promo_off, !ps.no_coalesce, ps.inline_slow_mem, true);
                                self.syncSmpPointers(cpu);
                            } else {
                                // Lukewarm, or crossed at an SVC or ERET, after which the other
                                // EL runs. The code asks only when it crosses: count again.
                                ps.hot_retired = 0;
                                ps.hot_since_ns = now;
                            }
                        }
                    }
                }
                if (self.exit_reason >= ExitReason.tlb_miss_r and self.exit_reason <= ExitReason.tlb_miss_coal_w) {
                    const t_tf0 = if (do_sample) nowNs() else 0;
                    defer if (do_sample) {
                        self.stats.t_tlb_flt_ns += (nowNs() -| t_tf0) * 256;
                    };
                    self.stats.exits_tlb_miss += 1;
                    if (self.profile_enabled) {
                        self.slots[target.slot_offset].prof_tlb_exits +|= 1;
                    }
                    const fault_pc = self.exit_pc;
                    const miss_va = self.exit_va;
                    const is_coal = (self.exit_reason >= ExitReason.tlb_miss_coal_r);
                    const is_write = (self.exit_reason == ExitReason.tlb_miss_w or self.exit_reason == ExitReason.tlb_miss_coal_w);
                    const was_cached = self.checkTlbAlreadyCached(miss_va, cpu.current_el, is_write);
                    var filled = was_cached;
                    if (!was_cached) {
                        filled = (helperFillTlb(cpu, mem, self, miss_va, if (is_write) 1 else 0) != 0);
                    }
                    // Record in-page SoftTLB misses BEFORE block-header fast retry so hot
                    // entry-PC loads/stores (e.g. `el0t_64_sync` stack `stp`, SHA-1 `ldp q`)
                    // promote promptly instead of taking hundreds of thousands of exits!
                    if (!was_cached and filled and ran < 16384 and !cpu.power_down and !cpu.wfi_wait and !cpu.irq_window) {
                        const miss_slot = self.findSlotByEntryPc(cpu, mem, self.fault_entry_pc) orelse target.slot_offset;
                        const ms = &self.slots[miss_slot];
                        const m_icnt = (ms.prof_meta >> 18) & 0x3ff;
                        if (ms.valid and !ms.inline_slow_mem) {
                            const mf_fetched = cpu.fetchCodeWordNoFault(mem, fault_pc);
                            const mf_word = if (mf_fetched) |fw| fw.insn else 0;
                            const is_uimm = (mf_word & 0x3b00_0000) == 0x3900_0000;
                            const is_unsc = (mf_word & 0x3b20_0000) == 0x3800_0000 and ((mf_word >> 10) & 3) != 2;
                            const is_rego = (mf_word & 0x3b20_0c00) == 0x3820_0800;
                            const is_pair = (mf_word & 0x3a00_0000) == 0x2800_0000;
                            const is_struct = (mf_word & 0xbf00_0000) == 0x0c00_0000;
                            const m_leaf = is_uimm or is_unsc or is_rego or is_pair or is_struct;
                            const streams = (m_icnt <= 18 or (ms.is_self_loop and m_icnt <= 36)) and
                                ran < (if (ms.is_self_loop) @as(u64, 2048) else @as(u64, 256));
                            // 1. Tiny pure-streaming loops (`<= 18` insns) and 1-block streaming
                            //    self-loops (`is_self_loop and <= 36` insns, e.g. ZSTD row-hash):
                            //    promote whole slot while keeping multi-block Clang/CPython DAGs pure-leaf!
                            if (streams and m_leaf) {
                                ms.tlb_misses +|= 1;
                                if (ms.tlb_misses >= 256) {
                                    if (ms.paddr_count > 0) {
                                        recordSharedInlineMemPaddr(ms.paddrs[0] | (ms.entry_pc & 0xfff));
                                    }
                                    self.recompileSlot(cpu, mem, miss_slot, !ms.no_coalesce, true, false);
                                    self.syncSmpPointers(cpu);
                                }
                            } else if (!streams and (((mf_word >> 26) & 1) != 0 or cpu.current_el == 1 or is_coal) and (is_pair or is_uimm or is_unsc or is_struct) and
                                (miss_va & 0xfff) <= (if (cpu.current_el == 1) @as(u64, 4096 - 16) else @as(u64, 4096 - 32)) and
                                ms.tlb_fill_pc_count < ms.tlb_fill_pcs.len)
                            {
                                // 2. Larger streaming vector loops (SHA-1 `ldp q`), hot EL1
                                //    exception/kernel paths (`el0t_64_sync`) and the head of a
                                //    coalesced group (the first round of a copy of a page):
                                //    4-slot Misra-Gries top-K tracker (`>= 64` misses) promotes
                                //    multiple alternating PCs!
                                var matched_k: ?usize = null;
                                var empty_k: ?usize = null;
                                for (0..4) |tk| {
                                    if (ms.hot_tlb_pcs[tk] == fault_pc) {
                                        matched_k = tk;
                                        break;
                                    }
                                    if (empty_k == null and ms.hot_tlb_cnts[tk] == 0) empty_k = tk;
                                }
                                if (matched_k) |tk| {
                                    ms.hot_tlb_cnts[tk] +|= 1;
                                    if (ms.hot_tlb_cnts[tk] >= 64) {
                                        ms.hot_tlb_cnts[tk] = 0;
                                        ms.hot_tlb_pcs[tk] = tlb_invalid_tag;
                                        var already = false;
                                        for (ms.tlb_fill_pcs[0..ms.tlb_fill_pc_count]) |tpc| {
                                            if (tpc == fault_pc) {
                                                already = true;
                                                break;
                                            }
                                        }
                                        if (!already) {
                                            ms.tlb_fill_pcs[ms.tlb_fill_pc_count] = fault_pc;
                                            ms.tlb_fill_pc_count += 1;
                                            if (mf_fetched) |fw| {
                                                recordSharedTlbFillPaddr(fw.paddr_base | (fault_pc & 0xfff));
                                            }
                                            self.recompileSlot(cpu, mem, miss_slot, !ms.no_coalesce, false, false);
                                            self.syncSmpPointers(cpu);
                                        }
                                    }
                                } else if (empty_k) |tk| {
                                    ms.hot_tlb_pcs[tk] = fault_pc;
                                    ms.hot_tlb_cnts[tk] = 1;
                                } else {
                                    for (0..4) |tk| {
                                        if (ms.hot_tlb_cnts[tk] > 0) ms.hot_tlb_cnts[tk] -= 1;
                                        if (ms.hot_tlb_cnts[tk] == 0) ms.hot_tlb_pcs[tk] = tlb_invalid_tag;
                                    }
                                }
                            }
                        }
                    }
                    // Fast block-header TLB retry: when a normal in-page SoftTLB fill succeeds
                    // at a compiled block entry, re-enter JIT directly instead of falling back
                    // to `stepSingleCold` + `runDecodedOneBlockCold` (avoids 23-MIPS block interp
                    // and `decoded_cache` pollution!). Guarded by `last_tlb_retry_pc` (max 1 retry).
                    if (!was_cached and filled and fault_pc != last_tlb_retry_pc and
                        (miss_va & 0xfff) <= (if (is_coal) @as(u64, 4096 - 256) else @as(u64, 4096 - 32)))
                    {
                        if (self.compiledHintAt(cpu, mem, fault_pc)) |h| {
                            if (self.directCompiledTarget(cpu, mem, fault_pc, h)) |retry_t| {
                                cpu.pc = fault_pc;
                                last_tlb_retry_pc = fault_pc;
                                pending_target = retry_t;
                                continue;
                            }
                        }
                    }
                    cpu.pc = fault_pc;
                    try stepSingleCold(cpu, mem);
                    if (self.smp_active == 0) self.up_irq_pending = @intFromBool(cpu.irqPendingNow());
                    executed += 1;
                    self.stats.interp_insns += 1;
                    if (!cpu.power_down and !cpu.wfi_wait and !cpu.irq_window and cpu.pc == fault_pc +% 4) {
                        if (was_cached or (is_coal and !filled)) {
                            const fault_slot = self.findSlotByEntryPc(cpu, mem, self.fault_entry_pc) orelse target.slot_offset;
                            const s = &self.slots[fault_slot];
                            if (s.valid) {
                                const f_fetched = cpu.fetchCodeWordNoFault(mem, fault_pc);
                                const f_word = if (f_fetched) |fw| fw.insn else 0;
                                const f_paddr: u64 = if (f_fetched) |fw| (fw.paddr_base | (fault_pc & 0xfff)) else 0;
                                const is_ls_uimm = (f_word & 0x3b00_0000) == 0x3900_0000;
                                const is_ls_unsc = (f_word & 0x3b20_0000) == 0x3800_0000 and ((f_word >> 10) & 3) != 2;
                                const is_ls_rego = (f_word & 0x3b20_0c00) == 0x3820_0800;
                                const is_pair_ls = (f_word & 0x3a00_0000) == 0x2800_0000;
                                const struct_bytes: u32 = if ((f_word & 0xbf00_0000) == 0x0c00_0000) blk_lm: {
                                    const mq = ((f_word >> 30) & 1) != 0;
                                    const mop: u4 = @truncate((f_word >> 12) & 0xf);
                                    const mn: u32 = switch (mop) {
                                        0b0111 => 1,
                                        0b1010, 0b1000 => 2,
                                        0b0110, 0b0100 => 3,
                                        0b0010, 0b0000 => 4,
                                        else => 0,
                                    };
                                    break :blk_lm mn * (if (mq) @as(u32, 16) else 8);
                                } else 0;
                                const is_leaf_straddle = is_ls_uimm or is_ls_unsc or is_ls_rego or is_pair_ls or (struct_bytes != 0);
                                const acc_bytes: u32 = blk_ab: {
                                    if (struct_bytes != 0) break :blk_ab struct_bytes;
                                    const f_vec = ((f_word >> 26) & 1) != 0;
                                    if (is_pair_ls) {
                                        const opc: u2 = @truncate((f_word >> 30) & 3);
                                        if (f_vec) {
                                            if (opc == 3) break :blk_ab 0;
                                            break :blk_ab @as(u32, 8) << opc; // S=8B, D=16B, Q=32B pair
                                        }
                                        break :blk_ab if ((opc & 2) != 0) 16 else 8;
                                    } else if (is_ls_uimm or is_ls_unsc or is_ls_rego) {
                                        const sz: u2 = @truncate((f_word >> 30) & 3);
                                        const opc: u2 = @truncate((f_word >> 22) & 3);
                                        if (f_vec and sz == 0 and (opc & 2) != 0) break :blk_ab 16; // LDR/STR Q
                                        break :blk_ab @as(u32, 1) << sz;
                                    }
                                    break :blk_ab 0;
                                };
                                const is_true_straddle = acc_bytes >= 2 and (((miss_va & 0xfff) + acc_bytes) > 4096);
                                if (is_coal and !s.no_coalesce) {
                                    // Peel `fault_pc` into `no_coal_pcs` (10-op normal pure-leaf load/store!)
                                    // WITHOUT emitting 80-op 2-page straddle codegen or polluting
                                    // `shared_straddle_paddrs` with aligned struct loads!
                                    if (ran < 4096) {
                                        s.faults +|= 1;
                                        if (s.faults >= 128) {
                                            var promoted_pc = false;
                                            if (was_cached and s.no_coal_pc_count < s.no_coal_pcs.len) {
                                                var already = false;
                                                for (s.no_coal_pcs[0..s.no_coal_pc_count]) |npc| {
                                                    if (npc == fault_pc) {
                                                        already = true;
                                                        break;
                                                    }
                                                }
                                                if (!already) {
                                                    s.no_coal_pcs[s.no_coal_pc_count] = fault_pc;
                                                    s.no_coal_pc_count += 1;
                                                    self.stats.recomp_straddle += 1;
                                                    self.recompileSlot(cpu, mem, fault_slot, true, s.inline_slow_mem, false);
                                                    self.syncSmpPointers(cpu);
                                                    promoted_pc = true;
                                                }
                                            }
                                            if (!promoted_pc) {
                                                self.stats.recomp_coal += 1;
                                                self.recompileSlot(cpu, mem, fault_slot, false, s.inline_slow_mem, false);
                                                self.syncSmpPointers(cpu);
                                            }
                                        }
                                    }
                                } else if (was_cached and !is_coal and !s.inline_slow_mem) {
                                    // Record ONLY genuinely page-straddling scalar/vector/LD1..LD4/ST1..ST4 PCs
                                    // (`>= 16` true straddles -> 2-page pure-leaf straddle + cross-core hint).
                                    if (is_leaf_straddle and is_true_straddle and s.straddle_pc_count < s.straddle_pcs.len) {
                                        s.straddles +|= 1;
                                        if (s.straddles >= 32) {
                                            var already = false;
                                            for (s.straddle_pcs[0..s.straddle_pc_count]) |spc| {
                                                if (spc == fault_pc) {
                                                    already = true;
                                                    break;
                                                }
                                            }
                                            if (!already) {
                                                s.straddle_pcs[s.straddle_pc_count] = fault_pc;
                                                s.straddle_pc_count += 1;
                                                recordSharedStraddlePaddr(f_paddr);
                                                self.stats.recomp_straddle += 1;
                                                self.recompileSlot(cpu, mem, fault_slot, !s.no_coalesce, false, false);
                                                self.syncSmpPointers(cpu);
                                            } else {
                                                s.straddles = 0;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        if (executed < limit and !self.hasCompiledPc(cpu, mem, cpu.pc)) {
                            const rem_blk = try cpu.runDecodedOneBlockCold(mem, @intCast(limit - executed));
                            executed += rem_blk;
                            self.stats.interp_insns += rem_blk;
                        }
                        if (cpu.decoded_epoch != self.seen_epoch) break;
                        continue;
                    }
                    self.cur_el = cpu.current_el;
                    const irq_t = cpu.irqPendingNow();
                    if (self.smp_active == 0) self.up_irq_pending = @intFromBool(irq_t);
                    const smp_t = self.smp_active == 0 or
                        @as(*const std.atomic.Value(u32), @ptrFromInt(self.smp_poll_ptr)).load(.monotonic) == 0;
                    if (!cpu.power_down and !cpu.wfi_wait and !cpu.irq_window and !irq_t and smp_t and
                        cpu.decoded_epoch == self.seen_epoch)
                    {
                        continue;
                    }
                    break;
                }
                if (self.exit_reason == ExitReason.step_one) {
                    const step_pc = self.exit_pc;
                    cpu.pc = step_pc;
                    try stepSingleCold(cpu, mem);
                    if (self.smp_active == 0) self.up_irq_pending = @intFromBool(cpu.irqPendingNow());
                    executed += 1;
                    self.stats.interp_insns += 1;
                    if (!cpu.power_down and !cpu.wfi_wait and !cpu.irq_window and cpu.pc == step_pc +% 4) {
                        if (executed < limit and !self.hasCompiledPc(cpu, mem, cpu.pc)) {
                            const rem_blk = try cpu.runDecodedOneBlockCold(mem, @intCast(limit - executed));
                            executed += rem_blk;
                            self.stats.interp_insns += rem_blk;
                        }
                        if (cpu.decoded_epoch != self.seen_epoch) break;
                        continue;
                    }
                    break;
                }
                if (self.exit_reason == ExitReason.fault) {
                    self.stats.exits_fault += 1;
                    Stats.recordPc(&self.stats.fault_hist, self.exit_pc);
                    const fault_pc = self.exit_pc;
                    cpu.pc = fault_pc;
                    try stepSingleCold(cpu, mem);
                    if (self.smp_active == 0) self.up_irq_pending = @intFromBool(cpu.irqPendingNow());
                    executed += 1;
                    self.stats.interp_insns += 1;
                    if (!cpu.power_down and !cpu.wfi_wait and !cpu.irq_window and cpu.pc == fault_pc +% 4) {
                        const fault_slot = self.findSlotByEntryPc(cpu, mem, self.fault_entry_pc) orelse target.slot_offset;
                        const s = &self.slots[fault_slot];
                        if (s.valid and !s.no_coalesce) {
                            s.faults +|= 1;
                            if (s.faults >= 8) {
                                self.stats.recomp_coal += 1;
                                self.recompileSlot(cpu, mem, fault_slot, false, s.inline_slow_mem, false);
                                self.syncSmpPointers(cpu);
                            }
                        }
                        if (executed < limit and !self.hasCompiledPc(cpu, mem, cpu.pc)) {
                            const rem_blk = try cpu.runDecodedOneBlockCold(mem, @intCast(limit - executed));
                            executed += rem_blk;
                            self.stats.interp_insns += rem_blk;
                        }
                    }
                    self.cur_el = cpu.current_el;
                    const irq_f = cpu.irqPendingNow();
                    if (self.smp_active == 0) self.up_irq_pending = @intFromBool(irq_f);
                    const smp_f = self.smp_active == 0 or
                        @as(*const std.atomic.Value(u32), @ptrFromInt(self.smp_poll_ptr)).load(.monotonic) == 0;
                    if (!cpu.power_down and !cpu.wfi_wait and !cpu.irq_window and !irq_f and smp_f and
                        cpu.decoded_epoch == self.seen_epoch)
                    {
                        continue;
                    }
                    break;
                }
                if (self.exit_reason == ExitReason.smp_event) {
                    self.stats.exits_smp += 1;
                    break;
                }
                if (self.exit_reason == ExitReason.fallback_exit) {
                    self.stats.exits_fallback += 1;
                    self.cur_el = cpu.current_el;
                    const irq_now = cpu.irqPendingNow();
                    if (self.smp_active == 0) self.up_irq_pending = @intFromBool(irq_now);
                    const smp_clean = self.smp_active == 0 or
                        @as(*const std.atomic.Value(u32), @ptrFromInt(self.smp_poll_ptr)).load(.monotonic) == 0;
                    if (!cpu.power_down and !cpu.wfi_wait and !cpu.irq_window and !irq_now and smp_clean and
                        cpu.decoded_epoch == self.seen_epoch and
                        !(cpu.current_el == 0 and ((cpu.cpacr_el1 >> 20) & 3) != 3))
                    {
                        continue;
                    }
                    break;
                }
                if (self.exit_reason == ExitReason.budget) {
                    self.stats.exits_budget += 1;
                    Stats.recordPc(&self.stats.budget_hist, cpu.pc);
                } else {
                    self.stats.exits_branch += 1;
                    if (self.profile_enabled) {
                        self.slots[target.slot_offset].prof_br_exits +|= 1;
                    }
                    if ((self.stats.exits_branch & 63) == 0) {
                        const dst_pc = cpu.pc;
                        Stats.recordPc(&self.stats.br_hist, dst_pc);
                        // Sampled Boyer-Moore `noteHot` dynamic region merging: ONLY for regions
                        // containing an indirect `BR` or `BLR` (computed-goto / virtual dispatch)
                        // with real block/insn headroom! Never merge on `RET` or `Shape C-Natural`
                        // loops (eliminates ~190K wasted recompiles & dead caller code bloat!).
                        if (self.evict_backoff == 0) {
                            if (self.findSlotByEntryPc(cpu, mem, self.fault_entry_pc)) |src_slot_off| {
                                const s = &self.slots[src_slot_off];
                                const shape = s.prof_meta & 3;
                                const blks = (s.prof_meta >> 12) & 0x3f;
                                const icnt = (s.prof_meta >> 18) & 0x3ff;
                                const has_br = (s.prof_meta & compiler.meta_has_br) != 0;
                                const has_blr = (s.prof_meta & compiler.meta_has_blr) != 0;
                                const max_seeds: usize = if (self.is_spidermonkey or self.is_android_v8) 2 else s.extra_seeds.len;
                                if (s.valid and !s.omg_promoted and !s.is_self_loop and shape != 1 and (has_br or has_blr) and
                                    s.extra_seed_count < max_seeds and blks + 4 <= compiler.max_blocks and
                                    icnt + 48 <= compiler.max_region_insns and dst_pc != s.entry_pc)
                                {
                                    const need_hits: u16 = if (has_br) 12 else 64;
                                    if (s.hot_dst_pc == dst_pc) {
                                        s.hot_dst_hits +|= 1;
                                        if (s.hot_dst_hits >= need_hits) {
                                            s.hot_dst_hits = 0;
                                            var dup = false;
                                            for (s.extra_seeds[0..s.extra_seed_count]) |es| {
                                                if (es == dst_pc) {
                                                    dup = true;
                                                    break;
                                                }
                                            }
                                            if (!dup) {
                                                if (self.compiledHintAt(cpu, mem, dst_pc)) |dh| {
                                                    if (dh.slot_offset == src_slot_off) dup = true;
                                                }
                                            }
                                            if (!dup and cpu.fetchCodeWordNoFault(mem, dst_pc) != null) {
                                                s.extra_seeds[s.extra_seed_count] = dst_pc;
                                                s.extra_seed_count += 1;
                                                if (s.paddr_count > 0) {
                                                    recordSharedNoteHotEdge(s.paddrs[0] | (s.entry_pc & 0xfff), s.entry_pc, dst_pc);
                                                }
                                                self.stats.recomp_notehot += 1;
                                                self.recompileSlot(cpu, mem, src_slot_off, !s.no_coalesce, s.inline_slow_mem, false);
                                                self.syncSmpPointers(cpu);
                                            }
                                        }
                                    } else if (s.hot_dst_hits > 1) {
                                        s.hot_dst_hits -= 1;
                                    } else {
                                        s.hot_dst_pc = dst_pc;
                                        s.hot_dst_hits = 1;
                                    }
                                }
                            }
                        }
                    }
                    prev_was_br = true;
                }
                continue;
            }
            const was_jit_exit = prev_was_br;
            prev_was_br = false;

            // Cold path: run full-speed chained DecodedBlocks until a compiled
            // block is reached, a block hits `cur_threshold`, or chunk expires!
            const cold_el = cpu.current_el;
            const rem_u32: u32 = @intCast(limit - executed);
            const t_i0 = if (do_sample) nowNs() else 0;
            const cold = try cpu.runDecodedUntilJit(mem, rem_u32, self, was_jit_exit);
            if (do_sample) self.stats.t_interp_ns += (nowNs() -| t_i0) * 256;
            if (cold.steps > 0) {
                executed += cold.steps;
                self.stats.interp_insns += cold.steps;
                if (cold_el == 0) self.stats.el0_interp_insns += cold.steps else self.stats.el1_interp_insns += cold.steps;
            }
            if (cpu.power_down or cpu.wfi_wait or cpu.irq_window or executed >= limit) break;

            switch (cold.action) {
                .enter_compiled => {
                    const found = if (cold.hint) |h|
                        self.directCompiledTarget(cpu, mem, cpu.pc, h)
                    else
                        self.lookupCompiled(cpu, mem, cpu.pc);
                    if (found) |t| {
                        pending_target = t;
                        continue;
                    }
                    // Same PC under a new mode_bits (e.g. FPCR.FZ changed): compile new variant!
                    const compiled = self.compileAt(cpu, mem, cpu.pc);
                    self.syncSmpPointers(cpu);
                    if (compiled) |t| {
                        pending_target = t;
                        continue;
                    }
                    try stepSingleCold(cpu, mem);
                    executed += 1;
                    self.stats.interp_insns += 1;
                },
                .compile_now => {
                    const target_pc = if (self.pending_compile_pc != 0) self.pending_compile_pc else cpu.pc;
                    self.pending_compile_pc = 0;
                    const compiled = self.compileAt(cpu, mem, target_pc);
                    self.syncSmpPointers(cpu);
                    if (target_pc == cpu.pc) {
                        if (compiled) |t| {
                            pending_target = t;
                            continue;
                        }
                        try stepSingleCold(cpu, mem);
                        executed += 1;
                        self.stats.interp_insns += 1;
                    }
                },
                .none => {
                    if (cold.steps == 0) {
                        try stepSingleCold(cpu, mem);
                        executed += 1;
                        self.stats.interp_insns += 1;
                    }
                },
            }
        }
        return executed;
    }

    pub fn printStats(self: *const WasmJit, cpu: *const aarch64_cpu.Cpu, writer: *std.Io.Writer) !void {
        const cpu_index = cpu.cpu_index;
        const total = self.stats.jit_insns + self.stats.interp_insns;
        const pct = if (total > 0) 100.0 * @as(f64, @floatFromInt(self.stats.jit_insns)) / @as(f64, @floatFromInt(total)) else 0.0;
        try writer.print(
            "tinyarm-wasm-jit[cpu{d}]: caps=0x{x} thr={d}(cs={d},eb={d}) compiled={d} (fail={d}, ref={d}, evict={d}, {d} B, {d} blks, {d} insns) jit={d} ({d:.1}%) interp={d} entries={d} exits(bud={d} br={d}(hit={d}) tlb={d} flt={d} fb={d} smp={d}) fallback={d} ld_slow={d} st_slow={d} tlb_flush={d} code_flush={d}\n",
            .{
                cpu_index,
                self.caps,
                self.cur_threshold,
                self.host_cost_shift,
                self.evict_backoff,
                self.stats.compiles_ok,
                self.stats.compiles_fail,
                self.stats.compiles_refused,
                self.stats.evictions,
                self.stats.compile_bytes,
                self.stats.compile_blocks,
                self.stats.compile_insns,
                self.stats.jit_insns,
                pct,
                self.stats.interp_insns,
                self.stats.jit_entries,
                self.stats.exits_budget,
                self.stats.exits_branch,
                self.stats.exits_br_hit,
                self.stats.exits_tlb_miss,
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
        try writer.print(
            "  xray: el0(jit={d}M interp={d}M) el1(jit={d}M interp={d}M) omg={d}/{d} xfer_bumps(tlb={d} tlbp={d} code={d} codep={d}) reval(ok={d} fail={d}) recomp(c={d} s={d} nh={d}) lk_miss={d} dec(fills={d} conf={d} reval={d} code_wr={d} tlbi_pg={d}) time_ms(jit={d:.0} interp={d:.0} lk={d:.0} tf={d:.0} zig_c={d:.0} js_c={d:.0})\n",
            .{
                self.stats.el0_jit_insns / 1_000_000,
                self.stats.el0_interp_insns / 1_000_000,
                self.stats.el1_jit_insns / 1_000_000,
                self.stats.el1_interp_insns / 1_000_000,
                self.omg_count,
                self.omg_budget,
                self.stats.xfer_bumps_tlb,
                self.stats.xfer_bumps_tlbp,
                self.stats.xfer_bumps_code,
                self.stats.xfer_bumps_codep,
                self.stats.reval_slot_ok,
                self.stats.reval_slot_fail,
                self.stats.recomp_coal,
                self.stats.recomp_straddle,
                self.stats.recomp_notehot,
                self.stats.lookup_miss,
                cpu.decoded_fills,
                cpu.decoded_conflicts,
                cpu.decoded_revalidations,
                cpu.decoded_code_writes,
                cpu.tlbi_pages,
                @as(f64, @floatFromInt(self.stats.t_jit_ns)) / 1e6,
                @as(f64, @floatFromInt(self.stats.t_interp_ns)) / 1e6,
                @as(f64, @floatFromInt(self.stats.t_lookup_ns)) / 1e6,
                @as(f64, @floatFromInt(self.stats.t_tlb_flt_ns)) / 1e6,
                @as(f64, @floatFromInt(self.stats.t_compile_zig_ns)) / 1e6,
                @as(f64, @floatFromInt(self.stats.t_compile_js_ns)) / 1e6,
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

        var b_sorted = self.stats.budget_hist;
        std.mem.sort(PcHistEntry, &b_sorted, {}, struct {
            fn gt(_: void, a: PcHistEntry, b: PcHistEntry) bool {
                return a.count > b.count;
            }
        }.gt);
        var bp: usize = 0;
        for (b_sorted) |e| {
            if (e.count == 0 or bp >= 6) break;
            if (bp == 0) try writer.writeAll("  top budget PCs:");
            try writer.print(" 0x{x}({d})", .{ e.pc, e.count });
            bp += 1;
        }
        if (bp > 0) try writer.writeByte('\n');

        var f_sorted = self.stats.fault_hist;
        std.mem.sort(PcHistEntry, &f_sorted, {}, struct {
            fn gt(_: void, a: PcHistEntry, b: PcHistEntry) bool {
                return a.count > b.count;
            }
        }.gt);
        var fp: usize = 0;
        for (f_sorted) |e| {
            if (e.count == 0 or fp >= 6) break;
            if (fp == 0) try writer.writeAll("  top fault PCs:");
            try writer.print(" 0x{x}({d})", .{ e.pc, e.count });
            fp += 1;
        }
        if (fp > 0) try writer.writeByte('\n');
        var br_sorted = self.stats.br_hist;
        std.mem.sort(PcHistEntry, &br_sorted, {}, struct {
            fn gt(_: void, a: PcHistEntry, b: PcHistEntry) bool {
                return a.count > b.count;
            }
        }.gt);
        var brp: usize = 0;
        for (br_sorted) |e| {
            if (e.count == 0 or brp >= 6) break;
            if (brp == 0) try writer.writeAll("  top br_miss PCs(x64):");
            try writer.print(" 0x{x}({d})", .{ e.pc, e.count });
            brp += 1;
        }
        if (brp > 0) try writer.writeByte('\n');
        if (self.profile_enabled) {
            const TopItem = struct {
                slot_idx: u16,
                time_ns: u64,
                insns: u64,
            };
            var top: [20]TopItem = undefined;
            var top_n: usize = 0;
            var tot_slot_ns: u64 = 0;
            for (self.slots[0..self.slot_count], 0..) |*s, si| {
                if (!s.valid or s.prof_insns == 0) continue;
                tot_slot_ns += s.prof_time_ns;
                const cand = TopItem{ .slot_idx = @intCast(si), .time_ns = s.prof_time_ns, .insns = s.prof_insns };
                if (top_n < top.len) {
                    top[top_n] = cand;
                    top_n += 1;
                } else {
                    var min_i: usize = 0;
                    for (1..top_n) |ti| {
                        if (top[ti].time_ns < top[min_i].time_ns or
                            (top[ti].time_ns == top[min_i].time_ns and top[ti].insns < top[min_i].insns))
                        {
                            min_i = ti;
                        }
                    }
                    if (cand.time_ns > top[min_i].time_ns or
                        (cand.time_ns == top[min_i].time_ns and cand.insns > top[min_i].insns))
                    {
                        top[min_i] = cand;
                    }
                }
            }
            std.mem.sort(TopItem, top[0..top_n], {}, struct {
                fn gt(_: void, a: TopItem, b: TopItem) bool {
                    if (a.time_ns != b.time_ns) return a.time_ns > b.time_ns;
                    return a.insns > b.insns;
                }
            }.gt);
            const sh_names = [_][]const u8{ "self", "nat", "brtbl", "br+in" };
            var cum_ns: u64 = 0;
            for (top[0..top_n], 0..) |it, hp| {
                const s = &self.slots[it.slot_idx];
                cum_ns += s.prof_time_ns;
                const sh = sh_names[s.prof_meta & 3];
                const xr = (s.prof_meta >> 2) & 0x3f;
                const rg = (s.prof_meta >> 8) & 0xf;
                const blks = (s.prof_meta >> 12) & 0x3f;
                const icnt = (s.prof_meta >> 18) & 0x3ff;
                const fl: u16 = @as(u16, @intFromBool(s.no_coalesce)) |
                    (@as(u16, @intFromBool(s.inline_slow_mem)) << 1) |
                    (@as(u16, s.straddle_pc_count) << 4);
                const t_ms = @as(f64, @floatFromInt(s.prof_time_ns)) / 1e6;
                const spct = if (tot_slot_ns > 0) @as(f64, @floatFromInt(s.prof_time_ns)) * 100.0 / @as(f64, @floatFromInt(tot_slot_ns)) else 0.0;
                const cpct = if (tot_slot_ns > 0) @as(f64, @floatFromInt(cum_ns)) * 100.0 / @as(f64, @floatFromInt(tot_slot_ns)) else 0.0;
                const mips = if (s.prof_time_ns > 0) @as(f64, @floatFromInt(s.prof_insns)) * 1000.0 / @as(f64, @floatFromInt(s.prof_time_ns)) else 0.0;
                try writer.print(
                    "  hot[{d:2}]: pc=0x{x} {d:.0}ms({d:.1}%/{d:.1}%) {d}M({d:.0}MIPS) ent={d} tlb={d} br={d} {s} b={d} i={d} x={d} rg={d} w={d}B fl=0x{x}\n",
                    .{ hp, s.entry_pc, t_ms, spct, cpct, s.prof_insns / 1_000_000, mips, s.prof_entries, s.prof_tlb_exits, s.prof_br_exits, sh, blks, icnt, xr, rg, s.prof_wasm_len, fl },
                );
            }
        }
    }
};

fn compilePagesStillFresh(cpu: *const aarch64_cpu.Cpu, paddrs: []const u64, start_epoch: u64) bool {
    for (paddrs) |pa| {
        if (cpu.codeWriteEpochFor(pa) > start_epoch) return false;
    }
    return true;
}

const Revalidation = enum { current, other_mapping, stale };

fn revalidateSlot(jit: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, slot: *const SlotEntry) Revalidation {
    if (slot.paddr_count == 0) return .stale;
    const cur_cache_epoch = if ((slot.mode_bits & 3) == 0) cpu.user_cache_epoch else cpu.cache_epoch;
    const need_va_check = (slot.cache_epoch != cur_cache_epoch);
    for (0..slot.paddr_count) |i| {
        const pa = slot.paddrs[i];
        if (cpu.codeWriteEpochFor(pa) > slot.decoded_epoch) return .stale;
    }
    if (need_va_check) {
        for (slot.vpages[0..slot.paddr_count], slot.paddrs[0..slot.paddr_count]) |va, pa| {
            const cur_pa = cpu.codePhysicalPage(mem, va) orelse return .other_mapping;
            if (cur_pa != pa) return .other_mapping;
        }
        for (slot.vpages[0..slot.paddr_count]) |va| cpu.noteCompiledCodePage(@truncate(slot.mode_bits & 3), va);
    }
    for (slot.paddrs[0..slot.paddr_count]) |pa| {
        if (cpu.trackDecodedCodePageWasNew(pa)) jit.flushWriteTlbIfCached(pa);
    }
    return .current;
}

// ---- Indirect-call helpers invoked directly from compiled Wasm regions ------

fn helperStepOne(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64, insn: u32) callconv(.c) i32 {
    const jit = cpu.wasm_jit.?;
    const el_before = cpu.current_el;
    const cache_before = cpu.cache_epoch;
    const user_cache_before = cpu.user_cache_epoch;
    const dec_before = cpu.decoded_epoch;
    const fpcr_before = cpu.fpcr;
    const sctlr_before = cpu.sctlr_el1;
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
    if (cpu.pc == pc +% 4 and
        !cpu.power_down and
        !cpu.wfi_wait and
        !cpu.irq_window and
        cpu.current_el == el_before and
        cpu.cache_epoch == cache_before and
        (el_before != 0 or cpu.user_cache_epoch == user_cache_before) and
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

fn helperFillTlb(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, flags: i32) callconv(.c) i32 {
    const is_write = (flags & 1) != 0;
    const force_el0 = (flags & 2) != 0;
    const saved_el = cpu.current_el;
    const target_el: u2 = if (force_el0) 0 else saved_el;
    if (force_el0) cpu.current_el = 0;
    defer if (force_el0) {
        cpu.current_el = saved_el;
    };
    if (!is_write) {
        jit.stats.load_slow_calls += 1;
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlbR(addr & ~@as(u64, 0xfff), target_el, host_page);
            return 1;
        }
        return 0;
    } else {
        jit.stats.store_slow_calls += 1;
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                const vpage = addr & ~@as(u64, 0xfff);
                jit.fillTlbW(vpage, res.paddr_base, target_el, res.host_page);
                // In AArch64 VMSA every writable page is architecturally readable at the
                // same EL: pre-warming `tlb_r` alongside `tlb_w` avoids a second SoftTLB
                // miss exit on subsequent reads from newly-written RW buffers/stack!
                jit.fillTlbR(vpage, target_el, res.host_page);
                return 1;
            }
        }
        return 0;
    }
}

fn helperCrypto(cpu: *aarch64_cpu.Cpu, insn: u32) callconv(.c) void {
    cpu.execCryptoFast(insn);
}

fn helperFloatEst(cpu: *aarch64_cpu.Cpu, insn: u32) callconv(.c) void {
    cpu.execFloatEstFast(insn);
}

fn helperReadCntvct(cpu: *aarch64_cpu.Cpu) callconv(.c) u64 {
    return cpu.readGenericTimerCounter();
}

fn helperWriteTtbr0(cpu: *aarch64_cpu.Cpu, _: *memory.MachineMemory, val: u64, select: u32) callconv(.c) i32 {
    return @intFromBool(if (select == 0) cpu.writeTtbr0Fast(val) else cpu.writeTtbr1Fast(val));
}

fn helperIcIvau(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64) callconv(.c) i32 {
    const res = cpu.translateDataPageFastWithPaddr(mem, addr, .read) orelse return 1;
    const vpage = addr & ~@as(u64, 0xfff);
    jit.fillTlbR(vpage, cpu.current_el, res.host_page);
    if (cpu.smpShared() != null) {
        cpu.smpInvalidateDecodedAt(res.paddr_base);
        jit.seen_epoch = cpu.decoded_epoch;
    }
    jit.last_ic_vpage = vpage;
    return 0;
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

    const bytes: usize = @as(usize, 1) << size_log2;
    const off: usize = @intCast(addr & 0xfff);
    if (off + bytes <= 4096) {
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlbW(addr & ~@as(u64, 0xfff), res.paddr_base, cpu.current_el, res.host_page);
                switch (size_log2) {
                    0 => res.host_page[off] = @truncate(val),
                    1 => std.mem.writeInt(u16, res.host_page[off..][0..2], @truncate(val), .little),
                    2 => std.mem.writeInt(u32, res.host_page[off..][0..4], @truncate(val), .little),
                    3 => std.mem.writeInt(u64, res.host_page[off..][0..8], val, .little),
                }
                return 0;
            }
        }
    } else {
        const first_len: usize = 4096 - off;
        const second_len: usize = bytes - first_len;
        const addr2 = addr +% first_len;
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res1| {
            if (!cpu.isTrackedCodePage(res1.paddr_base)) {
                if (cpu.translateDataPageFastWithPaddr(mem, addr2, .write)) |res2| {
                    if (!cpu.isTrackedCodePage(res2.paddr_base)) {
                        var raw: [8]u8 = undefined;
                        std.mem.writeInt(u64, &raw, val, .little);
                        jit.fillTlbW(addr & ~@as(u64, 0xfff), res1.paddr_base, cpu.current_el, res1.host_page);
                        jit.fillTlbW(addr2 & ~@as(u64, 0xfff), res2.paddr_base, cpu.current_el, res2.host_page);
                        @memcpy(res1.host_page[off..][0..first_len], raw[0..first_len]);
                        @memcpy(res2.host_page[0..second_len], raw[first_len..bytes]);
                        return 0;
                    }
                }
            }
        }
    }

    _ = signalFaultToReexec(jit, pc);
    return 1;
}

fn helperLd128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, dst_ptr: u32, _: u32) callconv(.c) i32 {
    jit.stats.load_slow_calls += 1;
    const pc = jit.exit_pc;
    const dst: *[16]u8 = @ptrFromInt(dst_ptr);
    const off: usize = @intCast(addr & 0xfff);
    if (off + 16 <= 4096) {
        if (cpu.translateDataPageFast(mem, addr, .read)) |host_page| {
            jit.fillTlbR(addr & ~@as(u64, 0xfff), cpu.current_el, host_page);
            @memcpy(dst, host_page[off..][0..16]);
            return 0;
        }
    } else {
        const first_len: usize = 4096 - off;
        const second_len: usize = 16 - first_len;
        const addr2 = addr +% first_len;
        if (cpu.translateDataPageFast(mem, addr, .read)) |hp1| {
            if (cpu.translateDataPageFast(mem, addr2, .read)) |hp2| {
                jit.fillTlbR(addr & ~@as(u64, 0xfff), cpu.current_el, hp1);
                jit.fillTlbR(addr2 & ~@as(u64, 0xfff), cpu.current_el, hp2);
                @memcpy(dst[0..first_len], hp1[off..][0..first_len]);
                @memcpy(dst[first_len..16], hp2[0..second_len]);
                return 0;
            }
        }
    }
    const val = cpu.jitLoadU128(mem, addr) catch {
        _ = signalFaultToReexec(jit, pc);
        return 1;
    };
    std.mem.writeInt(u128, dst, val, .little);
    return 0;
}

fn helperSt128Slow(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64, src_ptr: u32, meta: u32) callconv(.c) i32 {
    jit.stats.store_slow_calls += 1;
    const pc = jit.exit_pc;
    const len: usize = switch (meta) {
        1 => 32,
        2 => 8,
        else => 16,
    };
    const src: [*]const u8 = @ptrFromInt(src_ptr);
    const off: usize = @intCast(addr & 0xfff);
    if (off + len <= 4096) {
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res| {
            if (!cpu.isTrackedCodePage(res.paddr_base)) {
                jit.fillTlbW(addr & ~@as(u64, 0xfff), res.paddr_base, cpu.current_el, res.host_page);
                @memcpy(res.host_page[off..][0..len], src[0..len]);
                return 0;
            }
        }
    } else {
        const first_len: usize = 4096 - off;
        const second_len: usize = len - first_len;
        const addr2 = addr +% first_len;
        if (cpu.translateDataPageFastWithPaddr(mem, addr, .write)) |res1| {
            if (!cpu.isTrackedCodePage(res1.paddr_base)) {
                if (cpu.translateDataPageFastWithPaddr(mem, addr2, .write)) |res2| {
                    if (!cpu.isTrackedCodePage(res2.paddr_base)) {
                        jit.fillTlbW(addr & ~@as(u64, 0xfff), res1.paddr_base, cpu.current_el, res1.host_page);
                        jit.fillTlbW(addr2 & ~@as(u64, 0xfff), res2.paddr_base, cpu.current_el, res2.host_page);
                        @memcpy(res1.host_page[off..][0..first_len], src[0..first_len]);
                        @memcpy(res2.host_page[0..second_len], src[first_len..len]);
                        return 0;
                    }
                }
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
            jit.fillTlbW(aligned & ~@as(u64, 0xfff), res.paddr_base, cpu.current_el, res.host_page);
            const off: usize = @intCast(aligned & 0xfff);
            @memset(res.host_page[off..][0..64], 0);
            return 0;
        }
    }
    _ = signalFaultToReexec(jit, pc);
    return 1;
}

test "spidermonkeySlotsForSmp scales process executable pool budget across SMP cores" {
    try std.testing.expectEqual(@as(u32, 1536), spidermonkeySlotsForSmp(0));
    try std.testing.expectEqual(@as(u32, 1536), spidermonkeySlotsForSmp(1));
    try std.testing.expectEqual(@as(u32, 1024), spidermonkeySlotsForSmp(2));
    try std.testing.expectEqual(@as(u32, 512), spidermonkeySlotsForSmp(4));
    try std.testing.expectEqual(@as(u32, 256), spidermonkeySlotsForSmp(8));
    try std.testing.expectEqual(@as(u32, 128), spidermonkeySlotsForSmp(16));
    try std.testing.expectEqual(@as(u32, 64), spidermonkeySlotsForSmp(32));
    try std.testing.expectEqual(@as(u32, 64), spidermonkeySlotsForSmp(64));
    try std.testing.expectEqual(@as(u32, 64), spidermonkeySlotsForSmp(256));
}

test "webkit and desktop slot pools scale across SMP cores" {
    try std.testing.expectEqual(@as(u32, 2048), mobileWebkitSlotsForSmp(1));
    try std.testing.expectEqual(@as(u32, 2048), mobileWebkitSlotsForSmp(2));
    try std.testing.expectEqual(@as(u32, 2048), mobileWebkitSlotsForSmp(4));
    try std.testing.expectEqual(@as(u32, 1365), mobileWebkitSlotsForSmp(6));
    try std.testing.expectEqual(@as(u32, 1024), mobileWebkitSlotsForSmp(8));
    try std.testing.expectEqual(@as(u32, 384), mobileWebkitSlotsForSmp(64));

    try std.testing.expectEqual(@as(u32, 1024), mobileWebkitOmgBudgetForSmp(1));
    try std.testing.expectEqual(@as(u32, 1024), mobileWebkitOmgBudgetForSmp(4));
    try std.testing.expectEqual(@as(u32, 512), mobileWebkitOmgBudgetForSmp(8));
    try std.testing.expectEqual(@as(u32, 128), mobileWebkitOmgBudgetForSmp(64));
    // `allocSlot` never evicts a promoted slot: others must always be left.
    for (1..257) |cpus| {
        const n: u32 = @intCast(cpus);
        try std.testing.expect(mobileWebkitOmgBudgetForSmp(n) <= mobileWebkitSlotsForSmp(n) / 2);
        try std.testing.expect(desktopWebkitOmgBudgetForSmp(n) <= desktopWebkitSlotsForSmp(n) / 2);
    }

    try std.testing.expectEqual(@as(u32, 3072), desktopWebkitSlotsForSmp(1));
    try std.testing.expectEqual(@as(u32, 3072), desktopWebkitSlotsForSmp(2));
    try std.testing.expectEqual(@as(u32, 3072), desktopWebkitSlotsForSmp(4));
    try std.testing.expectEqual(@as(u32, 1536), desktopWebkitSlotsForSmp(8));
    try std.testing.expectEqual(@as(u32, 768), desktopWebkitSlotsForSmp(64));

    try std.testing.expectEqual(@as(u32, 1536), desktopWebkitOmgBudgetForSmp(1));
    try std.testing.expectEqual(@as(u32, 1536), desktopWebkitOmgBudgetForSmp(4));
    try std.testing.expectEqual(@as(u32, 768), desktopWebkitOmgBudgetForSmp(8));
    try std.testing.expectEqual(@as(u32, 384), desktopWebkitOmgBudgetForSmp(64));

    try std.testing.expectEqual(@as(u32, 16384), desktopSlotsForSmp(1));
    try std.testing.expectEqual(@as(u32, 6144), desktopSlotsForSmp(2));
    try std.testing.expectEqual(@as(u32, 3072), desktopSlotsForSmp(4));
    try std.testing.expectEqual(@as(u32, 1536), desktopSlotsForSmp(8));
    try std.testing.expectEqual(@as(u32, 1024), desktopSlotsForSmp(64));

    try std.testing.expectEqual(@as(u32, 2048), androidV8SlotsForSmp(0));
    try std.testing.expectEqual(@as(u32, 2048), androidV8SlotsForSmp(1));
    try std.testing.expectEqual(@as(u32, 2048), androidV8SlotsForSmp(2));
    try std.testing.expectEqual(@as(u32, 1536), androidV8SlotsForSmp(4));
    try std.testing.expectEqual(@as(u32, 768), androidV8SlotsForSmp(8));
    try std.testing.expectEqual(@as(u32, 512), androidV8SlotsForSmp(16));
    try std.testing.expectEqual(@as(u32, 512), androidV8SlotsForSmp(64));
}

test "loopless regions reach OMG when hot now, and leave three quarters of the budget to loops" {
    const dag = 2;
    for ([_]u32{ 0, 1, 3 }) |loop| {
        try std.testing.expect(webkitOmgThreshold(dag) < webkitOmgThreshold(loop));
        try std.testing.expectEqual(@as(u32, 1024), webkitOmgBudgetForShape(1024, loop));
        try std.testing.expect(webkitOmgHotEnough(loop, std.math.maxInt(u64)));
    }
    try std.testing.expectEqual(@as(u32, 256), webkitOmgBudgetForShape(1024, dag));
    try std.testing.expect(webkitOmgHotEnough(dag, webkit_omg_dag_window_ns));
    try std.testing.expect(!webkitOmgHotEnough(dag, webkit_omg_dag_window_ns + 1));
}

test "a user address space gets back what it had, but no stores to code and no transfers to old code" {
    const testing = std.testing;
    const jit = try WasmJit.create(testing.allocator, 0, false, 1);
    defer jit.destroy();
    var cpu = aarch64_cpu.Cpu.init(0, 0);
    defer cpu.deinit();
    var host_page: [4096]u8 = undefined;
    const data: u64 = 0x40_1000;
    const code: u64 = 0x40_2000;
    const kernel: u64 = 0xffff_ff80_0000_3000;
    const code_pa: u64 = 0x4500_2000;
    const has = struct {
        fn has(table: anytype, vpage: u64) bool {
            return (table[tlbIndex(vpage)].tag ^ (vpage >> 12)) << 12 == 0;
        }
    }.has;

    jit.fillTlbW(data, 0x4500_1000, 0, &host_page);
    jit.fillTlbW(code, code_pa, 0, &host_page);
    jit.fillTlbW(kernel, 0x4500_3000, 1, &host_page);
    const transfers = jit.xfer_gen_el0;

    // A space that is not known starts with nothing but the kernel's.
    jit.switchUserSpace(&cpu, 0, 1, false, 0);
    for ([_]u64{ data, code }) |vpage| try testing.expect(!has(&jit.tlb_r, vpage) and !has(&jit.tlb_w, vpage));
    try testing.expect(has(&jit.tlb_r, kernel) and has(&jit.tlb_w, kernel));
    const others = jit.xfer_gen_el0;
    try testing.expect(others != transfers);

    // Meanwhile one of the first space's pages became code.
    try testing.expect(cpu.trackDecodedCodePage(code_pa));
    jit.switchUserSpace(&cpu, 1, 0, true, 0);
    try testing.expect(has(&jit.tlb_r, data) and has(&jit.tlb_w, data));
    try testing.expect(has(&jit.tlb_r, code) and !has(&jit.tlb_w, code));
    try testing.expectEqual(transfers, jit.xfer_gen_el0);

    // New code ends the transfers of the spaces that are away too.
    @memset(&jit.xfer_ppages, std.math.maxInt(u64));
    jit.invalidateCodePage(code_pa);
    const newer = jit.xfer_gen_el0;
    jit.switchUserSpace(&cpu, 0, 1, true, 0);
    for ([_]u32{ transfers, others, newer }) |old| try testing.expect(jit.xfer_gen_el0 != old);
}

test "when the transfer generations start again, no slot counts as marked" {
    const testing = std.testing;
    const jit = try WasmJit.create(testing.allocator, 0, false, 1);
    defer jit.destroy();
    jit.slot_count = 2;
    for ([_]bool{ false, true }) |el1| {
        // As marked in the first generation that is handed out after the wrap.
        for (jit.slots[0..2]) |*slot| slot.marked_xfer_gen = 128;
        if (el1) {
            jit.xfer_gen_el1 = 0 -% @as(u32, 256);
            jit.bumpXferGenEl1();
        } else {
            jit.xfer_gen_el0_last = 0 -% @as(u32, 256);
            jit.newXferGenEl0();
        }
        for (jit.slots[0..2]) |slot| try testing.expectEqual(128, slot.marked_xfer_gen);
        if (el1) jit.bumpXferGenEl1() else jit.newXferGenEl0();
        try testing.expectEqual(128, if (el1) jit.xfer_gen_el1 else jit.xfer_gen_el0);
        for (jit.slots[0..2]) |slot| try testing.expectEqual(0, slot.marked_xfer_gen);
    }
}
