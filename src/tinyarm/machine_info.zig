//! What a host needs to look into a running machine: where guest RAM is in the
//! host's memory and which framebuffers the config says the guest keeps there.
//! The host reads pixels (and whatever else it shares with the guest) in place;
//! TinyARM copies and draws nothing.
//!
//! Native embedders get it through tinyarm_machine_info (include/tinyarm.h). The
//! web build exports the same function: called before `_start`, it returns
//! an offset in the shared linear memory that stays valid. Look there for
//! `state` to become `running` (docs/VIRT.md).
const std = @import("std");
const builtin = @import("builtin");
const boot = @import("boot.zig");
const config = @import("config.zig");
const host_device = @import("host_device.zig");
const atomic64 = @import("atomic64.zig");

pub const magic: u32 = std.mem.readInt(u32, "TARM", .little);
pub const version: u32 = 1;

pub const State = struct {
    pub const none: u32 = 0;
    /// Guest RAM is loaded and stays where it is until `state` changes.
    pub const running: u32 = 1;
};

/// C layout: include/tinyarm.h, and web hosts read it at these offsets (docs/VIRT.md).
pub const Display = extern struct {
    /// Guest-physical address of the first pixel.
    addr: u64,
    /// Guest-physical address of a word that changes with each frame, or 0.
    frame_addr: u64,
    width: u32,
    height: u32,
    /// Bytes per row.
    stride: u32,
    /// DRM fourcc.
    format: u32,
};

pub const cores_magic: u32 = std.mem.readInt(u32, "TCPU", .little);
pub const max_cores = 16;

/// What a core has done since the machine started. The core itself writes it, every few
/// chunks of guest code and at each sleep, so it is never older than some milliseconds.
pub const Core = extern struct {
    /// Time asleep in WFI.
    idle_ns: atomic64.Value = .init(0),
    /// Guest instructions.
    insns: atomic64.Value = .init(0),
    sleeps: atomic64.Value = .init(0),
    /// 1 unless it sleeps or is off.
    active: u32 = 0,
    /// Regions of compiled code (web build).
    jit_blocks: u32 = 0,

    pub fn publish(self: *Core, now: struct { idle_ns: u64, insns: u64, sleeps: u64, active: bool, jit_blocks: u32 }) void {
        self.idle_ns.store(now.idle_ns, .monotonic);
        self.insns.store(now.insns, .monotonic);
        self.sleeps.store(now.sleeps, .monotonic);
        @atomicStore(u32, &self.active, @intFromBool(now.active), .monotonic);
        @atomicStore(u32, &self.jit_blocks, now.jit_blocks, .monotonic);
    }
};

pub const Info = extern struct {
    magic: u32 = magic,
    version: u32 = version,
    state: u32 = State.none,
    display_count: u32 = 0,
    /// Guest-physical start and size of RAM, and its address in host memory.
    ram_addr: u64 = 0,
    ram_size: u64 = 0,
    ram_host: u64 = 0,
    /// Web build: address of the word the boot core waits on when idle. Adding
    /// to it and notifying makes the machine look at its input at once instead
    /// of within 5 ms. 0 elsewhere.
    wake_host: u64 = 0,
    /// Web build: address of a byte that asks the machine to stop when set to 1,
    /// as tinyarm_request_stop does (wake it too). 0 elsewhere.
    stop_host: u64 = 0,
    displays: [config.max_displays]Display = @splat(std.mem.zeroes(Display)),
    /// `cores_magic` while `cores` is kept up to date, and how many of them there are.
    cores_magic: u32 = 0,
    core_count: u32 = 0,
    /// Devices whose queues the host serves: the address of the first one's
    /// record (host_device.zig), the others follow it, and their number.
    host_devices: u64 = 0,
    host_device_count: u32 = 0,
    _pad: u32 = 0,
    cores: [max_cores]Core = @splat(.{}),
};

comptime {
    std.debug.assert(@sizeOf(Display) == 32);
    std.debug.assert(@offsetOf(Info, "ram_addr") == 16);
    std.debug.assert(@offsetOf(Info, "displays") == 56);
    std.debug.assert(@offsetOf(Info, "cores_magic") == 120);
    std.debug.assert(@offsetOf(Info, "host_devices") == 128 and @offsetOf(Info, "host_device_count") == 136);
    std.debug.assert(@offsetOf(Info, "cores") == 144 and @sizeOf(Core) == 32);
}

var info: Info = .{};

pub fn get() callconv(.c) *const Info {
    return &info;
}

/// The machine's RAM is loaded: publish it.
pub fn publish(ram: []u8, displays: []const config.Display, hosts: []host_device.HostDevice, wake: ?*const u32, stop: ?*const u8) void {
    info.display_count = @intCast(displays.len);
    info.ram_addr = boot.ram_base_addr;
    info.ram_size = ram.len;
    info.ram_host = @intFromPtr(ram.ptr);
    info.wake_host = if (wake) |word| @intFromPtr(word) else 0;
    info.stop_host = if (stop) |byte| @intFromPtr(byte) else 0;
    for (displays, info.displays[0..displays.len]) |display, *out| out.* = .{
        .addr = display.addr,
        .frame_addr = display.frame_addr,
        .width = display.width,
        .height = display.height,
        .stride = @intCast(display.rowBytes()),
        .format = display.format,
    };
    info.host_device_count = @intCast(hosts.len);
    info.host_devices = if (hosts.len != 0) host_device.recordsAddress() else 0;
    host_device.publish(hosts);
    @atomicStore(u32, &info.state, State.running, .seq_cst);
}

/// The place of each core of a machine with `count` of them, from its start on.
pub fn publishCores(count: usize) []Core {
    const cores = info.cores[0..@min(count, max_cores)];
    @memset(cores, .{});
    info.core_count = @intCast(cores.len);
    @atomicStore(u32, &info.cores_magic, cores_magic, .release);
    return cores;
}

/// The machine is about to free its RAM.
pub fn withdraw() void {
    @atomicStore(u32, &info.cores_magic, 0, .release);
    @atomicStore(u32, &info.state, State.none, .seq_cst);
    host_device.withdraw();
}

test "published RAM and displays" {
    var ram: [4096]u8 = undefined;
    publish(&ram, &.{.{ .addr = boot.ram_base_addr, .width = 8, .height = 4, .frame_addr = boot.ram_base_addr + 128 }}, &.{}, null, null);
    defer withdraw();
    const seen = get();
    try std.testing.expectEqual(State.running, seen.state);
    try std.testing.expectEqual(@as(u64, ram.len), seen.ram_size);
    try std.testing.expectEqual(@as(u32, 1), seen.display_count);
    try std.testing.expectEqual(@as(u32, 32), seen.displays[0].stride);
    try std.testing.expectEqual(config.fourcc("XR24"), seen.displays[0].format);
    try std.testing.expectEqual(@as(u32, 0), seen.host_device_count);
}

test "published cores" {
    const cores = publishCores(max_cores + 1);
    try std.testing.expectEqual(@as(usize, max_cores), cores.len);
    cores[1].publish(.{ .idle_ns = 5_000_000, .insns = 1 << 40, .sleeps = 2, .active = true, .jit_blocks = 7 });
    const seen = get();
    try std.testing.expectEqual(cores_magic, seen.cores_magic);
    try std.testing.expectEqual(@as(u64, 1 << 40), seen.cores[1].insns.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), seen.cores[1].active);
    withdraw();
    try std.testing.expectEqual(@as(u32, 0), seen.cores_magic);
}
