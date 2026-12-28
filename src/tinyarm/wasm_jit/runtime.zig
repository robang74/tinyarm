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

/// Where the set of a transfer to `pc` starts in `xfer`.
pub inline fn xferSetOffset(pc: u64) u32 {
    return @intCast(xferSetIndex(pc) * @sizeOf([xfer_ways]XferEntry));
}

pub const ras_size: usize = 16;
pub const block_sets: usize = 16384;
pub const block_ways: usize = 4;
pub const jit_slot_pool_desktop: u32 = 16384;
/// V8 limits the machine code of all workers of a process (`kMaxCommittedWasmCodeMB`:
/// 4,095 MiB on every 64-bit target in V8 15.9) and ends the process beyond it. An
/// optimized module takes 32-64 KiB. 12,288 different modules stay far below, also with
/// the dead ones that wait for a worker's garbage collection while Clang runs on all
/// cores. Modules that several cores have count once: V8 gives them the same code.
/// Phones get as many: with half of it, eight Clangs compiled nearly three times as often
/// and took 136 s instead of 80 s.
pub const jit_slot_pool_v8_smp_total: u32 = 12288;
pub const jit_slot_pool_v8_smp_min: u32 = 1024;
pub const jit_slot_pool_webkit: u32 = 3072;
pub const jit_slot_pool_mobile: u32 = 2048;
/// WebKit JSC allocates all Wasm BBQ/OMG machine code across the entire
/// `WebContent` process out of a fixed `FixedVMPoolExecutableAllocator` (`512 MiB`, of which
/// Wasm code gets 372 MiB, on a Mac and on an M4 iPad alike). `tinyarm-jit.js`
/// compiles initial regions (including multi-cluster modules) as BBQ code (~3–12 KiB/slot)
/// and promotes hot regions (`webkitOmgThreshold`) to B3/Air OMG code
/// (`compile_flag_allow_omg`), about half as large and up to three times as fast.
/// All cores share a pool of 8,192 slots on mobile, 12,288 on desktop Safari. Promoted
/// regions take their places in it, up to the half that is each core's in any case
/// (`slot_min`), and go on beside it from there.
pub const jit_slot_pool_mobile_webkit_total: u32 = 8192;
pub const jit_slot_pool_mobile_webkit_min: u32 = 384;
pub const jit_slot_pool_webkit_total: u32 = 12288;
pub const jit_slot_pool_webkit_min: u32 = 768;
/// Regions in OMG code at a time, for all cores together: each core may have a quarter of
/// its even share in any case, the rest goes to whoever has hot code. JSC gives the memory
/// of dead OMG code back as it does with BBQ code, once it is collected and its place is
/// swept (`_collectStep` in tinyarm-jit.js; 16,000 modules that called each other through
/// one table, all of them in OMG code: 19 MiB at the end), so a promotion ends with its
/// region, and a new one takes the place of the coldest.
pub const webkit_omg_pool_total: u32 = 8192;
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
pub const jit_slot_pool_max: usize = jit_slot_pool_desktop;

/// The slots that all cores of a machine share, or null on SpiderMonkey, where each core
/// keeps its even share. A core may have half of its even share in any case (an eighth on
/// V8); beyond that the pool goes to the cores that have code to run (`canGrow`).
pub fn slotPoolForCaps(caps: u32) ?u32 {
    if ((caps & cap_spidermonkey) != 0) return null;
    if ((caps & cap_mobile_webkit) != 0) return jit_slot_pool_mobile_webkit_total;
    if ((caps & cap_webkit_desktop) != 0) return jit_slot_pool_webkit_total;
    return jit_slot_pool_v8_smp_total;
}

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

/// Retired guest instructions after which a region is worth OMG. The loopless
/// DAGs (`shape_code` 2) are where an interpreter such as CPython's spends nearly
/// all its time: in BBQ alone it ran at about a third of its speed. A promotion costs about
/// 0.3 ms of the core and a few ms of a helper thread of the browser, so one pays off after
/// about 10 ms of BBQ code.
pub inline fn webkitOmgThreshold(shape_code: u32) u32 {
    return if (shape_code == 2) 262_144 else 1_048_576;
}

/// A DAG must retire its threshold within this time: code that is only lukewarm is not
/// worth the compile.
pub const webkit_omg_dag_window_ns: u64 = 4_000_000_000;

pub const EvictPressure = enum { up, hold, down };

/// What one window of `evict_window` compiles says about the slot pool, on the engines
/// whose compile threshold goes up with it (not V8). Once the pool is full every compile
/// evicts, so evictions alone say nothing about churn: `retired`, the JIT instructions
/// since the last window, does. SpiderMonkey still goes by evictions alone, for its
/// Tier-2 Ion queues.
pub inline fn evictPressure(is_spidermonkey: bool, evictions: u32, retired: u64) EvictPressure {
    if (is_spidermonkey) {
        if (evictions >= evict_window / 2) return .up;
        return if (evictions < evict_window / 8) .down else .hold;
    }
    const busy: u64 = 512_000_000;
    if (evictions >= (evict_window * 3) / 4 and retired < busy) return .up;
    return if (evictions < evict_window / 4 or retired >= 2 * busy) .down else .hold;
}

pub inline fn webkitOmgHotEnough(shape_code: u32, elapsed_ns: u64) bool {
    return shape_code != 2 or elapsed_ns <= webkit_omg_dag_window_ns;
}

/// Scale per-core `SlotEntry` array size across `smp_cpus` on V8 so multi-core
/// `wasm32` guests fit `>= 3,864 MiB` guest RAM inside 4 GiB AND stay well
/// inside V8's per-process limit for machine code.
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
    member_sets: [compiler.max_members]u16 = @splat(0),
    member_ways: [compiler.max_members]u8 = @splat(0),
    mode_bits: u8 = 0,
    valid: bool = false,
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
    /// Built from samples: 1 + its place in `hot_regions`.
    hot_region: u8 = 0,
};

/// Where a sampled loop is entered: the seeds of its region.
pub const max_hot_seeds = 40;
const HotRegion = extern struct {
    slot_off: u16 = 0xffff,
    tries: u8 = 0,
    count: u8 = 0,
    /// Has new `tlb_fill_pcs`: built again at the next look at the samples.
    stale: bool = false,
    seeds: [max_hot_seeds]u64 = @splat(0),
};
const HotSample = extern struct { pc: u64, space: u64, mode_bits: u8 };
const hot_window = 512;

/// Slots get their memory in chunks. Every core may fill the pool that they share, but few
/// do, and the guest wants nearly all of wasm32's 4 GiB.
pub const slot_chunk_len = 512;
const SlotChunk = [slot_chunk_len]SlotEntry;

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
    unpark_flags: u32 = 0,
};

/// What `cpu.nzcv` holds below the flags' own bits when a region leaves the flags
/// uncomputed: the kind of the instruction that sets them, whose operands are in
/// `WasmJit.fl_a` and `fl_b`. With `has_imm`, `fl_a` is the result and the second
/// operand is in the word itself. `unparkFlags` computes the flags.
pub const parked = struct {
    pub const kind_mask: u32 = 0xf;
    pub const sub64: u32 = 1;
    pub const sub32: u32 = 2;
    pub const add64: u32 = 3;
    pub const add32: u32 = 4;
    pub const logic64: u32 = 5;
    pub const logic32: u32 = 6;
    pub const has_imm: u32 = 8;
    pub const imm_shift = 4;
    pub const imm_bits = 24;
};

fn nzcvOf(comptime T: type, r: T, c: bool, v: bool) u32 {
    const top = @bitSizeOf(T) - 1;
    return (@as(u32, @truncate(r >> top)) << 31) | (@as(u32, @intFromBool(r == 0)) << 30) |
        (@as(u32, @intFromBool(c)) << 29) | (@as(u32, @intFromBool(v)) << 28);
}

fn unparkedNzcv(comptime T: type, kind: u32, fl_a: u64, fl_b: u64, imm: ?u32) u32 {
    const top = @bitSizeOf(T) - 1;
    const x: T = @truncate(fl_a);
    const b: T = if (imm) |k| k else @truncate(fl_b);
    switch (kind) {
        parked.sub64, parked.sub32 => {
            const a = if (imm != null) x +% b else x;
            const r = a -% b;
            return nzcvOf(T, r, a >= b, ((a ^ b) & (a ^ r)) >> top != 0);
        },
        parked.add64, parked.add32 => {
            const a = if (imm != null) x -% b else x;
            const r = a +% b;
            return nzcvOf(T, r, r < a, (~(a ^ b) & (a ^ r)) >> top != 0);
        },
        else => return nzcvOf(T, x, false, false),
    }
}

/// Computes the flags that a region left parked. Everything but regions reads `cpu.nzcv` as flags.
pub fn unparkFlags(self: *const WasmJit, cpu: *aarch64_cpu.Cpu) void {
    const word = cpu.nzcv;
    if ((word & parked.kind_mask) == 0) return;
    const imm: ?u32 = if ((word & parked.has_imm) != 0) (word >> parked.imm_shift) & ((1 << parked.imm_bits) - 1) else null;
    const kind = word & (parked.kind_mask & ~parked.has_imm);
    cpu.nzcv = switch (kind) {
        parked.sub64, parked.add64, parked.logic64 => unparkedNzcv(u64, kind, self.fl_a, self.fl_b, imm),
        else => unparkedNzcv(u32, kind, self.fl_a, self.fl_b, imm),
    };
}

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
    recipes: u64 = 0,
    /// Regions compiled again with fewer instructions, as their code did not fit the buffer.
    too_long: u64 = 0,
    left_out: u64 = 0,
    /// Regions built from samples.
    hot_builds: u64 = 0,
    /// Regions emitted a second time, without scalar locals (`VState`).
    no_scalars: u64 = 0,
    cold_sides: u64 = 0,
    compiles_shared: u64 = 0,
    trimmed: u64 = 0,
    chunks_given: u64 = 0,
    chunks_taken: u64 = 0,
    /// Garbage collections that this core asked for, on Safari only those after promotions.
    collections: u64 = 0,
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
    extern "tinyarm_host" fn tinyarm_jit_collect() void;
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
    fn tinyarm_jit_free(_: u32) void {
        // It takes long: no other core may wait for this one then.
        if (test_running) |running| std.debug.assert(running.load(.monotonic) == 0);
        test_ns += test_free_ns;
    }
    fn tinyarm_jit_collect() void {}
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

// -- What the cores of a machine share about their regions ----------------------
//
// Each core compiles for itself, into its own worker. V8 gives equal modules of one
// process the same machine code, so on V8 only different modules take up code space,
// and a region that another core has costs little to compile.

const shared_module_buckets = 1 << 16;
/// How many cores hold a module, by a hash of its bytes.
var shared_modules: [shared_module_buckets]u16 = @splat(0);
/// Different modules alive in all cores (on engines that share nothing, all).
var shared_live: u32 = 0;
/// Modules that lost the last core that held them.
var shared_dead: u32 = 0;
/// 1 while a core collects garbage.
var shared_collecting: u32 = 0;
/// Regions in OMG code in all cores.
var shared_omg: u32 = 0;
/// Regions that ever got there.
var shared_promotions: u32 = 0;

/// V8 frees a dead module only after a full garbage collection of every worker that had it,
/// and rarely starts one here by itself (`_fullGc` in tinyarm-jit.js). Until then the module
/// keeps its machine code and its two or three memory mappings, of which Linux and Android
/// allow a process 65,530. So a core collects after `gc_frees` modules of its own, and after
/// `gc_dead` that died in all cores together. What one collection finds dead goes with the
/// next: eight programs that share no code stay near 12,288 + 2 * 1,024 modules, like eight
/// that run the same.
const gc_frees: u32 = 512;
const gc_dead: u32 = 1024;
const gc_frees_min: u32 = 32;
const gc_frees_idle: u32 = 256;

/// When JSC has OMG code for a region, it gives the BBQ code to every thread of the page, and
/// frees it when all of them have collected garbage. A core that rests, or goes round in what
/// it has compiled, has no reason for that. So each core collects after so many promotions,
/// whoever had them.
const gc_promotions: u32 = 256;

/// For a core that was never on, which has no WasmJit: its thread keeps replaced code too.
/// `at` is `shared_promotions` at its last collection.
pub fn collectWhileOff(at: *u32) void {
    const now = @atomicLoad(u32, &shared_promotions, .monotonic);
    if (now -% at.* < gc_promotions) return;
    at.* = now;
    host_api.tinyarm_jit_collect();
}

pub inline fn collectionDue(frees: u32, dead: u32, idle: bool) bool {
    if (frees >= gc_frees or (idle and frees >= gc_frees_idle)) return true;
    return frees >= gc_frees_min and dead >= gc_dead;
}

const SharedCore = extern struct {
    /// Valid slots of the core.
    used: u32 align(64) = 0,
    /// When it last compiled, in ms.
    last_ms: u32 = 0,
    /// Slots that other cores ask it to give up, and `want_chunk`.
    trim: u32 = 0,
    /// Its chunks of slots.
    chunks: u32 = 0,
    /// The core that wants one of them.
    asker: u32 = 0,
    /// The address of a chunk that another core gave this one, `gift_coming`, or 0.
    gift: usize = 0,
    /// How often `rest_ms` doubles before it counts as resting.
    rest_doubled: u32 = 0,

    /// How long it has compiled nothing, in ms. Its clock can be a little ahead of `now`.
    fn idleMs(self: *const SharedCore, now: u32) u32 {
        return @intCast(@max(0, @as(i32, @bitCast(now -% @atomicLoad(u32, &self.last_ms, .monotonic)))));
    }

    fn rests(self: *const SharedCore, now: u32) bool {
        return self.idleMs(now) >= rest_ms << @intCast(@atomicLoad(u32, &self.rest_doubled, .monotonic));
    }
};
/// In `SharedCore.trim`: `asker` has no memory for more slots and wants a chunk.
const want_chunk: u32 = 1 << 31;
const gift_coming: usize = 1;
/// A core rests when it has compiled nothing for so long, or for longer if that was wrong
/// before (`askForChunk`): a program that sleeps between its turns compiles nothing either.
/// At most 4 s for such a program, 32 s for one that works in short turns.
const rest_ms: u32 = 1000;
const rest_doublings = 2;
const rest_doublings_turns = 5;
var shared_cores: [64]SharedCore = @splat(.{});

/// The choices behind a region's shape that depend on what a core has run and compiled
/// so far. A core that follows another's builds the same module. No choice is wrong,
/// so a record that two cores write at once does no harm.
const Recipe = extern struct {
    tag: u32 = 0,
    module: u16 = 0,
    count: u16 = 0,
    bits: [6]u32 = @splat(0),
};
const recipe_bits = 14;
/// In the mode bits of a recipe's tag: of a region built from samples.
const recipe_hot: u8 = 1 << 7;
var shared_recipes: [1 << recipe_bits]Recipe = @splat(.{});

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
    // `extern struct` keeps this order: what regions name most comes first.
    // The operands of the instruction that `cpu.nzcv` names (`parked`).
    fl_a: u64 = 0,
    fl_b: u64 = 0,
    exit_pc: u64 = 0,
    exit_va: u64 = 0,
    /// Takes the tags of failed probes. V8 loads a tag twice when only the compare uses it.
    probe_sink: u64 = 0,
    probe_sink_gen: u32 = 0,
    xfer_gen_el0: u32 = 128, // shifted left by 7; low 7 bits hold full mode_bits!
    xfer_gen_el1: u32 = 128, // separate EL1 gen so MSR TTBR0_EL1 never wipes kernel xfer!
    exit_reason: u32 = 0,
    faulted: u32 = 0,
    smp_poll_ptr: u32 = 0,

    /// Split 16K read + 16K write SoftTLBs. The read one starts within the 128 bytes that
    /// x86-64's short offsets reach.
    tlb_r: [tlb_size]TlbEntry = undefined,
    tlb_w: [tlb_size]TlbEntry = undefined,

    xfer: [xfer_sets][xfer_ways]XferEntry = undefined,

    fault_entry_pc: u64 = 0,
    seen_epoch: u64 = 1,
    seen_tlb_req: u64 = 0,
    seen_cache_epoch: u64 = 0,
    last_ic_vpage: u64 = tlb_invalid_tag,
    exit_insn: u32 = 0,
    ras_sp: u32 = 0,
    smp_active: u32 = 0,
    smp_epoch_ptr: u32 = 0,
    smp_tlb_req_ptr: u32 = 0,
    smp_irq_sig_ptr: u32 = 0,
    smp_stop_ptr: u32 = 0,
    /// smp_poll_ptr on a machine with devices that the host serves, else 0.
    host_poll_ptr: u32 = 0,
    up_irq_pending: u32 = 0,
    cur_el: u32 = 0,
    entry_budget: i32 = 0,
    live_budget: i32 = 0,
    last_mode_bits: u8 = 0xff,
    _pad_hdr: [3]u8 = @splat(0),
    /// Where what crosses a page is put together: LDP Q (32 bytes) and LD1..LD4, ST1..ST4 (64).
    temp_v128: [64]u8 align(16) = @splat(0),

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
    /// The slots that have memory: chunks are added in order, as they are needed.
    slot_limit: u32 = 0,
    /// When it last gave a chunk because it rested, in ms, or 0.
    gave_ms: u32 = 0,
    next_slot_cursor: u32 = 0,
    next_slot_gen: u32 = 1,
    block_gen: u32 = 1,
    base_threshold: u32 = base_threshold_default,
    cur_threshold: u32 = base_threshold_default,
    host_cost_shift: u32 = 0,
    evict_backoff: u32 = 0,
    /// The engine is V8. It alone gives equal modules of a process the same machine code
    /// and reads branch hints, and its optimizing compiler gets what suits it: guest state
    /// in `cpu` between the blocks, and regions without the code that never ran.
    is_v8: bool = false,
    recipe: Recipe = .{},
    /// Choices taken so far, and how many of them are another core's.
    recipe_at: u32 = 0,
    recipe_known: u32 = 0,
    /// Different modules that all cores may have, and slots that are a core's in any case.
    pool_total: u32 = 0,
    slot_min: u32 = 0,
    /// An even share of the pool.
    slot_share: u32 = 0,
    /// Modules this core dropped since its last collection, and `shared_dead` at that time.
    frees_since_gc: u32 = 0,
    dead_at_gc: u32 = 0,
    /// `shared_promotions` at that time.
    promotions_at_gc: u32 = 0,
    /// Regions in OMG code that a core may have in any case, and how many all may have.
    omg_min: u32 = 0,
    omg_total: u32 = 0,
    valid_count: u32 = 0,
    free_top: u32 = 0,
    cpu_index: u32 = 0,
    evict_grace: u32 = 0,
    evict_win_compiles: u32 = 0,
    evict_win_evictions: u32 = 0,
    evict_win_start_insns: u64 = 0,
    evict_last_ns: u64 = 0,
    pending_compile_pc: u64 = 0,
    omg_promote_slot: u32 = 0,
    omg_count: u32 = 0,
    omg_cursor: u32 = 0,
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
    slot_chunks: [jit_slot_pool_max / slot_chunk_len]?*SlotChunk = @splat(null),
    /// Second-chance mark per slot. The caller of a region sets it, not the region:
    /// the regions of all cores then have the same bytes, and V8 gives equal modules
    /// of one process the same machine code.
    slot_ref: [jit_slot_pool_max]u8 = @splat(0),
    slot_module: [jit_slot_pool_max]u16 = @splat(0),
    free_slots: [jit_slot_pool_max]u16 = undefined,

    emit_buf: [393216]u8 = undefined,
    hint_buf: [4096]u32 = undefined,

    /// `compileRegion`: the seeds are the places that samples named.
    building_hot: bool = false,
    hot_samples: [hot_window]HotSample = undefined,
    hot_sample_count: u32 = 0,
    hot_regions: [32]HotRegion = @splat(.{}),
    hot_region_next: u8 = 0,
    /// The number of hot regions built lately from a place (`hotTriesIndex`), successful or
    /// not: without a limit two of them could replace each other for ever.
    hot_tries: [256]u8 = @splat(0),
    hot_windows: u8 = 0,
    hot_test_random: u64 = 1,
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
        if (comptime enabled) {
            if (init_jit_slots) {
                self.caps = host_api.tinyarm_jit_caps();
                if ((self.caps & cap_enabled) != 0) {
                    const engines = cap_mobile_webkit | cap_webkit_desktop | cap_spidermonkey;
                    self.is_v8 = (self.caps & engines) == 0;
                    const even_share: u32 = if ((self.caps & cap_mobile_webkit) != 0)
                        mobileWebkitSlotsForSmp(smp_cpus)
                    else if ((self.caps & cap_webkit_desktop) != 0)
                        desktopWebkitSlotsForSmp(smp_cpus)
                    else if ((self.caps & cap_spidermonkey) != 0)
                        spidermonkeySlotsForSmp(smp_cpus)
                    else
                        desktopSlotsForSmp(smp_cpus);
                    if (slotPoolForCaps(self.caps)) |total| {
                        self.pool_total = @max(total, even_share);
                        self.slot_share = even_share;
                        self.slot_min = @max(even_share / @as(u32, if (self.is_v8) 8 else 2), 64);
                    }
                    const want_slots: u32 = if (self.pool_total != 0) self.pool_total else even_share;
                    const base = host_api.tinyarm_jit_init_slots(want_slots);
                    if (base >= 0) {
                        self.base_slot = @intCast(base);
                        self.slot_count = want_slots;
                        if ((self.caps & (cap_mobile_webkit | cap_webkit_desktop)) != 0) {
                            self.is_webkit = true;
                            self.omg_total = webkit_omg_pool_total;
                            self.omg_min = self.omg_total / @max(smp_cpus, 1) / 4;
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
                .unpark_flags = @intCast(@intFromPtr(&helperUnparkFlags)),
                .write_ttbr0 = @intCast(@intFromPtr(&helperWriteTtbr0)),
                .aes_sbox_ptr = @intCast(@intFromPtr(&aarch64_cpu.aes_sbox_table)),
                .aes_inv_sbox_ptr = @intCast(@intFromPtr(&aarch64_cpu.aes_inv_sbox_table)),
                .recip_est_ptr = @intCast(@intFromPtr(&aarch64_cpu.recip_est_table)),
                .crc32_table_ptr = @intCast(@intFromPtr(&aarch64_cpu.crc32_s8_table)),
                .crc32c_table_ptr = @intCast(@intFromPtr(&aarch64_cpu.crc32c_s8_table)),
            };
        }
        if (!self.addSlots()) return error.OutOfMemory;
        self.free_top = self.slot_count;
        for (0..self.slot_count) |i| self.free_slots[i] = @intCast(self.slot_count - 1 - i);
        return self;
    }

    pub fn destroy(self: *WasmJit) void {
        if (comptime enabled) {
            if (self.slot_count > 0) {
                for (0..self.slot_limit) |i| {
                    if (self.slotAt(i).valid) {
                        host_api.tinyarm_jit_free(self.base_slot + @as(u32, @intCast(i)));
                        self.demote(@intCast(i));
                        self.releaseModule(@intCast(i));
                    }
                }
            }
        }
        const alloc = std.mem.Allocator{ .ptr = self.allocator_ptr, .vtable = self.allocator_vtable };
        for (self.slot_chunks) |chunk| if (chunk) |c| alloc.destroy(c);
        const me = &shared_cores[self.cpu_index % shared_cores.len];
        if (self.takeGift()) |c| alloc.destroy(c);
        @atomicStore(u32, &me.chunks, 0, .monotonic);
        @atomicStore(u32, &me.trim, 0, .monotonic);
        @atomicStore(u32, &me.rest_doubled, 0, .monotonic);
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

    inline fn canPromote(self: *const WasmJit) bool {
        return self.omg_count < self.omg_min or @atomicLoad(u32, &shared_omg, .monotonic) < self.omg_total;
    }

    fn promote(self: *WasmJit, slot_off: u16) void {
        self.slotAt(slot_off).omg_promoted = true;
        self.slot_ref[slot_off] = 7;
        self.omg_count += 1;
        _ = @atomicRmw(u32, &shared_omg, .Add, 1, .monotonic);
        _ = @atomicRmw(u32, &shared_promotions, .Add, 1, .monotonic);
    }

    /// The region in `slot_off` is no longer a promoted one, if it was.
    fn demote(self: *WasmJit, slot_off: u16) void {
        const slot = self.slotAt(slot_off);
        if (!slot.omg_promoted) return;
        slot.omg_promoted = false;
        self.omg_count -= 1;
        _ = @atomicRmw(u32, &shared_omg, .Sub, 1, .monotonic);
    }

    /// Makes room for one more promoted region: second chance over those of this core. False
    /// when all belong to other cores, or all of this one's are in use.
    fn evictPromoted(self: *WasmJit, cpu: *aarch64_cpu.Cpu) bool {
        if (self.omg_count == 0) return false;
        for (0..self.slot_limit * 2) |_| {
            const cand: u16 = @intCast(self.omg_cursor);
            self.omg_cursor = (self.omg_cursor + 1) % self.slot_limit;
            const slot = self.slotAt(cand);
            if (!slot.valid or !slot.omg_promoted) continue;
            if (self.slot_ref[cand] != 0) {
                self.slot_ref[cand] -= 1;
                continue;
            }
            self.freeSlot(cpu, cand);
            return true;
        }
        return false;
    }

    inline fn recomputeThreshold(self: *WasmJit) void {
        const shift: u5 = @intCast(@min(self.host_cost_shift + self.evict_backoff, max_total_shift));
        const val: u64 = @as(u64, self.base_threshold) << shift;
        self.cur_threshold = @intCast(@min(val, jit_st_trigger - 1));
    }

    inline fn nowMs() u32 {
        return @truncate(nowNs() / 1_000_000);
    }

    inline fn nowNs() u64 {
        if (comptime builtin.target.os.tag == .wasi) {
            var ts: std.os.wasi.timestamp_t = 0;
            _ = std.os.wasi.clock_time_get(.MONOTONIC, 0, &ts);
            return @intCast(ts);
        }
        return if (builtin.is_test) test_ns else 0;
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
        for (0..self.slot_limit) |i| {
            if (self.slotAt(i).valid) {
                host_api.tinyarm_jit_free(self.base_slot + @as(u32, @intCast(i)));
                self.demote(@intCast(i));
                self.releaseModule(@intCast(i));
                self.free_slots[self.free_top] = @intCast(i);
                self.free_top += 1;
                self.slotAt(i).valid = false;
                self.slotAt(i).member_count = 0;
                self.slot_ref[i] = 0;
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
        for (0..self.slot_limit) |i| self.slotAt(i).marked_xfer_gen = 0;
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
            self.host_poll_ptr = if (shared.bus.hosts.len != 0) self.smp_poll_ptr else 0;
            self.seen_tlb_req = cpu.smp_tlb_done;
        } else {
            self.smp_active = 0;
            self.up_irq_pending = @intFromBool(cpu.irqPendingNow());
        }
    }

    /// Whether a host has an interrupt for the guest (host_device.zig), which does not
    /// wait for the end of the chunk.
    pub inline fn hostWaits(self: *const WasmJit) bool {
        if (self.host_poll_ptr == 0) return false;
        const flags: *const std.atomic.Value(u32) = @ptrFromInt(self.host_poll_ptr);
        return flags.load(.monotonic) & smp.poll_host != 0;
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
        const slot = self.slotAt(slot_off);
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
        self.demote(slot_off);
        self.releaseModule(slot_off);
        self.free_slots[self.free_top] = slot_off;
        self.free_top += 1;
        slot.valid = false;
        slot.member_count = 0;
        self.slot_ref[slot_off] = 0;
    }

    /// The module in `slot_off` as one that this core uses. Its bytes are in `emit_buf`.
    fn retainModule(self: *WasmJit, slot_off: u16, len: usize) void {
        self.valid_count += 1;
        const me = &shared_cores[self.cpu_index % shared_cores.len];
        @atomicStore(u32, &me.used, self.valid_count -| self.omg_count, .monotonic);
        @atomicStore(u32, &me.last_ms, nowMs(), .monotonic);
        @atomicStore(u32, &me.chunks, self.slot_limit / slot_chunk_len, .monotonic);
        if (self.is_v8) {
            const bucket: u16 = @truncate(std.hash.Wyhash.hash(0, self.emit_buf[0..len]));
            self.slot_module[slot_off] = bucket;
            if (@atomicRmw(u16, &shared_modules[bucket], .Add, 1, .monotonic) != 0) {
                self.stats.compiles_shared += 1;
                return;
            }
        }
        _ = @atomicRmw(u32, &shared_live, .Add, 1, .monotonic);
    }

    fn releaseModule(self: *WasmJit, slot_off: u16) void {
        self.valid_count -= 1;
        @atomicStore(u32, &shared_cores[self.cpu_index % shared_cores.len].used, self.valid_count -| self.omg_count, .monotonic);
        if (self.is_v8) {
            self.frees_since_gc += 1;
            if (@atomicRmw(u16, &shared_modules[self.slot_module[slot_off]], .Sub, 1, .monotonic) != 1) return;
            _ = @atomicRmw(u32, &shared_dead, .Add, 1, .monotonic);
        }
        _ = @atomicRmw(u32, &shared_live, .Sub, 1, .monotonic);
    }

    /// Collects garbage if it is time. Only while other cores need not wait for this one: V8
    /// lets go of the modules that the last collection found, which takes 4 ms on a desktop and
    /// 12 ms on a phone, and at times over 100 ms. There one core at a time, as the host needs
    /// much memory for a moment; the others stay due.
    fn collectIfDue(self: *WasmJit, idle: bool) void {
        if (self.is_webkit and self.promotionsWait()) {
            self.promotions_at_gc = @atomicLoad(u32, &shared_promotions, .monotonic);
            host_api.tinyarm_jit_collect();
            self.stats.collections += 1;
        }
        if (!self.is_v8) return;
        const dead = @atomicLoad(u32, &shared_dead, .monotonic);
        if (!collectionDue(self.frees_since_gc, dead -% self.dead_at_gc, idle)) return;
        if (@cmpxchgStrong(u32, &shared_collecting, 0, 1, .acquire, .monotonic) != null) return;
        defer @atomicStore(u32, &shared_collecting, 0, .release);
        host_api.tinyarm_jit_collect();
        self.stats.collections += 1;
        self.frees_since_gc = 0;
        self.dead_at_gc = dead;
    }

    inline fn promotionsWait(self: *const WasmJit) bool {
        return @atomicLoad(u32, &shared_promotions, .monotonic) -% self.promotions_at_gc >= gc_promotions;
    }

    pub inline fn slotAt(self: *const WasmJit, slot_off: usize) *SlotEntry {
        return &self.slot_chunks[slot_off / slot_chunk_len].?[slot_off % slot_chunk_len];
    }

    /// Memory for the next `slot_chunk_len` slots; false without any.
    fn addSlots(self: *WasmJit) bool {
        const alloc = std.mem.Allocator{ .ptr = self.allocator_ptr, .vtable = self.allocator_vtable };
        const chunk = alloc.create(SlotChunk) catch blk: {
            // The first chunk comes before the core has its number.
            if (self.slot_limit == 0) return false;
            break :blk self.takeGift() orelse return false;
        };
        self.addChunk(chunk);
        return true;
    }

    fn addChunk(self: *WasmJit, chunk: *SlotChunk) void {
        for (chunk) |*slot| slot.* = .{};
        self.slot_chunks[self.slot_limit / slot_chunk_len] = chunk;
        self.slot_limit += slot_chunk_len;
    }

    /// The chunk that another core gave this one, if there is one.
    fn takeGift(self: *WasmJit) ?*SlotChunk {
        const gift = &shared_cores[self.cpu_index % shared_cores.len].gift;
        const address = @atomicLoad(usize, gift, .acquire);
        if (address <= gift_coming) return null;
        @atomicStore(usize, gift, 0, .monotonic);
        self.stats.chunks_taken += 1;
        return @ptrFromInt(address);
    }

    /// Whether one more module fits: while all cores together stay below `pool_total`, and
    /// the first `slot_min` of a core in any case.
    fn canGrow(self: *WasmJit) bool {
        if (self.free_top == 0) return false;
        const full = self.pool_total != 0 and @atomicLoad(u32, &shared_live, .monotonic) >= self.pool_total;
        if (self.free_slots[self.free_top - 1] >= self.slot_limit and !self.addSlots()) {
            // With the pool full too, one more chunk is of little use to a core that has its even
            // share: it asks only cores that rest. While others compile, the pool is seldom full.
            if (self.pool_total != 0) self.askForChunk(full and self.valid_count -| self.omg_count >= self.slot_share);
            return false;
        }
        if (!full) return true;
        self.askOthers();
        return self.valid_count -| self.omg_count < self.slot_min;
    }

    /// The pool is full. The regions of a core that has not compiled for a while are worth
    /// less than this one's: ask the core with the most to give up some.
    fn askOthers(self: *WasmJit) void {
        const now = nowMs();
        var best: ?*SharedCore = null;
        var best_used: u32 = self.slot_min;
        for (&shared_cores, 0..) |*core, i| {
            if (i == self.cpu_index % shared_cores.len) continue;
            const used = @atomicLoad(u32, &core.used, .monotonic);
            if (used <= best_used) continue;
            // One that is busy itself gives only what it has more than this one.
            if (core.idleMs(now) < 250 and used < self.valid_count -| self.omg_count + 256) continue;
            best = core;
            best_used = used;
        }
        if (best) |core| _ = @atomicRmw(u32, &core.trim, .Or, 64, .monotonic);
    }

    /// Linear memory is full: a guest of nearly 4 GiB leaves room for 34 chunks. Asks a
    /// core that rests for one of its chunks, else the core with the most. This core goes on
    /// with the slots it has and takes the chunk between regions (`trimForOthers`), or when it
    /// needs one before that (`addSlots`).
    fn askForChunk(self: *WasmJit, only_resting: bool) void {
        const index = self.cpu_index % shared_cores.len;
        const me = &shared_cores[index];
        const now = nowMs();
        if (self.gave_ms != 0) {
            // It wants back what it gave. If that is not long ago, it only slept. If at once, it
            // works in short turns, as for each picture of a game, and did not rest at all.
            const ago = now -% self.gave_ms;
            const most: u32 = if (ago < 100) rest_doublings_turns else rest_doublings;
            const slept = ago < rest_ms << rest_doublings;
            const old = @atomicLoad(u32, &me.rest_doubled, .monotonic);
            const doubled = if (slept) @max(old, @min(old + 1, most)) else 0;
            @atomicStore(u32, &me.rest_doubled, doubled, .monotonic);
            self.gave_ms = 0;
        }
        if (@atomicLoad(usize, &me.gift, .monotonic) != 0) return;
        const mine = self.slot_limit / slot_chunk_len;
        var best: ?*SharedCore = null;
        var best_chunks: u32 = 0;
        var best_rests = false;
        for (&shared_cores, 0..) |*core, i| {
            if (i == index) continue;
            const chunks = @atomicLoad(u32, &core.chunks, .monotonic);
            const rests = core.rests(now);
            if (chunks <= self.chunksKept(rests, mine) or (only_resting and !rests)) continue;
            if (best != null and (if (rests == best_rests) chunks <= best_chunks else best_rests)) continue;
            best = core;
            best_chunks = chunks;
            best_rests = rests;
        }
        const core = best orelse return;
        if (@atomicLoad(u32, &core.trim, .monotonic) & want_chunk != 0) return;
        @atomicStore(u32, &core.asker, @intCast(index), .monotonic);
        _ = @atomicRmw(u32, &core.trim, .Or, want_chunk, .release);
    }

    /// The chunks that a core keeps when one with `theirs` asks. A difference of one would go
    /// back and forth between two busy cores. One that rests keeps half an even share, or as
    /// many as the other has.
    fn chunksKept(self: *const WasmJit, rests: bool, theirs: u32) u32 {
        if (!rests) return theirs + 1;
        return @max(1, @min(theirs, std.math.divCeil(u32, self.slot_share, 2 * slot_chunk_len) catch unreachable));
    }

    /// Gives up the slots that other cores asked for. Only between regions, or while the core
    /// has no work: nothing else may hold a slot then.
    pub fn trimForOthers(self: *WasmJit, cpu: *aarch64_cpu.Cpu, running: bool) void {
        if (self.pool_total == 0) return;
        self.cpu_index = cpu.cpu_index;
        const me = &shared_cores[self.cpu_index % shared_cores.len];
        // It may not need the chunk any more: as one of its own, others can ask for it.
        if (self.slot_limit < self.slot_count) if (self.takeGift()) |chunk| {
            self.addChunk(chunk);
            @atomicStore(u32, &me.chunks, self.slot_limit / slot_chunk_len, .monotonic);
        };
        if (@atomicLoad(u32, &me.trim, .monotonic) == 0) return;
        const asked = @atomicRmw(u32, &me.trim, .Xchg, 0, .acquire);
        // The others need not wait for this core meanwhile: on WebKit it can take long, for
        // the garbage collections of `tinyarm_jit_free`.
        const shared = if (running) cpu.smpShared() else null;
        if (shared) |sh| sh.beginHostWait(cpu.cpu_index);
        defer if (shared) |sh| {
            sh.endHostWait(cpu.cpu_index);
            cpu.smpServiceTlb();
            cpu.smpSyncDecodedEpoch();
        };
        var n = asked & ~want_chunk;
        if (asked & want_chunk != 0) n -|= self.giveChunk(cpu, running);
        for (0..n) |_| {
            if (self.valid_count -| self.omg_count <= self.slot_min) return;
            if (!self.evictOne(cpu)) return;
            self.stats.trimmed += 1;
        }
    }

    /// Hands the last chunk to the core that asked for one, not to the allocator: there this
    /// core's own next compile or any small allocation could take it. Returns how many regions
    /// went with it. For `trimForOthers` only.
    fn giveChunk(self: *WasmJit, cpu: *aarch64_cpu.Cpu, running: bool) u32 {
        const me = &shared_cores[self.cpu_index % shared_cores.len];
        const to = &shared_cores[@atomicLoad(u32, &me.asker, .monotonic) % shared_cores.len];
        const mine = self.slot_limit / slot_chunk_len;
        const now = nowMs();
        const rests = !running and me.rests(now);
        if (to == me or mine <= self.chunksKept(rests, @atomicLoad(u32, &to.chunks, .monotonic))) {
            // It runs what it compiled before, and is not one to ask before others.
            if (running) @atomicStore(u32, &me.last_ms, now, .monotonic);
            return 0;
        }
        if (@cmpxchgStrong(usize, &to.gift, 0, gift_coming, .monotonic, .monotonic) != null) return 0;
        // Before the work, so that nobody asks for a second one on account of this one.
        @atomicStore(u32, &me.chunks, mine - 1, .monotonic);

        const had = self.valid_count;
        const limit = self.slot_limit - slot_chunk_len;
        // Afterwards neither a table of this core nor code that can still run knows the slots.
        for (limit..self.slot_limit) |i| self.freeSlot(cpu, @intCast(i));
        // Slots without memory are at the bottom of the free ones, the lowest on top.
        var at = self.free_top;
        var from = self.free_top;
        while (from > 0) {
            from -= 1;
            const slot_off = self.free_slots[from];
            if (slot_off >= limit) continue;
            at -= 1;
            self.free_slots[at] = slot_off;
        }
        std.debug.assert(at == self.slot_count - limit);
        for (0..at) |i| self.free_slots[i] = @intCast(self.slot_count - 1 - i);
        if (self.next_slot_cursor >= limit) self.next_slot_cursor = 0;
        if (self.omg_cursor >= limit) self.omg_cursor = 0;
        const chunk = self.slot_chunks[limit / slot_chunk_len].?;
        self.slot_chunks[limit / slot_chunk_len] = null;
        self.slot_limit = limit;
        self.stats.chunks_given += 1;
        @atomicStore(usize, &to.gift, @intFromPtr(chunk), .release);
        // From here on: the work above can take over 100 ms on a busy device.
        if (rests) self.gave_ms = @max(1, nowMs());
        return had - self.valid_count;
    }

    /// For a core without work, while no other waits for it. `quiet`: nothing has come for
    /// it meanwhile that a collection would delay.
    pub fn whileIdle(self: *WasmJit, cpu: *aarch64_cpu.Cpu, quiet: bool) void {
        self.trimForOthers(cpu, false);
        if (quiet) self.collectIfDue(true);
    }

    /// Second-chance clock over the slots. Promoted regions go when another one is worth
    /// more (`evictPromoted`).
    fn evictOne(self: *WasmJit, cpu: *aarch64_cpu.Cpu) bool {
        var scanned: u32 = 0;
        while (scanned < self.slot_limit * 4) : (scanned += 1) {
            const cand: u16 = @intCast(self.next_slot_cursor);
            self.next_slot_cursor = (self.next_slot_cursor + 1) % self.slot_limit;
            const slot = self.slotAt(cand);
            if (!slot.valid or slot.omg_promoted) continue;
            if (self.slot_ref[cand] != 0) {
                self.slot_ref[cand] -= 1;
                continue;
            }
            self.freeSlot(cpu, cand);
            return true;
        }
        const fallback: u16 = @intCast(self.next_slot_cursor);
        self.next_slot_cursor = (self.next_slot_cursor + 1) % self.slot_limit;
        if (!self.slotAt(fallback).valid) return false;
        self.freeSlot(cpu, fallback);
        return true;
    }

    /// Takes a free slot; without one, or with the pool full, evicts for it. On V8 an
    /// eviction makes no room in the pool while another core holds the same module: a core
    /// with more than its even share then gives up some more, so that the pool keeps its size.
    fn allocSlot(self: *WasmJit, cpu: *aarch64_cpu.Cpu) struct { slot_off: u16, evicted: bool } {
        var evicted = false;
        for (0..8) |_| {
            if (self.canGrow()) break;
            if (evicted and self.valid_count -| self.omg_count <= self.slot_share) break;
            if (!self.evictOne(cpu)) break;
            evicted = true;
            self.stats.evictions += 1;
        }
        self.free_top -= 1;
        const slot_off = self.free_slots[self.free_top];
        std.debug.assert(slot_off < self.slot_limit);
        return .{ .slot_off = slot_off, .evicted = evicted };
    }

    fn unallocSlot(self: *WasmJit, slot_off: u16) void {
        self.free_slots[self.free_top] = slot_off;
        self.free_top += 1;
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
                const slot = self.slotAt(b.slot_offset);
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

    /// See `Cpu.interpretedEnd`.
    pub fn ranEnd(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) u64 {
        const pa_page = cpu.codePhysicalPage(mem, pc) orelse return 0;
        return cpu.interpretedEnd(pc, pa_page);
    }

    /// Fast O(1) check used by `fillDecodedBlock` / `runDecodedBlockOnceHot`.
    pub fn hasCompiledPc(self: *const WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) bool {
        return self.compiledHintAt(cpu, mem, pc) != null;
    }

    /// Fast O(1) handoff from `DecodedBlock` cached hint directly to a compiled slot,
    /// avoiding a 4-way probe into the 2 MiB `WasmJit.blocks` table on every cold->JIT return!
    inline fn directCompiledTarget(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64, hint: CompiledHint) ?CompiledTarget {
        const mode_bits = currentModeBits(cpu);
        if (hint.mode_bits == mode_bits and hint.slot_offset < self.slot_limit) {
            const slot = self.slotAt(hint.slot_offset);
            if (slot.valid and slot.slot_gen == hint.slot_gen and slot.mode_bits == mode_bits) {
                const cur_cache_epoch = if ((mode_bits & 3) == 0) cpu.user_cache_epoch else cpu.cache_epoch;
                if (slot.cache_epoch == cur_cache_epoch and slot.code_gen == self.code_gen) {
                    self.slot_ref[hint.slot_offset] = if (slot.omg_promoted) 7 else 1;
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
            const slot = self.slotAt(b.slot_offset);
            if (!slot.valid) {
                b.valid = false;
                b.pc = tlb_invalid_tag;
                self.clearBlockFp(set_idx, way);
                continue;
            }
            const cur_cache_epoch = if ((mode_bits & 3) == 0) cpu.user_cache_epoch else cpu.cache_epoch;
            const cur_xfer_gen = if ((mode_bits & 3) == 0) self.xfer_gen_el0 else self.xfer_gen_el1;
            if (slot.cache_epoch == cur_cache_epoch and slot.code_gen == self.code_gen) {
                self.slot_ref[b.slot_offset] = if (slot.omg_promoted) 7 else 1;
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
                self.slot_ref[b.slot_offset] = 1;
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

    fn recipeTag(pc: u64, pa_page: u64, mode_bits: u8, seeds: []const u64) u32 {
        const at = ((pc >> 2) ^ ((pa_page >> 12) *% 0x9e37_79b9_7f4a_7c15)) *% 0xff51_afd7_ed55_8ccd;
        var h = @as(u32, @truncate((at ^ (at >> 32)) *% 0xc4ce_b9fe_1a85_ec53 >> 32)) ^ (@as(u32, mode_bits) *% 0x0101_0101);
        for (seeds) |s| h = (h ^ @as(u32, @truncate(s -% pc))) *% 0x9e37_79b1;
        return h | 1;
    }

    /// Before a compile: follow the core that holds this region, if there is one.
    fn takeRecipe(self: *WasmJit, tag: u32) void {
        self.recipe = .{ .tag = tag };
        self.recipe_at = 0;
        self.recipe_known = 0;
        if (!self.is_v8) return;
        const r = &shared_recipes[tag >> (32 - recipe_bits)];
        if (@atomicLoad(u32, &r.tag, .acquire) != tag) return;
        if (@atomicLoad(u16, &shared_modules[@atomicLoad(u16, &r.module, .monotonic)], .monotonic) == 0) return;
        for (&self.recipe.bits, &r.bits) |*to, *from| to.* = @atomicLoad(u32, from, .monotonic);
        self.recipe_known = @atomicLoad(u16, &r.count, .monotonic);
        self.stats.recipes += 1;
    }

    fn giveRecipe(self: *WasmJit, slot_off: u16) void {
        if (!self.is_v8) return;
        const r = &shared_recipes[self.recipe.tag >> (32 - recipe_bits)];
        @atomicStore(u32, &r.tag, 0, .monotonic);
        @atomicStore(u16, &r.module, self.slot_module[slot_off], .monotonic);
        @atomicStore(u16, &r.count, @intCast(@min(self.recipe_at, 192)), .monotonic);
        for (&r.bits, &self.recipe.bits) |*to, *from| @atomicStore(u32, to, from.*, .monotonic);
        @atomicStore(u32, &r.tag, self.recipe.tag, .release);
    }

    /// The other core's next choice, or null for one of our own (`choose`).
    pub fn followed(self: *WasmJit) ?bool {
        const at = self.recipe_at;
        if (at >= self.recipe_known or at >= 192) return null;
        self.recipe_at += 1;
        return (self.recipe.bits[at >> 5] >> @intCast(at & 31)) & 1 != 0;
    }

    pub fn choose(self: *WasmJit, yes: bool) bool {
        const at = self.recipe_at;
        if (at < 192) {
            const bit = @as(u32, 1) << @intCast(at & 31);
            if (yes) self.recipe.bits[at >> 5] |= bit else self.recipe.bits[at >> 5] &= ~bit;
            self.recipe_at += 1;
        }
        return yes;
    }

    /// Whether a region other than the one in `slot_off` can be entered at `pc`.
    pub fn compiledElsewhere(self: *const WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64, slot_off: u16) bool {
        const hint = self.compiledHintAt(cpu, mem, pc) orelse return false;
        return hint.slot_offset != slot_off;
    }

    /// Counts a compile. The compile threshold goes up while the pool churns and comes
    /// down again, see `evictPressure`. A second without a compile ends the churn at once
    /// (except on SpiderMonkey), so that what starts after a big compile job is not
    /// interpreted for its sake. V8 does without: interpreting costs it more than compiling.
    fn backOff(self: *WasmJit, evicted: bool) void {
        if (!self.is_spidermonkey) {
            const now = nowNs();
            if (self.evict_backoff > 0 and self.evict_last_ns != 0 and (now -| self.evict_last_ns) >= 1_000_000_000) {
                self.evict_backoff = 0;
                self.evict_grace = 512;
                self.evict_win_compiles = 0;
                self.evict_win_evictions = 0;
                self.evict_win_start_insns = self.stats.jit_insns;
                self.recomputeThreshold();
            }
            self.evict_last_ns = now;
            if (self.evict_grace > 0) self.evict_grace -= 1;
        }
        self.evict_win_compiles += 1;
        if (evicted) self.evict_win_evictions += 1;
        if (self.evict_win_compiles < evict_window) return;
        const retired = self.stats.jit_insns -| self.evict_win_start_insns;
        switch (evictPressure(self.is_spidermonkey, self.evict_win_evictions, retired)) {
            .up => if (self.evict_grace == 0 and self.evict_backoff < max_evict_backoff) {
                self.evict_backoff += 1;
                self.recomputeThreshold();
            },
            .down => if (self.evict_backoff > 0) {
                self.evict_backoff -= 1;
                self.recomputeThreshold();
            },
            .hold => {},
        }
        self.evict_win_compiles = 0;
        self.evict_win_evictions = 0;
        self.evict_win_start_insns = self.stats.jit_insns;
    }

    /// Compile a multi-block region at `pc` and register ALL cluster-0 member PCs
    /// against one shared Wasm table slot.
    fn compileAt(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64) ?CompiledTarget {
        if (!cpu_profile_options.jit_hot_test) return self.compileWith(cpu, mem, pc, null);
        // For tests: as if samples had named this place and any others near it.
        var region = HotRegion{ .count = 1 };
        region.seeds[0] = pc;
        self.hot_test_random = self.hot_test_random *% 0x5851_f42d_4c95_7f2d +% 0x1405_7b7e_f767_814f;
        var r = self.hot_test_random >> 24;
        const most = r % 12;
        while (region.count < 1 + most) : (region.count += 1) {
            r = (r *% 0x9e37_79b9_7f4a_7c15) ^ (r >> 29);
            region.seeds[region.count] = pc +% ((r >> 40) % 128 -% 48) *% 4;
        }
        const at = self.hot_region_next;
        const seen = self.hot_regions[at].slot_off;
        if (seen < self.slot_limit and self.slotAt(seen).hot_region == at + 1) self.slotAt(seen).hot_region = 0;
        const target = self.compileWith(cpu, mem, pc, region.seeds[0..region.count]) orelse return null;
        self.hot_region_next = @intCast((@as(usize, at) + 1) % self.hot_regions.len);
        region.slot_off = target.slot_offset;
        self.hot_regions[at] = region;
        self.slotAt(target.slot_offset).hot_region = at + 1;
        return target;
    }

    /// `hot`: the seeds of a region built from samples, which takes these entries over from
    /// the regions that have them.
    fn compileWith(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, pc: u64, hot: ?[]const u64) ?CompiledTarget {
        self.cpu_index = cpu.cpu_index;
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
        const init_extra_seed_count = if (hot != null) 0 else loadSharedNoteHotSeeds(cpu, mem, entry_paddr, pc, init_max_seeds, &init_extra_seeds);
        const seeds = hot orelse init_extra_seeds[0..init_extra_seed_count];
        const alloc = self.allocSlot(cpu);
        const slot_off = alloc.slot_off;
        const table_idx = self.base_slot + slot_off;

        const t_zig0 = if (self.profile_enabled) nowNs() else 0;
        self.takeRecipe(recipeTag(pc, pa_page orelse 0, mode_bits | @as(u8, if (hot != null) recipe_hot else 0), seeds));
        self.building_hot = hot != null;
        defer self.building_hot = false;
        const compile_res = compiler.compileRegion(self, cpu, mem, pc, el, sa_enabled, uci_enabled, uct_enabled, fpcr_rn, fpcr_fz, true, init_inline_slow, &.{}, &.{}, &.{}, seeds, slot_off, false) orelse {
            if (self.profile_enabled) self.stats.t_compile_zig_ns += nowNs() -| t_zig0;
            self.stats.compiles_fail += 1;
            self.unallocSlot(slot_off);
            if (hot == null) cpu.setDecodedBlockJitState(pc, pa_page, jit_st_never, self.block_gen);
            return null;
        };
        if (self.profile_enabled) self.stats.t_compile_zig_ns += nowNs() -| t_zig0;

        // Mark every physical & virtual code page touched by this region; flush `tlb_w`
        // ONLY when a genuinely new page transitioned 0 -> 1 AND was cached in `tlb_w`!
        for (compile_res.vpages[0..compile_res.paddr_count], compile_res.paddrs[0..compile_res.paddr_count]) |va, pa| {
            cpu.noteCompiledCodePage(el, va);
            if (cpu.trackDecodedCodePageWasNew(pa)) self.flushWriteTlbIfCached(pa);
        }

        if (!self.is_v8) self.backOff(alloc.evicted);

        // SMP compile window: mark core as not running guest code during JS/V8 compile.
        const shared = cpu.smpShared();
        if (shared) |sh| sh.beginHostWait(cpu.cpu_index);
        const t_js0 = if (self.profile_enabled) nowNs() else 0;
        self.collectIfDue(false);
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
            self.unallocSlot(slot_off);
            if (hot == null) cpu.setDecodedBlockJitState(pc, pa_page, self.cur_threshold, self.block_gen);
            return null;
        }
        if (rc < 0) {
            self.stats.compiles_fail += 1;
            self.unallocSlot(slot_off);
            if (hot == null) cpu.setDecodedBlockJitState(pc, pa_page, jit_st_never, self.block_gen);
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
            if (self.is_v8) {
                self.frees_since_gc += 1;
                _ = @atomicRmw(u32, &shared_dead, .Add, 1, .monotonic);
            }
            self.unallocSlot(slot_off);
            if (hot == null) cpu.setDecodedBlockJitState(pc, pa_page, self.cur_threshold, self.block_gen);
            return null;
        }

        self.retainModule(slot_off, compile_res.wasm_len);
        self.next_slot_gen +%= 1;
        if (self.next_slot_gen == 0) self.next_slot_gen = 1;
        const slot = self.slotAt(slot_off);
        self.slot_ref[slot_off] = 1;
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
            self.releaseModule(slot_off);
            self.unallocSlot(slot_off);
            slot.valid = false;
            if (hot == null) cpu.setDecodedBlockJitState(pc, pa_page, self.cur_threshold, self.block_gen);
            return null;
        }
        self.markSlotPages(slot);

        // Register ALL enterable member PCs of this region against `slot_off`!
        const primary_pos = self.registerSlotMembers(cpu, slot_off, mode_bits, table_idx, &compile_res, hot != null);

        self.giveRecipe(slot_off);
        self.stats.compiles_ok += 1;
        self.stats.compile_bytes += compile_res.wasm_len;
        self.stats.compile_blocks += compile_res.block_count;
        self.stats.compile_insns += compile_res.insn_count;
        return .{ .table_idx = table_idx, .slot_offset = slot_off, .entry_pos = primary_pos };
    }

    /// Called where a chunk of the budget ends, which it does wherever the code is at that
    /// time: notes the place, and looks at them all when there are enough.
    fn sampleHot(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) void {
        if (!self.is_v8 or cpu.current_el != 0) return;
        self.hot_samples[self.hot_sample_count] = .{ .pc = cpu.pc, .space = cpu.ttbr0_el1, .mode_bits = currentModeBits(cpu) };
        self.hot_sample_count += 1;
        if (self.hot_sample_count < hot_window) return;
        self.hot_sample_count = 0;
        self.hot_windows +%= 1;
        if (self.hot_windows == 0) for (&self.hot_tries) |*tries| {
            tries.* /= 2;
        };
        self.buildHot(cpu, mem);
    }

    /// Finds a loop that the samples show the code going round in, through several regions,
    /// and builds one region of it.
    noinline fn buildHot(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) void {
        const mode_bits = currentModeBits(cpu);
        for (&self.hot_regions, 1..) |*region, i| {
            if (!region.stale or region.slot_off >= self.slot_limit) continue;
            const slot = self.slotAt(region.slot_off);
            if (slot.valid and slot.hot_region == i) {
                // Another program may be running by now.
                if (slot.mode_bits != mode_bits or revalidateSlot(self, cpu, mem, slot) != .current) continue;
            } else {
                region.stale = false;
                continue;
            }
            region.stale = false;
            self.recompileSlot(cpu, mem, region.slot_off, !slot.no_coalesce, false);
        }
        var places: [128]HotPlace = undefined;
        var n: usize = 0;
        for (&self.hot_samples, 0..) |*s, i| {
            if (s.space != cpu.ttbr0_el1 or s.mode_bits != mode_bits) continue;
            const place = for (places[0..n]) |*p| {
                if (p.pc == s.pc) break p;
            } else blk: {
                if (n == places.len) continue;
                places[n] = .{ .pc = s.pc };
                n += 1;
                break :blk &places[n - 1];
            };
            place.count += 1;
            place.when |= @as(u16, 1) << @intCast(i / (hot_window / 16));
        }
        if (n < 2) return;
        std.mem.sort(HotPlace, places[0..n], {}, HotPlace.hotter);
        for (places[0..n]) |*p| {
            const hint = self.compiledHintAt(cpu, mem, p.pc) orelse continue;
            p.region = self.slotAt(hint.slot_offset).hot_region;
        }
        for (places[0..n]) |*p| {
            if (p.count < hot_window / 64) return;
            if (p.region == 0 and self.buildHotAt(cpu, mem, places[0..n], p)) return;
        }
    }

    const HotPlace = struct {
        pc: u64,
        count: u32 = 0,
        /// The sixteenths of the window that it was found in.
        when: u16 = 0,
        region: u8 = 0,

        fn hotter(_: void, a: @This(), b: @This()) bool {
            return a.count > b.count;
        }

        /// Whether `top` was found in at least half of the times that this place was.
        fn runsWith(self: *const @This(), top: *const @This()) bool {
            return 2 * @as(u32, @popCount(self.when & top.when)) >= @popCount(self.when);
        }
    };

    fn buildHotAt(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, places: []const HotPlace, top: *const HotPlace) bool {
        var next = HotRegion{};
        var old: u8 = 0;
        var total: u32 = 0;
        next.seeds[0] = top.pc;
        next.count = 1;
        for (places) |*p| {
            const far = if (p.pc > top.pc) p.pc - top.pc else top.pc - p.pc;
            if (far > 12288 or p.count < 2 or !p.runsWith(top)) continue;
            total += p.count;
            if (p.region != 0) {
                // Part of the loop is one region already: that one grows.
                if (old == 0) old = p.region;
                continue;
            }
            if (p == top or next.count == next.seeds.len) continue;
            next.seeds[next.count] = p.pc;
            next.count += 1;
        }
        if (total < hot_window / 16) return false;
        if (old != 0) {
            const region = &self.hot_regions[old - 1];
            next.tries = region.tries;
            if (next.tries >= 6) return false;
            for (region.seeds[0..region.count]) |pc| {
                if (next.count == next.seeds.len) break;
                next.seeds[next.count] = pc;
                next.count += 1;
            }
        }
        if (next.count < 2) return false;
        const tries = &self.hot_tries[hotTriesIndex(top.pc, cpu.ttbr0_el1)];
        if (tries.* >= 6) return false;
        tries.* += 1;
        next.tries += 1;
        const target = self.compileWith(cpu, mem, next.seeds[0], next.seeds[0..next.count]) orelse {
            if (old != 0) self.hot_regions[old - 1].tries += 1;
            return false;
        };
        const at = if (old != 0) old - 1 else self.freeHotRegion();
        self.stats.hot_builds += 1;
        const region = &self.hot_regions[at];
        if (self.hotRegionLives(at)) {
            if (old != 0) self.freeSlot(cpu, region.slot_off) else self.slotAt(region.slot_off).hot_region = 0;
        }
        next.slot_off = target.slot_offset;
        region.* = next;
        self.slotAt(target.slot_offset).hot_region = at + 1;
        return true;
    }

    fn hotRegionLives(self: *WasmJit, at: u8) bool {
        const slot_off = self.hot_regions[at].slot_off;
        if (slot_off >= self.slot_limit) return false;
        const slot = self.slotAt(slot_off);
        return slot.valid and slot.hot_region == at + 1;
    }

    /// A place in `hot_regions` that no region needs any more, else each in turn.
    fn freeHotRegion(self: *WasmJit) u8 {
        for (0..self.hot_regions.len) |i| if (!self.hotRegionLives(@intCast(i))) return @intCast(i);
        const at = self.hot_region_next;
        self.hot_region_next = @intCast((@as(usize, at) + 1) % self.hot_regions.len);
        return at;
    }

    fn hotTriesIndex(pc: u64, space: u64) u8 {
        return @truncate(((pc >> 2) ^ (space >> 12)) *% 0x9e37_79b9_7f4a_7c15 >> 56);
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
        takes_over: bool,
    ) u8 {
        const slot = self.slotAt(slot_off);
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
                if (b.matches(mpc, pa_page, mode_bits) and self.slotAt(b.slot_offset).valid) {
                    already_exists = true;
                    if (takes_over) {
                        b.valid = false;
                        self.evictXferPc(mpc);
                    }
                    break;
                }
            }
            if (already_exists and mi > 0 and !takes_over) continue;

            var way: usize = 0;
            var found_empty = false;
            for (set, 0..) |*b, i| {
                if (!b.valid or !self.slotAt(b.slot_offset).valid) {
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
                    if (cand_slot != slot_off and !self.slotAt(cand_slot).omg_promoted and self.slot_ref[cand_slot] == 0) {
                        way = cand_way;
                        picked = true;
                        break;
                    }
                }
                if (!picked) {
                    for (0..block_ways) |k| {
                        const cand_way = (way + k) % block_ways;
                        const cand_slot = set[cand_way].slot_offset;
                        if (cand_slot != slot_off and !self.slotAt(cand_slot).omg_promoted) {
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
                    const old_pa = slotPhysicalPage(self.slotAt(old.slot_offset), old_pc);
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
                if (self.slotAt(b.slot_offset).valid and self.slotAt(b.slot_offset).entry_pc == entry_pc) {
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
    fn recompileSlot(self: *WasmJit, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, slot_off: u16, allow_coalesce: bool, inline_slow_mem: bool) void {
        const slot = self.slotAt(slot_off);
        if (!slot.valid) return;
        const pc = slot.entry_pc;
        const mode_bits = slot.mode_bits;
        if (mode_bits != currentModeBits(cpu)) return;
        const el: u2 = @truncate(mode_bits & 3);
        const sa_enabled = (mode_bits & (1 << 2)) != 0;
        const uci_enabled = (mode_bits & (1 << 3)) != 0;
        const uct_enabled = (mode_bits & (1 << 4)) != 0;
        const fpcr_rn = (mode_bits & (1 << 5)) != 0;
        const fpcr_fz = (mode_bits & (1 << 6)) != 0;

        const translation_epoch = cpu.translationEpoch(el);
        const seeds = if (slot.hot_region != 0) blk: {
            const region = &self.hot_regions[slot.hot_region - 1];
            break :blk region.seeds[0..region.count];
        } else slot.extra_seeds[0..slot.extra_seed_count];
        self.takeRecipe(recipeTag(pc, cpu.codePhysicalPage(mem, pc) orelse 0, mode_bits | @as(u8, if (slot.hot_region != 0) recipe_hot else 0), seeds));
        self.building_hot = slot.hot_region != 0;
        defer self.building_hot = false;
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
            seeds,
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
        self.collectIfDue(false);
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

        self.releaseModule(slot_off);
        self.retainModule(slot_off, compile_res.wasm_len);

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

        _ = self.registerSlotMembers(cpu, slot_off, mode_bits, slot.table_idx, &compile_res, slot.hot_region != 0);
        self.giveRecipe(slot_off);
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
                    // A core that compiles nothing may still have dropped slots for others.
                    self.collectIfDue(false);
                    sh.endHostWait(cpu.cpu_index);
                    cpu.smpServiceTlb();
                    cpu.smpSyncDecodedEpoch();
                }
            }
        }
        if (self.is_webkit and self.promotionsWait()) {
            const shared = cpu.smpShared();
            if (shared) |sh| sh.beginHostWait(cpu.cpu_index);
            self.collectIfDue(false);
            if (shared) |sh| {
                sh.endHostWait(cpu.cpu_index);
                cpu.smpServiceTlb();
                cpu.smpSyncDecodedEpoch();
            }
        }
        var executed: u64 = 0;
        const max_chunk: u64 = if (cpu.smpShared() != null) 131072 else 262144;
        const limit: u64 = @min(budget, max_chunk);

        self.trimForOthers(cpu, true);
        self.syncSmpPointers(cpu);
        var prev_was_br = false;
        var pending_target: ?CompiledTarget = null;
        var last_tlb_retry_pc: u64 = tlb_invalid_tag;

        while (executed < limit and !cpu.power_down and !cpu.wfi_wait and !cpu.irq_window) {
            // The kernel may have returned to EL0 with FP access off.
            if (cpu.el0FpTrapped()) break;
            if (self.hostWaits()) break;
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
                unparkFlags(self, cpu);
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
                        const s = self.slotAt(target.slot_offset);
                        s.prof_insns += ran;
                        s.prof_time_ns += dt_j_ns;
                        s.prof_entries += 1;
                    }
                }
                if (self.is_webkit and self.omg_promote_slot != 0) {
                    const promo_off_u32 = self.omg_promote_slot - 1;
                    self.omg_promote_slot = 0;
                    if (promo_off_u32 < self.slot_limit) {
                        const promo_off: u16 = @intCast(promo_off_u32);
                        const ps = self.slotAt(promo_off);
                        const shape = ps.prof_meta & 0x3;
                        if (ps.valid and !ps.omg_promoted) {
                            const now = nowNs();
                            if (ps.mode_bits == currentModeBits(cpu) and webkitOmgHotEnough(shape, now -% ps.hot_since_ns) and
                                (self.canPromote() or self.evictPromoted(cpu)))
                            {
                                self.promote(promo_off);
                                self.recompileSlot(cpu, mem, promo_off, !ps.no_coalesce, ps.inline_slow_mem);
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
                        self.slotAt(target.slot_offset).prof_tlb_exits +|= 1;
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
                        const ms = self.slotAt(miss_slot);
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
                                    self.recompileSlot(cpu, mem, miss_slot, !ms.no_coalesce, true);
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
                                            if (ms.hot_region != 0) {
                                                self.hot_regions[ms.hot_region - 1].stale = true;
                                            } else {
                                                self.recompileSlot(cpu, mem, miss_slot, !ms.no_coalesce, false);
                                                self.syncSmpPointers(cpu);
                                            }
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
                            const s = self.slotAt(fault_slot);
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
                                                    self.recompileSlot(cpu, mem, fault_slot, true, s.inline_slow_mem);
                                                    self.syncSmpPointers(cpu);
                                                    promoted_pc = true;
                                                }
                                            }
                                            if (!promoted_pc) {
                                                self.stats.recomp_coal += 1;
                                                self.recompileSlot(cpu, mem, fault_slot, false, s.inline_slow_mem);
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
                                                self.recompileSlot(cpu, mem, fault_slot, !s.no_coalesce, false);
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
                        const s = self.slotAt(fault_slot);
                        if (s.valid and !s.no_coalesce) {
                            s.faults +|= 1;
                            if (s.faults >= 8) {
                                self.stats.recomp_coal += 1;
                                self.recompileSlot(cpu, mem, fault_slot, false, s.inline_slow_mem);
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
                    if (executed >= limit) {
                        self.sampleHot(cpu, mem);
                        self.syncSmpPointers(cpu);
                    }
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
                    if (executed >= limit) {
                        self.sampleHot(cpu, mem);
                        self.syncSmpPointers(cpu);
                    }
                    Stats.recordPc(&self.stats.budget_hist, cpu.pc);
                } else {
                    self.stats.exits_branch += 1;
                    if (executed >= limit) {
                        // On its way to another region when the budget ran out.
                        self.sampleHot(cpu, mem);
                        self.syncSmpPointers(cpu);
                        break;
                    }
                    if (self.profile_enabled) {
                        self.slotAt(target.slot_offset).prof_br_exits +|= 1;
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
                                const s = self.slotAt(src_slot_off);
                                const shape = s.prof_meta & 3;
                                const blks = (s.prof_meta >> 12) & 0x3f;
                                const icnt = (s.prof_meta >> 18) & 0x3ff;
                                const has_br = (s.prof_meta & compiler.meta_has_br) != 0;
                                const has_blr = (s.prof_meta & compiler.meta_has_blr) != 0;
                                const max_seeds: usize = if (self.is_spidermonkey or self.is_android_v8) 2 else s.extra_seeds.len;
                                if (s.valid and !s.omg_promoted and !s.is_self_loop and shape != 1 and (has_br or has_blr) and
                                    s.extra_seed_count < max_seeds and blks + 4 <= compiler.usual_blocks and s.hot_region == 0 and
                                    icnt + 48 <= compiler.usual_region_insns and dst_pc != s.entry_pc)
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
                                                self.recompileSlot(cpu, mem, src_slot_off, !s.no_coalesce, s.inline_slow_mem);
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
        try writer.print("  regions: insns={d} blocks={d} recipes={d} left_out={d} cold_sides={d} shared={d} hot={d} twice={d} too_long={d} trimmed={d} chunks={d} given={d} taken={d} collections={d} slots={d} live={d}/{d}\n", .{
            self.stats.compile_insns, self.stats.compile_blocks,        self.stats.recipes,      self.stats.left_out,     self.stats.cold_sides,  self.stats.compiles_shared, self.stats.hot_builds,                      self.stats.no_scalars, self.stats.too_long,
            self.stats.trimmed,       self.slot_limit / slot_chunk_len, self.stats.chunks_given, self.stats.chunks_taken, self.stats.collections, self.valid_count,           @atomicLoad(u32, &shared_live, .monotonic), self.pool_total,
        });
        try writer.print(
            "  xray: el0(jit={d}M interp={d}M) el1(jit={d}M interp={d}M) omg={d}/{d} xfer_bumps(tlb={d} tlbp={d} code={d} codep={d}) reval(ok={d} fail={d}) recomp(c={d} s={d} nh={d}) lk_miss={d} dec(fills={d} conf={d} reval={d} code_wr={d} tlbi_pg={d}) time_ms(jit={d:.0} interp={d:.0} lk={d:.0} tf={d:.0} zig_c={d:.0} js_c={d:.0})\n",
            .{
                self.stats.el0_jit_insns / 1_000_000,
                self.stats.el0_interp_insns / 1_000_000,
                self.stats.el1_jit_insns / 1_000_000,
                self.stats.el1_interp_insns / 1_000_000,
                self.omg_count,
                self.omg_total,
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
            for (0..self.slot_limit) |si| {
                const s = self.slotAt(si);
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
                const s = self.slotAt(it.slot_idx);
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
    unparkFlags(jit, cpu);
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

fn helperUnparkFlags(cpu: *aarch64_cpu.Cpu) callconv(.c) u64 {
    unparkFlags(cpu.wasm_jit.?, cpu);
    return cpu.nzcv;
}

fn helperReadCntvct(cpu: *aarch64_cpu.Cpu) callconv(.c) u64 {
    return cpu.readGenericTimerCounter();
}

fn helperWriteTtbr0(cpu: *aarch64_cpu.Cpu, _: *memory.MachineMemory, val: u64, select: u32) callconv(.c) i32 {
    return @intFromBool(if (select == 0) cpu.writeTtbr0Fast(val) else cpu.writeTtbr1Fast(val));
}

/// Returns 1 to leave the instruction to the interpreter.
fn helperIcIvau(cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, jit: *WasmJit, addr: u64) callconv(.c) i32 {
    const res = cpu.translateDataPageFastWithPaddr(mem, addr, .read) orelse return 1;
    // This region may be made of the page's old code too, which must not go on.
    if (cpu.mayHaveDecodedCode(res.paddr_base)) return 1;
    const vpage = addr & ~@as(u64, 0xfff);
    jit.fillTlbR(vpage, cpu.current_el, res.host_page);
    if (cpu.smpShared() != null) {
        cpu.smpInvalidateDecodedAt(res.paddr_base);
        // Other cores' changes came along with this one, and the region may be made of
        // what they changed. Its ISB would not end it: this core has seen them now.
        if (cpu.decoded_epoch > jit.seen_epoch + 1) return 1;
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

    try std.testing.expectEqual(@as(u32, 3072), desktopWebkitSlotsForSmp(1));
    try std.testing.expectEqual(@as(u32, 3072), desktopWebkitSlotsForSmp(2));
    try std.testing.expectEqual(@as(u32, 3072), desktopWebkitSlotsForSmp(4));
    try std.testing.expectEqual(@as(u32, 1536), desktopWebkitSlotsForSmp(8));
    try std.testing.expectEqual(@as(u32, 768), desktopWebkitSlotsForSmp(64));

    try std.testing.expectEqual(@as(u32, 16384), desktopSlotsForSmp(1));
    try std.testing.expectEqual(@as(u32, 6144), desktopSlotsForSmp(2));
    try std.testing.expectEqual(@as(u32, 3072), desktopSlotsForSmp(4));
    try std.testing.expectEqual(@as(u32, 1536), desktopSlotsForSmp(8));
    try std.testing.expectEqual(@as(u32, 1024), desktopSlotsForSmp(64));
}

test "each engine's pool leaves room for code that is not promoted" {
    try std.testing.expectEqual(null, slotPoolForCaps(cap_spidermonkey));
    try std.testing.expectEqual(jit_slot_pool_v8_smp_total, slotPoolForCaps(cap_simd128).?);
    try std.testing.expectEqual(jit_slot_pool_v8_smp_total, slotPoolForCaps(cap_android_v8).?);
    // JSC has 372 MiB for Wasm code: 20 KiB a region, in OMG code 10, and room for dead ones.
    for ([_]u32{ cap_mobile_webkit, cap_webkit_desktop }) |caps| {
        const promoted = webkit_omg_pool_total + webkit_omg_pool_total / 4;
        try std.testing.expect(slotPoolForCaps(caps).? / 2 * 20 + promoted * 10 < 300 * 1024);
    }
}

test "the compile threshold follows churn, not a full pool" {
    const full = evict_window; // every compile evicts
    const webkit = false;
    const spidermonkey = true;
    // WebKit: up while compiles come thick, down when they are rare.
    try std.testing.expectEqual(EvictPressure.up, evictPressure(webkit, full, 100_000_000));
    try std.testing.expectEqual(EvictPressure.hold, evictPressure(webkit, full, 600_000_000));
    try std.testing.expectEqual(EvictPressure.down, evictPressure(webkit, full, 1_100_000_000));
    try std.testing.expectEqual(EvictPressure.hold, evictPressure(webkit, evict_window / 2, 100_000_000));
    try std.testing.expectEqual(EvictPressure.down, evictPressure(webkit, 0, 100_000_000));
    // SpiderMonkey looks at evictions only.
    try std.testing.expectEqual(EvictPressure.up, evictPressure(spidermonkey, full, 9_000_000_000));
    try std.testing.expectEqual(EvictPressure.down, evictPressure(spidermonkey, evict_window / 8 - 1, 0));
}

fn resetSharedModules() void {
    for (&shared_recipes) |*r| @atomicStore(u32, &r.tag, 0, .monotonic);
    @atomicStore(u32, &shared_live, 0, .monotonic);
    @atomicStore(u32, &shared_dead, 0, .monotonic);
    @atomicStore(u32, &shared_collecting, 0, .monotonic);
    for (&shared_modules) |*m| @atomicStore(u16, m, 0, .monotonic);
    shared_cores = @splat(.{});
}

/// A slot with a module of these bytes, as a compile takes it.
fn takeTestSlot(jit: *WasmJit, cpu: *aarch64_cpu.Cpu, bytes: u32) struct { slot: u16, evicted: bool } {
    const got = jit.allocSlot(cpu);
    std.mem.writeInt(u32, jit.emit_buf[0..4], bytes, .little);
    jit.retainModule(got.slot_off, 4);
    jit.slotAt(got.slot_off).* = .{ .valid = true };
    return .{ .slot = got.slot_off, .evicted = got.evicted };
}

test "slots get memory as they are needed, and a full pool evicts" {
    const testing = std.testing;
    const jit = try WasmJit.create(testing.allocator, 0, false, 1);
    defer jit.destroy();
    var cpu = aarch64_cpu.Cpu.init(0, 0);
    defer cpu.deinit();
    resetSharedModules();
    defer resetSharedModules();
    jit.is_v8 = true;
    jit.slot_count = 3 * slot_chunk_len;
    jit.free_top = jit.slot_count;
    for (0..jit.slot_count) |i| jit.free_slots[i] = @intCast(jit.slot_count - 1 - i);
    jit.pool_total = slot_chunk_len + 10;
    jit.slot_min = 4;
    jit.slot_share = 8;

    const take = takeTestSlot;
    try testing.expectEqual(slot_chunk_len, jit.slot_limit);
    for (0..slot_chunk_len) |i| try testing.expectEqual(@as(u16, @intCast(i)), take(jit, &cpu, @intCast(i)).slot);
    try testing.expectEqual(slot_chunk_len, jit.slot_limit);
    // A module that is there already does not count again.
    for (0..100) |_| try testing.expect(!take(jit, &cpu, 7).evicted);
    try testing.expectEqual(2 * slot_chunk_len, jit.slot_limit);
    for (0..10) |i| try testing.expect(!take(jit, &cpu, @intCast(100_000 + i)).evicted);
    const used = jit.valid_count;
    for (0..50) |i| try testing.expect(take(jit, &cpu, @intCast(200_000 + i)).evicted);
    // One of the 101 slots with the same module made no room, so that another went as well.
    try testing.expect(jit.valid_count <= used);
    try testing.expectEqual(jit.pool_total, shared_live);
    try testing.expectEqual(2 * slot_chunk_len, jit.slot_limit);
    // Another core asks for some of them.
    const before = jit.valid_count;
    @atomicStore(u32, &shared_cores[jit.cpu_index].trim, 64, .monotonic);
    jit.trimForOthers(&cpu, true);
    try testing.expectEqual(before - 64, jit.valid_count);
}

test "cores that held the same modules stay in the pool with different ones" {
    const testing = std.testing;
    const cores = 4;
    resetSharedModules();
    defer resetSharedModules();
    var jits: [cores]*WasmJit = undefined;
    var cpus: [cores]aarch64_cpu.Cpu = undefined;
    var made: usize = 0;
    defer for (jits[0..made], cpus[0..made]) |jit, *cpu| {
        cpu.deinit();
        jit.destroy();
    };
    for (&jits, &cpus, 0..) |*jit, *cpu, i| {
        jit.* = try WasmJit.create(testing.allocator, 0, false, 1);
        cpu.* = aarch64_cpu.Cpu.init(0, 0);
        cpu.cpu_index = @intCast(i);
        made += 1;
        const j = jit.*;
        j.cpu_index = @intCast(i);
        j.is_v8 = true;
        j.slot_count = 4 * slot_chunk_len;
        j.free_top = j.slot_count;
        for (0..j.slot_count) |k| j.free_slots[k] = @intCast(j.slot_count - 1 - k);
        j.pool_total = 2 * slot_chunk_len;
        j.slot_share = j.pool_total / cores;
        j.slot_min = j.slot_share / 8;
    }
    const pool = jits[0].pool_total;
    // The kernel, or threads of one process: each core has all of it.
    for (0..pool - 100) |i| for (jits, &cpus) |jit, *cpu| {
        _ = takeTestSlot(jit, cpu, @intCast(i));
    };
    // The count is of hash buckets, so that a few of them have two modules.
    try testing.expect(shared_live <= pool - 100 and shared_live > pool - 120);
    var slots: u32 = 0;
    for (jits) |jit| slots += jit.valid_count;
    try testing.expectEqual(cores * (pool - 100), slots);
    // Then a process of its own on each.
    for (0..2 * pool) |i| for (jits, &cpus, 1..) |jit, *cpu, core| {
        _ = takeTestSlot(jit, cpu, @intCast(core * 100_000 + i));
        try testing.expect(shared_live < 2 * pool);
    };
    try testing.expect(shared_live <= pool);
    for (jits) |jit| try testing.expect(jit.valid_count >= jit.slot_min);

    // The first core has the most and pauses: another one asks it, and it gives up some. A
    // core that has compiled nothing yet does not take that request for its own.
    for (jits[1..]) |jit| {
        while (jit.valid_count > jit.slot_min) std.debug.assert(jit.evictOne(&cpus[jit.cpu_index]));
    }
    while (jits[0].canGrow()) _ = takeTestSlot(jits[0], &cpus[0], jits[0].valid_count + 900_000);
    shared_cores[0].last_ms -%= 1000;
    try testing.expect(!jits[1].canGrow());
    try testing.expectEqual(@as(u32, 64), shared_cores[0].trim);
    jits[2].cpu_index = 0;
    jits[2].trimForOthers(&cpus[2], true);
    try testing.expectEqual(@as(u32, 64), shared_cores[0].trim);
    const had = jits[0].valid_count;
    jits[0].trimForOthers(&cpus[0], true);
    try testing.expectEqual(had - 64, jits[0].valid_count);
    try testing.expect(jits[1].canGrow());
}

/// The time in tests.
var test_ns: u64 = 0;
/// How long it takes to free a module in tests.
var test_free_ns: u64 = 0;
/// Whether the core runs whose slots a test frees.
var test_running: ?*std.atomic.Value(u32) = null;

/// Cores of a machine whose memory ends when `chunks[i]` chunks are with core i.
const ShortOfMemory = struct {
    const testing = std.testing;
    limited: testing.FailingAllocator,
    jits: [8]*WasmJit,
    cpus: [8]aarch64_cpu.Cpu,
    cores: usize,

    fn init(self: *ShortOfMemory, chunks: []const u32, is_v8: bool) !void {
        resetSharedModules();
        test_ns = 100 * std.time.ns_per_s;
        self.cores = 0;
        errdefer self.deinit();
        var total: usize = 0;
        for (chunks) |n| total += n;
        // Each core takes two allocations at first, one of them its first chunk.
        self.limited = .init(testing.allocator, .{ .fail_index = chunks.len + total });
        for (chunks, 0..) |_, i| {
            const jit = try WasmJit.create(self.limited.allocator(), 0, false, 1);
            self.jits[i] = jit;
            self.cpus[i] = aarch64_cpu.Cpu.init(0, 0);
            self.cpus[i].cpu_index = @intCast(i);
            self.cores += 1;
            jit.cpu_index = @intCast(i);
            jit.is_v8 = is_v8;
            jit.is_webkit = !is_v8;
            jit.pool_total = jit_slot_pool_v8_smp_total;
            jit.slot_count = jit.pool_total;
            jit.free_top = jit.slot_count;
            for (0..jit.slot_count) |k| jit.free_slots[k] = @intCast(jit.slot_count - 1 - k);
            jit.slot_share = jit.pool_total / @as(u32, @intCast(chunks.len));
            jit.slot_min = jit.slot_share / 8;
        }
        // The same modules on all, so that the pool has room.
        for (chunks, 0..) |n, i| for (0..n * slot_chunk_len) |k| {
            try testing.expect(!self.take(i, @intCast(k)));
        };
        for (chunks, 0..) |n, i| try testing.expectEqual(n * slot_chunk_len, self.jits[i].slot_limit);
    }

    fn deinit(self: *ShortOfMemory) void {
        for (self.jits[0..self.cores], self.cpus[0..self.cores]) |jit, *cpu| {
            cpu.deinit();
            jit.destroy();
        }
        resetSharedModules();
        test_ns = 0;
    }

    /// Whether the core had to evict for it.
    fn take(self: *ShortOfMemory, core: usize, bytes: u32) bool {
        return takeTestSlot(self.jits[core], &self.cpus[core], bytes).evicted;
    }

    fn answer(self: *ShortOfMemory, core: usize, running: bool) void {
        const jit = self.jits[core];
        if (running) jit.trimForOthers(&self.cpus[core], true) else jit.whileIdle(&self.cpus[core], false);
    }

    fn wait(ms: u64) void {
        test_ns += ms * std.time.ns_per_ms;
    }

    /// New regions for core `busy`, while all others have no work.
    fn work(self: *ShortOfMemory, busy: usize, first: u32, n: u32) u32 {
        var evicted: u32 = 0;
        for (first..first + n) |i| {
            evicted += @intFromBool(self.take(busy, @intCast(i)));
            for (0..self.cores) |core| if (core != busy) self.answer(core, false);
        }
        return evicted;
    }

    fn asked(core: usize) bool {
        return shared_cores[core].trim & want_chunk != 0;
    }

    fn chunksOf(self: *ShortOfMemory, core: usize) u32 {
        return self.jits[core].slot_limit / slot_chunk_len;
    }

    fn check(self: *ShortOfMemory) !void {
        for (self.jits[0..self.cores]) |jit| {
            // Free slots without memory are at the bottom, the lowest of them on top.
            const without = jit.slot_count - jit.slot_limit;
            for (jit.free_slots[0..without], 0..) |slot_off, i| try testing.expectEqual(jit.slot_count - 1 - i, slot_off);
            for (jit.free_slots[without..jit.free_top]) |slot_off| {
                try testing.expect(slot_off < jit.slot_limit and !jit.slotAt(slot_off).valid);
            }
            var valid: u32 = 0;
            for (0..jit.slot_limit) |i| valid += @intFromBool(jit.slotAt(i).valid);
            try testing.expectEqual(valid, jit.valid_count);
            try testing.expectEqual(jit.slot_limit, valid + jit.free_top - without);
            for (jit.slot_chunks, 0..) |chunk, i| try testing.expectEqual(i < jit.slot_limit / slot_chunk_len, chunk != null);
            try testing.expect(jit.next_slot_cursor < jit.slot_limit and jit.omg_cursor < jit.slot_limit);
        }
    }
};

test "cores without memory for more slots get chunks of those that have more" {
    const testing = std.testing;
    // What cores had after a benchmark in a guest of 4,028 MiB, first come, first served.
    for ([_][]const u32{ &.{ 2, 14, 1, 17 }, &.{ 6, 24, 1, 3 }, &.{ 24, 4, 2, 8, 1, 16, 1, 1 } }) |chunks| {
        var m: ShortOfMemory = undefined;
        try m.init(chunks, true);
        defer m.deinit();
        var total: u32 = 0;
        for (chunks) |n| total += n;
        var given: u64 = 0;
        var next: u32 = 1_000_000;
        for (0..24) |round| {
            // All are busy, each with code of its own.
            for (0..slot_chunk_len) |_| for (0..m.cores) |core| {
                m.answer(core, true);
                _ = m.take(core, next);
                next += 1;
            };
            try m.check();
            var now: u64 = 0;
            for (m.jits[0..m.cores]) |jit| now += jit.stats.chunks_given;
            // Once they are level nothing moves any more.
            if (round > 12) try testing.expectEqual(given, now);
            given = now;
        }
        // The pool is full by now, and a core with its even share does not ask then.
        var sum: u32 = 0;
        for (0..m.cores) |core| {
            try testing.expect(m.chunksOf(core) >= m.jits[core].slot_share / slot_chunk_len);
            sum += m.chunksOf(core);
        }
        try testing.expectEqual(total, sum);
        try testing.expect(given >= 4 and given < total);
    }
}

test "a busy core gets the chunks of cores that rest, down to half an even share" {
    // What cores had, which one works, and what they have then. A pool is 24 chunks.
    for ([_]struct { [4]u32, usize, [4]u32 }{
        .{ .{ 14, 2, 17, 1 }, 3, .{ 4, 2, 4, 24 } },
        .{ .{ 5, 1, 1, 5 }, 1, .{ 3, 5, 1, 3 } },
        .{ .{ 2, 2, 1, 1 }, 3, .{ 1, 2, 1, 2 } },
    }) |case| {
        var m: ShortOfMemory = undefined;
        try m.init(&case[0], true);
        defer m.deinit();
        ShortOfMemory.wait(rest_ms);
        _ = m.work(case[1], 1_000_000, 40 * slot_chunk_len);
        try m.check();
        for (case[2], 0..) |chunks, core| try std.testing.expectEqual(chunks, m.chunksOf(core));
    }
}

test "with a full pool a core that has its even share asks only cores that rest" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 6, 6, 6, 6 }, false);
    defer m.deinit();
    try testing.expectEqual(m.jits[0].pool_total, shared_live);
    try testing.expect(m.take(0, 1_000_000));
    for (1..4) |core| try testing.expect(!ShortOfMemory.asked(core));
    ShortOfMemory.wait(rest_ms);
    try testing.expect(m.work(0, 1_000_001, 5000) < 1000);
    try m.check();
    try testing.expectEqual(15, m.chunksOf(0));
}

test "a core with few free slots and a full pool still takes the chunk that waits for it" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 1, 16, 16, 1 }, true);
    defer m.deinit();
    try testing.expect(m.take(0, 1_000_000));
    for (1..3) |core| m.answer(core, true);
    try testing.expect(shared_cores[0].gift > gift_coming);
    // Code that is no longer valid; meanwhile others fill the pool.
    for (0..40) |i| m.jits[0].freeSlot(&m.cpus[0], @intCast(100 + i));
    var next: u32 = 2_000_000;
    while (shared_live < m.jits[0].pool_total) : (next += 1) _ = m.take(1 + next % 2, next);
    ShortOfMemory.wait(rest_ms);
    _ = m.work(0, 3_000_000, 40 * slot_chunk_len);
    try testing.expectEqual(24, m.chunksOf(0));
}

test "a chunk that comes when it is no longer needed is there for others" {
    const testing = std.testing;
    for ([_]bool{ false, true }) |running| {
        var m: ShortOfMemory = undefined;
        try m.init(&.{ 3, 1, 1, 1 }, true);
        defer m.deinit();
        try testing.expect(m.take(1, 1_000_000));
        m.answer(0, true);
        try testing.expect(shared_cores[1].gift > gift_coming);
        m.answer(1, running);
        try testing.expectEqual(2, m.chunksOf(1));
        try testing.expectEqual(2, shared_cores[1].chunks);
        try m.check();
    }
}

test "a core that sleeps between its turns soon keeps its code" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 7, 13, 13, 1 }, true);
    defer m.deinit();
    var next: u32 = 1_000_000;
    var gave: u64 = 0;
    for (0..11) |turn| {
        // Core 0 sleeps for 1.5 s, or once for long, while the others work on one program.
        const long = turn == 10;
        for (0..slot_chunk_len) |i| {
            for (1..3) |core| {
                m.answer(core, true);
                _ = m.take(core, 1_000_000 + next % 3000);
                next += 1;
            }
            m.answer(0, false);
            if (i % 64 == 0) ShortOfMemory.wait(if (long) 5000 else 190);
        }
        const now = m.jits[0].stats.chunks_given;
        // It gave some in its first pause, and in the long one, but not again and again.
        try testing.expectEqual(turn < 1 or long, now != gave);
        gave = now;
        // Its turn: something new, and what it had is compiled again.
        _ = m.take(0, @intCast(900_000 + turn));
        for (0..7 * slot_chunk_len) |_| {
            if (m.jits[0].valid_count >= 6 * slot_chunk_len) break;
            for (1..3) |core| m.answer(core, true);
            _ = m.take(0, 500_000 + m.jits[0].valid_count);
        } else return error.TestUnexpectedResult;
        if (turn == 9) try testing.expectEqual(1, shared_cores[0].rest_doubled);
    }
    // The long pause was a rest.
    try testing.expectEqual(0, shared_cores[0].rest_doubled);
}

test "a core whose clock is ahead does not rest" {
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 4, 5, 12, 1 }, true);
    defer m.deinit();
    shared_cores[1].last_ms += 1;
    _ = m.take(0, 1_000_000);
    try std.testing.expect(!ShortOfMemory.asked(1) and ShortOfMemory.asked(2));
}

test "a chunk is given once, and to the core that asked" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 5, 1, 1, 2 }, false);
    defer m.deinit();
    const donor = m.jits[0];
    // Nobody asked.
    m.answer(0, true);
    try testing.expectEqual(5, m.chunksOf(0));
    // Both cursors are in the chunk that goes, and a promoted region is, and a decoded block
    // names one of its slots.
    const hint: CompiledHint = .{ .slot_offset = @intCast(donor.slot_limit - 4), .mode_bits = WasmJit.currentModeBits(&m.cpus[0]) };
    donor.next_slot_cursor = donor.slot_limit - slot_chunk_len;
    donor.omg_cursor = donor.slot_limit - slot_chunk_len;
    donor.promote(@intCast(donor.slot_limit - 3));
    try testing.expect(m.take(1, 1_000_000));
    try testing.expect(shared_cores[0].trim & want_chunk != 0);
    // A second core asks before the first one is served: it asks again later.
    try testing.expect(m.take(2, 1_000_001));
    m.answer(0, true);
    try m.check();
    try testing.expectEqual(4, m.chunksOf(0));
    var mem: memory.MachineMemory = undefined;
    @memset(std.mem.asBytes(&mem), 0);
    try testing.expectEqual(null, donor.directCompiledTarget(&m.cpus[0], &mem, 0, hint));
    try testing.expectEqual(0, donor.omg_count);
    try testing.expectEqual(4 * slot_chunk_len, donor.valid_count);
    try testing.expect(shared_cores[1].gift > gift_coming and shared_cores[2].gift == 0);
    // The giving core cannot take it back, and gives no second one for the same request.
    try testing.expect(m.take(0, 1_000_002));
    m.answer(0, true);
    try testing.expectEqual(4, m.chunksOf(0));
    try testing.expect(!m.take(1, 1_000_003));
    try testing.expectEqual(2, m.chunksOf(1));
    try testing.expectEqual(0, shared_cores[1].gift);
    try testing.expectEqual(1, donor.stats.chunks_given);
    try testing.expectEqual(1, m.jits[1].stats.chunks_taken);

    // 4 and 2: another one. 3 and 3, or 3 and 2: none, whoever asks.
    for (0..2 * slot_chunk_len) |i| {
        _ = m.take(1, @intCast(2_000_000 + i));
        m.answer(0, true);
    }
    try testing.expectEqual(3, m.chunksOf(0));
    try testing.expectEqual(3, m.chunksOf(1));
    for (0..slot_chunk_len) |i| {
        _ = m.take(3, @intCast(3_000_000 + i));
        for (0..2) |core| m.answer(core, true);
    }
    try testing.expectEqual(2, m.chunksOf(3));
    // A core that runs old code refuses, and is asked no sooner than others from then on.
    ShortOfMemory.wait(rest_ms);
    shared_cores[0].asker = 3;
    shared_cores[0].trim = want_chunk;
    m.answer(0, true);
    try testing.expectEqual(3, m.chunksOf(0));
    try testing.expectEqual(0, shared_cores[0].idleMs(WasmJit.nowMs()));
    // Two that were asked for the same core: one gives.
    for (0..2) |core| {
        shared_cores[core].asker = 2;
        shared_cores[core].trim = want_chunk;
        m.answer(core, true);
    }
    try testing.expectEqual(1, @intFromBool(m.chunksOf(0) == 2) + @as(u32, @intFromBool(m.chunksOf(1) == 2)));
    // One that is on its way at the end is not lost (`testing.allocator`).
    try testing.expect(shared_cores[2].gift > gift_coming);
    try m.check();
}

test "no chunk is lost or in two places, whatever cores do" {
    const testing = std.testing;
    for (0..12) |seed| {
        var random: std.Random.DefaultPrng = .init(seed);
        const r = random.random();
        var chunks: [8]u32 = undefined;
        const cores = r.intRangeAtMost(usize, 2, 8);
        var total: u32 = 0;
        for (chunks[0..cores]) |*n| {
            n.* = r.intRangeAtMost(u32, 1, 5);
            total += n.*;
        }
        var m: ShortOfMemory = undefined;
        try m.init(chunks[0..cores], seed % 2 == 0);
        defer m.deinit();
        // Every third machine has a pool of half its slots, so that it is full.
        if (seed % 3 == 0) for (m.jits[0..cores]) |jit| {
            jit.pool_total = total * slot_chunk_len / 2;
        };
        for (0..400) |step| {
            const core = r.uintLessThan(usize, cores);
            const jit = m.jits[core];
            switch (r.uintLessThan(u32, 8)) {
                0 => for (0..r.uintLessThan(u32, 200)) |_| {
                    const slot = r.uintLessThan(u16, @intCast(jit.slot_limit));
                    if (jit.slotAt(slot).valid) jit.freeSlot(&m.cpus[core], slot);
                },
                1 => for (0..20) |_| {
                    const slot = r.uintLessThan(u16, @intCast(jit.slot_limit));
                    if (jit.slotAt(slot).valid and !jit.slotAt(slot).omg_promoted) jit.promote(slot);
                },
                2 => ShortOfMemory.wait(r.uintLessThan(u64, 3 * rest_ms)),
                3, 4 => m.answer(core, r.boolean()),
                else => for (0..r.uintLessThan(u32, 600)) |_| {
                    _ = m.take(core, r.uintLessThan(u32, 40_000));
                },
            }
            // To look at all slots takes longest.
            if (step % 8 == 7) try m.check();
            var found: u32 = 0;
            for (shared_cores[0..cores], m.jits[0..cores]) |*of, jit_| {
                try testing.expect(of.gift != gift_coming);
                try testing.expectEqual(jit_.slot_limit / slot_chunk_len, of.chunks);
                found += jit_.slot_limit / slot_chunk_len + @intFromBool(of.gift != 0);
            }
            try testing.expectEqual(total, found);
        }
    }
}

test "whom a core asks for a chunk" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 3, 1, 1, 1 }, true);
    defer m.deinit();
    // The chunks of the others, which of them rest, whether it asks only those, and which one
    // it asks. Itself it has 3, half an even share.
    for ([_]struct { [3]u32, [3]bool, bool, usize }{
        .{ .{ 4, 4, 4 }, .{ false, false, false }, false, 0 },
        .{ .{ 5, 9, 6 }, .{ false, false, false }, false, 2 },
        .{ .{ 9, 5, 4 }, .{ false, false, true }, false, 3 },
        .{ .{ 4, 9, 6 }, .{ true, false, true }, false, 3 },
        .{ .{ 6, 9, 4 }, .{ true, false, true }, false, 1 },
        .{ .{ 3, 9, 3 }, .{ true, false, true }, false, 2 },
        .{ .{ 9, 9, 9 }, .{ false, false, false }, true, 0 },
        .{ .{ 9, 4, 9 }, .{ false, true, false }, true, 2 },
    }) |case| {
        for (shared_cores[1..4], case[0], case[1]) |*core, chunks, rests| {
            core.chunks = chunks;
            core.last_ms = WasmJit.nowMs() - rest_ms + @intFromBool(!rests);
            // Others asked for some of its slots.
            core.trim = 64;
        }
        m.jits[0].askForChunk(case[2]);
        for (shared_cores[1..4], 1..) |core, i| {
            try testing.expectEqual(if (i == case[3]) 64 | want_chunk else 64, core.trim);
        }
    }
    // Nobody while one is on its way.
    shared_cores[0].gift = gift_coming;
    shared_cores[2].trim = 0;
    m.jits[0].askForChunk(true);
    try testing.expectEqual(0, shared_cores[2].trim);
}

test "how many chunks a core keeps" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    // An even share of 8 cores is 3 chunks.
    try m.init(&.{ 1, 1, 1, 1, 1, 1, 1, 1 }, true);
    defer m.deinit();
    for ([_][3]u32{ .{ 0, 1, 1 }, .{ 1, 1, 2 }, .{ 2, 2, 3 }, .{ 9, 2, 10 } }) |case| {
        try testing.expectEqual(case[1], m.jits[0].chunksKept(true, case[0]));
        try testing.expectEqual(case[2], m.jits[0].chunksKept(false, case[0]));
    }
}

test "a core that has its even share takes no chunk of a busy one when the pool is full" {
    const testing = std.testing;
    // With the same modules on all cores the pool has room.
    for ([_]bool{ true, false }) |room| {
        var m: ShortOfMemory = undefined;
        try m.init(&.{ 6, 8, 5, 5 }, room);
        defer m.deinit();
        try testing.expect(m.take(0, 1_000_000));
        try testing.expectEqual(room, ShortOfMemory.asked(1));
        // One with less does.
        shared_cores[1].trim = 0;
        try testing.expect(m.take(2, 1_000_001));
        try testing.expect(ShortOfMemory.asked(1));
        // Promoted regions do not count.
        shared_cores[1].trim = 0;
        m.jits[0].promote(7);
        try testing.expect(m.take(0, 1_000_002));
        try testing.expect(ShortOfMemory.asked(1));
    }
}

test "a request for slots leaves one for a chunk, and a clock that is ahead means busy" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 6, 6, 6, 6 }, false);
    defer m.deinit();
    shared_cores[1].last_ms += 1;
    shared_cores[1].trim = want_chunk;
    m.jits[0].askOthers();
    try testing.expectEqual(want_chunk, shared_cores[1].trim);
    ShortOfMemory.wait(251);
    m.jits[0].askOthers();
    try testing.expectEqual(want_chunk | 64, shared_cores[1].trim);
}

test "a core that soon wants back what it gave rests later" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 12, 1 }, true);
    defer m.deinit();
    // The time counts from the end of the work.
    test_free_ns = std.time.ns_per_ms;
    defer test_free_ns = 0;
    // How long after it gave one it goes on, and how often the time has doubled then.
    for ([_][2]u32{ .{ 3999, 1 }, .{ 100, 2 }, .{ 100, 2 }, .{ 99, 3 }, .{ 0, 4 }, .{ 0, 5 }, .{ 0, 5 }, .{ 100, 5 }, .{ 4000, 0 } }, 0..) |case, i| {
        shared_cores[0].asker = 1;
        shared_cores[0].trim = want_chunk;
        ShortOfMemory.wait(rest_ms << @intCast(shared_cores[0].rest_doubled));
        m.answer(0, false);
        try testing.expectEqual(11 - i, m.chunksOf(0));
        // The other one does not keep it: it would have more than this one.
        testing.allocator.destroy(@as(*SlotChunk, @ptrFromInt(shared_cores[1].gift)));
        shared_cores[1].gift = 0;
        ShortOfMemory.wait(case[0]);
        _ = m.take(0, @intCast(1_000_000 + i));
        try testing.expectEqual(case[1], shared_cores[0].rest_doubled);
    }
}

test "a core that ends leaves nothing for the next one with its number" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 1, 5 }, true);
    defer m.deinit();
    shared_cores[1].trim = want_chunk;
    shared_cores[1].rest_doubled = 2;
    m.cores = 1;
    m.cpus[1].deinit();
    m.jits[1].destroy();
    try testing.expectEqual(0, shared_cores[1].chunks);
    try testing.expectEqual(0, shared_cores[1].trim);
    try testing.expectEqual(0, shared_cores[1].rest_doubled);
}

test "what a core takes for a chunk" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 5, 1 }, true);
    defer m.deinit();
    // Not the mark of one that is on its way.
    shared_cores[1].gift = gift_coming;
    m.answer(1, false);
    try testing.expectEqual(gift_coming, shared_cores[1].gift);
    try testing.expectEqual(1, m.chunksOf(1));
    // A new core has no number yet: what waits for core 0 is not its.
    shared_cores[1].gift = 0;
    const chunk = try testing.allocator.create(SlotChunk);
    @memset(std.mem.asBytes(chunk), 1);
    shared_cores[0].gift = @intFromPtr(chunk);
    m.limited.fail_index += 1;
    try testing.expectError(error.OutOfMemory, WasmJit.create(m.limited.allocator(), 0, false, 1));
    // Its memory can have anything in it.
    m.answer(0, false);
    try testing.expectEqual(6, m.chunksOf(0));
    try m.check();
}

test "a core with all slots takes no chunk that comes too late" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 24, 8 }, true);
    defer m.deinit();
    ShortOfMemory.wait(rest_ms);
    shared_cores[1].trim = want_chunk;
    m.answer(1, false);
    try testing.expect(shared_cores[0].gift > gift_coming);
    m.answer(0, false);
    try testing.expectEqual(24, m.chunksOf(0));
    try m.check();
}

test "a busy core that gives a chunk then does what others asked of it meanwhile" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 6, 1 }, true);
    defer m.deinit();
    var per_cpu: [2]smp.PerCpu = @splat(.{});
    var shared: smp.Shared = undefined;
    shared.per_cpu = &per_cpu;
    shared.code_inv_ring = @splat(.init(std.math.maxInt(u64)));
    m.cpus[0].smp = &shared;
    defer m.cpus[0].smp = null;
    test_running = &per_cpu[0].running;
    defer test_running = null;
    for ([_]bool{ true, false }, 1..) |running, i| {
        per_cpu[0].running = .init(@intFromBool(running));
        per_cpu[0].tlb_request = .init(i);
        shared.decoded_epoch = .init(1 + i);
        shared_cores[0].asker = 1;
        shared_cores[0].trim = want_chunk;
        m.answer(0, running);
        try testing.expectEqual(6 - i, m.chunksOf(0));
        // One without work does it when it goes on. Until then nobody waits for it.
        try testing.expectEqual(@intFromBool(running), per_cpu[0].running.raw);
        try testing.expectEqual(1, per_cpu[0].tlb_done.raw);
        try testing.expectEqual(2, m.cpus[0].decoded_epoch);
        m.answer(1, false);
    }
    // The same when they want slots only.
    per_cpu[0].running = .init(1);
    shared_cores[0].trim = 64;
    const had = m.jits[0].valid_count;
    m.answer(0, true);
    try testing.expectEqual(had - 64, m.jits[0].valid_count);
    try testing.expectEqual(1, per_cpu[0].running.raw);
}

test "a core rests when it has compiled nothing for a while, not in every pause" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 4, 3, 1, 1 }, true);
    defer m.deinit();
    shared_cores[0].asker = 1;
    ShortOfMemory.wait(rest_ms - 1);
    shared_cores[0].trim = want_chunk;
    m.answer(0, false);
    try testing.expectEqual(4, m.chunksOf(0));
    // To refuse is not to compile.
    ShortOfMemory.wait(1);
    shared_cores[0].trim = want_chunk;
    m.answer(0, false);
    try testing.expectEqual(3, m.chunksOf(0));
}

test "regions that go with a chunk count for the slots that others ask for" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 5, 1 }, true);
    defer m.deinit();
    const donor = m.jits[0];
    shared_cores[0].asker = 1;
    for ([_]u32{ slot_chunk_len, 10 }) |regions| {
        for (regions..slot_chunk_len) |i| donor.freeSlot(&m.cpus[0], @intCast(donor.slot_limit - 1 - i));
        const had = donor.valid_count;
        shared_cores[0].trim = 64 | want_chunk;
        m.answer(0, true);
        try testing.expectEqual(had - @max(64, regions), donor.valid_count);
        m.answer(1, false);
    }
    try testing.expectEqual(3, m.chunksOf(0));
}

test "the search for a promoted region goes round in the slots that have memory" {
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 2, 1 }, false);
    defer m.deinit();
    const jit = m.jits[0];
    jit.promote(3);
    jit.slot_ref[3] = 0;
    jit.omg_cursor = jit.slot_limit - 1;
    try std.testing.expect(jit.evictPromoted(&m.cpus[0]));
    try m.check();
}

test "cores collect often enough that few dead modules wait" {
    const testing = std.testing;
    // A core that dropped nothing has nothing to find, whatever died elsewhere.
    try testing.expect(!collectionDue(0, 1 << 20, true));
    try testing.expect(!collectionDue(gc_frees_min - 1, gc_dead, true));
    try testing.expect(collectionDue(gc_frees_min, gc_dead, false));
    try testing.expect(!collectionDue(gc_frees - 1, gc_dead - 1, false));
    try testing.expect(collectionDue(gc_frees, 0, false));
    try testing.expect(collectionDue(gc_frees_idle, 0, true));

    const cores = 8;
    resetSharedModules();
    defer resetSharedModules();
    // The counter goes round.
    @atomicStore(u32, &shared_dead, std.math.maxInt(u32) - 100, .monotonic);
    var jits: [cores]*WasmJit = undefined;
    var cpus: [cores]aarch64_cpu.Cpu = undefined;
    var made: usize = 0;
    defer for (jits[0..made], cpus[0..made]) |jit, *cpu| {
        cpu.deinit();
        jit.destroy();
    };
    for (&jits, &cpus, 0..) |*jit, *cpu, i| {
        jit.* = try WasmJit.create(testing.allocator, 0, false, 1);
        cpu.* = aarch64_cpu.Cpu.init(0, 0);
        cpu.cpu_index = @intCast(i);
        made += 1;
        const j = jit.*;
        j.cpu_index = @intCast(i);
        j.is_v8 = true;
        j.dead_at_gc = shared_dead;
        j.slot_count = 2 * slot_chunk_len;
        j.free_top = j.slot_count;
        for (0..j.slot_count) |k| j.free_slots[k] = @intCast(j.slot_count - 1 - k);
        j.pool_total = 2 * slot_chunk_len;
        j.slot_share = j.pool_total / cores;
        j.slot_min = j.slot_share / 8;
    }
    // Nothing is shared, so that each core alone keeps what it dropped until it collects.
    var most: u32 = 0;
    for (0..8 * gc_frees) |i| {
        for (jits, &cpus, 1..) |jit, *cpu, core| {
            jit.collectIfDue(false);
            _ = takeTestSlot(jit, cpu, @intCast(core * 100_000 + i));
        }
        var waiting: u32 = 0;
        for (jits) |jit| waiting += jit.frees_since_gc;
        most = @max(most, waiting);
    }
    try testing.expect(most >= gc_dead and most <= gc_dead + cores * gc_frees_min);
    for (jits) |jit| try testing.expect(jit.stats.collections > 8 and jit.stats.collections < 40);

    // One at a time: a core that finds another collecting tries again later.
    const jit = jits[0];
    jit.frees_since_gc = gc_frees;
    const collections = jit.stats.collections;
    @atomicStore(u32, &shared_collecting, 1, .monotonic);
    jit.collectIfDue(false);
    try testing.expectEqual(collections, jit.stats.collections);
    try testing.expectEqual(gc_frees, jit.frees_since_gc);
    @atomicStore(u32, &shared_collecting, 0, .monotonic);
    // An idle core that has just been woken does not begin one.
    jit.whileIdle(&cpus[0], false);
    try testing.expectEqual(collections, jit.stats.collections);
    jit.whileIdle(&cpus[0], true);
    try testing.expectEqual(collections + 1, jit.stats.collections);
    try testing.expectEqual(@as(u32, 0), jit.frees_since_gc);
}

test "on WebKit every core collects after enough promotions, whoever had them" {
    const testing = std.testing;
    var m: ShortOfMemory = undefined;
    try m.init(&.{ 1, 1 }, false);
    defer m.deinit();
    const busy = m.jits[0];
    const resting = m.jits[1];
    // The counter goes round.
    @atomicStore(u32, &shared_promotions, std.math.maxInt(u32) - 100, .monotonic);
    for ([_]*WasmJit{ busy, resting }) |jit| jit.promotions_at_gc = shared_promotions;
    for (0..3) |round| {
        for (0..gc_promotions) |i| {
            resting.whileIdle(&m.cpus[1], true);
            try testing.expectEqual(round, resting.stats.collections);
            busy.promote(@intCast(i));
            busy.demote(@intCast(i));
        }
        busy.collectIfDue(false);
        resting.whileIdle(&m.cpus[1], false);
        try testing.expectEqual(round, resting.stats.collections);
        resting.whileIdle(&m.cpus[1], true);
        for ([_]*WasmJit{ busy, resting }) |jit| try testing.expectEqual(round + 1, jit.stats.collections);
    }
    // V8 frees the code of its first compiler at once.
    try testing.expect(!busy.is_v8);
    busy.is_webkit = false;
    _ = @atomicRmw(u32, &shared_promotions, .Add, gc_promotions, .monotonic);
    busy.collectIfDue(false);
    try testing.expectEqual(3, busy.stats.collections);
}

test "flags that a region parked come out as the instruction sets them" {
    const jit = try WasmJit.create(std.testing.allocator, 0, false, 1);
    defer jit.destroy();
    var cpu = aarch64_cpu.Cpu.init(0, 0);
    defer cpu.deinit();
    // Flags that are there already stay.
    cpu.nzcv = 0x6000_0000;
    unparkFlags(jit, &cpu);
    try std.testing.expectEqual(@as(u32, 0x6000_0000), cpu.nzcv);

    const values = [_]u64{
        0,                     1,                     2,                     0xfff,                 0xff_ffff,
        0x7fff_fffe,           0x7fff_ffff,           0x8000_0000,           0x8000_0001,           0xffff_ffff,
        0x1_0000_0000,         0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0x8000_0000_0000_0001, 0xffff_ffff_ffff_ffff,
        0x1234_5678_9abc_def0,
    };
    inline for (.{ u32, u64 }) |T| {
        const wide = T == u64;
        const S = if (wide) i64 else i32;
        for (values) |lhs| for (values) |rhs| for ([_]bool{ false, true }) |has_imm| {
            if (has_imm and rhs >= 1 << parked.imm_bits) continue;
            const a: T = @truncate(lhs);
            const b: T = @truncate(rhs);
            const sa: i128 = @as(S, @bitCast(a));
            const sb: i128 = @as(S, @bitCast(b));
            for ([_]u32{ if (wide) parked.sub64 else parked.sub32, if (wide) parked.add64 else parked.add32, if (wide) parked.logic64 else parked.logic32 }, 0..) |kind, op| {
                const r: T = switch (op) {
                    0 => a -% b,
                    1 => a +% b,
                    else => a,
                };
                const exact: i128 = if (op == 0) sa - sb else sa + sb;
                const c = switch (op) {
                    0 => a >= b,
                    1 => @as(u128, a) + b > std.math.maxInt(T),
                    else => false,
                };
                const v = op != 2 and (exact < std.math.minInt(S) or exact > std.math.maxInt(S));
                const want = (@as(u32, @intFromBool(@as(S, @bitCast(r)) < 0)) << 31) | (@as(u32, @intFromBool(r == 0)) << 30) |
                    (@as(u32, @intFromBool(c)) << 29) | (@as(u32, @intFromBool(v)) << 28);
                // An immediate leaves room for the result alone.
                jit.fl_a = if (has_imm) r else lhs;
                jit.fl_b = if (has_imm) 0xdead_beef_dead_beef else rhs;
                cpu.nzcv = kind | (if (has_imm) parked.has_imm | (@as(u32, @intCast(rhs)) << parked.imm_shift) else 0);
                unparkFlags(jit, &cpu);
                try std.testing.expectEqual(want, cpu.nzcv);
            }
        };
    }
}

test "a core follows the choices of one that holds the region, and makes the rest itself" {
    const testing = std.testing;
    resetSharedModules();
    defer resetSharedModules();
    const a = try WasmJit.create(testing.allocator, 0, false, 2);
    defer a.destroy();
    const b = try WasmJit.create(testing.allocator, 0, false, 2);
    defer b.destroy();
    for ([_]*WasmJit{ a, b }) |j| {
        j.is_v8 = true;
        j.slot_count = 8;
    }
    const tag = WasmJit.recipeTag(0x40_1000, 0x8000_1000, 0, &.{0x40_2000});
    try testing.expect(tag != WasmJit.recipeTag(0x40_1000, 0x8000_1000, 0, &.{0x40_2004}));
    try testing.expect(tag != WasmJit.recipeTag(0x40_1000, 0x8000_2000, 0, &.{0x40_2000}));
    try testing.expect(tag != WasmJit.recipeTag(0x40_1000, 0x8000_1000, 4, &.{0x40_2000}));

    var choices: [45]bool = undefined;
    for (&choices, 0..) |*yes, i| yes.* = i % 3 == 0 or i % 7 == 4;
    a.takeRecipe(tag);
    for (choices) |yes| {
        try testing.expectEqual(@as(?bool, null), a.followed());
        try testing.expectEqual(yes, a.choose(yes));
    }
    std.mem.writeInt(u32, a.emit_buf[0..4], 1, .little);
    a.retainModule(0, 4);
    a.giveRecipe(0);

    b.takeRecipe(tag);
    for (choices) |yes| try testing.expectEqual(@as(?bool, yes), b.followed());
    try testing.expectEqual(@as(?bool, null), b.followed());
    // Another region: nothing to follow.
    b.takeRecipe(tag ^ 2);
    try testing.expectEqual(@as(?bool, null), b.followed());
    // No core holds it any more.
    a.releaseModule(0);
    b.takeRecipe(tag);
    try testing.expectEqual(@as(?bool, null), b.followed());
}

test "a promotion ends with its region, and room for one more comes from the coldest" {
    const testing = std.testing;
    const jit = try WasmJit.create(testing.allocator, 0, false, 1);
    defer jit.destroy();
    jit.omg_total = 2;
    for (0..3) |i| jit.slotAt(i).valid = true;
    const before = shared_omg;
    defer shared_omg = before;
    shared_omg = 0;
    jit.promote(0);
    try testing.expect(jit.canPromote());
    jit.promote(1);
    try testing.expect(!jit.canPromote());
    jit.demote(2); // was never promoted
    try testing.expectEqual(2, jit.omg_count);
    jit.demote(1);
    try testing.expect(jit.canPromote());
    try testing.expectEqual(1, shared_omg);
    try testing.expect(!jit.slotAt(1).omg_promoted and jit.slotAt(0).omg_promoted);
}

test "loopless regions reach OMG when hot now" {
    const dag = 2;
    for ([_]u32{ 0, 1, 3 }) |loop| {
        try std.testing.expect(webkitOmgThreshold(dag) < webkitOmgThreshold(loop));
        try std.testing.expect(webkitOmgHotEnough(loop, std.math.maxInt(u64)));
    }
    try std.testing.expect(webkitOmgHotEnough(dag, webkit_omg_dag_window_ns));
    try std.testing.expect(!webkitOmgHotEnough(dag, webkit_omg_dag_window_ns + 1));
}

test "places belong to one hot loop when they were seen at the same times" {
    const Place = WasmJit.HotPlace;
    const steady = Place{ .pc = 0x1000, .when = 0xffff };
    const early = Place{ .pc = 0x1000, .when = 0x00ff };
    try std.testing.expect((Place{ .pc = 0x2000, .when = 0xffff }).runsWith(&steady));
    try std.testing.expect((Place{ .pc = 0x2000, .when = 0x8001 }).runsWith(&steady));
    try std.testing.expect(steady.runsWith(&early));
    try std.testing.expect(!(Place{ .pc = 0x2000, .when = 0xfe01 }).runsWith(&early));
}

test "a hot region takes a place that no other needs, if there is one" {
    const testing = std.testing;
    const jit = try WasmJit.create(testing.allocator, 0, false, 1);
    defer jit.destroy();
    jit.slot_limit = jit.hot_regions.len;
    for (&jit.hot_regions, 0..) |*region, i| {
        const slot = jit.slotAt(@intCast(i));
        slot.valid = true;
        slot.hot_region = @intCast(i + 1);
        region.slot_off = @intCast(i);
    }
    try testing.expectEqual(0, jit.freeHotRegion());
    try testing.expectEqual(1, jit.freeHotRegion());
    jit.slotAt(7).valid = false;
    try testing.expectEqual(7, jit.freeHotRegion());
    try testing.expectEqual(7, jit.freeHotRegion());
    jit.slotAt(7).valid = true;
    jit.slotAt(9).hot_region = 0;
    try testing.expectEqual(9, jit.freeHotRegion());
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
    for ([_]bool{ false, true }) |el1| {
        // As marked in the first generation that is handed out after the wrap.
        for (0..2) |i| jit.slotAt(i).marked_xfer_gen = 128;
        if (el1) {
            jit.xfer_gen_el1 = 0 -% @as(u32, 256);
            jit.bumpXferGenEl1();
        } else {
            jit.xfer_gen_el0_last = 0 -% @as(u32, 256);
            jit.newXferGenEl0();
        }
        for (0..2) |i| try testing.expectEqual(128, jit.slotAt(i).marked_xfer_gen);
        if (el1) jit.bumpXferGenEl1() else jit.newXferGenEl0();
        try testing.expectEqual(128, if (el1) jit.xfer_gen_el1 else jit.xfer_gen_el0);
        for (0..2) |i| try testing.expectEqual(0, jit.slotAt(i).marked_xfer_gen);
    }
}
