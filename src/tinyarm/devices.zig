const std = @import("std");
const builtin = @import("builtin");
const boot = @import("boot.zig");
const config = @import("config.zig");
const gicv3 = @import("gicv3.zig");
const host_device = @import("host_device.zig");
const virt = @import("virt.zig");

pub const mip_ssip: u32 = 1 << 1;
pub const mip_msip: u32 = 1 << 3;
pub const mip_stip: u32 = 1 << 5;
pub const mip_mtip: u32 = 1 << 7;
pub const mip_seip: u32 = 1 << 9;
pub const mip_meip: u32 = 1 << 11;

pub const VirtioKind = enum {
    console,
    /// The multiport console: ports the host adds and removes at run time
    /// (virtio_runtime.zig, "Ports").
    ports,
    net,
    block,
    @"9p",
    /// Entropy source: the guest's buffers are filled with random bytes.
    rng,
};

pub const NetDeviceSpec = struct {
    mac: [6]u8,
};

pub const VirtioDevice = struct {
    /// Queues of the single-queue-set devices (console, net, block, 9p).
    pub const legacy_queue_count = 8;
    /// The multiport console's: a receive and a transmit queue per port, plus
    /// the control pair (2 and 3).
    pub const max_queue = 2 + 2 * @as(u32, config.max_ports);
    pub const default_queue_num = 16;
    pub const net_queue_num = 256;
    pub const ninep_queue_num = 256;
    /// What QEMU's virtio-mmio reports for every queue, so that a driver with
    /// a fixed queue size it accepts finds room on the `virt` machine too.
    pub const virt_queue_num = 1024;
    pub const config_space_size = 256;

    pub const Queue = struct {
        ready: u32 = 0,
        num: u32 = default_queue_num,
        num_max: u32 = default_queue_num,
        last_avail_idx: u16 = 0,
        desc_addr: u64 = 0,
        avail_addr: u64 = 0,
        used_addr: u64 = 0,
        manual_recv: bool = false,
    };

    kind: VirtioKind,
    irq_num: u32,
    int_status: u32 = 0,
    status: u32 = 0,
    device_features_sel: u32 = 0,
    driver_features_sel: u32 = 0,
    queue_sel: u32 = 0,
    /// Queues this device has; selecting another one reads as unavailable.
    queue_count: u32 = legacy_queue_count,
    queues: [max_queue]Queue = @splat(.{}),
    /// Largest queue offered, when not the kind's own; 0: that one.
    queue_num_max: u32 = 0,
    device_id: u32,
    vendor_id: u32 = 0xffff,
    device_features: u32 = 0,
    config_space: [config_space_size]u8 = @splat(0),

    pub fn console(irq_num: u32) VirtioDevice {
        var dev = VirtioDevice.init(.console, irq_num, 3);
        dev.device_features = 1 << 0;
        std.mem.writeInt(u16, dev.config_space[0..2], 80, .little);
        std.mem.writeInt(u16, dev.config_space[2..4], 25, .little);
        dev.configureQueues();
        return dev;
    }

    /// virtio-console feature bit: ports, a control queue pair.
    pub const console_f_multiport = 1;

    /// The multiport console with `port_count` ports (max_nr_ports). Its port
    /// N has queues 2N+2 (receive) and 2N+3 (transmit) for N >= 1, port 0
    /// queues 0 and 1, and the control messages go over queues 2 (to the
    /// guest) and 3 (from it). No port is a console (hvc): they show up as
    /// /dev/vportXpN, named by the host.
    pub fn ports(irq_num: u32, port_count: u8) VirtioDevice {
        var dev = VirtioDevice.init(.ports, irq_num, 3);
        dev.device_features = 1 << console_f_multiport;
        dev.queue_count = 2 + 2 * @as(u32, port_count);
        // struct virtio_console_config: cols, rows (unused), max_nr_ports.
        std.mem.writeInt(u32, dev.config_space[4..8], port_count, .little);
        dev.configureQueues();
        return dev;
    }

    /// The receive queue (device to driver) of port `port`.
    pub fn portReceiveQueue(port: u32) u32 {
        return if (port == 0) 0 else 2 * port + 2;
    }

    /// The transmit queue (driver to device) of port `port`.
    pub fn portTransmitQueue(port: u32) u32 {
        return if (port == 0) 1 else 2 * port + 3;
    }

    /// The port whose transmit queue is `queue_index`; null for the control
    /// queues and receive queues.
    pub fn portOfTransmitQueue(queue_index: u32) ?u32 {
        if (queue_index == 1) return 0;
        if (queue_index < 5 or queue_index % 2 == 0) return null;
        return (queue_index - 3) / 2;
    }

    pub const port_control_receive_queue = 2;
    pub const port_control_transmit_queue = 3;

    pub fn net(irq_num: u32, mac: [6]u8) VirtioDevice {
        var dev = VirtioDevice.init(.net, irq_num, 1);
        dev.device_features = 1 << 5;
        @memcpy(dev.config_space[0..6], &mac);
        dev.configureQueues();
        return dev;
    }

    pub fn block(irq_num: u32, byte_size: u64) VirtioDevice {
        var dev = VirtioDevice.init(.block, irq_num, 2);
        const sectors = byte_size / 512;
        std.mem.writeInt(u64, dev.config_space[0..8], sectors, .little);
        return dev;
    }

    pub fn rng(irq_num: u32) VirtioDevice {
        var dev = VirtioDevice.init(.rng, irq_num, 4);
        dev.queue_count = 1;
        return dev;
    }

    /// virtio-blk feature bits: a read-only disk, and a write cache the guest
    /// flushes (VIRTIO_BLK_T_FLUSH reaches the host file's fsync).
    pub const blk_f_ro = 5;
    pub const blk_f_flush = 9;

    /// virtio-blk feature bits and limits for discard and write-zeroes.
    pub const blk_f_discard = 13;
    pub const blk_f_write_zeroes = 14;
    /// Largest range per discard/write-zeroes segment: 2 GiB.
    pub const blk_max_discard_sectors: u32 = 1 << 22;
    pub const blk_max_discard_seg: u32 = 32;
    /// Discard granularity in sectors: 4 KiB, the block size the host's file
    /// systems (APFS, ext4) punch holes at.
    pub const blk_discard_sector_alignment: u32 = 8;

    /// Offers discard and write-zeroes on a block device. Only for writable
    /// drives: the host serves them by punching holes in the disk file.
    pub fn enableBlockDiscard(self: *VirtioDevice) void {
        std.debug.assert(self.kind == .block);
        self.device_features |= (1 << blk_f_discard) | (1 << blk_f_write_zeroes);
        // struct virtio_blk_config: max_discard_sectors at 36,
        // max_discard_seg 40, discard_sector_alignment 44,
        // max_write_zeroes_sectors 48, max_write_zeroes_seg 52,
        // write_zeroes_may_unmap 56.
        std.mem.writeInt(u32, self.config_space[36..40], blk_max_discard_sectors, .little);
        std.mem.writeInt(u32, self.config_space[40..44], blk_max_discard_seg, .little);
        std.mem.writeInt(u32, self.config_space[44..48], blk_discard_sector_alignment, .little);
        std.mem.writeInt(u32, self.config_space[48..52], blk_max_discard_sectors, .little);
        std.mem.writeInt(u32, self.config_space[52..56], blk_max_discard_seg, .little);
        self.config_space[56] = 1;
    }

    pub fn nineP(irq_num: u32, tag: []const u8) VirtioDevice {
        var dev = VirtioDevice.init(.@"9p", irq_num, 9);
        const len: u16 = @intCast(@min(tag.len, config_space_size - 2));
        std.mem.writeInt(u16, dev.config_space[0..2], len, .little);
        @memcpy(dev.config_space[2..][0..len], tag[0..len]);
        dev.device_features = 1 << 0;
        return dev;
    }

    fn init(kind: VirtioKind, irq_num: u32, device_id: u32) VirtioDevice {
        return .{
            .kind = kind,
            .irq_num = irq_num,
            .device_id = device_id,
        };
    }

    fn reset(self: *VirtioDevice) void {
        self.status = 0;
        self.queue_sel = 0;
        self.device_features_sel = 0;
        self.driver_features_sel = 0;
        self.int_status = 0;
        for (&self.queues) |*queue| {
            queue.* = .{};
        }
        self.configureQueues();
    }

    fn configureQueues(self: *VirtioDevice) void {
        switch (self.kind) {
            .console => self.queues[0].manual_recv = true,
            // Every even queue carries data to the guest: the ports' receive
            // queues and the control receive queue.
            .ports => {
                var index: u32 = 0;
                while (index < self.queue_count) : (index += 2) self.queues[index].manual_recv = true;
            },
            .net => {
                for (&self.queues) |*queue| {
                    queue.num = net_queue_num;
                    queue.num_max = net_queue_num;
                }
                self.queues[0].manual_recv = true;
            },
            .@"9p" => {
                for (&self.queues) |*queue| {
                    queue.num = ninep_queue_num;
                    queue.num_max = ninep_queue_num;
                }
            },
            else => {},
        }
        if (self.queue_num_max != 0) for (&self.queues) |*queue| {
            queue.num = self.queue_num_max;
            queue.num_max = self.queue_num_max;
        };
    }

    pub fn read(self: *VirtioDevice, offset: u64, size: AccessSize) u64 {
        if (offset >= 0x100) return self.readConfig(offset - 0x100, size);
        if (size != .u32) return 0;
        return switch (offset) {
            0x000 => 0x7472_6976,
            0x004 => 2,
            0x008 => self.device_id,
            0x00c => self.vendor_id,
            0x010 => switch (self.device_features_sel) {
                0 => self.device_features,
                1 => 1,
                else => 0,
            },
            0x014 => self.device_features_sel,
            0x030 => self.queue_sel,
            0x034 => if (self.selectedQueuePtr()) |queue| queue.num_max else 0,
            0x038 => if (self.selectedQueuePtr()) |queue| queue.num else 0,
            0x044 => if (self.selectedQueuePtr()) |queue| queue.ready else 0,
            0x060 => self.int_status,
            0x070 => self.status,
            0x080 => @as(u32, @truncate(self.selectedQueue().desc_addr)),
            0x084 => @as(u32, @truncate(self.selectedQueue().desc_addr >> 32)),
            0x090 => @as(u32, @truncate(self.selectedQueue().avail_addr)),
            0x094 => @as(u32, @truncate(self.selectedQueue().avail_addr >> 32)),
            0x0a0 => @as(u32, @truncate(self.selectedQueue().used_addr)),
            0x0a4 => @as(u32, @truncate(self.selectedQueue().used_addr >> 32)),
            0x0fc => 0,
            else => 0,
        };
    }

    pub fn write(self: *VirtioDevice, offset: u64, value: u64, size: AccessSize, plic: *Plic) ?u32 {
        if (offset >= 0x100) {
            self.writeConfig(offset - 0x100, value, size);
            return null;
        }
        if (size != .u32) return null;
        const val: u32 = @truncate(value);
        switch (offset) {
            0x014 => self.device_features_sel = val,
            0x020 => {},
            0x024 => self.driver_features_sel = val,
            0x030 => self.queue_sel = val,
            0x038 => if (self.selectedQueuePtr()) |queue| {
                if (std.math.isPowerOfTwo(val) and val > 0 and val <= queue.num_max) queue.num = val;
            },
            0x044 => if (self.selectedQueuePtr()) |queue| {
                queue.ready = val & 1;
            },
            0x050 => if (val < self.queue_count) return val,
            0x064 => {
                self.int_status &= ~val;
                if (self.int_status == 0) plic.setIrq(self.irq_num, false);
            },
            0x070 => {
                self.status = val;
                if (val == 0) {
                    plic.setIrq(self.irq_num, false);
                    self.reset();
                }
            },
            0x080 => if (self.selectedQueuePtr()) |queue| setLow32(&queue.desc_addr, val),
            0x084 => if (self.selectedQueuePtr()) |queue| setHigh32(&queue.desc_addr, val),
            0x090 => if (self.selectedQueuePtr()) |queue| setLow32(&queue.avail_addr, val),
            0x094 => if (self.selectedQueuePtr()) |queue| setHigh32(&queue.avail_addr, val),
            0x0a0 => if (self.selectedQueuePtr()) |queue| setLow32(&queue.used_addr, val),
            0x0a4 => if (self.selectedQueuePtr()) |queue| setHigh32(&queue.used_addr, val),
            else => {},
        }
        return null;
    }

    pub fn raiseUsedBufferInterrupt(self: *VirtioDevice, plic: *Plic) void {
        self.int_status |= 1;
        plic.setIrq(self.irq_num, true);
    }

    /// The selected queue; an unavailable one (past queue_count) reads as
    /// all zeros (QueueNumMax 0 tells the driver it does not exist).
    fn selectedQueue(self: *VirtioDevice) Queue {
        const queue = self.selectedQueuePtr() orelse return .{ .num = 0, .num_max = 0 };
        return queue.*;
    }

    fn selectedQueuePtr(self: *VirtioDevice) ?*Queue {
        if (self.queue_sel >= self.queue_count) return null;
        return &self.queues[@intCast(self.queue_sel)];
    }

    fn readConfig(self: *VirtioDevice, offset: u64, size: AccessSize) u64 {
        const off: usize = @intCast(offset);
        if (off + size.bytes() > self.config_space.len) return 0;
        return readLittle(self.config_space[off..][0..size.bytes()]);
    }

    fn writeConfig(self: *VirtioDevice, offset: u64, value: u64, size: AccessSize) void {
        const off: usize = @intCast(offset);
        if (off + size.bytes() > self.config_space.len) return;
        writeLittle(self.config_space[off..][0..size.bytes()], value);
    }
};

pub const Htif = struct {
    tohost: u64 = 0,
    fromhost: u64 = 0,
    power_down: bool = false,
    console_log: [1024]u8 = @splat(0),
    console_log_len: usize = 0,

    pub fn read(self: *Htif, offset: u64, size: AccessSize) u64 {
        if (size == .u64) {
            return switch (offset) {
                0 => self.tohost,
                8 => self.fromhost,
                else => 0,
            };
        }
        if (size != .u32) return 0;
        return switch (offset) {
            0 => @as(u32, @truncate(self.tohost)),
            4 => @as(u32, @truncate(self.tohost >> 32)),
            8 => @as(u32, @truncate(self.fromhost)),
            12 => @as(u32, @truncate(self.fromhost >> 32)),
            else => 0,
        };
    }

    pub fn write(self: *Htif, offset: u64, value: u64, size: AccessSize) void {
        if (size == .u64) {
            switch (offset) {
                0 => {
                    self.tohost = value;
                    self.handleCommand();
                },
                8 => self.fromhost = value,
                else => {},
            }
            return;
        }
        if (size != .u32) return;
        const val: u32 = @truncate(value);
        switch (offset) {
            0 => self.tohost = (self.tohost & ~@as(u64, 0xffff_ffff)) | val,
            4 => {
                self.tohost = (self.tohost & 0xffff_ffff) | (@as(u64, val) << 32);
                self.handleCommand();
            },
            8 => self.fromhost = (self.fromhost & ~@as(u64, 0xffff_ffff)) | val,
            12 => self.fromhost = (self.fromhost & 0xffff_ffff) | (@as(u64, val) << 32),
            else => {},
        }
    }

    fn handleCommand(self: *Htif) void {
        const device = self.tohost >> 56;
        const cmd = (self.tohost >> 48) & 0xff;
        if (self.tohost == 1) {
            self.power_down = true;
        } else if (device == 1 and cmd == 1) {
            self.appendConsoleByte(@truncate(self.tohost));
            self.tohost = 0;
            self.fromhost = (device << 56) | (cmd << 48);
        } else if (device == 1 and cmd == 0) {
            self.tohost = 0;
        }
    }

    pub fn pendingConsole(self: *Htif) []const u8 {
        return self.console_log[0..self.console_log_len];
    }

    pub fn clearConsole(self: *Htif) void {
        self.console_log_len = 0;
    }

    fn appendConsoleByte(self: *Htif, byte: u8) void {
        if (self.console_log_len < self.console_log.len) {
            self.console_log[self.console_log_len] = byte;
            self.console_log_len += 1;
        }
    }
};

pub const Clint = struct {
    const rtc_freq: u64 = 10_000_000;
    const rtc_freq_div: u64 = 16;
    const ns_per_tick: u64 = std.time.ns_per_s / rtc_freq;
    const real_time_refresh_period: u64 = 4096;

    rtc_ticks: u64 = 0,
    timecmp: u64 = std.math.maxInt(u64),
    real_time_start_ns: ?i128 = null,
    real_time_last_refresh_insn: u64 = std.math.maxInt(u64),
    debug_timecmp_log_remaining: u32 = 0,

    pub fn initRealTime() Clint {
        return .{ .real_time_start_ns = hostMonotonicNanos() };
    }

    pub fn refresh(self: *Clint, insn_counter: u64) void {
        if (self.real_time_start_ns) |start_ns| {
            if (insn_counter != 0 and
                self.real_time_last_refresh_insn != std.math.maxInt(u64) and
                insn_counter -% self.real_time_last_refresh_insn < real_time_refresh_period)
            {
                return;
            }
            const now_ns = hostMonotonicNanos() orelse return;
            const elapsed_ns = now_ns - start_ns;
            self.rtc_ticks = if (elapsed_ns <= 0) 0 else @intCast(@divTrunc(elapsed_ns, @as(i128, ns_per_tick)));
            self.real_time_last_refresh_insn = insn_counter;
        } else {
            self.rtc_ticks = insn_counter / rtc_freq_div;
        }
    }

    pub fn isRealTime(self: Clint) bool {
        return self.real_time_start_ns != null;
    }

    pub fn instructionCounterForTick(self: Clint, tick: u64) u64 {
        _ = self;
        return tick *| rtc_freq_div;
    }

    pub fn sleepUntilTimerDue(self: *Clint, max_ns: u64) void {
        if (!self.isRealTime() or self.timecmp == std.math.maxInt(u64) or max_ns == 0) return;
        self.refresh(0);
        if (self.rtc_ticks >= self.timecmp) return;

        const missing_ticks = self.timecmp - self.rtc_ticks;
        const sleep_ns = if (missing_ticks > max_ns / ns_per_tick) max_ns else missing_ticks * ns_per_tick;
        hostSleepNanos(sleep_ns);
        self.refresh(0);
    }

    pub fn read(self: *Clint, offset: u64, size: AccessSize) u64 {
        if (size != .u32) return 0;
        return switch (offset) {
            0xbff8 => @as(u32, @truncate(self.rtc_ticks)),
            0xbffc => @as(u32, @truncate(self.rtc_ticks >> 32)),
            0x4000 => @as(u32, @truncate(self.timecmp)),
            0x4004 => @as(u32, @truncate(self.timecmp >> 32)),
            else => 0,
        };
    }

    pub fn write(self: *Clint, offset: u64, value: u64, size: AccessSize) u32 {
        if (size != .u32) return 0;
        const val: u32 = @truncate(value);
        switch (offset) {
            0x4000 => self.timecmp = (self.timecmp & ~@as(u64, 0xffff_ffff)) | val,
            0x4004 => self.timecmp = (self.timecmp & 0xffff_ffff) | (@as(u64, val) << 32),
            else => return 0,
        }
        if (self.debug_timecmp_log_remaining > 0) {
            self.debug_timecmp_log_remaining -= 1;
            std.debug.print(
                "tinyarm debug: clint_timecmp_write offset=0x{x} value=0x{x} timecmp={d} rtc={d}\n",
                .{ offset, val, self.timecmp, self.rtc_ticks },
            );
        }
        return mip_mtip;
    }

    pub fn pendingMip(self: Clint) u32 {
        return if (self.rtc_ticks >= self.timecmp) mip_mtip else 0;
    }
};

fn hostMonotonicNanos() ?i128 {
    if (builtin.target.os.tag == .linux) {
        var ts: std.os.linux.timespec = undefined;
        if (std.os.linux.clock_gettime(.MONOTONIC, &ts) != 0) return null;
        return @as(i128, @intCast(ts.sec)) * @as(i128, std.time.ns_per_s) + @as(i128, @intCast(ts.nsec));
    }
    return null;
}

fn hostSleepNanos(ns: u64) void {
    if (ns == 0) return;
    if (builtin.target.os.tag == .linux) {
        const sec = ns / std.time.ns_per_s;
        const nsec = ns % std.time.ns_per_s;
        var req: std.os.linux.timespec = .{
            .sec = @intCast(sec),
            .nsec = @intCast(nsec),
        };
        _ = std.os.linux.nanosleep(&req, null);
    }
}

pub const Plic = struct {
    pending_irq: u32 = 0,
    served_irq: u32 = 0,

    const hart_base = 0x200000;

    pub fn read(self: *Plic, offset: u64, size: AccessSize) u64 {
        if (size != .u32) return 0;
        return switch (offset) {
            hart_base => 0,
            hart_base + 4 => self.claim(),
            else => 0,
        };
    }

    pub fn write(self: *Plic, offset: u64, value: u64, size: AccessSize) void {
        if (size != .u32) return;
        if (offset == hart_base + 4) {
            const irq = @as(u32, @truncate(value));
            if (irq > 0 and irq <= 32) {
                self.served_irq &= ~(@as(u32, 1) << @intCast(irq - 1));
            }
        }
    }

    pub fn setIrq(self: *Plic, irq_num: u32, state: bool) void {
        if (irq_num == 0 or irq_num > 32) return;
        const mask = @as(u32, 1) << @intCast(irq_num - 1);
        if (state) {
            self.pending_irq |= mask;
        } else {
            self.pending_irq &= ~mask;
        }
    }

    pub fn pendingMip(self: Plic) u32 {
        return if ((self.pending_irq & ~self.served_irq) != 0) mip_meip | mip_seip else 0;
    }

    fn claim(self: *Plic) u32 {
        const mask = self.pending_irq & ~self.served_irq;
        if (mask == 0) return 0;
        const bit_index: u5 = @intCast(@ctz(mask));
        self.served_irq |= @as(u32, 1) << bit_index;
        return @as(u32, bit_index) + 1;
    }
};

/// GICv2 interrupt lines: SGIs/PPIs (0..31) plus 96 SPIs, enough for 16
/// consoles, the multiport console, a NIC, 4 drives and 3 9p devices from
/// SPI 16 up.
pub const gic_irq_words = 4;
pub const gic_max_irqs = gic_irq_words * 32;

pub const Gic = struct {
    dist_ctlr: u32 = 0,
    cpu_ctlr: u32 = 0,
    pmr: u32 = 0xff,
    enabled: [gic_irq_words]u32 = @splat(0),
    pending: [gic_irq_words]u32 = @splat(0),
    active: [gic_irq_words]u32 = @splat(0),

    pub fn readDist(self: *Gic, offset: u64, size: AccessSize) u64 {
        return self.readRegister(offset, size, readDist32);
    }

    pub fn writeDist(self: *Gic, offset: u64, value: u64, size: AccessSize) void {
        self.writeRegister(offset, value, size, writeDist32);
    }

    pub fn readCpu(self: *Gic, offset: u64, size: AccessSize) u64 {
        return self.readRegister(offset, size, readCpu32);
    }

    pub fn writeCpu(self: *Gic, offset: u64, value: u64, size: AccessSize) void {
        self.writeRegister(offset, value, size, writeCpu32);
    }

    fn readRegister(
        self: *Gic,
        offset: u64,
        size: AccessSize,
        comptime reader: fn (*Gic, u64) u32,
    ) u64 {
        const aligned = offset & ~@as(u64, 3);
        const shift: u5 = @intCast((offset & 3) * 8);
        const raw = reader(self, aligned) >> shift;
        return raw & maskForAccess(size);
    }

    fn writeRegister(
        self: *Gic,
        offset: u64,
        value: u64,
        size: AccessSize,
        comptime writer: fn (*Gic, u64, u32) void,
    ) void {
        if (size == .u32 and (offset & 3) == 0) {
            writer(self, offset, @truncate(value));
        }
    }

    fn readDist32(self: *Gic, offset: u64) u32 {
        if (offset >= 0x100 and offset < 0x100 + 4 * gic_irq_words) {
            return self.enabled[@intCast((offset - 0x100) / 4)];
        }
        if (offset >= 0x180 and offset < 0x180 + 4 * gic_irq_words) {
            return self.enabled[@intCast((offset - 0x180) / 4)];
        }
        if (offset >= 0x200 and offset < 0x200 + 4 * gic_irq_words) {
            return self.pending[@intCast((offset - 0x200) / 4)];
        }
        if (offset >= 0x280 and offset < 0x280 + 4 * gic_irq_words) {
            return self.pending[@intCast((offset - 0x280) / 4)];
        }
        if (offset >= 0x300 and offset < 0x300 + 4 * gic_irq_words) {
            return self.active[@intCast((offset - 0x300) / 4)];
        }
        if (offset >= 0x400 and offset < 0x800) return 0xa0a0_a0a0;
        if (offset >= 0x800 and offset < 0xc00) return 0x0101_0101;
        if (offset >= 0xc00 and offset < 0xd00) return 0;
        return switch (offset) {
            0x000 => self.dist_ctlr,
            0x004 => gic_irq_words - 1, // ITLinesNumber: 32 * (N + 1) lines
            0x008 => 0x0102_043b,
            0xf00 => 0,
            0xfe8 => 0x20,
            else => 0,
        };
    }

    fn writeDist32(self: *Gic, offset: u64, value: u32) void {
        if (offset >= 0x100 and offset < 0x100 + 4 * gic_irq_words) {
            self.enabled[@intCast((offset - 0x100) / 4)] |= value;
            return;
        }
        if (offset >= 0x180 and offset < 0x180 + 4 * gic_irq_words) {
            self.enabled[@intCast((offset - 0x180) / 4)] &= ~value;
            return;
        }
        if (offset >= 0x200 and offset < 0x200 + 4 * gic_irq_words) {
            self.pending[@intCast((offset - 0x200) / 4)] |= value;
            return;
        }
        if (offset >= 0x280 and offset < 0x280 + 4 * gic_irq_words) {
            self.pending[@intCast((offset - 0x280) / 4)] &= ~value;
            return;
        }
        switch (offset) {
            0x000 => self.dist_ctlr = value & 1,
            0xf00 => self.writeSgir(value),
            else => {},
        }
    }

    fn writeSgir(self: *Gic, value: u32) void {
        const intid = value & 0xf;
        const target_list = (value >> 16) & 0xff;
        const target_filter = (value >> 24) & 0x3;

        const targets_self = switch (target_filter) {
            0 => (target_list & 0x1) != 0,
            1 => false,
            2 => true,
            else => false,
        };
        if (!targets_self) return;

        self.setIrq(intid, true);
    }

    fn readCpu32(self: *Gic, offset: u64) u32 {
        return switch (offset) {
            0x000 => self.cpu_ctlr,
            0x004 => self.pmr,
            0x008 => 0,
            0x00c => self.claim(),
            0x014 => 0,
            0x018 => self.peek(),
            0x0fc => 0x0202_143b,
            else => 0,
        };
    }

    fn writeCpu32(self: *Gic, offset: u64, value: u32) void {
        switch (offset) {
            0x000 => self.cpu_ctlr = value & 1,
            0x004 => self.pmr = value & 0xff,
            0x010 => self.complete(value),
            else => {},
        }
    }

    pub fn setIrq(self: *Gic, intid: u32, state: bool) void {
        if (intid >= gic_max_irqs) return;
        const index: usize = @intCast(intid / 32);
        const mask = @as(u32, 1) << @intCast(intid % 32);
        if (state) {
            self.pending[index] |= mask;
        } else {
            self.pending[index] &= ~mask;
        }
    }

    pub fn hasPendingEnabled(self: Gic) bool {
        if ((self.dist_ctlr & 1) == 0 or (self.cpu_ctlr & 1) == 0) return false;
        for (0..gic_irq_words) |index| {
            if ((self.pending[index] & self.enabled[index] & ~self.active[index]) != 0) return true;
        }
        return false;
    }

    fn claim(self: *Gic) u32 {
        if (!self.hasPendingEnabled()) return 1023;
        for (0..gic_irq_words) |index| {
            const mask = self.pending[index] & self.enabled[index] & ~self.active[index];
            if (mask == 0) continue;
            const bit: u5 = @intCast(@ctz(mask));
            const bit_mask = @as(u32, 1) << bit;
            self.pending[index] &= ~bit_mask;
            self.active[index] |= bit_mask;
            return @as(u32, @intCast(index * 32)) + bit;
        }
        return 1023;
    }

    fn peek(self: Gic) u32 {
        if (!self.hasPendingEnabled()) return 1023;
        for (0..gic_irq_words) |index| {
            const mask = self.pending[index] & self.enabled[index] & ~self.active[index];
            if (mask != 0) return @as(u32, @intCast(index * 32)) + @as(u32, @intCast(@ctz(mask)));
        }
        return 1023;
    }

    fn complete(self: *Gic, value: u32) void {
        const intid = value & 0x3ff;
        if (intid >= gic_max_irqs) return;
        const index: usize = @intCast(intid / 32);
        const mask = @as(u32, 1) << @intCast(intid % 32);
        self.active[index] &= ~mask;
    }
};

pub const VirtioNotify = struct {
    virtio_index: usize,
    queue_index: u32,
};

pub const DeviceBus = struct {
    htif: Htif = .{},
    clint: Clint = .{},
    plic: Plic = .{},
    gic: Gic = .{},
    virtio: []VirtioDevice,
    pending_notifies: [64]VirtioNotify = @splat(.{ .virtio_index = 0, .queue_index = 0 }),
    pending_notify_head: usize = 0,
    pending_notify_len: usize = 0,
    /// Multi-core machines (smp.zig): the GICv3 replaces `gic`, MMIO from
    /// any core and the device runtime take `device_mutex`, and a virtqueue
    /// notify wakes the boot core, which services the devices.
    gic3: ?*gicv3.Gic3 = null,
    smp_io: ?std.Io = null,
    device_mutex: std.Io.Mutex = .init,
    notify_kick: ?gicv3.Kick = null,
    /// The `virt` machine (virt.zig): its UARTs and clock, and the virtio
    /// device in each transport. Null: the Linux machine's layout below.
    virt_devices: ?*VirtDevices = null,
    /// A device has work for the runtime that is not a virtqueue notify
    /// (output in a UART). Cleared when the runtime looks.
    host_work: std.atomic.Value(bool) = .init(false),
    /// The `virt` machine's devices whose queues the host serves. They take no
    /// device lock and need no boot core.
    hosts: []host_device.HostDevice = &.{},
    host_wake: ?HostWake = null,

    /// Web build: the words that a host changes to have core `cpu` look.
    pub const HostWake = struct {
        context: *anyopaque,
        words: *const fn (context: *anyopaque, cpu: u32) host_device.WakeWords,
    };

    pub const VirtDevices = struct {
        io: std.Io,
        uarts: [config.max_uarts]virt.Pl011,
        uart_count: u8,
        rtc: virt.Pl031 = .{},
        /// Index into `virtio` of the device in each transport.
        slots: [virt.virtio_slots]?u8 = @splat(null),
        /// Likewise into `hosts`.
        host_slots: [virt.virtio_slots]?u8 = @splat(null),

        fn hostSeconds(self: *const VirtDevices) u32 {
            const seconds = std.Io.Timestamp.now(self.io, .real).toSeconds();
            return @truncate(@as(u64, @bitCast(seconds)));
        }
    };

    /// One virtio device of the `virt` machine.
    pub const VirtSpec = struct {
        slot: ?u8,
        kind: union(enum) {
            block: struct { size: u64, writable: bool },
            net: NetDeviceSpec,
            rng,
            host: config.HostDevice,
        },
    };

    /// The devices of the `virt` machine. `virtio` and `hosts` are in the order of `specs`.
    pub fn initVirt(allocator: std.mem.Allocator, io: std.Io, uart_count: u8, specs: []const VirtSpec) !DeviceBus {
        std.debug.assert(uart_count <= config.max_uarts);
        if (specs.len > virt.virtio_slots) return error.TooManyVirtioDevices;
        var requests: [virt.virtio_slots]?u8 = undefined;
        var assigned: [virt.virtio_slots]u8 = undefined;
        for (specs, 0..) |spec, index| requests[index] = spec.slot;
        try virt.assignSlots(requests[0..specs.len], assigned[0..specs.len]);

        var host_count: usize = 0;
        for (specs) |spec| host_count += @intFromBool(spec.kind == .host);
        const hosts = try allocator.alloc(host_device.HostDevice, host_count);
        errdefer allocator.free(hosts);
        const virtio = try allocator.alloc(VirtioDevice, specs.len - host_count);
        errdefer allocator.free(virtio);
        const machine = try allocator.create(VirtDevices);
        errdefer allocator.destroy(machine);
        const output = try allocator.alloc([virt.Pl011.output_size]u8, config.max_uarts);
        machine.* = .{ .io = io, .uart_count = uart_count, .uarts = undefined };
        for (&machine.uarts, output) |*uart, *bytes| uart.* = .{ .output = bytes };
        var index: usize = 0;
        host_count = 0;
        for (specs, assigned[0..specs.len]) |spec, slot| {
            const irq = virt.virtio_irq + slot;
            if (spec.kind == .host) {
                hosts[host_count] = .init(io, host_count, 32 + irq, spec.kind.host);
                machine.host_slots[slot] = @intCast(host_count);
                host_count += 1;
                continue;
            }
            const dev = &virtio[index];
            dev.* = switch (spec.kind) {
                .block => |block| blk: {
                    var disk = VirtioDevice.block(irq, block.size);
                    disk.device_features |= if (block.writable) 1 << VirtioDevice.blk_f_flush else 1 << VirtioDevice.blk_f_ro;
                    break :blk disk;
                },
                .net => |net| VirtioDevice.net(irq, net.mac),
                .rng => VirtioDevice.rng(irq),
                .host => unreachable,
            };
            dev.queue_num_max = VirtioDevice.virt_queue_num;
            dev.configureQueues();
            machine.slots[slot] = @intCast(index);
            index += 1;
        }
        return .{ .virtio = virtio, .virt_devices = machine, .hosts = hosts };
    }

    /// The console devices: `count` single-port consoles (hvc0..), then the
    /// multiport console when `ports` > 0 (boot.RuntimeDevices, the config).
    pub const Consoles = struct {
        count: u8 = config.default_console_devices,
        ports: u8 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, drive_sizes: []const u64, net_devices: []const NetDeviceSpec) !DeviceBus {
        return initWithConsoles(allocator, .{}, drive_sizes, net_devices);
    }

    pub fn initWithConsoles(allocator: std.mem.Allocator, consoles: Consoles, drive_sizes: []const u64, net_devices: []const NetDeviceSpec) !DeviceBus {
        var devices: std.ArrayList(VirtioDevice) = .empty;
        errdefer devices.deinit(allocator);

        var irq: u32 = boot.virtio_irq;
        var i: usize = 0;
        while (i < consoles.count) : (i += 1) {
            try devices.append(allocator, VirtioDevice.console(irq));
            irq += 1;
        }
        if (consoles.ports > 0) {
            try devices.append(allocator, VirtioDevice.ports(irq, consoles.ports));
            irq += 1;
        }
        for (net_devices) |net_device| {
            try devices.append(allocator, VirtioDevice.net(irq, net_device.mac));
            irq += 1;
        }
        for (drive_sizes) |drive_size| {
            try devices.append(allocator, VirtioDevice.block(irq, drive_size));
            irq += 1;
        }
        for (&[_][]const u8{ "wasi0", "wasi1", "wasi2" }) |tag| {
            try devices.append(allocator, VirtioDevice.nineP(irq, tag));
            irq += 1;
        }

        return .{
            .clint = Clint.initRealTime(),
            .virtio = try devices.toOwnedSlice(allocator),
        };
    }

    pub fn deinit(self: *DeviceBus, allocator: std.mem.Allocator) void {
        allocator.free(self.virtio);
        allocator.free(self.hosts);
        const machine = self.virt_devices orelse return;
        const output: *[config.max_uarts][virt.Pl011.output_size]u8 = @ptrCast(machine.uarts[0].output);
        allocator.free(output[0..]);
        allocator.destroy(machine);
    }

    /// The UARTs of the `virt` machine, console channels 0 and up.
    pub fn uarts(self: *const DeviceBus) []virt.Pl011 {
        const machine = self.virt_devices orelse return &.{};
        return machine.uarts[0..machine.uart_count];
    }

    /// Queues host input for UART `index` and raises its interrupt; returns how
    /// many bytes fit.
    pub fn uartInput(self: *DeviceBus, index: usize, bytes: []const u8) usize {
        const uart = &self.uarts()[index];
        const count = uart.pushInput(bytes);
        uart.input_refused = count < bytes.len;
        self.syncUartIrq(index);
        return count;
    }

    /// Empties UART `index` of what the runtime has passed on; its transmit
    /// interrupt may have waited for the room.
    pub fn uartOutputTaken(self: *DeviceBus, index: usize) void {
        self.uarts()[index].clearOutput();
        self.syncUartIrq(index);
    }

    /// Saved machines (snapshot.zig): what the `virt` machine has besides `virtio` and the
    /// GIC. The transports are where the config says, as when the machine was saved.
    pub fn writeVirtState(self: *DeviceBus, w: *std.Io.Writer) !void {
        const machine = self.virt_devices.?;
        try w.writeByte(machine.uart_count);
        for (self.uarts()) |*uart| try uart.writeState(w);
        inline for (saved_rtc) |name| try w.writeInt(u32, @field(machine.rtc, name), .little);
        try w.writeByte(@intCast(self.hosts.len));
        for (self.hosts) |*host| try host.writeState(w);
    }

    /// After the GIC and `virtio`: the levels of the interrupt lines are in the GIC.
    pub fn readVirtState(self: *DeviceBus, r: *std.Io.Reader) !void {
        const machine = self.virt_devices.?;
        if (try r.takeByte() != machine.uart_count) return error.SnapshotDeviceMismatch;
        for (self.uarts()) |*uart| try uart.readState(r);
        inline for (saved_rtc) |name| @field(machine.rtc, name) = try r.takeInt(u32, .little);
        if (try r.takeByte() != self.hosts.len) return error.SnapshotDeviceMismatch;
        for (self.hosts) |*host| try host.readState(r);
        self.routeHosts();
        self.host_work.store(true, .seq_cst);
    }

    const saved_rtc = .{ "offset", "load", "match", "imsc" };

    fn syncUartIrq(self: *DeviceBus, index: usize) void {
        self.setSpi(virt.uart_irqs[index], self.uarts()[index].interruptLevel());
    }

    /// Sets the line of shared peripheral interrupt `spi` (INTID 32 + spi).
    fn setSpi(self: *DeviceBus, spi: u32, level: bool) void {
        if (self.gic3) |gic| return gic.setSpiLevel(32 + spi, level);
        self.gic.setIrq(32 + spi, level);
    }

    fn virtDevice(addr: u64, base: u64) ?u64 {
        if (addr < base or addr >= base + virt.device_size) return null;
        return addr - base;
    }

    fn readVirt(self: *DeviceBus, machine: *VirtDevices, addr: u64, size: AccessSize) ?u64 {
        // PrimeCell registers are 32 bits wide; narrower reads get their part.
        const shift: u5 = @intCast((addr & 3) * 8);
        for ([_]u64{ virt.uart0_base, virt.uart1_base }, 0..) |base, index| {
            const offset = virtDevice(addr, base) orelse continue;
            if (index >= machine.uart_count) return null;
            const uart = &machine.uarts[index];
            const value = uart.read(offset & ~@as(u64, 3));
            if (offset < 4) {
                self.syncUartIrq(index);
                // The host has more input than fitted: fetch it before this runs out.
                if (uart.input_refused and uart.input_len <= virt.Pl011.input_size / 2) self.host_work.store(true, .seq_cst);
            }
            return (value >> shift) & maskForAccess(size);
        }
        if (virtDevice(addr, virt.rtc_base)) |offset| {
            return (machine.rtc.read(offset & ~@as(u64, 3), machine.hostSeconds()) >> shift) & maskForAccess(size);
        }
        const transport = virtTransport(addr) orelse return null;
        if (machine.slots[transport.slot]) |index| return self.virtio[index].read(transport.offset, size);
        // An empty transport identifies itself with device ID 0, as on QEMU.
        if (size != .u32) return 0;
        return switch (transport.offset) {
            0x000 => 0x7472_6976,
            0x004 => 2,
            else => 0,
        };
    }

    fn writeVirt(self: *DeviceBus, machine: *VirtDevices, addr: u64, value: u64, size: AccessSize) ?u32 {
        for ([_]u64{ virt.uart0_base, virt.uart1_base }, 0..) |base, index| {
            const offset = virtDevice(addr, base) orelse continue;
            if (index >= machine.uart_count) return null;
            if (offset & 3 != 0) return 0;
            const uart = &machine.uarts[index];
            const was_empty = uart.output_len == 0;
            uart.write(offset, @truncate(value & maskForAccess(size)));
            if (was_empty and uart.output_len != 0) self.host_work.store(true, .seq_cst);
            self.syncUartIrq(index);
            return 0;
        }
        if (virtDevice(addr, virt.rtc_base)) |offset| {
            if (offset & 3 == 0) machine.rtc.write(offset, @truncate(value), machine.hostSeconds());
            return 0;
        }
        const transport = virtTransport(addr) orelse return null;
        const index = machine.slots[transport.slot] orelse return 0;
        self.writeVirtio(index, transport.offset, value, size);
        return 0;
    }

    fn virtTransport(addr: u64) ?struct { slot: usize, offset: u64 } {
        if (addr < virt.virtio_base or addr >= virt.virtio_base + virt.virtio_slots * virt.virtio_stride) return null;
        const delta = addr - virt.virtio_base;
        return .{ .slot = @intCast(delta / virt.virtio_stride), .offset = delta % virt.virtio_stride };
    }

    /// The device in the transport at `addr` that the host serves, and the register.
    fn hostAt(self: *DeviceBus, addr: u64) ?struct { device: *host_device.HostDevice, offset: u64 } {
        const transport = virtTransport(addr) orelse return null;
        const index = self.virt_devices.?.host_slots[transport.slot] orelse return null;
        return .{ .device = &self.hosts[index], .offset = transport.offset };
    }

    /// Whether a host's interrupt waits for a core to look (syncHostIrqs).
    pub fn hostIrqPending(self: *const DeviceBus) bool {
        for (self.hosts) |*host| if (host.irqChanged()) return true;
        return false;
    }

    /// Gives the GIC what the hosts have set since. Any core, for all of them.
    pub fn syncHostIrqs(self: *DeviceBus) void {
        for (self.hosts) |*host| host.sync();
    }

    fn routeHosts(self: *DeviceBus) void {
        const wake = self.host_wake orelse return;
        for (self.hosts) |*host| host.route(wake);
    }

    pub fn attachSmp(self: *DeviceBus, gic: *gicv3.Gic3, io: std.Io, notify_kick: gicv3.Kick, host_wake: ?HostWake) void {
        self.gic3 = gic;
        self.smp_io = io;
        self.notify_kick = notify_kick;
        self.host_wake = host_wake;
        for (self.hosts) |*host| host.gic = gic;
        self.routeHosts();
    }

    pub fn detachSmp(self: *DeviceBus) void {
        for (self.hosts) |*host| host.detach();
        self.host_wake = null;
        self.gic3 = null;
        self.smp_io = null;
        self.notify_kick = null;
    }

    pub fn lockDevices(self: *DeviceBus) void {
        if (self.smp_io) |io| self.device_mutex.lockUncancelable(io);
    }

    pub fn unlockDevices(self: *DeviceBus) void {
        if (self.smp_io) |io| self.device_mutex.unlock(io);
    }

    pub fn read(self: *DeviceBus, addr: u64, size: AccessSize) ?u64 {
        if (self.hosts.len != 0) if (self.hostAt(addr)) |host| return host.device.read(host.offset, size);
        if (self.gic3) |gic| {
            if (gic.claims(addr)) return gic.read(addr, size);
            self.lockDevices();
            const value = self.readDevice(addr, size);
            const wanted = self.host_work.load(.monotonic);
            self.unlockDevices();
            if (wanted) if (self.notify_kick) |kick| kick.func(kick.context, 0);
            return value;
        }
        return self.readDevice(addr, size);
    }

    pub fn write(self: *DeviceBus, addr: u64, value: u64, size: AccessSize) ?u32 {
        if (self.hosts.len != 0) if (self.hostAt(addr)) |host| {
            host.device.write(host.offset, value, size);
            return 0;
        };
        if (self.gic3) |gic| {
            if (gic.claims(addr)) {
                gic.write(addr, value, size);
                if (self.hosts.len != 0 and gicv3.Gic3.isRoute(addr)) self.routeHosts();
                return 0;
            }
            self.lockDevices();
            const result = self.writeDevice(addr, value, size);
            const notified = self.pending_notify_len != 0 or self.host_work.load(.monotonic);
            self.unlockDevices();
            if (notified) if (self.notify_kick) |kick| kick.func(kick.context, 0);
            return result;
        }
        return self.writeDevice(addr, value, size);
    }

    fn readDevice(self: *DeviceBus, addr: u64, size: AccessSize) ?u64 {
        if (self.virt_devices) |machine| return self.readVirt(machine, addr, size);
        if (addr >= boot.default_htif_base_addr and addr < boot.default_htif_base_addr + 16) {
            return self.htif.read(addr - boot.default_htif_base_addr, size);
        }
        if (addr >= boot.clint_base_addr and addr < boot.clint_base_addr + boot.clint_size) {
            return self.clint.read(addr - boot.clint_base_addr, size);
        }
        if (addr >= boot.plic_base_addr and addr < boot.plic_base_addr + boot.plic_size) {
            return self.plic.read(addr - boot.plic_base_addr, size);
        }
        if (addr >= boot.gic_dist_base_addr and addr < boot.gic_dist_base_addr + 0x0001_0000) {
            return self.gic.readDist(addr - boot.gic_dist_base_addr, size);
        }
        if (addr >= boot.gic_cpu_base_addr and addr < boot.gic_cpu_base_addr + 0x0001_0000) {
            return self.gic.readCpu(addr - boot.gic_cpu_base_addr, size);
        }
        if (self.virtioIndex(addr)) |entry| {
            return self.virtio[entry.index].read(entry.offset, size);
        }
        return null;
    }

    fn writeDevice(self: *DeviceBus, addr: u64, value: u64, size: AccessSize) ?u32 {
        if (self.virt_devices) |machine| return self.writeVirt(machine, addr, value, size);
        if (addr >= boot.default_htif_base_addr and addr < boot.default_htif_base_addr + 16) {
            self.htif.write(addr - boot.default_htif_base_addr, value, size);
            return 0;
        }
        if (addr >= boot.clint_base_addr and addr < boot.clint_base_addr + boot.clint_size) {
            return self.clint.write(addr - boot.clint_base_addr, value, size);
        }
        if (addr >= boot.plic_base_addr and addr < boot.plic_base_addr + boot.plic_size) {
            self.plic.write(addr - boot.plic_base_addr, value, size);
            return 0;
        }
        if (addr >= boot.gic_dist_base_addr and addr < boot.gic_dist_base_addr + 0x0001_0000) {
            self.gic.writeDist(addr - boot.gic_dist_base_addr, value, size);
            return 0;
        }
        if (addr >= boot.gic_cpu_base_addr and addr < boot.gic_cpu_base_addr + 0x0001_0000) {
            self.gic.writeCpu(addr - boot.gic_cpu_base_addr, value, size);
            return 0;
        }
        if (self.virtioIndex(addr)) |entry| {
            self.writeVirtio(entry.index, entry.offset, value, size);
            return 0;
        }
        return null;
    }

    fn writeVirtio(self: *DeviceBus, index: usize, offset: u64, value: u64, size: AccessSize) void {
        const queue_index = self.virtio[index].write(offset, value, size, &self.plic);
        self.syncVirtioGicIrq(&self.virtio[index]);
        if (queue_index) |ready_queue| {
            self.pushPendingNotify(.{
                .virtio_index = index,
                .queue_index = ready_queue,
            });
        }
    }

    pub fn pendingMip(self: DeviceBus) u32 {
        return self.clint.pendingMip() | self.plic.pendingMip();
    }

    pub fn setGicIrq(self: *DeviceBus, intid: u32, state: bool) void {
        self.gic.setIrq(intid, state);
    }

    pub fn hasPendingGicIrq(self: *const DeviceBus) bool {
        return self.gic.hasPendingEnabled();
    }

    /// Sets the capacity of the `block_index`th block device and, when it
    /// changed (a data disk resized while a snapshot waited), tells the guest
    /// with a configuration-change interrupt.
    pub fn updateBlockCapacity(self: *DeviceBus, block_index: usize, byte_size: u64) void {
        var index: usize = 0;
        for (self.virtio) |*dev| {
            if (dev.kind != .block) continue;
            if (index == block_index) {
                const sectors = byte_size / 512;
                if (std.mem.readInt(u64, dev.config_space[0..8], .little) == sectors) return;
                std.mem.writeInt(u64, dev.config_space[0..8], sectors, .little);
                dev.int_status |= 2;
                self.plic.setIrq(dev.irq_num, true);
                self.syncVirtioGicIrq(dev);
                return;
            }
            index += 1;
        }
    }

    /// Offers discard/write-zeroes on the `block_index`th block device.
    pub fn enableBlockDiscard(self: *DeviceBus, block_index: usize) void {
        var index: usize = 0;
        for (self.virtio) |*dev| {
            if (dev.kind != .block) continue;
            if (index == block_index) return dev.enableBlockDiscard();
            index += 1;
        }
    }

    pub fn raiseVirtioUsedBufferInterrupt(self: *DeviceBus, dev: *VirtioDevice) void {
        dev.raiseUsedBufferInterrupt(&self.plic);
        self.syncVirtioGicIrq(dev);
    }

    fn syncVirtioGicIrq(self: *DeviceBus, dev: *VirtioDevice) void {
        self.setSpi(dev.irq_num, dev.int_status != 0);
    }

    pub fn takePendingNotify(self: *DeviceBus) ?VirtioNotify {
        if (self.pending_notify_len == 0) return null;
        const notify = self.pending_notifies[self.pending_notify_head];
        self.pending_notify_head = (self.pending_notify_head + 1) % self.pending_notifies.len;
        self.pending_notify_len -= 1;
        return notify;
    }

    pub fn pushPendingNotify(self: *DeviceBus, notify: VirtioNotify) void {
        if (self.pending_notify_len == self.pending_notifies.len) {
            const tail = (self.pending_notify_head + self.pending_notify_len - 1) % self.pending_notifies.len;
            self.pending_notifies[tail] = notify;
            return;
        }
        const tail = (self.pending_notify_head + self.pending_notify_len) % self.pending_notifies.len;
        self.pending_notifies[tail] = notify;
        self.pending_notify_len += 1;
    }

    fn virtioIndex(self: DeviceBus, addr: u64) ?struct { index: usize, offset: u64 } {
        if (addr < boot.virtio_base_addr) return null;
        const delta = addr - boot.virtio_base_addr;
        const index = delta / boot.virtio_size;
        if (index >= self.virtio.len) return null;
        return .{
            .index = @intCast(index),
            .offset = delta % boot.virtio_size,
        };
    }
};

pub const AccessSize = enum(u3) {
    u8 = 0,
    u16 = 1,
    u32 = 2,
    u64 = 3,

    pub fn fromBytes(byte_count: usize) !AccessSize {
        return switch (byte_count) {
            1 => .u8,
            2 => .u16,
            4 => .u32,
            8 => .u64,
            else => error.UnsupportedAccessSize,
        };
    }

    pub fn bytes(self: AccessSize) usize {
        return @as(usize, 1) << @backingInt(self);
    }
};

fn setLow32(value: *u64, lo: u32) void {
    value.* = (value.* & ~@as(u64, 0xffff_ffff)) | lo;
}

fn setHigh32(value: *u64, hi: u32) void {
    value.* = (value.* & 0xffff_ffff) | (@as(u64, hi) << 32);
}

fn readLittle(bytes: []const u8) u64 {
    return switch (bytes.len) {
        1 => bytes[0],
        2 => std.mem.readInt(u16, bytes[0..2], .little),
        4 => std.mem.readInt(u32, bytes[0..4], .little),
        8 => std.mem.readInt(u64, bytes[0..8], .little),
        else => 0,
    };
}

fn writeLittle(bytes: []u8, value: u64) void {
    switch (bytes.len) {
        1 => bytes[0] = @truncate(value),
        2 => std.mem.writeInt(u16, bytes[0..2], @truncate(value), .little),
        4 => std.mem.writeInt(u32, bytes[0..4], @truncate(value), .little),
        8 => std.mem.writeInt(u64, bytes[0..8], value, .little),
        else => {},
    }
}

fn maskForAccess(size: AccessSize) u32 {
    return switch (size) {
        .u8 => 0xff,
        .u16 => 0xffff,
        .u32, .u64 => 0xffff_ffff,
    };
}

test "clint timer compare clears and raises mtip" {
    var clint: Clint = .{ .rtc_ticks = 10, .timecmp = 20 };
    try std.testing.expectEqual(@as(u32, 0), clint.pendingMip());
    try std.testing.expectEqual(mip_mtip, clint.write(0x4000, 5, .u32));
    try std.testing.expectEqual(mip_mtip, clint.pendingMip());
}

test "plic claim and complete" {
    var plic: Plic = .{};
    plic.setIrq(3, true);
    try std.testing.expectEqual(mip_meip | mip_seip, plic.pendingMip());
    try std.testing.expectEqual(@as(u64, 3), plic.read(0x200004, .u32));
    try std.testing.expectEqual(@as(u64, 0), plic.read(0x200004, .u32));
    plic.write(0x200004, 3, .u32);
    try std.testing.expectEqual(@as(u64, 3), plic.read(0x200004, .u32));
}

test "virtio mmio queue and block config" {
    var plic: Plic = .{};
    var dev = VirtioDevice.block(9, 4096);
    try std.testing.expectEqual(@as(u64, 0x74726976), dev.read(0x000, .u32));
    try std.testing.expectEqual(@as(u64, 2), dev.read(0x008, .u32));
    try std.testing.expectEqual(@as(u64, 8), dev.read(0x100, .u64));
    _ = dev.write(0x030, 1, .u32, &plic);
    _ = dev.write(0x038, 8, .u32, &plic);
    _ = dev.write(0x080, 0x12345678, .u32, &plic);
    _ = dev.write(0x084, 0x9abcdef0, .u32, &plic);
    try std.testing.expectEqual(@as(u64, 8), dev.queues[1].num);
    try std.testing.expectEqual(@as(u64, 0x9abcdef012345678), dev.queues[1].desc_addr);
}

test "virtio block discard is offered only on enabled drives" {
    const allocator = std.testing.allocator;
    var bus = try DeviceBus.init(allocator, &.{ 4096, 8192 }, &.{});
    defer bus.deinit(allocator);
    bus.enableBlockDiscard(1);
    const ro = &bus.virtio[config.default_console_devices];
    const rw = &bus.virtio[config.default_console_devices + 1];
    try std.testing.expectEqual(@as(u64, 0), ro.read(0x010, .u32) & (1 << VirtioDevice.blk_f_discard));
    try std.testing.expectEqual(@as(u64, 0), ro.read(0x100 + 36, .u32));
    const features = rw.read(0x010, .u32);
    try std.testing.expect(features & (1 << VirtioDevice.blk_f_discard) != 0);
    try std.testing.expect(features & (1 << VirtioDevice.blk_f_write_zeroes) != 0);
    // Capacity stays in place; the discard limits follow struct virtio_blk_config.
    try std.testing.expectEqual(@as(u64, 16), rw.read(0x100, .u64));
    try std.testing.expectEqual(@as(u64, VirtioDevice.blk_max_discard_sectors), rw.read(0x100 + 36, .u32));
    try std.testing.expectEqual(@as(u64, VirtioDevice.blk_max_discard_seg), rw.read(0x100 + 40, .u32));
    try std.testing.expectEqual(@as(u64, 8), rw.read(0x100 + 44, .u32));
    try std.testing.expectEqual(@as(u64, VirtioDevice.blk_max_discard_sectors), rw.read(0x100 + 48, .u32));
    try std.testing.expectEqual(@as(u64, VirtioDevice.blk_max_discard_seg), rw.read(0x100 + 52, .u32));
    try std.testing.expectEqual(@as(u64, 1), rw.read(0x100 + 56, .u8));
    // A device reset (driver re-probe) keeps the offer.
    var plic: Plic = .{};
    _ = rw.write(0x070, 0, .u32, &plic);
    try std.testing.expect(rw.read(0x010, .u32) & (1 << VirtioDevice.blk_f_discard) != 0);
}

test "device bus exposes virtio topology config and notify routing" {
    var bus = try DeviceBus.init(std.testing.allocator, &.{4096}, &.{.{ .mac = .{ 0x02, 0, 0, 0, 0, 2 } }});
    defer bus.deinit(std.testing.allocator);

    const consoles = config.default_console_devices;
    try std.testing.expectEqual(@as(usize, consoles + 5), bus.virtio.len);
    for (bus.virtio[0..consoles]) |dev| try std.testing.expectEqual(VirtioKind.console, dev.kind);
    try std.testing.expectEqual(VirtioKind.net, bus.virtio[consoles].kind);
    try std.testing.expectEqual(VirtioKind.block, bus.virtio[consoles + 1].kind);
    try std.testing.expectEqual(VirtioKind.@"9p", bus.virtio[consoles + 2].kind);
    try std.testing.expectEqual(@as(u64, 0x02), bus.virtio[consoles].read(0x100, .u8));
    try std.testing.expectEqual(@as(u64, 8), bus.virtio[consoles + 1].read(0x100, .u64));
    try std.testing.expectEqual(@as(u64, 5), bus.virtio[consoles + 2].read(0x100, .u16));

    const block_addr = boot.virtio_base_addr + (consoles + 1) * boot.virtio_size;
    try std.testing.expectEqual(@as(?u32, 0), bus.write(block_addr + 0x050, 3, .u32));
    const notify = bus.takePendingNotify() orelse return error.MissingNotify;
    try std.testing.expectEqual(@as(usize, consoles + 1), notify.virtio_index);
    try std.testing.expectEqual(@as(u32, 3), notify.queue_index);
    try std.testing.expectEqual(@as(?VirtioNotify, null), bus.takePendingNotify());
}

test "every virtio device of a full bus has a gic interrupt line" {
    // 16 consoles, the multiport console, a NIC, 4 drives and 3 9p devices:
    // SPIs up to 32 + 16 + 24.
    var bus = try DeviceBus.initWithConsoles(std.testing.allocator, .{ .count = config.max_console_devices, .ports = config.max_ports }, &.{ 4096, 4096, 4096, 4096 }, &.{.{ .mac = .{ 0x02, 0, 0, 0, 0, 2 } }});
    defer bus.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u64, gic_irq_words - 1), bus.read(boot.gic_dist_base_addr + 0x004, .u32));
    for (bus.virtio, 0..) |*dev, index| {
        const intid = 32 + dev.irq_num;
        try std.testing.expect(intid < gic_max_irqs);
        const word: usize = intid / 32;
        const mask = @as(u32, 1) << @as(u5, @intCast(intid % 32));
        // Enable it through GICD_ISENABLER, raise it, and claim it.
        _ = bus.write(boot.gic_dist_base_addr + 0x000, 1, .u32);
        _ = bus.write(boot.gic_cpu_base_addr + 0x000, 1, .u32);
        _ = bus.write(boot.gic_dist_base_addr + 0x100 + word * 4, mask, .u32);
        bus.raiseVirtioUsedBufferInterrupt(dev);
        try std.testing.expectEqual(@as(?u64, intid), bus.read(boot.gic_cpu_base_addr + 0x00c, .u32));
        _ = bus.write(boot.gic_cpu_base_addr + 0x010, intid, .u32);
        _ = bus.write(boot.virtio_base_addr + index * boot.virtio_size + 0x064, 1, .u32);
    }
}

test "the virt machine's transports" {
    const allocator = std.testing.allocator;
    var bus = try DeviceBus.initVirt(allocator, std.testing.io, 1, &.{
        .{ .slot = 31, .kind = .{ .block = .{ .size = 4096, .writable = true } } },
        .{ .slot = null, .kind = .{ .block = .{ .size = 8192, .writable = false } } },
        .{ .slot = 29, .kind = .{ .net = .{ .mac = .{ 0x52, 0x54, 0, 1, 2, 3 } } } },
        .{ .slot = 30, .kind = .rng },
    });
    defer bus.deinit(allocator);
    // Device ID per transport: block 2, net 1, entropy 4, none 0.
    for (0..virt.virtio_slots) |slot| {
        const base = virt.virtio_base + slot * virt.virtio_stride;
        try std.testing.expectEqual(@as(?u64, 0x7472_6976), bus.read(base, .u32));
        try std.testing.expectEqual(@as(?u64, 2), bus.read(base + 0x004, .u32));
        const id: u64 = switch (slot) {
            0, 31 => 2,
            29 => 1,
            30 => 4,
            else => 0,
        };
        try std.testing.expectEqual(@as(?u64, id), bus.read(base + 0x008, .u32));
    }
    const last = virt.virtio_base + 31 * virt.virtio_stride;
    try std.testing.expectEqual(virt.virtio_irq + 31, bus.virtio[0].irq_num);
    try std.testing.expectEqual(@as(?u64, 8), bus.read(last + 0x100, .u64));
    try std.testing.expectEqual(@as(?u64, 0x52), bus.read(virt.virtio_base + 29 * virt.virtio_stride + 0x100, .u8));
    // A writable disk has a cache to flush, a read-only one says so.
    const ro: u64 = 1 << VirtioDevice.blk_f_ro;
    const flush: u64 = 1 << VirtioDevice.blk_f_flush;
    try std.testing.expectEqual(flush, bus.read(last + 0x010, .u32).? & (ro | flush));
    try std.testing.expectEqual(ro, bus.read(virt.virtio_base + 0x010, .u32).? & (ro | flush));
    // Every queue takes a driver sized for QEMU, also after a reset.
    for ([_]u64{ 0, 29, 30, 31 }) |slot| {
        const base = virt.virtio_base + slot * virt.virtio_stride;
        for (0..2) |_| {
            try std.testing.expectEqual(@as(?u64, VirtioDevice.virt_queue_num), bus.read(base + 0x034, .u32));
            _ = bus.write(base + 0x070, 0, .u32);
        }
    }
    // A notify names the device, not the transport; an empty one drops it.
    _ = bus.write(last + 0x050, 0, .u32);
    try std.testing.expectEqual(@as(usize, 0), bus.takePendingNotify().?.virtio_index);
    try std.testing.expectEqual(@as(?u32, 0), bus.write(virt.virtio_base + 5 * virt.virtio_stride + 0x050, 0, .u32));
    try std.testing.expectEqual(@as(?VirtioNotify, null), bus.takePendingNotify());
    // Its interrupt arrives as SPI 16 + slot.
    bus.raiseVirtioUsedBufferInterrupt(&bus.virtio[0]);
    const intid = 32 + virt.virtio_irq + 31;
    try std.testing.expect(bus.gic.pending[intid / 32] & @as(u32, 1) << (intid % 32) != 0);
    // Past the last transport, and where the Linux machine has its devices.
    try std.testing.expectEqual(@as(?u64, null), bus.read(virt.virtio_base + 32 * virt.virtio_stride, .u32));
    try std.testing.expectEqual(@as(?u64, null), bus.read(boot.default_htif_base_addr, .u32));
    // The second UART is there only when the config asks for it.
    try std.testing.expectEqual(@as(?u64, null), bus.read(virt.uart1_base + 0x018, .u32));

    try std.testing.expectError(error.VirtioSlotTaken, DeviceBus.initVirt(allocator, std.testing.io, 1, &.{
        .{ .slot = 3, .kind = .rng },
        .{ .slot = 3, .kind = .rng },
    }));
}

test "a device that the host serves sits in its transport and wakes the core it is routed to" {
    const allocator = std.testing.allocator;
    var bus = try DeviceBus.initVirt(allocator, std.testing.io, 1, &.{
        .{ .slot = null, .kind = .rng },
        .{ .slot = 2, .kind = .{ .host = .{ .device_id = 16 } } },
        .{ .slot = 9, .kind = .{ .block = .{ .size = 4096, .writable = true } } },
        .{ .slot = null, .kind = .{ .host = .{ .device_id = 42, .queues = 3 } } },
    });
    defer bus.deinit(allocator);
    for (0..virt.virtio_slots) |slot| {
        const id: u64 = switch (slot) {
            0 => 4,
            1 => 42,
            2 => 16,
            9 => 2,
            else => 0,
        };
        try std.testing.expectEqual(@as(?u64, id), bus.read(virt.virtio_base + slot * virt.virtio_stride + 0x008, .u32));
    }
    // TinyARM's own keep their place in `virtio`, whatever stands between them.
    try std.testing.expectEqual(@as(usize, 2), bus.virtio.len);
    _ = bus.write(virt.virtio_base + 9 * virt.virtio_stride + 0x050, 0, .u32);
    try std.testing.expectEqual(@as(usize, 1), bus.takePendingNotify().?.virtio_index);
    // A notify for the host is nothing for the runtime.
    const gpu = virt.virtio_base + 2 * virt.virtio_stride;
    _ = bus.write(gpu + 0x050, 0, .u32);
    try std.testing.expectEqual(@as(?VirtioNotify, null), bus.takePendingNotify());
    try std.testing.expectEqual(@as(u32, 1), bus.hosts[0].record.kick);
    try std.testing.expectEqual(@as(u32, 0), bus.hosts[1].record.kick);

    // The cores come: the record says which words to change, and follows the route.
    const Words = struct {
        fn of(_: *anyopaque, cpu: u32) host_device.WakeWords {
            return .{ .wake = 0x100 + cpu, .poll = 0x200 + cpu };
        }
    };
    var gic = gicv3.testGic(3);
    var nothing: u8 = 0;
    bus.attachSmp(&gic, std.testing.io, .{ .context = &nothing, .func = undefined }, .{ .context = &nothing, .words = Words.of });
    const record = bus.hosts[0].record;
    try std.testing.expectEqual(@as(u64, 0x100), record.irq_wake);
    try std.testing.expectEqual(@as(u64, 0x200), record.irq_poll);
    const intid = 32 + virt.virtio_irq + 2;
    // IROUTER, whose halves come one by one (memory.zig).
    _ = bus.write(boot.gic_dist_base_addr + 0x6000 + 8 * intid, 2, .u32);
    _ = bus.write(boot.gic_dist_base_addr + 0x6000 + 8 * intid + 4, 0, .u32);
    try std.testing.expectEqual(@as(u64, 0x102), record.irq_wake);
    try std.testing.expectEqual(@as(u64, 0x202), record.irq_poll);
    try std.testing.expectEqual(@as(u64, 0x100), bus.hosts[1].record.irq_wake);
    // What the host sets gets to that core once any core looks.
    gic.spi_enabled[(intid - 32) / 32] = @as(u32, 1) << (intid % 32);
    try std.testing.expect(!bus.hostIrqPending());
    record.interrupt = 1;
    try std.testing.expect(bus.hostIrqPending());
    bus.syncHostIrqs();
    try std.testing.expect(!bus.hostIrqPending());
    try std.testing.expectEqual(gicv3.spurious, gic.acknowledge(0, 0xf0));
    try std.testing.expectEqual(@as(u32, intid), gic.acknowledge(2, 0xf0));
    // They go: a host that comes late changes words that are nobody's.
    bus.detachSmp();
    try std.testing.expect(record.irq_wake > 0x1000 and record.irq_poll > 0x1000);
}

test "the virt machine's UARTs raise their interrupts and wake the runtime" {
    const allocator = std.testing.allocator;
    var bus = try DeviceBus.initVirt(allocator, std.testing.io, 2, &.{});
    defer bus.deinit(allocator);
    const Line = struct {
        fn raised(b: *const DeviceBus, uart: usize) bool {
            const intid = 32 + virt.uart_irqs[uart];
            return b.gic.pending[intid / 32] & @as(u32, 1) << @intCast(intid % 32) != 0;
        }
    };
    // Input interrupts once the guest unmasks them, until it has read it all.
    try std.testing.expectEqual(@as(usize, 2), bus.uartInput(1, "ab"));
    try std.testing.expect(!Line.raised(&bus, 1));
    _ = bus.write(virt.uart1_base + 0x038, 1 << 4, .u32); // UARTIMSC.RXIM
    try std.testing.expect(Line.raised(&bus, 1));
    try std.testing.expect(!Line.raised(&bus, 0));
    try std.testing.expectEqual(@as(?u64, 'a'), bus.read(virt.uart1_base, .u8));
    try std.testing.expect(Line.raised(&bus, 1));
    try std.testing.expectEqual(@as(?u64, 'b'), bus.read(virt.uart1_base, .u32));
    try std.testing.expect(!Line.raised(&bus, 1));

    // The first byte of output is work for the runtime; more is not news.
    try std.testing.expect(!bus.host_work.load(.seq_cst));
    _ = bus.write(virt.uart0_base, 'x', .u8);
    try std.testing.expect(bus.host_work.swap(false, .seq_cst));
    _ = bus.write(virt.uart0_base, 'y', .u32);
    try std.testing.expect(!bus.host_work.load(.seq_cst));
    try std.testing.expectEqualStrings("xy", bus.uarts()[0].pendingOutput());

    // More input than fits: the runtime is called when half of it is read.
    const flood: [virt.Pl011.input_size + 1]u8 = @splat('z');
    try std.testing.expectEqual(virt.Pl011.input_size, bus.uartInput(0, &flood));
    for (0..virt.Pl011.input_size / 2 - 1) |_| _ = bus.read(virt.uart0_base, .u32);
    try std.testing.expect(!bus.host_work.load(.seq_cst));
    _ = bus.read(virt.uart0_base, .u32);
    try std.testing.expect(bus.host_work.load(.seq_cst));

    // Bytes of the 32-bit identification registers, as a driver may read them.
    try std.testing.expectEqual(@as(?u64, 0x11), bus.read(virt.uart0_base + 0xfe0, .u8));
    try std.testing.expectEqual(@as(?u64, 0), bus.read(virt.uart0_base + 0xfe1, .u8));
}

test "device bus exposes minimal gicv2 registers" {
    var bus = try DeviceBus.init(std.testing.allocator, &.{}, &.{});
    defer bus.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?u64, gic_irq_words - 1), bus.read(boot.gic_dist_base_addr + 0x004, .u32));
    try std.testing.expectEqual(@as(?u64, 1023), bus.read(boot.gic_cpu_base_addr + 0x00c, .u32));
    try std.testing.expectEqual(@as(?u32, 0), bus.write(boot.gic_dist_base_addr + 0x100, 0x20, .u32));
    try std.testing.expectEqual(@as(?u64, 0x20), bus.read(boot.gic_dist_base_addr + 0x100, .u32));
    try std.testing.expectEqual(@as(?u32, 0), bus.write(boot.gic_dist_base_addr + 0x180, 0x20, .u32));
    try std.testing.expectEqual(@as(?u64, 0), bus.read(boot.gic_dist_base_addr + 0x100, .u32));
}

test "gicv2 software generated interrupt targets local cpu" {
    var bus = try DeviceBus.init(std.testing.allocator, &.{}, &.{});
    defer bus.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?u32, 0), bus.write(boot.gic_dist_base_addr + 0x000, 1, .u32));
    try std.testing.expectEqual(@as(?u32, 0), bus.write(boot.gic_cpu_base_addr + 0x000, 1, .u32));
    try std.testing.expectEqual(@as(?u32, 0), bus.write(boot.gic_dist_base_addr + 0x100, 1 << 3, .u32));
    try std.testing.expectEqual(@as(?u32, 0), bus.write(boot.gic_dist_base_addr + 0xf00, (1 << 16) | 3, .u32));

    try std.testing.expect(bus.hasPendingGicIrq());
    try std.testing.expectEqual(@as(?u64, 3), bus.read(boot.gic_cpu_base_addr + 0x00c, .u32));
}

test "multiport console: queues per port, unavailable past them, notify routing" {
    var plic: Plic = .{};
    var dev = VirtioDevice.ports(9, 4);
    // VIRTIO_CONSOLE_F_MULTIPORT and max_nr_ports.
    try std.testing.expectEqual(@as(u64, 1 << VirtioDevice.console_f_multiport), dev.read(0x010, .u32));
    try std.testing.expectEqual(@as(u64, 4), dev.read(0x100 + 4, .u32));
    try std.testing.expectEqual(@as(u32, 10), dev.queue_count);
    for (0..10) |index| {
        _ = dev.write(0x030, index, .u32, &plic);
        try std.testing.expectEqual(@as(u64, VirtioDevice.default_queue_num), dev.read(0x034, .u32));
        try std.testing.expectEqual(index % 2 == 0, dev.queues[index].manual_recv);
    }
    _ = dev.write(0x030, 10, .u32, &plic);
    try std.testing.expectEqual(@as(u64, 0), dev.read(0x034, .u32));
    _ = dev.write(0x080, 0x1234, .u32, &plic);
    try std.testing.expectEqual(@as(?u32, 9), dev.write(0x050, 9, .u32, &plic));
    try std.testing.expectEqual(@as(?u32, null), dev.write(0x050, 10, .u32, &plic));
    // Port 3: queues 8 and 9; port 0: 0 and 1; 2 and 3 are the control pair.
    try std.testing.expectEqual(@as(u32, 8), VirtioDevice.portReceiveQueue(3));
    try std.testing.expectEqual(@as(u32, 0), VirtioDevice.portReceiveQueue(0));
    try std.testing.expectEqual(@as(?u32, 3), VirtioDevice.portOfTransmitQueue(9));
    try std.testing.expectEqual(@as(u32, 9), VirtioDevice.portTransmitQueue(3));
    try std.testing.expectEqual(@as(u32, 1), VirtioDevice.portTransmitQueue(0));
    try std.testing.expectEqual(@as(?u32, 1), VirtioDevice.portOfTransmitQueue(5));
    try std.testing.expectEqual(@as(?u32, 0), VirtioDevice.portOfTransmitQueue(1));
    try std.testing.expectEqual(@as(?u32, null), VirtioDevice.portOfTransmitQueue(3));
    try std.testing.expectEqual(@as(?u32, null), VirtioDevice.portOfTransmitQueue(8));
    // A reset keeps the queue count and which queues receive.
    _ = dev.write(0x070, 0, .u32, &plic);
    try std.testing.expectEqual(@as(u32, 10), dev.queue_count);
    try std.testing.expect(dev.queues[8].manual_recv);
}

test "device bus places the multiport console after the consoles" {
    var bus = try DeviceBus.initWithConsoles(std.testing.allocator, .{ .count = 3, .ports = 64 }, &.{4096}, &.{});
    defer bus.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3 + 1 + 1 + 3), bus.virtio.len);
    for (bus.virtio[0..3]) |dev| try std.testing.expectEqual(VirtioKind.console, dev.kind);
    try std.testing.expectEqual(VirtioKind.ports, bus.virtio[3].kind);
    try std.testing.expectEqual(@as(u32, 130), bus.virtio[3].queue_count);
    try std.testing.expectEqual(VirtioKind.block, bus.virtio[4].kind);
}

test "virtio used-buffer interrupt asserts and ack clears plic" {
    var plic: Plic = .{};
    var dev = VirtioDevice.block(9, 4096);

    dev.raiseUsedBufferInterrupt(&plic);
    try std.testing.expectEqual(@as(u32, 1), dev.int_status);
    try std.testing.expectEqual(mip_meip | mip_seip, plic.pendingMip());

    _ = dev.write(0x064, 1, .u32, &plic);
    try std.testing.expectEqual(@as(u32, 0), dev.int_status);
    try std.testing.expectEqual(@as(u32, 0), plic.pendingMip());
}

test "device bus mirrors virtio interrupts to gic" {
    var bus = try DeviceBus.init(std.testing.allocator, &.{4096}, &.{});
    defer bus.deinit(std.testing.allocator);
    const block_index = config.default_console_devices;
    const intid = 32 + bus.virtio[block_index].irq_num;
    const pending_index: usize = @intCast(intid / 32);
    const pending_mask = @as(u32, 1) << @as(u5, @intCast(intid % 32));

    bus.raiseVirtioUsedBufferInterrupt(&bus.virtio[block_index]);
    try std.testing.expectEqual(@as(u32, 1), bus.virtio[block_index].int_status);
    try std.testing.expect((bus.gic.pending[pending_index] & pending_mask) != 0);

    _ = bus.write(boot.virtio_base_addr + block_index * boot.virtio_size + 0x064, 1, .u32);
    try std.testing.expectEqual(@as(u32, 0), bus.virtio[block_index].int_status);
    try std.testing.expectEqual(@as(u32, 0), bus.gic.pending[pending_index] & pending_mask);
}

test "htif accepts 32 and 64 bit tohost accesses" {
    var htif: Htif = .{};
    htif.write(0, (@as(u64, 1) << 56) | (@as(u64, 1) << 48), .u64);
    try std.testing.expectEqual(@as(u64, 0), htif.tohost);
    try std.testing.expectEqual((@as(u64, 1) << 56) | (@as(u64, 1) << 48), htif.fromhost);

    htif.write(0, 1, .u32);
    htif.write(4, 0, .u32);
    try std.testing.expect(htif.power_down);
}
