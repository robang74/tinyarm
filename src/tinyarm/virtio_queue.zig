const std = @import("std");
const boot = @import("boot.zig");
const devices = @import("devices.zig");
const memory = @import("memory.zig");
const smp = @import("smp.zig");

pub const desc_f_next: u16 = 1;
pub const desc_f_write: u16 = 2;
pub const desc_f_indirect: u16 = 4;

pub const Descriptor = struct {
    addr: u64,
    len: u32,
    flags: u16,
    next: u16,

    pub fn isWrite(self: Descriptor) bool {
        return (self.flags & desc_f_write) != 0;
    }

    pub fn hasNext(self: Descriptor) bool {
        return (self.flags & desc_f_next) != 0;
    }
};

pub const ChainStats = struct {
    read_size: u32 = 0,
    write_size: u32 = 0,
    desc_count: u16 = 0,
};

pub fn nextAvailable(mem: *memory.MachineMemory, queue: *devices.VirtioDevice.Queue) !?u16 {
    if (queue.ready == 0) return null;
    const avail_idx = try mem.readInt(u16, queue.avail_addr + 2, .read);
    if (queue.last_avail_idx == avail_idx) return null;
    // The driver may run on another core: read the ring entry and its
    // descriptors only after the index that publishes them.
    smp.fenceAcquire();
    const ring_index = queue.last_avail_idx & @as(u16, @truncate(queue.num - 1));
    return try mem.readInt(u16, queue.avail_addr + 4 + @as(u64, ring_index) * 2, .read);
}

pub fn hasAvailable(mem: *memory.MachineMemory, queue: *const devices.VirtioDevice.Queue) !bool {
    if (queue.ready == 0) return false;
    const avail_idx = try mem.readInt(u16, queue.avail_addr + 2, .read);
    return queue.last_avail_idx != avail_idx;
}

pub fn readDescriptor(mem: *memory.MachineMemory, queue: *const devices.VirtioDevice.Queue, index: u16) !Descriptor {
    if (index >= queue.num) return error.DescriptorIndexOutOfRange;
    const base = queue.desc_addr + @as(u64, index) * 16;
    return .{
        .addr = try mem.readInt(u64, base + 0, .read),
        .len = try mem.readInt(u32, base + 8, .read),
        .flags = try mem.readInt(u16, base + 12, .read),
        .next = try mem.readInt(u16, base + 14, .read),
    };
}

pub fn chainStats(mem: *memory.MachineMemory, queue: *const devices.VirtioDevice.Queue, start_index: u16) !ChainStats {
    var stats: ChainStats = .{};
    var index = start_index;
    while (true) {
        const desc = try readDescriptor(mem, queue, index);
        stats.desc_count += 1;
        if (desc.isWrite()) {
            stats.write_size += desc.len;
        } else {
            stats.read_size += desc.len;
        }
        if (!desc.hasNext()) return stats;
        if ((desc.flags & desc_f_indirect) != 0) return error.IndirectDescriptorsNotImplemented;
        if (stats.desc_count >= queue.num) return error.DescriptorLoop;
        index = desc.next;
    }
}

pub fn copyFromChain(
    mem: *memory.MachineMemory,
    queue: *const devices.VirtioDevice.Queue,
    start_index: u16,
    skip: u32,
    dest: []u8,
) !void {
    var index = start_index;
    var remaining_skip = skip;
    var written: usize = 0;
    var seen: u16 = 0;
    while (written < dest.len) {
        const desc = try readDescriptor(mem, queue, index);
        if (desc.isWrite()) return error.UnexpectedWriteDescriptor;
        seen += 1;
        if (remaining_skip >= desc.len) {
            remaining_skip -= desc.len;
        } else {
            const off = remaining_skip;
            remaining_skip = 0;
            const take = @min(dest.len - written, desc.len - off);
            const src = try mem.slice(desc.addr + off, take, .read);
            @memcpy(dest[written..][0..take], src);
            written += take;
        }
        if (written == dest.len) return;
        if (!desc.hasNext()) return error.ChainTooShort;
        if (seen >= queue.num) return error.DescriptorLoop;
        index = desc.next;
    }
}

pub fn copyToChain(
    mem: *memory.MachineMemory,
    queue: *const devices.VirtioDevice.Queue,
    start_index: u16,
    skip: u32,
    src: []const u8,
) !void {
    var index = start_index;
    var remaining_skip = skip;
    var read: usize = 0;
    var seen: u16 = 0;
    while (read < src.len) {
        const desc = try readDescriptor(mem, queue, index);
        seen += 1;
        if (desc.isWrite()) {
            if (remaining_skip >= desc.len) {
                remaining_skip -= desc.len;
            } else {
                const off = remaining_skip;
                remaining_skip = 0;
                const take = @min(src.len - read, desc.len - off);
                const dest = try mem.slice(desc.addr + off, take, .write);
                @memcpy(dest, src[read..][0..take]);
                read += take;
            }
        }
        if (read == src.len) return;
        if (!desc.hasNext()) return error.ChainTooShort;
        if (seen >= queue.num) return error.DescriptorLoop;
        index = desc.next;
    }
}

pub fn consume(mem: *memory.MachineMemory, queue: *devices.VirtioDevice.Queue, desc_index: u16, len: u32) !void {
    const used_idx = try mem.readInt(u16, queue.used_addr + 2, .read);
    const ring_index = used_idx & @as(u16, @truncate(queue.num - 1));
    const elem = queue.used_addr + 4 + @as(u64, ring_index) * 8;
    try mem.writeInt(u32, elem + 0, desc_index);
    try mem.writeInt(u32, elem + 4, len);
    // Publish the used element before the index.
    smp.fenceRelease();
    try mem.writeInt(u16, queue.used_addr + 2, used_idx +% 1);
    queue.last_avail_idx +%= 1;
}

fn writeDesc(mem: *memory.MachineMemory, queue: devices.VirtioDevice.Queue, index: u16, desc: Descriptor) !void {
    const base = queue.desc_addr + @as(u64, index) * 16;
    try mem.writeInt(u64, base + 0, desc.addr);
    try mem.writeInt(u32, base + 8, desc.len);
    try mem.writeInt(u16, base + 12, desc.flags);
    try mem.writeInt(u16, base + 14, desc.next);
}

test "walk copy and consume split virtqueue descriptors" {
    const base = boot.ram_base_addr;
    var low: [16]u8 = @splat(0);
    var ram: [4096]u8 = @splat(0);
    var mem = memory.MachineMemory{
        .low_ram = &low,
        .ram = &ram,
    };
    var queue = devices.VirtioDevice.Queue{
        .ready = 1,
        .num = 4,
        .desc_addr = base,
        .avail_addr = base + 0x100,
        .used_addr = base + 0x200,
    };

    try writeDesc(&mem, queue, 0, .{ .addr = base + 0x300, .len = 4, .flags = desc_f_next, .next = 1 });
    try writeDesc(&mem, queue, 1, .{ .addr = base + 0x310, .len = 4, .flags = desc_f_write, .next = 0 });
    try mem.writeInt(u16, queue.avail_addr + 2, 1);
    try mem.writeInt(u16, queue.avail_addr + 4, 0);
    try mem.writeInt(u32, base + 0x300, 0x44332211);

    const start = (try nextAvailable(&mem, &queue)).?;
    const stats = try chainStats(&mem, &queue, start);
    try std.testing.expectEqual(@as(u32, 4), stats.read_size);
    try std.testing.expectEqual(@as(u32, 4), stats.write_size);

    var input: [4]u8 = undefined;
    try copyFromChain(&mem, &queue, start, 0, &input);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44 }, &input);

    try copyToChain(&mem, &queue, start, 0, &.{ 0xaa, 0xbb, 0xcc, 0xdd });
    try consume(&mem, &queue, start, 4);

    try std.testing.expectEqual(@as(u32, 0xddccbbaa), try mem.readInt(u32, base + 0x310, .read));
    try std.testing.expectEqual(@as(u16, 1), queue.last_avail_idx);
    try std.testing.expectEqual(@as(u32, 0), try mem.readInt(u32, queue.used_addr + 4, .read));
    try std.testing.expectEqual(@as(u32, 4), try mem.readInt(u32, queue.used_addr + 8, .read));
}
