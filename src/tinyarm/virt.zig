//! The `virt` machine: QEMU `virt`'s memory map with a GICv3, for guests that
//! bring their own loader (seL4 systems, bare-metal images). See
//! docs/VIRT.md.
//!
//!   0x0800_0000  GICv3 distributor        (gicv3.zig)
//!   0x080a_0000  GICv3 redistributors, 128 KiB per core
//!   0x0900_0000  PL011 UART 0, SPI 1      console channel 0
//!   0x0901_0000  PL031 RTC, SPI 2         (no alarm interrupt)
//!   0x0904_0000  PL011 UART 1, SPI 8      console channel 1, when `uarts` is 2
//!   0x0a00_0000  32 virtio-mmio transports, 0x200 bytes each, SPI 16+n
//!   0x4000_0000  RAM
//!
//! The addresses and interrupt numbers are QEMU's, so an image built for
//! `qemu-system-aarch64 -machine virt,gic-version=3` runs unchanged. What QEMU
//! has and this machine does not: flash, fw_cfg, PCIe, GPIO, the ITS, EL2/EL3,
//! and the device tree QEMU writes at the start of RAM.
const std = @import("std");
const boot = @import("boot.zig");
const config = @import("config.zig");
const devices = @import("devices.zig");

pub const uart0_base: u64 = 0x0900_0000;
pub const rtc_base: u64 = 0x0901_0000;
pub const uart1_base: u64 = 0x0904_0000;
pub const device_size: u64 = 0x1000;
pub const virtio_base: u64 = 0x0a00_0000;
pub const virtio_stride: u64 = 0x200;
pub const virtio_slots = config.virt_virtio_slots;
/// SPI number of transport 0 (INTID 48).
pub const virtio_irq: u32 = 16;
pub const uart_irqs = [config.max_uarts]u32{ 1, 8 };

/// ARM PrimeCell UART. The host side is two byte queues: what the guest
/// transmitted, which the device runtime takes in batches, and input waiting
/// for the guest to read it. The line settings are kept but mean nothing.
pub const Pl011 = struct {
    /// Bytes the guest may still have to read. Far more than the hardware's
    /// 16 entry FIFO, so a burst of input does not wait for the next hook;
    /// RXFF reads as on hardware, from 16 bytes up.
    pub const input_size = 4096;
    /// Transmitted bytes waiting for the runtime. When full, TXFF holds the
    /// guest back, as a slow line would.
    pub const output_size = 16 * 1024;
    const fifo_size = 16;

    const fr_cts: u32 = 1 << 0;
    const fr_rxfe: u32 = 1 << 4;
    const fr_txff: u32 = 1 << 5;
    const fr_rxff: u32 = 1 << 6;
    const fr_txfe: u32 = 1 << 7;
    const int_rx: u32 = 1 << 4;
    const int_tx: u32 = 1 << 5;
    const int_rt: u32 = 1 << 6;
    const int_mask: u32 = 0x7ff;
    const id = [8]u8{ 0x11, 0x10, 0x14, 0x00, 0x0d, 0xf0, 0x05, 0xb1 };

    input: [input_size]u8 = undefined,
    input_head: usize = 0,
    input_len: usize = 0,
    /// The host has more input than fitted.
    input_refused: bool = false,
    output: [output_size]u8 = undefined,
    output_len: usize = 0,
    /// When the runtime first saw an unfinished line (host nanoseconds).
    output_seen_ns: ?i96 = null,
    /// Transmit interrupt: raised when a byte left the FIFO, until cleared.
    tx_done: bool = false,
    ibrd: u32 = 0,
    fbrd: u32 = 0,
    lcr_h: u32 = 0,
    cr: u32 = 0x300,
    ifls: u32 = 0x12,
    imsc: u32 = 0,
    dmacr: u32 = 0,

    pub fn read(self: *Pl011, offset: u64) u32 {
        return switch (offset) {
            0x000 => self.takeInput(),
            0x018 => fr_cts |
                (if (self.input_len == 0) fr_rxfe else @as(u32, 0)) |
                (if (self.input_len >= fifo_size) fr_rxff else @as(u32, 0)) |
                (if (self.output_len == output_size) fr_txff else @as(u32, 0)) |
                (if (self.output_len == 0) fr_txfe else @as(u32, 0)),
            0x024 => self.ibrd,
            0x028 => self.fbrd,
            0x02c => self.lcr_h,
            0x030 => self.cr,
            0x034 => self.ifls,
            0x038 => self.imsc,
            0x03c => self.rawInterrupts(),
            0x040 => self.rawInterrupts() & self.imsc,
            0x048 => self.dmacr,
            0xfe0...0xffc => readId(&id, offset),
            else => 0,
        };
    }

    pub fn write(self: *Pl011, offset: u64, value: u32) void {
        switch (offset) {
            0x000 => {
                if (self.output_len == output_size) return; // overrun: lost
                self.output[self.output_len] = @truncate(value);
                self.output_len += 1;
                self.tx_done = true;
            },
            0x024 => self.ibrd = value & 0xffff,
            0x028 => self.fbrd = value & 0x3f,
            0x02c => self.lcr_h = value & 0xff,
            0x030 => self.cr = value & 0xff87,
            0x034 => self.ifls = value & 0x3f,
            0x038 => self.imsc = value & int_mask,
            0x044 => if (value & int_tx != 0) {
                self.tx_done = false;
            },
            0x048 => self.dmacr = value & 0x7,
            else => {},
        }
    }

    /// The receive interrupts follow the FIFO, not UARTICR: a driver that
    /// clears them and then reads only part of the input is told of the rest.
    fn rawInterrupts(self: *const Pl011) u32 {
        return (if (self.input_len > 0) int_rx | int_rt else @as(u32, 0)) |
            (if (self.tx_done) int_tx else @as(u32, 0));
    }

    /// The level of the UART's interrupt line.
    pub fn interruptLevel(self: *const Pl011) bool {
        return self.rawInterrupts() & self.imsc != 0;
    }

    fn takeInput(self: *Pl011) u32 {
        if (self.input_len == 0) return 0;
        const byte = self.input[self.input_head];
        self.input_head = (self.input_head + 1) % input_size;
        self.input_len -= 1;
        return byte;
    }

    /// Queues host bytes for the guest; returns how many fit.
    pub fn pushInput(self: *Pl011, bytes: []const u8) usize {
        const count = @min(bytes.len, input_size - self.input_len);
        for (bytes[0..count]) |byte| {
            self.input[(self.input_head + self.input_len) % input_size] = byte;
            self.input_len += 1;
        }
        return count;
    }

    pub fn pendingOutput(self: *const Pl011) []const u8 {
        return self.output[0..self.output_len];
    }

    pub fn clearOutput(self: *Pl011) void {
        self.output_len = 0;
        self.output_seen_ns = null;
    }
};

/// ARM PrimeCell real-time clock: seconds since 1970 (UTC) from the host's
/// clock, or from what the guest loaded. It has no alarm: RTCMR is kept, RTCRIS
/// stays 0.
pub const Pl031 = struct {
    const id = [8]u8{ 0x31, 0x10, 0x14, 0x00, 0x0d, 0xf0, 0x05, 0xb1 };

    /// What the guest loaded (RTCLR) minus the host's time then.
    offset: u32 = 0,
    load: u32 = 0,
    match: u32 = 0,
    imsc: u32 = 0,

    pub fn read(self: *const Pl031, offset: u64, host_seconds: u32) u32 {
        return switch (offset) {
            0x000 => host_seconds +% self.offset,
            0x004 => self.match,
            0x008 => self.load,
            0x00c => 1,
            0x010 => self.imsc,
            0xfe0...0xffc => readId(&id, offset),
            else => 0,
        };
    }

    pub fn write(self: *Pl031, offset: u64, value: u32, host_seconds: u32) void {
        switch (offset) {
            0x004 => self.match = value,
            0x008 => {
                self.load = value;
                self.offset = value -% host_seconds;
            },
            0x010 => self.imsc = value & 1,
            else => {},
        }
    }
};

/// PrimeCell identification registers 0xfe0..0xffc, one byte each.
fn readId(id: *const [8]u8, offset: u64) u32 {
    if (offset & 3 != 0) return 0;
    return id[@intCast((offset - 0xfe0) / 4)];
}

/// Gives every request a transport: the ones that name theirs first, then the
/// rest in order from the lowest free one.
pub fn assignSlots(requests: []const ?u8, assigned: []u8) !void {
    std.debug.assert(requests.len == assigned.len);
    var used: u32 = 0;
    for (requests, assigned) |request, *slot| {
        const wanted = request orelse continue;
        if (wanted >= virtio_slots) return error.InvalidVirtioSlot;
        const bit = @as(u32, 1) << @intCast(wanted);
        if (used & bit != 0) return error.VirtioSlotTaken;
        used |= bit;
        slot.* = wanted;
    }
    for (requests, assigned) |request, *slot| {
        if (request != null) continue;
        const free = @ctz(~used);
        if (free >= virtio_slots) return error.TooManyVirtioDevices;
        used |= @as(u32, 1) << @intCast(free);
        slot.* = @intCast(free);
    }
}

/// `len` bytes of guest RAM at guest-physical `addr`.
pub fn ramRange(ram: []u8, addr: u64, len: u64) ![]u8 {
    if (addr < boot.ram_base_addr) return error.AddressOutsideRam;
    const offset = addr - boot.ram_base_addr;
    if (offset > ram.len or len > ram.len - offset) return error.AddressOutsideRam;
    return ram[@intCast(offset)..][0..@intCast(len)];
}

/// Checks what the config places in RAM and stores its words.
pub fn storeWords(ram: []u8, words: []const config.Word) !void {
    for (words) |word| {
        const bytes = try ramRange(ram, word.addr, 4);
        std.mem.writeInt(u32, bytes[0..4], word.value, .little);
    }
}

pub fn checkDisplays(ram: []u8, displays: []const config.Display) !void {
    for (displays) |display| {
        _ = ramRange(ram, display.addr, display.size()) catch return error.DisplayOutsideRam;
        if (display.addr % 4 != 0 or display.rowBytes() % 4 != 0) return error.DisplayMisaligned;
        if (display.frame_addr != 0) {
            _ = ramRange(ram, display.frame_addr, 4) catch return error.DisplayOutsideRam;
            if (display.frame_addr % 4 != 0) return error.DisplayMisaligned;
        }
    }
}

test "a UART passes bytes both ways and signals input until it is read" {
    var uart: Pl011 = .{};
    try std.testing.expectEqual(@as(u32, 0x11), uart.read(0xfe0));
    try std.testing.expectEqual(@as(u32, 0xb1), uart.read(0xffc));
    try std.testing.expectEqual(Pl011.fr_rxfe | Pl011.fr_txfe | Pl011.fr_cts, uart.read(0x018));

    for ("ok") |byte| uart.write(0, byte);
    try std.testing.expectEqualStrings("ok", uart.pendingOutput());
    uart.write(0x038, Pl011.int_tx);
    try std.testing.expect(uart.interruptLevel());
    uart.write(0x044, Pl011.int_tx);
    try std.testing.expect(!uart.interruptLevel());
    uart.clearOutput();

    // Input that arrived before the interrupt was unmasked still signals.
    try std.testing.expectEqual(@as(usize, 2), uart.pushInput(&.{ 7, 8 }));
    try std.testing.expect(!uart.interruptLevel());
    uart.write(0x038, Pl011.int_rx);
    try std.testing.expect(uart.interruptLevel());
    // Clearing the interrupt first, as drivers do, does not lose the bytes.
    uart.write(0x044, Pl011.int_mask);
    try std.testing.expectEqual(@as(u32, 7), uart.read(0));
    try std.testing.expect(uart.interruptLevel());
    try std.testing.expectEqual(@as(u32, 8), uart.read(0));
    try std.testing.expect(!uart.interruptLevel());
    try std.testing.expect(uart.read(0x018) & Pl011.fr_rxfe != 0);
}

test "a full UART holds the guest back and refuses host input" {
    var uart: Pl011 = .{};
    for (0..Pl011.output_size) |_| uart.write(0, 'x');
    try std.testing.expect(uart.read(0x018) & Pl011.fr_txff != 0);
    uart.clearOutput();
    try std.testing.expect(uart.read(0x018) & Pl011.fr_txff == 0);

    const block: [1000]u8 = @splat(1);
    var queued: usize = 0;
    for (0..5) |_| queued += uart.pushInput(&block);
    try std.testing.expectEqual(@as(usize, Pl011.input_size), queued);
    try std.testing.expect(uart.read(0x018) & Pl011.fr_rxff != 0);
    // The ring wraps.
    for (0..10) |_| _ = uart.read(0);
    try std.testing.expectEqual(@as(usize, 2), uart.pushInput(&.{ 5, 6 }));
    for (0..Pl011.input_size - 10) |_| try std.testing.expectEqual(@as(u32, 1), uart.read(0));
    try std.testing.expectEqual(@as(u32, 5), uart.read(0));
    try std.testing.expectEqual(@as(u32, 6), uart.read(0));
}

test "the RTC follows the host clock from what the guest loads" {
    var rtc: Pl031 = .{};
    try std.testing.expectEqual(@as(u32, 1000), rtc.read(0, 1000));
    rtc.write(0x008, 5, 1000);
    try std.testing.expectEqual(@as(u32, 5), rtc.read(0, 1000));
    try std.testing.expectEqual(@as(u32, 65), rtc.read(0, 1060));
    try std.testing.expectEqual(@as(u32, 0x31), rtc.read(0xfe0, 0));
}

test "slots go to the devices that name them, the rest fill in" {
    var assigned: [4]u8 = undefined;
    try assignSlots(&.{ null, 0, 8, null }, &assigned);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 8, 2 }, &assigned);
    try std.testing.expectError(error.VirtioSlotTaken, assignSlots(&.{ 3, 3 }, assigned[0..2]));
}

test "words and displays must be in RAM" {
    var ram: [64]u8 = @splat(0);
    try storeWords(&ram, &.{.{ .addr = boot.ram_base_addr + 60, .value = 0x01020304 }});
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1 }, ram[60..]);
    try std.testing.expectError(error.AddressOutsideRam, storeWords(&ram, &.{.{ .addr = boot.ram_base_addr + 61, .value = 0 }}));
    try std.testing.expectError(error.AddressOutsideRam, storeWords(&ram, &.{.{ .addr = 0x1000, .value = 0 }}));
    try checkDisplays(&ram, &.{.{ .addr = boot.ram_base_addr, .width = 4, .height = 4 }});
    try std.testing.expectError(error.DisplayOutsideRam, checkDisplays(&ram, &.{.{ .addr = boot.ram_base_addr, .width = 4, .height = 5 }}));
}
