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
    /// Devices whose queues the host serves, and the address of the first one's
    /// record (host_device.zig); the others follow it.
    host_device_count: u32 = 0,
    _pad: u32 = 0,
    host_devices: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Display) == 32);
    std.debug.assert(@offsetOf(Info, "ram_addr") == 16);
    std.debug.assert(@offsetOf(Info, "displays") == 56);
    std.debug.assert(@offsetOf(Info, "host_device_count") == 120);
    std.debug.assert(@offsetOf(Info, "host_devices") == 128 and @sizeOf(Info) == 136);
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

/// The machine is about to free its RAM.
pub fn withdraw() void {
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
