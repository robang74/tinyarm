const std = @import("std");
const cpu_profile_options = @import("cpu_profile_options");
const aarch64_cpu = @import("aarch64_cpu.zig");

pub const Counters = struct {
    start_ns: i96 = 0,
    end_ns: i96 = 0,

    alloc_calls: u64 = 0,
    alloc_bytes: u64 = 0,
    free_calls: u64 = 0,
    free_bytes: u64 = 0,
    resize_calls: u64 = 0,
    remap_calls: u64 = 0,
    live_bytes: u64 = 0,
    peak_live_bytes: u64 = 0,

    low_ram_reads: u64 = 0,
    low_ram_writes: u64 = 0,
    low_ram_execs: u64 = 0,
    ram_reads: u64 = 0,
    ram_writes: u64 = 0,
    ram_execs: u64 = 0,
    mmio_reads: u64 = 0,
    mmio_writes: u64 = 0,
    mmu_translations: u64 = 0,
    mmu_page_walk_steps: u64 = 0,
    mmu_ad_updates: u64 = 0,
    tlb_read_hits: u64 = 0,
    tlb_read_misses: u64 = 0,
    tlb_write_hits: u64 = 0,
    tlb_write_misses: u64 = 0,
    tlb_exec_hits: u64 = 0,
    tlb_exec_misses: u64 = 0,

    runtime_hooks: u64 = 0,
    virtio_notifies: u64 = 0,
    virtio_block_reqs: u64 = 0,
    virtio_console_tx_reqs: u64 = 0,
    virtio_console_rx_reqs: u64 = 0,
    virtio_9p_reqs: u64 = 0,
    virtio_9p_read_reqs: u64 = 0,
    virtio_9p_read_request_bytes: u64 = 0,
    virtio_9p_read_reply_bytes: u64 = 0,
    virtio_9p_read_max_request: u64 = 0,
    virtio_9p_read_max_reply: u64 = 0,
    virtio_9p_write_reqs: u64 = 0,
    virtio_9p_write_request_bytes: u64 = 0,
    virtio_9p_write_reply_bytes: u64 = 0,
    virtio_9p_write_max_request: u64 = 0,
    virtio_9p_write_max_reply: u64 = 0,
    virtio_net_tx_reqs: u64 = 0,
    virtio_net_rx_reqs: u64 = 0,
    virtio_block_bytes: u64 = 0,
    virtio_console_bytes: u64 = 0,
    virtio_net_tx_bytes: u64 = 0,
    virtio_net_rx_bytes: u64 = 0,
    htif_console_bytes: u64 = 0,
    guest_output_bytes: u64 = 0,

    pub fn start(self: *Counters, io: std.Io) void {
        self.start_ns = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    }

    pub fn stop(self: *Counters, io: std.Io) void {
        self.end_ns = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    }

    pub fn wallMilliseconds(self: Counters) i64 {
        const end = if (self.end_ns != 0) self.end_ns else self.start_ns;
        return @intCast(@divTrunc(end - self.start_ns, std.time.ns_per_ms));
    }

    fn addLive(self: *Counters, bytes: usize) void {
        const amount: u64 = @intCast(bytes);
        self.live_bytes +|= amount;
        if (self.live_bytes > self.peak_live_bytes) self.peak_live_bytes = self.live_bytes;
    }

    fn removeLive(self: *Counters, bytes: usize) void {
        const amount: u64 = @intCast(bytes);
        self.live_bytes = if (amount > self.live_bytes) 0 else self.live_bytes - amount;
    }
};

/// Allocation call sites: the return addresses above the allocator, by a
/// frame-pointer walk (whole stacks need -Dframe-pointers), counted per
/// distinct stack. printReport lists the busiest with the image's load
/// address, for `atos -o tinyarm -l <load> <addresses>`.
pub const AllocSites = struct {
    pub const frames = 8;
    pub const capacity = 1024;

    pub const Site = struct {
        addrs: [frames]usize = @splat(0),
        calls: u64 = 0,
        bytes: u64 = 0,
    };

    sites: [capacity]Site = @splat(.{}),
    /// Allocations whose stack found no free slot.
    dropped: u64 = 0,
    lock: std.atomic.Mutex = .unlocked,

    pub fn record(self: *AllocSites, fp_start: usize, len: usize) void {
        var addrs: [frames]usize = @splat(0);
        var fp = fp_start;
        for (&addrs) |*addr| {
            if (fp == 0 or fp % 16 != 0) break;
            const record_ptr: *const [2]usize = @ptrFromInt(fp);
            addr.* = record_ptr[1];
            const next = record_ptr[0];
            if (next <= fp or next - fp > 1 << 24) break;
            fp = next;
        }
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.sliceAsBytes(&addrs));
        var slot: usize = @intCast(hash.final() % capacity);
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();
        for (0..capacity) |_| {
            const site = &self.sites[slot];
            if (site.calls == 0) site.addrs = addrs;
            if (std.mem.eql(usize, &site.addrs, &addrs)) {
                site.calls += 1;
                site.bytes +|= len;
                return;
            }
            slot = (slot + 1) % capacity;
        }
        self.dropped += 1;
    }

    pub fn print(self: *AllocSites, writer: *std.Io.Writer, top: usize) !void {
        var order: [capacity]u16 = undefined;
        var n: usize = 0;
        for (self.sites, 0..) |site, i| if (site.calls > 0) {
            order[n] = @intCast(i);
            n += 1;
        };
        if (n == 0) return;
        const Ctx = struct {
            sites: *const [capacity]Site,
            fn lessThan(ctx: @This(), a: u16, b: u16) bool {
                return ctx.sites[a].calls > ctx.sites[b].calls;
            }
        };
        std.mem.sort(u16, order[0..n], Ctx{ .sites = &self.sites }, Ctx.lessThan);
        try writer.print("alloc sites: {d} stacks, {d} dropped; load address 0x{x}\n", .{ n, self.dropped, loadAddress() });
        for (order[0..@min(n, top)]) |i| {
            const site = self.sites[i];
            try writer.print("  {d:>10} calls {d:>12} bytes", .{ site.calls, site.bytes });
            for (site.addrs) |addr| if (addr != 0) try writer.print(" 0x{x}", .{addr});
            try writer.writeByte('\n');
        }
    }

    extern fn _dyld_get_image_header(index: u32) ?*const anyopaque;

    fn loadAddress() usize {
        if (@import("builtin").target.os.tag != .macos) return 0;
        return @intFromPtr(_dyld_get_image_header(0));
    }
};

pub var alloc_sites: AllocSites = .{};

pub const CountingAllocator = struct {
    child: std.mem.Allocator,
    counters: *Counters,

    pub fn init(child: std.mem.Allocator, counters: *Counters) CountingAllocator {
        return .{ .child = child, .counters = counters };
    }

    pub fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const result = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        alloc_sites.record(@frameAddress(), len);
        self.counters.alloc_calls +|= 1;
        self.counters.alloc_bytes +|= @intCast(len);
        self.counters.addLive(len);
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.counters.resize_calls +|= 1;
        if (new_len > memory.len) {
            self.counters.addLive(new_len - memory.len);
        } else {
            self.counters.removeLive(memory.len - new_len);
        }
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const result = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (result != memory.ptr) alloc_sites.record(@frameAddress(), new_len);
        self.counters.remap_calls +|= 1;
        if (new_len > memory.len) {
            self.counters.addLive(new_len - memory.len);
        } else {
            self.counters.removeLive(memory.len - new_len);
        }
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.counters.free_calls +|= 1;
        self.counters.free_bytes +|= @intCast(memory.len);
        self.counters.removeLive(memory.len);
    }
};

pub const InsnProfile = struct {
    compressed: [4][8]u64 = @splat(@splat(0)),
    opcode: [128]u64 = @splat(0),
    opcode_funct3: [128][8]u64 = @splat(@splat(0)),
    load_aligned: [4]u64 = @splat(0),
    load_unaligned: [4]u64 = @splat(0),
    store_aligned: [4]u64 = @splat(0),
    store_unaligned: [4]u64 = @splat(0),
    pc: [pc_profile_slots]PcEntry = @splat(.{}),
    decoded_kind: [decoded_profile_kind_slots]u64 = @splat(0),
    decoded_kind_el0: [decoded_profile_kind_slots]u64 = @splat(0),
    decoded_kind_el1: [decoded_profile_kind_slots]u64 = @splat(0),
    decoded_transition: [decoded_profile_kind_slots][decoded_profile_kind_slots]u64 = @splat(@splat(0)),
    decoded_block_len: [decoded_block_len_slots]u64 = @splat(0),
    decoded_block_hits: u64 = 0,
    decoded_block_misses: u64 = 0,
    decoded_block_collisions: u64 = 0,
    decoded_block_evictions: u64 = 0,
    decoded_steps: u64 = 0,
    decoded_el0_steps: u64 = 0,
    decoded_el1_steps: u64 = 0,
    /// EL0 instructions run in general-class blocks, by the first kind in the
    /// block that kept it out of the user-scalar class.
    el0_general_steps: u64 = 0,
    el0_general_reason: [decoded_profile_kind_slots]u64 = @splat(0),
    /// EL0 instructions without a decoded kind (generic), by encoding group
    /// (bits 31:21), with the last encoding seen in each group.
    el0_generic: [generic_group_slots]u64 = @splat(0),
    /// Adjacent kinds inside executed EL0 user-scalar blocks (superinstruction
    /// candidates), weighted by block executions.
    el0_pairs: [decoded_profile_kind_slots][decoded_profile_kind_slots]u64 = @splat(@splat(0)),
    el0_pair_total: u64 = 0,
    el1_pairs: [decoded_profile_kind_slots][decoded_profile_kind_slots]u64 = @splat(@splat(0)),
    el1_pair_total: u64 = 0,
    el0_generic_sample: [generic_group_slots]u32 = @splat(0),
    /// Ordinary execution counts for the decoded FP/SIMD catch-all. Separate
    /// from generic's 31:21 encoding groups: FP precision and FMA need
    /// different operand-field layouts (see fpSimdGroup).
    el0_fp_simd: [fp_simd_group_slots]u64 = @splat(0),
    el0_fp_simd_sample: [fp_simd_group_slots]u32 = @splat(0),
    decoded_trace: [decoded_trace_slots]TraceEntry = @splat(.{}),
    decoded_trace_el0: [decoded_trace_slots]TraceEntry = @splat(.{}),
    decoded_trace_el0_unfused: [decoded_trace_slots]TraceEntry = @splat(.{}),

    pub fn recordCompressed(self: *InsnProfile, pc: u64, insn: u16) void {
        const quadrant: usize = insn & 3;
        const funct3: usize = (insn >> 13) & 7;
        self.compressed[quadrant][funct3] +|= 1;
        self.recordPc(pc, insn, true);
    }

    pub fn record32(self: *InsnProfile, pc: u64, insn: u32) void {
        const opcode: usize = @intCast(insn & 0x7f);
        const funct3: usize = @intCast((insn >> 12) & 7);
        self.opcode[opcode] +|= 1;
        self.opcode_funct3[opcode][funct3] +|= 1;
        self.recordPc(pc, insn, false);
    }

    pub fn recordDecoded(self: *InsnProfile, pc: u64, insn: u32, kind: u8, current_el: u2) void {
        if (comptime decoded_profile_kind_slots == 0) return;
        self.decoded_kind[kind] +|= 1;
        self.decoded_steps +|= 1;
        if (current_el == 0) {
            self.decoded_kind_el0[kind] +|= 1;
            self.decoded_el0_steps +|= 1;
        } else {
            self.decoded_kind_el1[kind] +|= 1;
            self.decoded_el1_steps +|= 1;
        }
        self.recordPc(pc, insn, false);
    }

    pub fn recordGenericEl0(self: *InsnProfile, insn: u32) void {
        if (comptime generic_group_slots == 0) return;
        const group: usize = @intCast(insn >> 21);
        self.el0_generic[group] +|= 1;
        self.el0_generic_sample[group] = insn;
    }

    pub fn recordFpSimdEl0(self: *InsnProfile, insn: u32) void {
        if (comptime fp_simd_group_slots == 0) return;
        const group = fpSimdGroup(insn);
        self.el0_fp_simd[group] +|= 1;
        self.el0_fp_simd_sample[group] = insn;
    }

    pub fn recordPairEl0(self: *InsnProfile, a: u8, b: u8) void {
        if (comptime decoded_profile_kind_slots == 0) return;
        self.el0_pairs[a][b] +|= 1;
        self.el0_pair_total +|= 1;
    }

    pub fn recordPairEl1(self: *InsnProfile, a: u8, b: u8) void {
        if (comptime decoded_profile_kind_slots == 0) return;
        self.el1_pairs[a][b] +|= 1;
        self.el1_pair_total +|= 1;
    }

    pub fn recordGeneralBlockEl0(self: *InsnProfile, len: u8, reason: u8) void {
        if (comptime decoded_profile_kind_slots == 0) return;
        self.el0_general_steps +|= len;
        self.el0_general_reason[reason] +|= len;
    }

    pub fn recordDecodedTransition(self: *InsnProfile, previous: u8, next: u8) void {
        if (comptime decoded_profile_kind_slots == 0) return;
        self.decoded_transition[previous][next] +|= 1;
    }

    pub fn recordDecodedBlock(self: *InsnProfile, len: u8, hit: bool, collision: bool, eviction: bool) void {
        if (comptime decoded_block_len_slots == 0) return;
        if (hit) {
            self.decoded_block_hits +|= 1;
        } else {
            self.decoded_block_misses +|= 1;
            if (collision) self.decoded_block_collisions +|= 1;
            if (eviction) self.decoded_block_evictions +|= 1;
        }
        self.decoded_block_len[@min(len, decoded_block_len_slots - 1)] +|= 1;
    }

    pub fn recordDecodedTrace(
        self: *InsnProfile,
        pc: u64,
        len: u8,
        kinds: [decoded_trace_profile_insns]u8,
        insns: [decoded_trace_profile_insns]u32,
        current_el: u2,
        fused: bool,
    ) void {
        if (comptime decoded_trace_slots == 0) return;
        recordDecodedTraceInto(&self.decoded_trace, pc, len, kinds, insns);
        if (current_el == 0) {
            recordDecodedTraceInto(&self.decoded_trace_el0, pc, len, kinds, insns);
            if (!fused) recordDecodedTraceInto(&self.decoded_trace_el0_unfused, pc, len, kinds, insns);
        }
    }

    fn recordDecodedTraceInto(trace: *[decoded_trace_slots]TraceEntry, pc: u64, len: u8, kinds: [decoded_trace_profile_insns]u8, insns: [decoded_trace_profile_insns]u32) void {
        const key = decodedTraceKey(pc, len, kinds, insns);
        const mask = decoded_trace_slots - 1;
        const index: usize = @intCast(key & mask);
        var replace_index = index;
        var replace_count: u64 = std.math.maxInt(u64);
        for (0..decoded_trace_probe_count) |probe| {
            const candidate_index = (index + probe) & mask;
            const entry = &trace[candidate_index];
            if (entry.count == 0 or
                (entry.pc == pc and entry.len == len and std.mem.eql(u8, entry.kinds[0..], kinds[0..]) and std.mem.eql(u32, entry.insns[0..], insns[0..])))
            {
                entry.* = .{
                    .pc = pc,
                    .len = len,
                    .kinds = kinds,
                    .insns = insns,
                    .count = entry.count +| 1,
                };
                return;
            }
            if (entry.count < replace_count) {
                replace_count = entry.count;
                replace_index = candidate_index;
            }
        }
        trace[replace_index] = .{
            .pc = pc,
            .len = len,
            .kinds = kinds,
            .insns = insns,
            .count = 1,
        };
    }

    pub inline fn recordLoad(self: *InsnProfile, comptime T: type, addr: u64) void {
        self.recordMem(T, addr, true);
    }

    pub inline fn recordStore(self: *InsnProfile, comptime T: type, addr: u64) void {
        self.recordMem(T, addr, false);
    }

    inline fn recordMem(self: *InsnProfile, comptime T: type, addr: u64, comptime load: bool) void {
        const size = @sizeOf(T);
        const index = memWidthIndex(size);
        const aligned = size == 1 or (addr & (size - 1)) == 0;
        if (load) {
            if (aligned) {
                self.load_aligned[index] +|= 1;
            } else {
                self.load_unaligned[index] +|= 1;
            }
        } else {
            if (aligned) {
                self.store_aligned[index] +|= 1;
            } else {
                self.store_unaligned[index] +|= 1;
            }
        }
    }

    inline fn recordPc(self: *InsnProfile, pc: u64, insn: u32, compressed: bool) void {
        if (comptime pc_profile_slots == 0) return;

        const mask = pc_profile_slots - 1;
        const index: usize = @intCast((pc >> 1) & mask);
        var replace_index = index;
        var replace_count: u64 = std.math.maxInt(u64);
        for (0..pc_profile_probe_count) |probe| {
            const candidate_index = (index + probe) & mask;
            const entry = &self.pc[candidate_index];
            if (entry.count == 0 or entry.pc == pc) {
                entry.* = .{
                    .pc = pc,
                    .insn = insn,
                    .count = entry.count +| 1,
                    .compressed = compressed,
                };
                return;
            }
            if (entry.count < replace_count) {
                replace_count = entry.count;
                replace_index = candidate_index;
            }
        }
        self.pc[replace_index] = .{
            .pc = pc,
            .insn = insn,
            .count = 1,
            .compressed = compressed,
        };
    }
};

pub fn printReport(writer: *std.Io.Writer, counters: Counters, status: []const u8, retired_insns: u64) !void {
    try writer.print(
        \\tinyarm profile: status={s} wall_ms={d} retired_insns={d} hooks={d}
        \\tinyarm profile: memory low_r={d} low_w={d} low_x={d} ram_r={d} ram_w={d} ram_x={d} mmio_r={d} mmio_w={d}
        \\tinyarm profile: mmu translations={d} page_walk_steps={d} ad_updates={d}
        \\tinyarm profile: tlb read_hits={d} read_misses={d} write_hits={d} write_misses={d} exec_hits={d} exec_misses={d}
        \\
    , .{
        status,
        counters.wallMilliseconds(),
        retired_insns,
        counters.runtime_hooks,
        counters.low_ram_reads,
        counters.low_ram_writes,
        counters.low_ram_execs,
        counters.ram_reads,
        counters.ram_writes,
        counters.ram_execs,
        counters.mmio_reads,
        counters.mmio_writes,
        counters.mmu_translations,
        counters.mmu_page_walk_steps,
        counters.mmu_ad_updates,
        counters.tlb_read_hits,
        counters.tlb_read_misses,
        counters.tlb_write_hits,
        counters.tlb_write_misses,
        counters.tlb_exec_hits,
        counters.tlb_exec_misses,
    });
    try writer.print(
        \\tinyarm profile: virtio notifies={d} block_reqs={d} block_bytes={d} console_tx_reqs={d} console_rx_reqs={d} console_bytes={d} htif_console_bytes={d} guest_output_bytes={d} ninep_reqs={d} net_tx_reqs={d} net_tx_bytes={d} net_rx_reqs={d} net_rx_bytes={d}
        \\tinyarm profile: ninep read_reqs={d} read_request_bytes={d} read_reply_bytes={d} read_max_request={d} read_max_reply={d} write_reqs={d} write_request_bytes={d} write_reply_bytes={d} write_max_request={d} write_max_reply={d}
        \\tinyarm profile: alloc calls={d} bytes={d} frees={d} free_bytes={d} resizes={d} remaps={d} live_bytes={d} peak_live_bytes={d}
        \\
    , .{
        counters.virtio_notifies,
        counters.virtio_block_reqs,
        counters.virtio_block_bytes,
        counters.virtio_console_tx_reqs,
        counters.virtio_console_rx_reqs,
        counters.virtio_console_bytes,
        counters.htif_console_bytes,
        counters.guest_output_bytes,
        counters.virtio_9p_reqs,
        counters.virtio_net_tx_reqs,
        counters.virtio_net_tx_bytes,
        counters.virtio_net_rx_reqs,
        counters.virtio_net_rx_bytes,
        counters.virtio_9p_read_reqs,
        counters.virtio_9p_read_request_bytes,
        counters.virtio_9p_read_reply_bytes,
        counters.virtio_9p_read_max_request,
        counters.virtio_9p_read_max_reply,
        counters.virtio_9p_write_reqs,
        counters.virtio_9p_write_request_bytes,
        counters.virtio_9p_write_reply_bytes,
        counters.virtio_9p_write_max_request,
        counters.virtio_9p_write_max_reply,
        counters.alloc_calls,
        counters.alloc_bytes,
        counters.free_calls,
        counters.free_bytes,
        counters.resize_calls,
        counters.remap_calls,
        counters.live_bytes,
        counters.peak_live_bytes,
    });
    try alloc_sites.print(writer, 40);
}

pub fn printInsnReport(writer: *std.Io.Writer, insns: InsnProfile) !void {
    try printDecodedSummary(writer, insns);
    try printTopDecodedKinds(writer, insns);
    try printTopDecodedKindsForEl(writer, insns, 0);
    try printTopDecodedKindsForEl(writer, insns, 1);
    try printEl0GeneralReasons(writer, insns);
    try printEl0Generic(writer, insns);
    try printEl0FpSimd(writer, insns);
    try printEl0Pairs(writer, insns);
    try printTopDecodedTransitions(writer, insns);
    try printTopDecodedTraces(writer, insns);
    try printTopCompressed(writer, insns);
    try printTopOpcode(writer, insns);
    try printTopOpcodeFunct3(writer, insns);
    try printMemAccesses(writer, insns);
    try printVectorOps(writer, insns);
    try printTopPc(writer, insns);
}

const Entry = struct {
    key: u16,
    count: u64,
};

const TransitionEntry = struct {
    from: u8 = 0,
    to: u8 = 0,
    count: u64 = 0,
};

const SymbolEntry = struct {
    addr: u64,
    kind: u8,
    name: []const u8,
};

const ResolvedSymbol = struct {
    addr: u64,
    offset: u64,
    name: []const u8,
};

pub const SymbolMap = struct {
    bytes: []u8,
    entries: []SymbolEntry,

    pub fn parse(allocator: std.mem.Allocator, bytes: []u8) !SymbolMap {
        var entries: std.ArrayList(SymbolEntry) = .empty;
        errdefer entries.deinit(allocator);

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;

            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const addr_text = fields.next() orelse continue;
            const kind_text = fields.next() orelse continue;
            const name = fields.next() orelse continue;
            const addr = std.fmt.parseUnsigned(u64, addr_text, 16) catch continue;
            const kind = if (kind_text.len > 0) kind_text[0] else continue;
            try entries.append(allocator, .{ .addr = addr, .kind = kind, .name = name });
        }

        const owned = try entries.toOwnedSlice(allocator);
        std.mem.sort(SymbolEntry, owned, {}, symbolLessThan);
        return .{ .bytes = bytes, .entries = owned };
    }

    pub fn deinit(self: *SymbolMap, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
        allocator.free(self.bytes);
        self.* = .{ .bytes = &.{}, .entries = &.{} };
    }

    pub fn resolve(self: SymbolMap, addr: u64) ?ResolvedSymbol {
        if (self.entries.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = self.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.entries[mid].addr <= addr) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo == 0) return null;
        const entry = self.entries[lo - 1];
        if (!isTextSymbolKind(entry.kind)) return null;
        return .{
            .addr = entry.addr,
            .offset = addr - entry.addr,
            .name = entry.name,
        };
    }
};

const PcEntry = struct {
    pc: u64 = 0,
    insn: u32 = 0,
    count: u64 = 0,
    compressed: bool = false,
};

const TraceEntry = struct {
    pc: u64 = 0,
    count: u64 = 0,
    len: u8 = 0,
    kinds: [decoded_trace_profile_insns]u8 = @splat(0),
    insns: [decoded_trace_profile_insns]u32 = @splat(0),
};

const pc_profile_slots: usize = if (cpu_profile_options.enabled) 32768 else 0;
const pc_profile_probe_count: usize = 4;
const pc_profile_top_count: usize = 32;
const decoded_profile_kind_slots: usize = if (cpu_profile_options.enabled) 256 else 0;
const generic_group_slots: usize = if (cpu_profile_options.enabled) 2048 else 0;
const fp_simd_group_slots: usize = if (cpu_profile_options.enabled) 8192 else 0;
const decoded_block_len_slots: usize = if (cpu_profile_options.enabled) 17 else 0;
pub const decoded_trace_profile_insns: usize = 16;
const decoded_trace_slots: usize = if (cpu_profile_options.enabled) 1024 else 0;
const decoded_trace_probe_count: usize = 4;

/// Keeps operation families separate without confusing FP operand fields with
/// operation encoding. Scalar/vector class (31:28), vector Q (24), precision
/// (23:22), and op (15:10) form the ordinary index. FMA has Ra in 15:10, so
/// only its type, negate, and subtract bits identify its operation.
fn fpSimdGroup(insn: u32) u16 {
    const class = ((insn >> 28) & 0xf) << 9;
    const q = ((insn >> 24) & 1) << 8;
    const precision = ((insn >> 22) & 3) << 6;
    const operation = if ((insn >> 24) == 0x1f)
        ((insn >> 20) & 2) | ((insn >> 15) & 1)
    else
        (insn >> 10) & 0x3f;
    return @intCast(class | q | precision | operation);
}

fn greater(_: void, lhs: Entry, rhs: Entry) bool {
    return lhs.count > rhs.count;
}

fn transitionGreater(_: void, lhs: TransitionEntry, rhs: TransitionEntry) bool {
    return lhs.count > rhs.count;
}

fn symbolLessThan(_: void, lhs: SymbolEntry, rhs: SymbolEntry) bool {
    if (lhs.addr != rhs.addr) return lhs.addr < rhs.addr;
    return !isTextSymbolKind(lhs.kind) and isTextSymbolKind(rhs.kind);
}

fn isTextSymbolKind(kind: u8) bool {
    return switch (kind) {
        'T', 't', 'W', 'w' => true,
        else => false,
    };
}

fn memWidthIndex(size: usize) usize {
    return switch (size) {
        1 => 0,
        2 => 1,
        4 => 2,
        8 => 3,
        else => @panic("unsupported profiled memory access width"),
    };
}

fn decodedTraceKey(pc: u64, len: u8, kinds: [decoded_trace_profile_insns]u8, insns: [decoded_trace_profile_insns]u32) u64 {
    var key = pc ^ (@as(u64, len) *% 0x9e37_79b9_7f4a_7c15);
    for (0..decoded_trace_profile_insns) |index| {
        key = (key ^ (@as(u64, kinds[index]) << @intCast((index & 7) * 8))) *% 0xbf58_476d_1ce4_e5b9;
        key = (key ^ insns[index]) *% 0x94d0_49bb_1331_11eb;
    }
    return key ^ (key >> 33);
}

fn printDecodedSummary(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime decoded_profile_kind_slots == 0) return;
    try writer.print("tinyarm decoded-profile: steps={d} el0_steps={d} el1_steps={d} block_hits={d} block_misses={d} block_collisions={d} block_evictions={d} block_len", .{
        insns.decoded_steps,
        insns.decoded_el0_steps,
        insns.decoded_el1_steps,
        insns.decoded_block_hits,
        insns.decoded_block_misses,
        insns.decoded_block_collisions,
        insns.decoded_block_evictions,
    });
    for (insns.decoded_block_len, 0..) |count, len| {
        if (count == 0) continue;
        try writer.print(" l{d}={d}", .{ len, count });
    }
    try writer.print("\n", .{});
}

fn printTopDecodedKinds(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime decoded_profile_kind_slots == 0) return;
    try printTopDecodedKindArray(writer, "tinyarm decoded-profile: kind_top", insns.decoded_kind);
}

fn printEl0GeneralReasons(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime decoded_profile_kind_slots == 0) return;
    try writer.print("tinyarm decoded-profile: el0_general_steps={d} of el0_steps={d}\n", .{ insns.el0_general_steps, insns.decoded_el0_steps });
    try printTopDecodedKindArray(writer, "tinyarm decoded-profile: el0_general_reason", insns.el0_general_reason);
}

fn printEl0Pairs(writer: *std.Io.Writer, insns: InsnProfile) !void {
    try printPairs(writer, "el0", &insns.el0_pairs, insns.el0_pair_total);
    try printPairs(writer, "el1", &insns.el1_pairs, insns.el1_pair_total);
}

fn printPairs(writer: *std.Io.Writer, comptime label: []const u8, pairs: *const [decoded_profile_kind_slots][decoded_profile_kind_slots]u64, pair_total: u64) !void {
    if (comptime decoded_profile_kind_slots == 0) return;
    const PairEntry = struct { a: u8, b: u8, count: u64 };
    var top: [400]PairEntry = undefined;
    var len: usize = 0;
    for (pairs, 0..) |row, a| for (row, 0..) |count, b| {
        if (count == 0) continue;
        const entry: PairEntry = .{ .a = @intCast(a), .b = @intCast(b), .count = count };
        if (len < top.len) {
            top[len] = entry;
            len += 1;
        } else {
            var min: usize = 0;
            for (top, 0..) |t, i| if (t.count < top[min].count) {
                min = i;
            };
            if (top[min].count < count) top[min] = entry;
        }
    };
    std.mem.sort(PairEntry, top[0..len], {}, struct {
        fn gt(_: void, x: PairEntry, y: PairEntry) bool {
            return x.count > y.count;
        }
    }.gt);
    try writer.print("tinyarm decoded-profile: " ++ label ++ "_pair_total={d}\n", .{pair_total});
    for (top[0..len]) |t| try writer.print("tinyarm decoded-profile: " ++ label ++ "_pair {s} {s} {d}\n", .{ decodedKindName(t.a), decodedKindName(t.b), t.count });
}

fn printEl0Generic(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime generic_group_slots == 0) return;
    var entries: [generic_group_slots]Entry = undefined;
    var len: usize = 0;
    var total: u64 = 0;
    for (insns.el0_generic, 0..) |count, group| {
        if (count == 0) continue;
        total += count;
        entries[len] = .{ .key = @intCast(group), .count = count };
        len += 1;
    }
    std.mem.sort(Entry, entries[0..len], {}, greater);
    try writer.print("tinyarm decoded-profile: el0_generic total={d}", .{total});
    for (entries[0..@min(len, 40)]) |entry| {
        try writer.print(" 0x{x:0>8}={d}", .{ insns.el0_generic_sample[@intCast(entry.key)], entry.count });
    }
    try writer.print("\n", .{});
}

fn printEl0FpSimd(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime fp_simd_group_slots == 0) return;
    var entries: [fp_simd_group_slots]Entry = undefined;
    var len: usize = 0;
    var total: u64 = 0;
    for (insns.el0_fp_simd, 0..) |count, group| {
        if (count == 0) continue;
        total += count;
        entries[len] = .{ .key = @intCast(group), .count = count };
        len += 1;
    }
    std.mem.sort(Entry, entries[0..len], {}, greater);
    try writer.print("tinyarm decoded-profile: el0_fp_simd total={d}", .{total});
    for (entries[0..@min(len, 64)]) |entry| {
        try writer.print(" 0x{x:0>8}={d}", .{ insns.el0_fp_simd_sample[@intCast(entry.key)], entry.count });
    }
    try writer.print("\n", .{});
}

test "FP/SIMD encoding groups preserve precision and not FMA Ra" {
    const fma = 0x1f00_0000;
    const other_ra = fma | (@as(u32, 31) << 10);
    try std.testing.expectEqual(fpSimdGroup(fma), fpSimdGroup(other_ra));
    try std.testing.expect(fpSimdGroup(fma) != fpSimdGroup(fma ^ 0x8000));
    try std.testing.expect(fpSimdGroup(0x1e20_2800) != fpSimdGroup(0x1e61_2800));
}

fn printTopDecodedKindsForEl(writer: *std.Io.Writer, insns: InsnProfile, el: u2) !void {
    if (comptime decoded_profile_kind_slots == 0) return;
    if (el == 0) {
        try printTopDecodedKindArray(writer, "tinyarm decoded-profile: el0_kind_top", insns.decoded_kind_el0);
    } else {
        try printTopDecodedKindArray(writer, "tinyarm decoded-profile: el1_kind_top", insns.decoded_kind_el1);
    }
}

fn printTopDecodedKindArray(writer: *std.Io.Writer, label: []const u8, counts: [decoded_profile_kind_slots]u64) !void {
    var entries: [decoded_profile_kind_slots]Entry = undefined;
    var len: usize = 0;
    for (counts, 0..) |count, kind| {
        if (count == 0) continue;
        entries[len] = .{ .key = @intCast(kind), .count = count };
        len += 1;
    }
    std.mem.sort(Entry, entries[0..len], {}, greater);
    try writer.print("{s}", .{label});
    for (entries[0..@min(len, 64)]) |entry| {
        try writer.print(" {s}={d}", .{ decodedKindName(@intCast(entry.key)), entry.count });
    }
    try writer.print("\n", .{});
}

fn printTopDecodedTransitions(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime decoded_profile_kind_slots == 0) return;
    var top: [24]TransitionEntry = @splat(.{});
    for (insns.decoded_transition, 0..) |row, from| {
        for (row, 0..) |count, to| {
            if (count == 0) continue;
            if (count <= top[top.len - 1].count) continue;
            var insert_at = top.len - 1;
            while (insert_at > 0 and count > top[insert_at - 1].count) : (insert_at -= 1) {
                top[insert_at] = top[insert_at - 1];
            }
            top[insert_at] = .{ .from = @intCast(from), .to = @intCast(to), .count = count };
        }
    }
    try writer.print("tinyarm decoded-profile: transition_top", .{});
    for (top) |entry| {
        if (entry.count == 0) break;
        try writer.print(" {s}>{s}={d}", .{
            decodedKindName(entry.from),
            decodedKindName(entry.to),
            entry.count,
        });
    }
    try writer.print("\n", .{});
}

fn printTopDecodedTraces(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime decoded_trace_slots == 0) return;
    try printTopDecodedTraceArray(writer, "tinyarm decoded-profile: trace_top", &insns.decoded_trace);
    try printTopDecodedTraceArray(writer, "tinyarm decoded-profile: trace_el0_top", &insns.decoded_trace_el0);
    try printTopDecodedTraceArray(writer, "tinyarm decoded-profile: trace_el0_unfused_top", &insns.decoded_trace_el0_unfused);
}

fn printTopDecodedTraceArray(writer: *std.Io.Writer, label: []const u8, traces: *const [decoded_trace_slots]TraceEntry) !void {
    var top: [16]TraceEntry = @splat(.{});
    for (traces) |entry| {
        if (entry.count == 0) continue;
        if (entry.count <= top[top.len - 1].count) continue;
        var insert_at = top.len - 1;
        while (insert_at > 0 and entry.count > top[insert_at - 1].count) : (insert_at -= 1) {
            top[insert_at] = top[insert_at - 1];
        }
        top[insert_at] = entry;
    }
    for (top) |entry| {
        if (entry.count == 0) break;
        const printed_len = @min(@as(usize, entry.len), decoded_trace_profile_insns);
        try writer.print("{s} pc=0x{x} count={d} len={d} kinds=", .{ label, entry.pc, entry.count, entry.len });
        for (entry.kinds[0..printed_len], 0..) |kind, index| {
            if (index != 0) try writer.print(",", .{});
            try writer.print("{s}", .{decodedKindName(kind)});
        }
        try writer.print(" insns=", .{});
        for (entry.insns[0..printed_len], 0..) |insn, index| {
            if (index != 0) try writer.print(",", .{});
            try writer.print("0x{x}", .{insn});
        }
        try writer.print("\n", .{});
    }
}

pub fn printSymbolizedReport(writer: *std.Io.Writer, insns: InsnProfile, symbols: SymbolMap) !void {
    try printSymbolizedDecodedTraces(writer, insns, symbols);
    try printSymbolizedTopPc(writer, insns, symbols);
}

fn printSymbolizedDecodedTraces(writer: *std.Io.Writer, insns: InsnProfile, symbols: SymbolMap) !void {
    if (comptime decoded_trace_slots == 0) return;
    var top: [16]TraceEntry = @splat(.{});
    for (insns.decoded_trace) |entry| {
        if (entry.count == 0) continue;
        if (entry.count <= top[top.len - 1].count) continue;
        var insert_at = top.len - 1;
        while (insert_at > 0 and entry.count > top[insert_at - 1].count) : (insert_at -= 1) {
            top[insert_at] = top[insert_at - 1];
        }
        top[insert_at] = entry;
    }
    for (top) |entry| {
        if (entry.count == 0) break;
        if (symbols.resolve(entry.pc)) |resolved| {
            try writer.print(
                "tinyarm decoded-profile: trace_symbol pc=0x{x} symbol={s}+0x{x} count={d} len={d}\n",
                .{ entry.pc, resolved.name, resolved.offset, entry.count, entry.len },
            );
        } else {
            try writer.print(
                "tinyarm decoded-profile: trace_symbol pc=0x{x} symbol=<unresolved> count={d} len={d}\n",
                .{ entry.pc, entry.count, entry.len },
            );
        }
    }
}

fn printSymbolizedTopPc(writer: *std.Io.Writer, insns: InsnProfile, symbols: SymbolMap) !void {
    if (comptime pc_profile_slots == 0) return;
    var top: [pc_profile_top_count]PcEntry = @splat(.{});
    for (insns.pc) |entry| {
        if (entry.count == 0) continue;
        if (entry.count <= top[pc_profile_top_count - 1].count) continue;

        var insert_at: usize = pc_profile_top_count - 1;
        while (insert_at > 0 and entry.count > top[insert_at - 1].count) : (insert_at -= 1) {
            top[insert_at] = top[insert_at - 1];
        }
        top[insert_at] = entry;
    }

    for (top) |entry| {
        if (entry.count == 0) break;
        if (symbols.resolve(entry.pc)) |resolved| {
            try writer.print(
                "tinyarm insn-profile: pc_symbol pc=0x{x} symbol={s}+0x{x} insn=0x{x} count={d}\n",
                .{ entry.pc, resolved.name, resolved.offset, entry.insn, entry.count },
            );
        } else {
            try writer.print(
                "tinyarm insn-profile: pc_symbol pc=0x{x} symbol=<unresolved> insn=0x{x} count={d}\n",
                .{ entry.pc, entry.insn, entry.count },
            );
        }
    }
}

fn decodedKindName(kind: u8) []const u8 {
    return aarch64_cpu.decodedKindName(kind);
}

fn printTopCompressed(writer: *std.Io.Writer, insns: InsnProfile) !void {
    var entries: [32]Entry = undefined;
    var len: usize = 0;
    for (0..4) |quadrant| {
        for (0..8) |funct3| {
            const count = insns.compressed[quadrant][funct3];
            if (count == 0) continue;
            entries[len] = .{ .key = @intCast(quadrant * 8 + funct3), .count = count };
            len += 1;
        }
    }
    std.mem.sort(Entry, entries[0..len], {}, greater);
    try writer.print("tinyarm insn-profile: compressed_top", .{});
    for (entries[0..@min(len, 12)]) |entry| {
        const quadrant = entry.key / 8;
        const funct3 = entry.key & 7;
        try writer.print(" q{d}.f{d}({s})={d}", .{
            quadrant,
            funct3,
            compressedName(@intCast(quadrant), @intCast(funct3)),
            entry.count,
        });
    }
    try writer.print("\n", .{});
}

fn printTopOpcode(writer: *std.Io.Writer, insns: InsnProfile) !void {
    var entries: [128]Entry = undefined;
    var len: usize = 0;
    for (insns.opcode, 0..) |count, opcode| {
        if (count == 0) continue;
        entries[len] = .{ .key = @intCast(opcode), .count = count };
        len += 1;
    }
    std.mem.sort(Entry, entries[0..len], {}, greater);
    try writer.print("tinyarm insn-profile: opcode_top", .{});
    for (entries[0..@min(len, 16)]) |entry| {
        try writer.print(" 0x{x:0>2}({s})={d}", .{ entry.key, opcodeName(@intCast(entry.key)), entry.count });
    }
    try writer.print("\n", .{});
}

fn printTopOpcodeFunct3(writer: *std.Io.Writer, insns: InsnProfile) !void {
    var entries: [128 * 8]Entry = undefined;
    var len: usize = 0;
    for (0..128) |opcode| {
        for (0..8) |funct3| {
            const count = insns.opcode_funct3[opcode][funct3];
            if (count == 0) continue;
            entries[len] = .{ .key = @intCast(opcode * 8 + funct3), .count = count };
            len += 1;
        }
    }
    std.mem.sort(Entry, entries[0..len], {}, greater);
    try writer.print("tinyarm insn-profile: opcode_funct3_top", .{});
    for (entries[0..@min(len, 20)]) |entry| {
        const opcode = entry.key / 8;
        const funct3 = entry.key & 7;
        try writer.print(" 0x{x:0>2}.f{d}({s})={d}", .{
            opcode,
            funct3,
            opcodeFunct3Name(@intCast(opcode), @intCast(funct3)),
            entry.count,
        });
    }
    try writer.print("\n", .{});
}

fn printMemAccesses(writer: *std.Io.Writer, insns: InsnProfile) !void {
    try writer.print(
        \\tinyarm insn-profile: mem_accesses load_aligned_1={d} load_unaligned_1={d} load_aligned_2={d} load_unaligned_2={d} load_aligned_4={d} load_unaligned_4={d} load_aligned_8={d} load_unaligned_8={d} store_aligned_1={d} store_unaligned_1={d} store_aligned_2={d} store_unaligned_2={d} store_aligned_4={d} store_unaligned_4={d} store_aligned_8={d} store_unaligned_8={d}
        \\
    , .{
        insns.load_aligned[0],
        insns.load_unaligned[0],
        insns.load_aligned[1],
        insns.load_unaligned[1],
        insns.load_aligned[2],
        insns.load_unaligned[2],
        insns.load_aligned[3],
        insns.load_unaligned[3],
        insns.store_aligned[0],
        insns.store_unaligned[0],
        insns.store_aligned[1],
        insns.store_unaligned[1],
        insns.store_aligned[2],
        insns.store_unaligned[2],
        insns.store_aligned[3],
        insns.store_unaligned[3],
    });
}

fn printVectorOps(writer: *std.Io.Writer, insns: InsnProfile) !void {
    const vector_loads =
        insns.opcode_funct3[0x07][0] +
        insns.opcode_funct3[0x07][5] +
        insns.opcode_funct3[0x07][6] +
        insns.opcode_funct3[0x07][7];
    const vector_stores =
        insns.opcode_funct3[0x27][0] +
        insns.opcode_funct3[0x27][5] +
        insns.opcode_funct3[0x27][6] +
        insns.opcode_funct3[0x27][7];
    try writer.print(
        "tinyarm insn-profile: vector_alu={d} vector_load={d} vector_store={d}\n",
        .{ insns.opcode[0x57], vector_loads, vector_stores },
    );
}

fn printTopPc(writer: *std.Io.Writer, insns: InsnProfile) !void {
    if (comptime pc_profile_slots == 0) return;

    var top: [pc_profile_top_count]PcEntry = @splat(.{});
    for (insns.pc) |entry| {
        if (entry.count == 0) continue;
        if (entry.count <= top[pc_profile_top_count - 1].count) continue;

        var insert_at: usize = pc_profile_top_count - 1;
        while (insert_at > 0 and entry.count > top[insert_at - 1].count) : (insert_at -= 1) {
            top[insert_at] = top[insert_at - 1];
        }
        top[insert_at] = entry;
    }

    try writer.print("tinyarm insn-profile: pc_top", .{});
    for (top) |entry| {
        if (entry.count == 0) break;
        try writer.print(" pc=0x{x}:insn=0x{x}:len={d}:count={d}", .{
            entry.pc,
            entry.insn,
            if (entry.compressed) @as(u8, 2) else @as(u8, 4),
            entry.count,
        });
    }
    try writer.print("\n", .{});
}

fn opcodeName(opcode: u7) []const u8 {
    return switch (opcode) {
        0x03 => "load",
        0x07 => "fload",
        0x0f => "fence",
        0x13 => "op-imm",
        0x17 => "auipc",
        0x1b => "op-imm-32",
        0x23 => "store",
        0x27 => "fstore",
        0x2f => "atomic",
        0x33 => "op",
        0x37 => "lui",
        0x3b => "op-32",
        0x43 => "fmadd",
        0x47 => "fmsub",
        0x4b => "fnmsub",
        0x4f => "fnmadd",
        0x53 => "float-op",
        0x63 => "branch",
        0x67 => "jalr",
        0x6f => "jal",
        0x73 => "system",
        else => "unknown",
    };
}

fn opcodeFunct3Name(opcode: u7, funct3: u3) []const u8 {
    return switch (opcode) {
        0x03 => switch (funct3) {
            0 => "lb",
            1 => "lh",
            2 => "lw",
            3 => "ld",
            4 => "lbu",
            5 => "lhu",
            6 => "lwu",
            else => "load",
        },
        0x23 => switch (funct3) {
            0 => "sb",
            1 => "sh",
            2 => "sw",
            3 => "sd",
            else => "store",
        },
        0x13 => switch (funct3) {
            0 => "addi",
            1 => "slli",
            2 => "slti",
            3 => "sltiu",
            4 => "xori",
            5 => "srli/srai",
            6 => "ori",
            7 => "andi",
        },
        0x1b => switch (funct3) {
            0 => "addiw",
            1 => "slliw",
            5 => "srliw/sraiw",
            else => "op-imm-32",
        },
        0x33 => switch (funct3) {
            0 => "add/sub/mul",
            1 => "sll/mulh",
            2 => "slt/mulhsu",
            3 => "sltu/mulhu",
            4 => "xor/div",
            5 => "srl/sra/divu",
            6 => "or/rem",
            7 => "and/remu",
        },
        0x3b => switch (funct3) {
            0 => "addw/subw/mulw",
            1 => "sllw",
            4 => "divw",
            5 => "srlw/sraw/divuw",
            6 => "remw",
            7 => "remuw",
            else => "op-32",
        },
        0x63 => switch (funct3) {
            0 => "beq",
            1 => "bne",
            4 => "blt",
            5 => "bge",
            6 => "bltu",
            7 => "bgeu",
            else => "branch",
        },
        0x73 => switch (funct3) {
            0 => "env/xret",
            1 => "csrrw",
            2 => "csrrs",
            3 => "csrrc",
            5 => "csrrwi",
            6 => "csrrsi",
            7 => "csrrci",
            else => "system",
        },
        else => opcodeName(opcode),
    };
}

fn compressedName(quadrant: u2, funct3: u3) []const u8 {
    return switch (quadrant) {
        0 => switch (funct3) {
            0 => "c.addi4spn",
            1 => "c.fld",
            2 => "c.lw",
            3 => "c.ld",
            5 => "c.fsd",
            6 => "c.sw",
            7 => "c.sd",
            else => "c.q0",
        },
        1 => switch (funct3) {
            0 => "c.addi",
            1 => "c.addiw",
            2 => "c.li",
            3 => "c.lui/addi16sp",
            4 => "c.alu",
            5 => "c.j",
            6 => "c.beqz",
            7 => "c.bnez",
        },
        2 => switch (funct3) {
            0 => "c.slli",
            1 => "c.fldsp",
            2 => "c.lwsp",
            3 => "c.ldsp",
            4 => "c.mv/add/jr/jalr",
            5 => "c.fsdsp",
            6 => "c.swsp",
            7 => "c.sdsp",
        },
        else => "wide",
    };
}

test "counting allocator tracks live and peak bytes" {
    var counters: Counters = .{};
    var counting = CountingAllocator.init(std.testing.allocator, &counters);
    const allocator = counting.allocator();

    const bytes = try allocator.alloc(u8, 16);
    try std.testing.expectEqual(@as(u64, 1), counters.alloc_calls);
    try std.testing.expectEqual(@as(u64, 16), counters.live_bytes);
    try std.testing.expectEqual(@as(u64, 16), counters.peak_live_bytes);

    allocator.free(bytes);
    try std.testing.expectEqual(@as(u64, 1), counters.free_calls);
    try std.testing.expectEqual(@as(u64, 0), counters.live_bytes);
}

test "symbol map resolves text symbols only" {
    const map_text =
        "0000000000001000 t text_func\n" ++
        "0000000000001010 d data_label\n" ++
        "0000000000002000 D data_alias\n" ++
        "0000000000002000 T exact_text_alias\n" ++
        "0000000000003000 W weak_text\n";

    const bytes = try std.testing.allocator.dupe(u8, map_text);
    var symbols = try SymbolMap.parse(std.testing.allocator, bytes);
    defer symbols.deinit(std.testing.allocator);

    const text = symbols.resolve(0x1008).?;
    try std.testing.expectEqualStrings("text_func", text.name);
    try std.testing.expectEqual(@as(u64, 8), text.offset);

    try std.testing.expect(symbols.resolve(0x1014) == null);

    const exact = symbols.resolve(0x2000).?;
    try std.testing.expectEqualStrings("exact_text_alias", exact.name);
    try std.testing.expectEqual(@as(u64, 0), exact.offset);

    const weak = symbols.resolve(0x3004).?;
    try std.testing.expectEqualStrings("weak_text", weak.name);
    try std.testing.expectEqual(@as(u64, 4), weak.offset);
}
