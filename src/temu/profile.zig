const std = @import("std");
const cpu_profile_options = @import("cpu_profile_options");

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
    compressed: [4][8]u64 = [_][8]u64{[_]u64{0} ** 8} ** 4,
    opcode: [128]u64 = [_]u64{0} ** 128,
    opcode_funct3: [128][8]u64 = [_][8]u64{[_]u64{0} ** 8} ** 128,
    load_aligned: [4]u64 = [_]u64{0} ** 4,
    load_unaligned: [4]u64 = [_]u64{0} ** 4,
    store_aligned: [4]u64 = [_]u64{0} ** 4,
    store_unaligned: [4]u64 = [_]u64{0} ** 4,
    pc: [pc_profile_slots]PcEntry = [_]PcEntry{.{}} ** pc_profile_slots,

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
        counters.alloc_calls,
        counters.alloc_bytes,
        counters.free_calls,
        counters.free_bytes,
        counters.resize_calls,
        counters.remap_calls,
        counters.live_bytes,
        counters.peak_live_bytes,
    });
}

pub fn printInsnReport(writer: *std.Io.Writer, insns: InsnProfile) !void {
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

const PcEntry = struct {
    pc: u64 = 0,
    insn: u32 = 0,
    count: u64 = 0,
    compressed: bool = false,
};

const pc_profile_slots: usize = if (cpu_profile_options.enabled) 32768 else 0;
const pc_profile_probe_count: usize = 4;
const pc_profile_top_count: usize = 32;

fn greater(_: void, lhs: Entry, rhs: Entry) bool {
    return lhs.count > rhs.count;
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

    var top = [_]PcEntry{.{}} ** pc_profile_top_count;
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
