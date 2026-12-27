//! virtio devices of the `virt` machine whose queues the HOST serves (`hostN` in
//! the config): TinyARM is the virtio-mmio transport and knows nothing of what the
//! device does. A program that embeds the library, or a worker of the page, reads
//! and writes the queues in guest RAM itself. docs/VIRT.md, "Devices the host serves".
//!
//! Both sides share a `Record`. The way there: a guest's core that writes
//! QueueNotify adds to `kick` and wakes whoever waits on it, without a lock and
//! without the boot core, which serves the other devices. The way back: the host
//! sets a bit of `interrupt` and has a core look. The line of the device's SPI is
//! high while `interrupt` is not 0.
//!
//! Who looks (web build, where the host cannot call us). `irq_wake` and `irq_poll`
//! are the words that the core which the guest routes the SPI to sleeps on and polls
//! at the end of a region of compiled code. Any core that looks (`sync`) gives the
//! level to the GIC, and the GIC wakes the right one. So what these addresses say
//! decides how soon the interrupt comes, not whether: they may be those of the core
//! that had it a moment ago.
//!
//! An interrupt is not lost to sleep: a core reads its wake word, then looks at
//! `interrupt`, then waits for the word to change (Shared.idle), and the host sets
//! `interrupt` before it changes the word.
const std = @import("std");
const config = @import("config.zig");
const devices = @import("devices.zig");
const gicv3 = @import("gicv3.zig");

pub const max_devices = config.max_host_devices;
pub const max_queues = config.max_host_queues;
pub const config_size = config.host_config_size;

/// VIRTIO_F_VERSION_1: always offered, and a driver has to take it.
pub const version_1: u64 = 1 << 32;

pub const status_driver_ok: u32 = 4;
pub const status_features_ok: u32 = 8;
pub const status_needs_reset: u32 = 64;

pub const interrupt_used_buffer: u32 = 1;
pub const interrupt_config: u32 = 2;

/// How long a reset waits for the host. A host that has stopped serving must not
/// hang the guest, which resets its devices when it powers off.
const reset_wait_ns = 2 * std.time.ns_per_s;
/// The wait also looks this often without being woken: whether the machine stops,
/// and for a host that does not wake it.
const reset_poll_ns = std.time.ns_per_ms;

/// C layout: include/tinyarm.h, and web hosts use it at these offsets (docs/VIRT.md).
pub const Queue = extern struct {
    /// 1: the host serves the queue; the other fields were written before.
    ready: u32 = 0,
    size: u32 = 0,
    /// Guest-physical addresses of the descriptors, the available and the used ring.
    desc: u64 = 0,
    avail: u64 = 0,
    used: u64 = 0,
};

pub const Record = extern struct {
    device_id: u32 align(64) = 0,
    status: u32 = 0,
    kick: u32 = 0,
    interrupt: u32 = 0,
    reset_seen: u32 = 0,
    resets: u32 = 0,
    driver_features: u64 = 0,
    queue_count: u32 = 0,
    config_generation: u32 = 0,
    irq_wake: u64 = 0,
    config: [config_size]u8 = @splat(0),
    queues: [max_queues]Queue = @splat(.{}),
    irq_poll: u64 = 0,
    _reserved: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Record) == 256 and @alignOf(Record) == 64);
    std.debug.assert(@sizeOf(Queue) == 32);
    std.debug.assert(@offsetOf(Record, "driver_features") == 24);
    std.debug.assert(@offsetOf(Record, "irq_wake") == 40);
    std.debug.assert(@offsetOf(Record, "config") == 48);
    std.debug.assert(@offsetOf(Record, "queues") == 112);
    std.debug.assert(@offsetOf(Record, "irq_poll") == 240);
}

/// Static: a host's thread may still look when the machine is gone.
var records: [max_devices]Record = @splat(.{});

pub fn recordsAddress() usize {
    return @intFromPtr(&records);
}

/// Addresses of the words of a core that a web host changes (Shared.hostWakeWords).
pub const WakeWords = struct { wake: u64 = 0, poll: u64 = 0 };

/// What a web host changes when there is no machine to wake.
var nobody: u32 = 0;

inline fn load(word: *const u32) u32 {
    return @atomicLoad(u32, word, .seq_cst);
}

inline fn store(word: *u32, value: u32) void {
    @atomicStore(u32, word, value, .seq_cst);
}

/// In halves: the web build has no 64-bit atomics. Its addresses have an upper half of 0.
fn store64(long: *u64, value: u64) void {
    const words: *[2]u32 = @ptrCast(long);
    store(&words[1], @truncate(value >> 32));
    store(&words[0], @truncate(value));
}

/// The transport of one device: what the guest's registers do.
pub const HostDevice = struct {
    record: *Record,
    io: std.Io,
    /// The interrupt's INTID.
    intid: u32,
    features: u64,
    queue_size_max: u32,
    /// The host can go on with a saved machine whose driver uses the device.
    resumable: bool = false,
    /// Null until the machine has its cores; a unit test may do without.
    gic: ?*gicv3.Gic3 = null,
    stop: ?*const std.atomic.Value(bool) = null,

    /// The registers a driver sets the device up with. Those of every request
    /// (QueueNotify, InterruptStatus) and Status take no lock.
    mutex: std.Io.Mutex = .init,
    device_features_sel: u32 = 0,
    driver_features_sel: u32 = 0,
    driver_features: u64 = 0,
    queue_sel: u32 = 0,
    /// A queue was ready since the last reset: the host has it to give back.
    live: bool = false,

    irq_mutex: std.Io.Mutex = .init,
    /// The level that the GIC has been told, under irq_mutex.
    raised: std.atomic.Value(u32) = .init(0),

    /// The device `index` of the machine: starts its record anew.
    pub fn init(io: std.Io, index: usize, intid: u32, spec: config.HostDevice) HostDevice {
        const record = &records[index];
        record.* = .{
            .device_id = spec.device_id,
            .queue_count = spec.queues,
            .config = spec.config,
        };
        var device: HostDevice = .{
            .record = record,
            .io = io,
            .intid = intid,
            .features = spec.features | version_1,
            .queue_size_max = spec.queue_size,
            .resumable = spec.resumable,
        };
        device.clearQueues();
        return device;
    }

    /// Saved machines (snapshot.zig). What the host keeps of the device is not in the file.
    /// So a device whose queues the host serves can only be saved when the config says that
    /// its host goes on without that (`resumable`), and while the host has nothing of the
    /// guest's to answer: its place in the queues is the used ring's index then.
    pub fn writeState(self: *HostDevice, w: *std.Io.Writer) !void {
        if (@atomicLoad(bool, &self.live, .seq_cst) and !self.resumable) return error.HostDeviceInUse;
        const record = self.record;
        try w.writeInt(u32, load(&record.device_id), .little);
        try w.writeInt(u32, load(&record.status), .little);
        try w.writeInt(u32, load(&record.interrupt), .little);
        try w.writeInt(u32, load(&record.config_generation), .little);
        try w.writeAll(&record.config);
        try w.writeInt(u32, self.raised.load(.seq_cst), .little);
        try w.writeInt(u32, self.device_features_sel, .little);
        try w.writeInt(u32, self.driver_features_sel, .little);
        try w.writeInt(u64, self.driver_features, .little);
        try w.writeInt(u64, record.driver_features, .little);
        try w.writeInt(u32, self.queue_sel, .little);
        try w.writeByte(@intFromBool(self.live));
        for (&record.queues) |*queue| {
            try w.writeInt(u32, load(&queue.ready), .little);
            try w.writeInt(u32, queue.size, .little);
            inline for (.{ "desc", "avail", "used" }) |name| try w.writeInt(u64, @field(queue, name), .little);
        }
    }

    pub fn readState(self: *HostDevice, r: *std.Io.Reader) !void {
        const record = self.record;
        // A host that has taken the device away does not get it back.
        const device_id = try r.takeInt(u32, .little);
        if (device_id != load(&record.device_id)) return error.SnapshotDeviceMismatch;
        const status = try r.takeInt(u32, .little);
        store(&record.interrupt, try r.takeInt(u32, .little));
        store(&record.config_generation, try r.takeInt(u32, .little));
        const saved_config = try r.take(config_size);
        self.raised.store(try r.takeInt(u32, .little), .seq_cst);
        self.device_features_sel = try r.takeInt(u32, .little);
        self.driver_features_sel = try r.takeInt(u32, .little);
        self.driver_features = try r.takeInt(u64, .little);
        store64(&record.driver_features, try r.takeInt(u64, .little));
        self.queue_sel = try r.takeInt(u32, .little);
        self.live = try r.takeByte() != 0;
        if (self.live) {
            if (!self.resumable) return error.HostDeviceInUse;
            @memcpy(&record.config, saved_config);
        }
        for (&record.queues) |*queue| {
            const ready = try r.takeInt(u32, .little);
            queue.size = try r.takeInt(u32, .little);
            inline for (.{ "desc", "avail", "used" }) |name| @field(queue, name) = try r.takeInt(u64, .little);
            store(&queue.ready, ready);
        }
        store(&record.status, status);
        self.kick();
    }

    /// Tells the host which core to wake: the one that the guest has the interrupt go to.
    pub fn route(self: *HostDevice, wake: devices.DeviceBus.HostWake) void {
        // Of two changes at once, the last to come here finds the last one.
        self.irq_mutex.lockUncancelable(self.io);
        defer self.irq_mutex.unlock(self.io);
        self.setWake(wake.words(wake.context, self.gic.?.spiCpu(self.intid)));
    }

    /// The machine's cores go.
    pub fn detach(self: *HostDevice) void {
        self.irq_mutex.lockUncancelable(self.io);
        defer self.irq_mutex.unlock(self.io);
        self.gic = null;
        if (self.record.irq_wake != 0) self.setWake(.{ .wake = @intFromPtr(&nobody), .poll = @intFromPtr(&nobody) });
    }

    fn setWake(self: *HostDevice, words: WakeWords) void {
        store64(&self.record.irq_poll, words.poll);
        store64(&self.record.irq_wake, words.wake);
    }

    // -- The guest's registers -------------------------------------------------
    // Not inline: they are called wherever the guest's loads and stores are.

    pub noinline fn read(self: *HostDevice, offset: u64, size: devices.AccessSize) u64 {
        const record = self.record;
        if (offset >= 0x100) return self.readConfig(offset - 0x100, size);
        if (size != .u32) return 0;
        switch (offset) {
            0x000 => return 0x7472_6976,
            0x004 => return 2,
            // The host may take the device away before the guest looks: an empty
            // transport reads 0 too.
            0x008 => return load(&record.device_id),
            0x00c => return 0xffff,
            0x060 => return load(&record.interrupt),
            // Not 0 while the host still has the queues of before the reset.
            0x070 => return if (load(&record.reset_seen) != load(&record.resets) and @atomicLoad(bool, &self.live, .seq_cst)) status_needs_reset else load(&record.status),
            // SHMLen and SHMBase of a region that is not there. Linux takes a
            // length of 0 for one that is.
            0x0b0, 0x0b4, 0x0b8, 0x0bc => return 0xffff_ffff,
            0x0fc => return load(&record.config_generation),
            else => {},
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const queue = self.selectedQueue();
        return switch (offset) {
            0x010 => half(self.features, self.device_features_sel),
            0x014 => self.device_features_sel,
            0x030 => self.queue_sel,
            0x034 => if (queue != null) self.queue_size_max else 0,
            0x038 => if (queue) |q| q.size else 0,
            0x044 => if (queue) |q| q.ready else 0,
            0x080 => if (queue) |q| half(q.desc, 0) else 0,
            0x084 => if (queue) |q| half(q.desc, 1) else 0,
            0x090 => if (queue) |q| half(q.avail, 0) else 0,
            0x094 => if (queue) |q| half(q.avail, 1) else 0,
            0x0a0 => if (queue) |q| half(q.used, 0) else 0,
            0x0a4 => if (queue) |q| half(q.used, 1) else 0,
            else => 0,
        };
    }

    pub noinline fn write(self: *HostDevice, offset: u64, value: u64, size: devices.AccessSize) void {
        if (offset >= 0x100) return self.writeConfig(offset - 0x100, value, size);
        if (size != .u32) return;
        const word: u32 = @truncate(value);
        switch (offset) {
            0x050 => return if (word < self.record.queue_count) self.kick(),
            0x064 => return self.acknowledge(word),
            else => {},
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (offset) {
            0x014 => self.device_features_sel = word,
            0x020 => setHalf(&self.driver_features, self.driver_features_sel, word),
            0x024 => self.driver_features_sel = word,
            0x030 => self.queue_sel = word,
            0x070 => if (word == 0) self.reset() else self.setStatus(word),
            else => {},
        }
        const queue = self.selectedQueue() orelse return;
        switch (offset) {
            0x038 => if (std.math.isPowerOfTwo(word) and word <= self.queue_size_max) {
                queue.size = word;
            },
            0x044 => {
                if (word & 1 != 0) @atomicStore(bool, &self.live, true, .seq_cst);
                store(&queue.ready, word & 1);
            },
            0x080 => setHalf(&queue.desc, 0, word),
            0x084 => setHalf(&queue.desc, 1, word),
            0x090 => setHalf(&queue.avail, 0, word),
            0x094 => setHalf(&queue.avail, 1, word),
            0x0a0 => setHalf(&queue.used, 0, word),
            0x0a4 => setHalf(&queue.used, 1, word),
            else => {},
        }
    }

    fn selectedQueue(self: *HostDevice) ?*Queue {
        if (self.queue_sel >= self.record.queue_count) return null;
        return &self.record.queues[self.queue_sel];
    }

    fn clearQueues(self: *HostDevice) void {
        for (&self.record.queues, 0..) |*queue, index| {
            store(&queue.ready, 0);
            queue.size = if (index < self.record.queue_count) self.queue_size_max else 0;
            queue.desc = 0;
            queue.avail = 0;
            queue.used = 0;
        }
    }

    fn setStatus(self: *HostDevice, value: u32) void {
        var status = value & 0xff;
        if (status & status_features_ok != 0 and load(&self.record.status) & status_features_ok == 0) {
            if (self.driver_features & ~self.features != 0 or self.driver_features & version_1 == 0) {
                status &= ~status_features_ok; // The driver reads it back and gives up.
            } else {
                store64(&self.record.driver_features, self.driver_features);
            }
        }
        store(&self.record.status, status);
        self.kick();
    }

    /// Returns once the host has given the queues back. Linux does not read the
    /// status again on virtio-mmio and frees them: what the host still wrote
    /// there would be in somebody else's memory.
    fn reset(self: *HostDevice) void {
        const record = self.record;
        // A host that has answered finds no queue. Where they were stays until then:
        // it may be reading that.
        for (&record.queues) |*queue| store(&queue.ready, 0);
        store(&record.status, 0);
        const number = @atomicRmw(u32, &record.resets, .Add, 1, .seq_cst) +% 1;
        self.kick();
        if (self.live) {
            const began = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
            while (true) {
                const seen = load(&record.reset_seen);
                if (seen == number) break;
                if (self.stop) |stop| if (stop.load(.monotonic)) break;
                if (std.Io.Timestamp.now(self.io, .awake).toNanoseconds() - began > reset_wait_ns) {
                    std.log.warn("tinyarm: the host does not answer the reset of its device {d}", .{load(&record.device_id)});
                    break;
                }
                self.io.futexWaitTimeout(u32, &record.reset_seen, seen, .{ .duration = .{ .raw = .fromNanoseconds(reset_poll_ns), .clock = .awake } }) catch {};
            }
        }
        self.device_features_sel = 0;
        self.driver_features_sel = 0;
        self.driver_features = 0;
        self.queue_sel = 0;
        store64(&record.driver_features, 0);
        self.clearQueues();
        self.acknowledge(~@as(u32, 0));
        if (load(&record.reset_seen) == number) @atomicStore(bool, &self.live, false, .seq_cst);
    }

    /// The host counts `config_generation` up when it changes more than a word.
    fn readConfig(self: *HostDevice, offset: u64, size: devices.AccessSize) u64 {
        if (offset + size.bytes() > config_size or offset % size.bytes() != 0) return 0;
        const at = self.record.config[@intCast(offset)..].ptr;
        return switch (size) {
            inline .u8, .u16, .u32 => |known| blk: {
                const word: *const Access(known) = @ptrCast(@alignCast(at));
                break :blk @atomicLoad(Access(known), word, .seq_cst);
            },
            .u64 => blk: {
                const words: *const [2]u32 = @ptrCast(@alignCast(at));
                break :blk load(&words[0]) | @as(u64, load(&words[1])) << 32;
            },
        };
    }

    fn writeConfig(self: *HostDevice, offset: u64, value: u64, size: devices.AccessSize) void {
        if (offset + size.bytes() > config_size or offset % size.bytes() != 0) return;
        const at = self.record.config[@intCast(offset)..].ptr;
        switch (size) {
            inline .u8, .u16, .u32 => |known| {
                const word: *Access(known) = @ptrCast(@alignCast(at));
                @atomicStore(Access(known), word, @truncate(value), .seq_cst);
            },
            .u64 => {
                const words: *[2]u32 = @ptrCast(@alignCast(at));
                store(&words[0], @truncate(value));
                store(&words[1], @truncate(value >> 32));
            },
        }
        self.kick();
    }

    fn Access(comptime size: devices.AccessSize) type {
        return switch (size) {
            .u8 => u8,
            .u16 => u16,
            .u32 => u32,
            .u64 => u64,
        };
    }

    // -- To the host -------------------------------------------------------------

    /// Has the host look: at the queues, the status and the config space.
    fn kick(self: *HostDevice) void {
        kickRecord(self.io, self.record);
    }

    // -- From the host -------------------------------------------------------------

    /// Whether the GIC does not know yet what `interrupt` says.
    pub inline fn irqChanged(self: *const HostDevice) bool {
        return (load(&self.record.interrupt) != 0) != (self.raised.load(.seq_cst) != 0);
    }

    /// Gives the GIC the level that `interrupt` says. Any core, and the host's
    /// thread in a native program.
    pub inline fn sync(self: *HostDevice) void {
        if (self.irqChanged()) self.syncNow();
    }

    noinline fn syncNow(self: *HostDevice) void {
        self.irq_mutex.lockUncancelable(self.io);
        defer self.irq_mutex.unlock(self.io);
        self.syncLocked();
    }

    /// Ends with a look at `interrupt` after the last change of `raised`: whoever
    /// sets `interrupt` later finds the new `raised`, and calls in himself.
    fn syncLocked(self: *HostDevice) void {
        while (self.irqChanged()) self.setLevel(self.raised.load(.seq_cst) == 0);
    }

    fn setLevel(self: *HostDevice, level: bool) void {
        self.raised.store(@intFromBool(level), .seq_cst);
        if (self.gic) |gic| gic.setSpiLevel(self.intid, level);
    }

    /// InterruptACK. What is left, or came since the guest read InterruptStatus,
    /// makes a new edge: the guest may have the line as edge-triggered.
    fn acknowledge(self: *HostDevice, bits: u32) void {
        self.irq_mutex.lockUncancelable(self.io);
        defer self.irq_mutex.unlock(self.io);
        _ = @atomicRmw(u32, &self.record.interrupt, .And, ~bits, .seq_cst);
        if (self.raised.load(.seq_cst) != 0) self.setLevel(false);
        self.syncLocked();
    }

    fn half(value: u64, which: u32) u32 {
        return switch (which) {
            0 => @truncate(value),
            1 => @truncate(value >> 32),
            else => 0,
        };
    }

    fn setHalf(value: *u64, which: u32, word: u32) void {
        switch (which) {
            0 => value.* = (value.* & ~@as(u64, 0xffff_ffff)) | word,
            1 => value.* = (value.* & 0xffff_ffff) | (@as(u64, word) << 32),
            else => {},
        }
    }
};

fn kickRecord(io: std.Io, record: *Record) void {
    _ = @atomicRmw(u32, &record.kick, .Add, 1, .seq_cst);
    io.futexWake(u32, &record.kick, std.math.maxInt(u32));
}

// -- A native program's side (include/tinyarm.h) --------------------------------

/// The devices of the running machine, for `interrupt`. The lock is held for a call
/// into the GIC, so that the machine does not go away meanwhile.
var serving: []HostDevice = &.{};
var serving_lock: std.atomic.Mutex = .unlocked;

fn lockServing() void {
    while (!serving_lock.tryLock()) std.atomic.spinLoopHint();
}

/// The machine is about to run.
pub fn publish(hosts: []HostDevice) void {
    lockServing();
    defer serving_lock.unlock();
    serving = hosts;
}

/// The machine is about to go. Whoever waits for a kick finds no machine running.
pub fn withdraw() void {
    lockServing();
    const hosts = serving;
    serving = &.{};
    serving_lock.unlock();
    for (hosts) |*host| host.kick();
}

/// ORs `bits` into the device's `interrupt` and gives the interrupt to the guest.
/// False when no machine with such a device runs.
pub fn interrupt(index: usize, bits: u32) bool {
    lockServing();
    defer serving_lock.unlock();
    if (index >= serving.len) return false;
    const host = &serving[index];
    _ = @atomicRmw(u32, &host.record.interrupt, .Or, bits, .seq_cst);
    host.sync();
    return true;
}

/// The host has given back everything it had before the reset number `number`.
pub fn resetDone(index: usize, number: u32) void {
    if (index >= max_devices) return;
    var threaded: std.Io.Threaded = .init_single_threaded;
    store(&records[index].reset_seen, number);
    threaded.io().futexWake(u32, &records[index].reset_seen, std.math.maxInt(u32));
}

/// Waits until the device's `kick` is not `seen`, at most `timeout_ns`; returns it.
pub fn wait(index: usize, seen: u32, timeout_ns: u64) u32 {
    if (index >= max_devices) return seen;
    const word = &records[index].kick;
    if (load(word) == seen and timeout_ns != 0) {
        var threaded: std.Io.Threaded = .init_single_threaded;
        threaded.io().futexWaitTimeout(u32, word, seen, .{ .duration = .{ .raw = .fromNanoseconds(@min(timeout_ns, std.math.maxInt(i64))), .clock = .awake } }) catch {};
    }
    return load(word);
}

const testing = std.testing;

fn testDevice(spec: config.HostDevice) HostDevice {
    return .init(testing.io, 0, 32 + 16, spec);
}

test "a driver finds the device, its features and its queues" {
    var bytes: [config_size]u8 = @splat(0);
    bytes[8] = 1;
    var dev = testDevice(.{ .device_id = 16, .features = 0b11, .queues = 2, .queue_size = 64, .config = bytes });
    const record = dev.record;
    try testing.expectEqual(@as(u64, 0x7472_6976), dev.read(0x000, .u32));
    try testing.expectEqual(@as(u64, 2), dev.read(0x004, .u32));
    try testing.expectEqual(@as(u64, 16), dev.read(0x008, .u32));
    try testing.expectEqual(@as(u64, 0b11), dev.read(0x010, .u32));
    dev.write(0x014, 1, .u32);
    try testing.expectEqual(@as(u64, 1), dev.read(0x010, .u32)); // VERSION_1
    dev.write(0x014, 2, .u32);
    try testing.expectEqual(@as(u64, 0), dev.read(0x010, .u32));
    // No shared memory: Linux asks for a length of -1.
    try testing.expectEqual(@as(u64, 0xffff_ffff), dev.read(0x0b0, .u32));

    // A feature that was not offered, or none of version 1, is refused.
    dev.write(0x070, 1 | 2, .u32);
    dev.write(0x020, 0b100, .u32);
    dev.write(0x070, 1 | 2 | 8, .u32);
    try testing.expectEqual(@as(u64, 3), dev.read(0x070, .u32));
    dev.write(0x020, 0b10, .u32);
    dev.write(0x070, 1 | 2 | 8, .u32);
    try testing.expectEqual(@as(u64, 3), dev.read(0x070, .u32));
    dev.write(0x024, 1, .u32);
    dev.write(0x020, 1, .u32);
    dev.write(0x070, 1 | 2 | 8, .u32);
    try testing.expectEqual(@as(u64, 11), dev.read(0x070, .u32));
    try testing.expectEqual(version_1 | 0b10, record.driver_features);
    try testing.expectEqual(@as(u32, 4), record.kick); // one a write of the status

    dev.write(0x030, 1, .u32);
    try testing.expectEqual(@as(u64, 64), dev.read(0x034, .u32));
    dev.write(0x038, 128, .u32); // more than offered
    try testing.expectEqual(@as(u64, 64), dev.read(0x038, .u32));
    dev.write(0x038, 16, .u32);
    for ([_]u64{ 0x080, 0x090, 0x0a0 }, 1..) |register, n| {
        dev.write(register, n << 12, .u32);
        dev.write(register + 4, n, .u32);
    }
    dev.write(0x044, 1, .u32);
    try testing.expectEqual(Queue{ .ready = 1, .size = 16, .desc = 0x1_0000_1000, .avail = 0x2_0000_2000, .used = 0x3_0000_3000 }, record.queues[1]);
    try testing.expectEqual(@as(u32, 0), record.queues[0].ready);
    dev.write(0x030, 2, .u32);
    try testing.expectEqual(@as(u64, 0), dev.read(0x034, .u32));
    dev.write(0x044, 1, .u32);
    try testing.expectEqual(@as(u32, 0), record.queues[2].ready);

    dev.write(0x050, 1, .u32);
    try testing.expectEqual(@as(u32, 5), record.kick);
    dev.write(0x050, 2, .u32); // no such queue
    try testing.expectEqual(@as(u32, 5), record.kick);

    try testing.expectEqual(@as(u64, 1), dev.read(0x100 + 8, .u32));
    try testing.expectEqual(@as(u64, 1), dev.read(0x100 + 8, .u8));
    dev.write(0x100 + 4, 0x55, .u32);
    try testing.expectEqual(@as(u8, 0x55), record.config[4]);
    try testing.expectEqual(@as(u32, 6), record.kick);
    try testing.expectEqual(@as(u64, 0x1_0000_0055), dev.read(0x100 + 4, .u32) | dev.read(0x100 + 8, .u32) << 32);
    try testing.expectEqual(@as(u64, 0), dev.read(0x100 + config_size, .u32));
    dev.write(0x100 + config_size, 1, .u32);

    // The host takes it away.
    record.device_id = 0;
    try testing.expectEqual(@as(u64, 0), dev.read(0x008, .u32));
}

test "a reset is over when the host has given the queues back" {
    var dev = testDevice(.{ .device_id = 16, .queues = 1 });
    const record = dev.record;
    // Nobody serves yet: the first reset of a driver does not wait.
    dev.write(0x070, 0, .u32);
    try testing.expectEqual(@as(u32, 1), record.resets);
    try testing.expectEqual(@as(u64, 0), dev.read(0x070, .u32));

    dev.write(0x070, 1, .u32);
    dev.write(0x090, 0x4000_0000, .u32);
    dev.write(0x044, 1, .u32);
    record.interrupt = 1;
    dev.sync();
    try testing.expectEqual(@as(u32, 1), dev.raised.load(.seq_cst));
    const Host = struct {
        fn serve(shared: *Record, status: *u64, queue: *Queue, device: *HostDevice) void {
            var seen: u32 = 0;
            while (load(&shared.resets) != 2) seen = wait(0, seen, std.time.ns_per_ms);
            status.* = device.read(0x070, .u32);
            queue.* = shared.queues[0];
            // Still at work on what it had.
            _ = @atomicRmw(u32, &shared.interrupt, .Or, 1, .seq_cst);
            resetDone(0, 2);
        }
    };
    var during: u64 = 0;
    var queue: Queue = .{};
    const thread = try std.Thread.spawn(.{}, Host.serve, .{ record, &during, &queue, &dev });
    dev.write(0x070, 0, .u32);
    try testing.expectEqual(@as(u32, 2), load(&record.reset_seen));
    thread.join();
    try testing.expectEqual(@as(u64, status_needs_reset), during);
    // Not ready any more, but still where it was, for a host that is at it.
    try testing.expectEqual(Queue{ .size = 256, .avail = 0x4000_0000 }, queue);

    try testing.expectEqual(@as(u64, 0), dev.read(0x070, .u32));
    try testing.expectEqual(@as(u32, 0), record.queues[0].ready);
    try testing.expectEqual(@as(u32, 0), record.interrupt);
    try testing.expectEqual(@as(u32, 0), dev.raised.load(.seq_cst));
}

test "the line follows the interrupt word, and what is left makes a new edge" {
    var gic = gicv3.testGic(2);
    const intid = 32 + 16;
    var dev = testDevice(.{ .device_id = 16 });
    dev.gic = &gic;
    gic.spi_enabled[0] = 1 << 16;
    gic.spi_edge[0] = 1 << 16;
    try testing.expect(!dev.irqChanged());
    dev.record.interrupt = 1;
    try testing.expect(dev.irqChanged());
    dev.sync();
    try testing.expect(!dev.irqChanged());
    try testing.expectEqual(@as(u32, intid), gic.acknowledge(0, 0xf0));
    try testing.expectEqual(@as(u64, 1), dev.read(0x060, .u32));
    // The host changes its config before the guest acknowledges the buffer.
    dev.record.interrupt |= 2;
    dev.write(0x064, 1, .u32);
    gic.endOfInterrupt(0, intid);
    try testing.expectEqual(@as(u32, intid), gic.acknowledge(0, 0xf0));
    try testing.expectEqual(@as(u64, 2), dev.read(0x060, .u32));
    dev.write(0x064, 2, .u32);
    gic.endOfInterrupt(0, intid);
    try testing.expectEqual(gicv3.spurious, gic.acknowledge(0, 0xf0));
    try testing.expect(!dev.irqChanged());
}

test "interrupts from another thread are not lost while others are acknowledged" {
    var gic = gicv3.testGic(1);
    var dev = testDevice(.{ .device_id = 16 });
    dev.gic = &gic;
    gic.spi_enabled[0] = 1 << 16;
    const rounds = 20_000;
    const Host = struct {
        fn serve(shared: *Record, device: *HostDevice, seen: *u32) void {
            for (1..rounds + 1) |round| {
                _ = @atomicRmw(u32, &shared.interrupt, .Or, 1, .seq_cst);
                device.sync();
                while (load(seen) != round) std.atomic.spinLoopHint();
            }
        }
    };
    var seen: u32 = 0;
    const thread = try std.Thread.spawn(.{}, Host.serve, .{ dev.record, &dev, &seen });
    defer thread.join();
    for (1..rounds + 1) |round| {
        while (gic.signal[0].val.load(.seq_cst) == gicv3.no_irq) std.atomic.spinLoopHint();
        const intid = gic.acknowledge(0, 0xf0);
        try testing.expectEqual(@as(u32, 48), intid);
        dev.write(0x064, dev.read(0x060, .u32), .u32);
        gic.endOfInterrupt(0, intid);
        store(&seen, @intCast(round));
    }
}
