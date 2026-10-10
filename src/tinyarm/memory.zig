const std = @import("std");
const boot = @import("boot.zig");
const cpu_profile_options = @import("cpu_profile_options");
const devices = @import("devices.zig");
const profile = @import("profile.zig");

pub const Access = enum {
    read,
    write,
    execute,
};

const page_size: usize = 4096;
const page_mask: u64 = page_size - 1;

pub const MachineMemory = struct {
    low_ram: []u8,
    ram: []u8,
    devices: ?*devices.DeviceBus = null,
    profile: ?*profile.Counters = null,

    pub fn readInt(self: *MachineMemory, comptime T: type, addr: u64, access: Access) !T {
        if (self.slice(addr, @sizeOf(T), access)) |bytes| {
            return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
        } else |err| switch (err) {
            error.UnmappedAddress => {
                if (self.devices) |bus| {
                    if (@sizeOf(T) == 8) {
                        self.countMmio(.read, 2);
                        const lo = bus.read(addr, .u32) orelse return error.UnmappedAddress;
                        const hi = bus.read(addr + 4, .u32) orelse return error.UnmappedAddress;
                        const value = (@as(u64, @as(u32, @truncate(hi))) << 32) | @as(u32, @truncate(lo));
                        return @as(T, @intCast(value));
                    } else {
                        const size = try devices.AccessSize.fromBytes(@sizeOf(T));
                        if (bus.read(addr, size)) |value| {
                            self.countMmio(.read, 1);
                            return @truncate(value);
                        }
                    }
                }
                return error.UnmappedAddress;
            },
            else => return err,
        }
    }

    pub inline fn readIntFast(self: *MachineMemory, comptime T: type, addr: u64, access: Access) ?T {
        const bytes = self.fastSlice(addr, @sizeOf(T), access) orelse return null;
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }

    pub inline fn physicalPagePtr(self: *MachineMemory, addr: u64) ?[*]u8 {
        const page_addr = addr & ~page_mask;
        if (page_addr < self.low_ram.len) {
            const start: usize = @intCast(page_addr);
            if (start + page_size <= self.low_ram.len) return self.low_ram[start..].ptr;
            return null;
        }
        if (page_addr >= boot.ram_base_addr) {
            const offset64 = page_addr - boot.ram_base_addr;
            if (offset64 <= std.math.maxInt(usize)) {
                const start: usize = @intCast(offset64);
                if (start + page_size <= self.ram.len) return self.ram[start..].ptr;
            }
        }
        return null;
    }

    pub fn writeInt(self: *MachineMemory, comptime T: type, addr: u64, value: T) !void {
        _ = try self.writeIntWithDeviceClear(T, addr, value);
    }

    pub fn writeIntWithDeviceClear(self: *MachineMemory, comptime T: type, addr: u64, value: T) !u32 {
        if (self.slice(addr, @sizeOf(T), .write)) |bytes| {
            std.mem.writeInt(T, bytes[0..@sizeOf(T)], value, .little);
            return 0;
        } else |err| switch (err) {
            error.UnmappedAddress => {
                if (self.devices) |bus| {
                    if (@sizeOf(T) == 8) {
                        self.countMmio(.write, 2);
                        const raw: u64 = @intCast(value);
                        const clear_lo = bus.write(addr, @as(u32, @truncate(raw)), .u32) orelse return error.UnmappedAddress;
                        const clear_hi = bus.write(addr + 4, @as(u32, @truncate(raw >> 32)), .u32) orelse return error.UnmappedAddress;
                        return clear_lo | clear_hi;
                    } else {
                        const size = try devices.AccessSize.fromBytes(@sizeOf(T));
                        if (bus.write(addr, value, size)) |clear_mip| {
                            self.countMmio(.write, 1);
                            return clear_mip;
                        }
                    }
                }
                return error.UnmappedAddress;
            },
            else => return err,
        }
    }

    pub inline fn writeIntFast(self: *MachineMemory, comptime T: type, addr: u64, value: T) bool {
        const bytes = self.fastSlice(addr, @sizeOf(T), .write) orelse return false;
        std.mem.writeInt(T, bytes[0..@sizeOf(T)], value, .little);
        return true;
    }

    pub fn slice(self: *MachineMemory, addr: u64, len: usize, access: Access) ![]u8 {
        if (addr < self.low_ram.len) {
            const start: usize = @intCast(addr);
            if (start + len <= self.low_ram.len) {
                self.countMemory(.low, access);
                return self.low_ram[start .. start + len];
            }
            return error.AccessCrossesRange;
        }
        if (addr >= boot.ram_base_addr) {
            const offset64 = addr - boot.ram_base_addr;
            if (offset64 <= std.math.maxInt(usize)) {
                const start: usize = @intCast(offset64);
                if (start + len <= self.ram.len) {
                    self.countMemory(.ram, access);
                    return self.ram[start .. start + len];
                }
            }
            return error.AccessCrossesRange;
        }
        return error.UnmappedAddress;
    }

    inline fn fastSlice(self: *MachineMemory, addr: u64, len: usize, access: Access) ?[]u8 {
        if (addr < self.low_ram.len) {
            const start: usize = @intCast(addr);
            if (start + len <= self.low_ram.len) {
                self.countMemory(.low, access);
                return self.low_ram[start .. start + len];
            }
            return null;
        }
        if (addr >= boot.ram_base_addr) {
            const offset64 = addr - boot.ram_base_addr;
            if (offset64 <= std.math.maxInt(usize)) {
                const start: usize = @intCast(offset64);
                if (start + len <= self.ram.len) {
                    self.countMemory(.ram, access);
                    return self.ram[start .. start + len];
                }
            }
        }
        return null;
    }

    const MemoryRange = enum { low, ram };

    inline fn countMemory(self: *MachineMemory, range: MemoryRange, access: Access) void {
        if (!cpu_profile_options.runtime_profile_enabled) return;
        const counters = self.profile orelse return;
        switch (range) {
            .low => switch (access) {
                .read => counters.low_ram_reads +|= 1,
                .write => counters.low_ram_writes +|= 1,
                .execute => counters.low_ram_execs +|= 1,
            },
            .ram => switch (access) {
                .read => counters.ram_reads +|= 1,
                .write => counters.ram_writes +|= 1,
                .execute => counters.ram_execs +|= 1,
            },
        }
    }

    pub inline fn countPhysicalAccess(self: *MachineMemory, addr: u64, access: Access) void {
        if (!cpu_profile_options.runtime_profile_enabled) return;
        if (self.profile == null) return;
        if (addr < self.low_ram.len) {
            self.countMemory(.low, access);
        } else if (addr >= boot.ram_base_addr) {
            self.countMemory(.ram, access);
        }
    }

    inline fn countMmio(self: *MachineMemory, access: Access, count: u64) void {
        if (!cpu_profile_options.runtime_profile_enabled) return;
        const counters = self.profile orelse return;
        switch (access) {
            .read, .execute => counters.mmio_reads +|= count,
            .write => counters.mmio_writes +|= count,
        }
    }

    pub inline fn countMmuTranslation(self: *MachineMemory) void {
        if (!cpu_profile_options.runtime_profile_enabled) return;
        if (self.profile) |counters| counters.mmu_translations +|= 1;
    }

    pub inline fn countMmuPageWalkStep(self: *MachineMemory) void {
        if (!cpu_profile_options.runtime_profile_enabled) return;
        if (self.profile) |counters| counters.mmu_page_walk_steps +|= 1;
    }

    pub inline fn countMmuAdUpdate(self: *MachineMemory) void {
        if (!cpu_profile_options.runtime_profile_enabled) return;
        if (self.profile) |counters| counters.mmu_ad_updates +|= 1;
    }

    pub inline fn countTlb(self: *MachineMemory, access: Access, hit: bool) void {
        if (!cpu_profile_options.runtime_profile_enabled) return;
        const counters = self.profile orelse return;
        switch (access) {
            .read => if (hit) {
                counters.tlb_read_hits +|= 1;
            } else {
                counters.tlb_read_misses +|= 1;
            },
            .write => if (hit) {
                counters.tlb_write_hits +|= 1;
            } else {
                counters.tlb_write_misses +|= 1;
            },
            .execute => if (hit) {
                counters.tlb_exec_hits +|= 1;
            } else {
                counters.tlb_exec_misses +|= 1;
            },
        }
    }
};

test "read low ram and high ram ranges" {
    var low: [16]u8 = @splat(0);
    var ram: [16]u8 = @splat(0);
    var mem = MachineMemory{
        .low_ram = &low,
        .ram = &ram,
    };

    try mem.writeInt(u32, 0, 0x12345678);
    try std.testing.expectEqual(@as(u32, 0x12345678), try mem.readInt(u32, 0, .read));

    try mem.writeInt(u32, boot.ram_base_addr + 4, 0xabcdef01);
    try std.testing.expectEqual(@as(u32, 0xabcdef01), try mem.readInt(u32, boot.ram_base_addr + 4, .read));
}

test "route MMIO through device bus" {
    var bus = try devices.DeviceBus.init(std.testing.allocator, &.{4096}, &.{});
    defer bus.deinit(std.testing.allocator);
    var low: [16]u8 = @splat(0);
    var ram: [16]u8 = @splat(0);
    var mem = MachineMemory{
        .low_ram = &low,
        .ram = &ram,
        .devices = &bus,
    };

    try std.testing.expectEqual(@as(u32, 0x74726976), try mem.readInt(u32, boot.virtio_base_addr, .read));
    try mem.writeInt(u32, boot.virtio_base_addr + 0x030, 2);
    try mem.writeInt(u32, boot.virtio_base_addr + 0x038, 8);
    try std.testing.expectEqual(@as(u32, 8), try mem.readInt(u32, boot.virtio_base_addr + 0x038, .read));
}

test "MMIO writes surface device interrupt clear mask" {
    var bus = try devices.DeviceBus.init(std.testing.allocator, &.{4096}, &.{});
    defer bus.deinit(std.testing.allocator);
    var low: [16]u8 = @splat(0);
    var ram: [16]u8 = @splat(0);
    var mem = MachineMemory{
        .low_ram = &low,
        .ram = &ram,
        .devices = &bus,
    };

    const clear_mip = try mem.writeIntWithDeviceClear(u32, boot.clint_base_addr + 0x4000, 123);
    try std.testing.expectEqual(devices.mip_mtip, clear_mip);
}

test "64-bit MMIO accesses split into 32-bit device operations" {
    var bus = try devices.DeviceBus.init(std.testing.allocator, &.{4096}, &.{});
    defer bus.deinit(std.testing.allocator);
    var low: [16]u8 = @splat(0);
    var ram: [16]u8 = @splat(0);
    var mem = MachineMemory{
        .low_ram = &low,
        .ram = &ram,
        .devices = &bus,
    };

    bus.clint.rtc_ticks = 0x0000_0004_0000_0003;
    try std.testing.expectEqual(
        @as(u64, 0x0000_0004_0000_0003),
        try mem.readInt(u64, boot.clint_base_addr + 0xbff8, .read),
    );

    const clear_mip = try mem.writeIntWithDeviceClear(
        u64,
        boot.clint_base_addr + 0x4000,
        0x0000_0002_0000_0001,
    );
    try std.testing.expectEqual(devices.mip_mtip, clear_mip);
    try std.testing.expectEqual(@as(u64, 0x0000_0002_0000_0001), bus.clint.timecmp);
}
