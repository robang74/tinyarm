//! virtio-mmio for the guests of acceptance/virt-bare-metal.sh.

fn reg(comptime T: type, addr: usize) *volatile T {
    return @ptrFromInt(addr);
}

/// Not a DSB, which would also end what IC IVAU began: a guest's own must do that.
fn barrier() void {
    asm volatile ("dmb sy" ::: .{ .memory = true });
}

pub const device_writes = 2;

/// A virtqueue of one request at a time, polled.
pub const Queue = struct {
    pub const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };

    base: usize,
    index: u16,
    ring: usize,
    used: u16 = 0,

    /// Queue `index`, and no other, of the device whose transport is at `base`.
    /// `ring`: a page for it.
    pub fn open(base: usize, index: u16, ring: usize) Queue {
        reg(u32, base + 0x070).* = 0;
        reg(u32, base + 0x070).* = 1 | 2; // ACKNOWLEDGE, DRIVER
        reg(u32, base + 0x024).* = 1;
        reg(u32, base + 0x020).* = 1; // VERSION_1
        reg(u32, base + 0x070).* = 1 | 2 | 8; // FEATURES_OK
        reg(u32, base + 0x030).* = index;
        reg(u32, base + 0x038).* = 4;
        for ([_]usize{ 0x080, 0x090, 0x0a0 }, [_]usize{ 0, 0x100, 0x200 }) |register, offset| {
            reg(u32, base + register).* = @intCast(ring + offset);
            reg(u32, base + register + 4).* = 0;
        }
        reg(u32, base + 0x044).* = 1;
        reg(u32, base + 0x070).* = 1 | 2 | 8 | 4; // DRIVER_OK
        return .{ .base = base, .index = index, .ring = ring };
    }

    /// Returns the used length.
    pub fn request(self: *Queue, parts: []const Desc) u32 {
        for (parts, 0..) |part, index| {
            const more: u16 = @intFromBool(index + 1 < parts.len);
            reg(u64, self.ring + index * 16).* = part.addr;
            reg(u32, self.ring + index * 16 + 8).* = part.len;
            reg(u16, self.ring + index * 16 + 12).* = part.flags | more;
            reg(u16, self.ring + index * 16 + 14).* = @intCast(index + 1);
        }
        reg(u16, self.ring + 0x104 + 2 * @as(usize, self.used % 4)).* = 0;
        barrier();
        reg(u16, self.ring + 0x102).* = self.used +% 1;
        barrier();
        reg(u32, self.base + 0x050).* = self.index;
        while (reg(u16, self.ring + 0x202).* == self.used) barrier();
        defer self.used +%= 1;
        return reg(u32, self.ring + 0x204 + 8 * @as(usize, self.used % 4) + 4).*;
    }
};

/// One virtio-blk request; returns its status byte.
pub fn disk(queue: *Queue, kind: u32, sector: u64, data: ?[]u8) u8 {
    const header = 0x4500_0000;
    const status = 0x4500_0010;
    reg(u32, header).* = kind;
    reg(u32, header + 4).* = 0;
    reg(u64, header + 8).* = sector;
    reg(u8, status).* = 0xff;
    const head: Queue.Desc = .{ .addr = header, .len = 16, .flags = 0, .next = 0 };
    const tail: Queue.Desc = .{ .addr = status, .len = 1, .flags = device_writes, .next = 0 };
    if (data) |bytes| {
        const flags: u16 = if (kind == 0) device_writes else 0;
        _ = queue.request(&.{ head, .{ .addr = @intFromPtr(bytes.ptr), .len = @intCast(bytes.len), .flags = flags, .next = 0 }, tail });
    } else _ = queue.request(&.{ head, tail });
    return reg(u8, status).*;
}
