//! The host's awake clock, which the guest's generic timer runs on.
//!
//! Reading that clock takes a call and a division. An AArch64 host's own counter (CNTVCT_EL0)
//! is one instruction, but it is not the awake clock: on Apple silicon it goes on while the
//! Mac sleeps, and starts again near zero when the Mac wakes from hibernation; a virtual
//! machine may be stopped and moved. So the counter only measures from an anchor, for one
//! window (a sixteenth to an eighth of a second) after it was last checked against the awake
//! clock. Outside the window, the next core that wants the time checks how far each has moved.
//! If they agree, the window moves on. If not, a new anchor is set from the awake clock.
//!
//! Whatever the counter does, but for what is said below:
//! - The time never goes back, neither on one core nor from one core to another that it
//!   synchronizes with. Under an anchor nobody is given a time after its last window, and the
//!   next anchor starts there or later. A core that still has the old one (compiled code keeps
//!   a copy) finds the counter outside the window.
//! - The time never stands still while the host is awake. A counter that starts again is
//!   outside the window too.
//! - Each time the host sleeps, at most one window of it is counted.
//!
//! Two things are not corrected. The clock has the counter's pace, so it drifts slowly from an
//! awake clock that the host adjusts (NTP). And a counter that starts again is not noticed if
//! the first core to read it finds it in the window all the same: the time then goes back by
//! less than one. That takes a host that hibernates again as soon as it has woken, or a guest
//! that is stopped until the counter is where it was.
//!
//! Hosts of other architectures read the awake clock each time.
const std = @import("std");
const builtin = @import("builtin");
const aot_options = @import("aot_options");

pub const uses_counter = builtin.target.cpu.arch == .aarch64;

/// The awake clock in nanoseconds.
pub inline fn awakeNs(io: std.Io) i96 {
    if (comptime !uses_counter) return std.Io.Timestamp.now(io, .awake).toNanoseconds();
    return process.now(.{ .io = io });
}

/// What compiled code needs to read the clock itself; null if it has not started, or the host
/// has no counter for it.
pub fn current() ?struct { anchor: Anchor, scale: Scale } {
    if (comptime !uses_counter) return null;
    const anchor = process.load() orelse return null;
    return .{ .anchor = anchor, .scale = process.scale };
}

pub const Process = Clock(Machine);
var main_process: Process = .{};

/// One clock for the process: AOT shards, which are objects of their own, use the main
/// module's. With one each, code of the same guest would live in different times.
const process: *Process = if (aot_options.shard < 0)
    &main_process
else
    @extern(*Process, .{ .name = process_symbol });
const process_symbol = "tinyarm_host_clock";

comptime {
    if (uses_counter and aot_options.shards > 0 and aot_options.shard < 0) {
        @export(&main_process, .{ .name = process_symbol });
    }
}

/// `anchor.checked_cnt` for a copy of an anchor that must not be used: no counter that starts
/// at zero comes near it.
pub const never: u64 = 1 << 63;

pub const Anchor = struct {
    /// The time at `base_cnt`.
    base_ns: i64,
    base_cnt: u64,
    /// Where the current window starts: at `base_cnt`, or where the counter last agreed with
    /// the awake clock.
    checked_cnt: u64,
};

/// Ticks of the counter to nanoseconds: ticks * mult_hi + (ticks * mult_lo >> 64).
pub const Scale = extern struct {
    mult_hi: u64 = 0,
    mult_lo: u64 = 0,
    /// A window has 1 << window_shift ticks.
    window_shift: u32 = 0,

    pub fn init(frequency: u64) Scale {
        const rest = std.time.ns_per_s % frequency;
        return .{
            .mult_hi = std.time.ns_per_s / frequency,
            .mult_lo = if (rest == 0) 0 else @intCast(((@as(u128, rest) << 64) + frequency - 1) / frequency),
            .window_shift = std.math.log2_int(u64, frequency) -| 3,
        };
    }

    pub inline fn window(self: Scale) u64 {
        return @as(u64, 1) << @intCast(self.window_shift);
    }

    pub inline fn ns(self: Scale, ticks: u64) i64 {
        const lo: u64 = if (self.mult_lo == 0) 0 else @intCast((@as(u128, ticks) * self.mult_lo) >> 64);
        return @bitCast(ticks *% self.mult_hi +% lo);
    }

    /// The same for a counter that may have gone back, and any distance.
    fn moved(self: Scale, ticks: u64) i64 {
        const signed: i64 = @bitCast(ticks);
        const distance: u128 = @abs(signed);
        const total = @min(distance * self.mult_hi + ((distance * self.mult_lo) >> 64), std.math.maxInt(i64));
        return if (signed < 0) -@as(i64, @intCast(total)) else @intCast(total);
    }
};

/// `Host` has the counter, its frequency and the awake clock: Machine, or a test's own.
fn Clock(comptime Host: type) type {
    return extern struct {
        const Self = @This();

        /// 0 before the first anchor, odd while one is written.
        sequence: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
        base_ns: std.atomic.Value(i64) = .init(0),
        base_cnt: std.atomic.Value(u64) = .init(0),
        checked_cnt: std.atomic.Value(u64) = .init(0),
        /// Written before the first anchor, and not changed after.
        scale: Scale = .{},
        /// Held by the core that checks, for this and what follows.
        busy: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
        /// The awake clock at `checked_cnt`.
        checked_ns: i64 = 0,

        /// How far the counter and the awake clock may differ from one check to the next: more
        /// than adjusting the clock does in a window (0.05%), or an interruption between the
        /// two readings. A new anchor for less would do no harm, only cost time.
        const tolerance_ns = std.time.ns_per_ms;

        inline fn now(self: *Self, host: Host) i64 {
            while (true) {
                if (self.load()) |anchor| {
                    @branchHint(.likely);
                    // Read after the anchor: at worst it is later than the anchor holds.
                    const cnt = host.counter();
                    if (self.holds(anchor, cnt)) {
                        @branchHint(.likely);
                        return self.at(anchor, cnt);
                    }
                }
                if (self.check(host)) |ns| return ns;
            }
        }

        /// The anchor as one core wrote it; null before the first.
        inline fn load(self: *Self) ?Anchor {
            while (true) {
                const sequence = self.sequence.load(.acquire);
                if (sequence == 0) {
                    @branchHint(.unlikely);
                    return null;
                }
                const anchor: Anchor = .{
                    .base_ns = self.base_ns.load(.acquire),
                    .base_cnt = self.base_cnt.load(.acquire),
                    .checked_cnt = self.checked_cnt.load(.acquire),
                };
                if (sequence & 1 == 0 and self.sequence.load(.monotonic) == sequence) {
                    @branchHint(.likely);
                    return anchor;
                }
                self.lock();
                self.unlock();
            }
        }

        /// Whether `cnt` is in the anchor's window. A counter that went back is far outside.
        inline fn holds(self: *const Self, anchor: Anchor, cnt: u64) bool {
            return (cnt -% anchor.checked_cnt) >> @intCast(self.scale.window_shift) == 0;
        }

        inline fn at(self: *const Self, anchor: Anchor, cnt: u64) i64 {
            return anchor.base_ns +% self.scale.ns(cnt -% anchor.base_cnt);
        }

        /// Makes the anchor hold again, unless another core just did. Returns the time itself
        /// on a host without a usable counter.
        noinline fn check(self: *Self, host: Host) ?i64 {
            const frequency = host.frequency();
            if (frequency == 0) return host.awakeNs();

            self.lock();
            defer self.unlock();
            const anchor = self.load() orelse {
                self.scale = .init(frequency);
                const start = self.sample(host);
                self.write(.{ .base_ns = start.ns, .base_cnt = start.cnt, .checked_cnt = start.cnt }, start.ns);
                return null;
            };
            if (self.holds(anchor, host.counter())) return null;

            const sampled = self.sample(host);
            const awake = @max(sampled.ns -| self.checked_ns, 0);
            const counted = self.scale.moved(sampled.cnt -% anchor.checked_cnt);
            if (@abs(counted -| awake) <= tolerance_ns) {
                // Not back: a counter a little behind another core's is soon past it.
                if (counted > 0) {
                    self.checked_ns = sampled.ns;
                    self.checked_cnt.store(sampled.cnt, .release);
                }
                return null;
            }
            // Nobody was given a time after the end of the window.
            const last = self.at(anchor, anchor.checked_cnt +% self.scale.window());
            const next = self.at(anchor, anchor.checked_cnt) +| awake;
            self.write(.{ .base_ns = @max(last, next), .base_cnt = sampled.cnt, .checked_cnt = sampled.cnt }, sampled.ns);
            return null;
        }

        fn write(self: *Self, anchor: Anchor, checked_ns: i64) void {
            const sequence = self.sequence.load(.monotonic);
            self.sequence.store(sequence + 1, .monotonic);
            // Each release keeps the stores before it before it.
            self.base_ns.store(anchor.base_ns, .release);
            self.base_cnt.store(anchor.base_cnt, .release);
            self.checked_cnt.store(anchor.checked_cnt, .release);
            self.sequence.store(sequence + 2, .release);
            self.checked_ns = checked_ns;
        }

        /// Both clocks at one time, as nearly as the host's scheduler lets us.
        fn sample(self: *const Self, host: Host) struct { ns: i64, cnt: u64 } {
            var ns: i64 = undefined;
            var cnt: u64 = undefined;
            var best: u64 = std.math.maxInt(u64);
            for (0..8) |_| {
                const before = host.counter();
                const between = host.awakeNs();
                const after = host.counter();
                const took = after -% before;
                if (took >= best) continue;
                best = took;
                ns = between;
                cnt = after;
                // Some 20 us; it takes a tenth of one if nothing comes between.
                if (took <= self.scale.window() >> 12) break;
            }
            return .{ .ns = ns, .cnt = cnt };
        }

        fn lock(self: *Self) void {
            var spins: u32 = 0;
            while (self.busy.swap(1, .acquire) != 0) {
                spins +%= 1;
                if (spins % 64 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            }
        }

        fn unlock(self: *Self) void {
            self.busy.store(0, .release);
        }
    };
}

const Machine = struct {
    io: std.Io,

    inline fn counter(_: Machine) u64 {
        // Without the ISB the host may read it before what comes first in the guest's program.
        const cnt = asm volatile ("isb\n\tmrs %[ret], cntvct_el0"
            : [ret] "=r" (-> u64),
        );
        if (comptime builtin.is_test) return cnt +% testing.counter_offset.load(.monotonic);
        return cnt;
    }

    fn frequency(_: Machine) u64 {
        if (comptime builtin.is_test) {
            if (testing.frequency) |hz| return hz;
        }
        return asm volatile ("mrs %[ret], cntfrq_el0"
            : [ret] "=r" (-> u64),
        );
    }

    fn awakeNs(self: Machine) i64 {
        return @intCast(std.Io.Timestamp.now(self.io, .awake).toNanoseconds());
    }
};

/// The process's clock in tests: what the host may do to the counter. Compiled code adds the
/// offset to the counter too (arm64_jit/compiler.zig).
pub const testing = struct {
    pub var counter_offset: std.atomic.Value(u64) = .init(0);
    pub var frequency: ?u64 = null;

    /// The counter goes on from another value. Forward: the host has slept for `ticks`.
    pub fn jump(ticks: i64) void {
        _ = counter_offset.fetchAdd(@bitCast(ticks), .seq_cst);
    }

    /// The counter starts again at zero: the host has been in hibernation.
    pub fn reset() void {
        const machine: Machine = undefined;
        _ = counter_offset.fetchSub(machine.counter(), .seq_cst);
    }

    /// Starts the clock again, with the counter and the frequency (null: its own) as given.
    /// Not while anybody reads it.
    pub fn restart(hz: ?u64) void {
        counter_offset.store(0, .seq_cst);
        frequency = hz;
        main_process = .{};
    }

    pub fn window() u64 {
        return main_process.scale.window();
    }

    pub fn windowNs() i64 {
        return main_process.scale.ns(window());
    }

    /// How often the anchor changed since the clock started.
    pub fn anchors() u64 {
        return main_process.sequence.load(.seq_cst) / 2;
    }
};

/// A host with a 24 MHz counter whose time passes only when a test says so.
const TestHost = struct {
    const hz = 24_000_000;
    const scale: Scale = .init(hz);

    cnt: u64 = 77 * hz,
    awake: i64 = 5 * std.time.ns_per_s,
    clock: Clock(*TestHost) = .{},
    frequency_reads: u64 = hz,

    fn counter(self: *TestHost) u64 {
        return self.cnt;
    }

    fn frequency(self: *TestHost) u64 {
        return self.frequency_reads;
    }

    fn awakeNs(self: *TestHost) i64 {
        return self.awake;
    }

    fn now(self: *TestHost) i64 {
        return self.clock.now(self);
    }

    /// The host runs, its awake clock `ppm` faster than the counter.
    fn run(self: *TestHost, ticks: u64, ppm: i64) void {
        self.cnt +%= ticks;
        const ns = scale.ns(ticks);
        self.awake += ns + @divTrunc(ns * ppm, 1_000_000);
    }

    fn sleep(self: *TestHost, ticks: u64) void {
        self.cnt +%= ticks;
    }

    fn anchors(self: *TestHost) u64 {
        return self.clock.sequence.raw / 2;
    }
};

const test_window = TestHost.scale.window();
const test_window_ns = TestHost.scale.ns(test_window);

test "host clock: a scale is exact and its window a sixteenth to an eighth of a second" {
    for ([_]u64{ 1_000_000, 19_200_000, 24_000_000, 24_576_001, 62_500_000, 121_875_000, 1_000_000_000, 1_050_000_000 }) |hz| {
        const scale: Scale = .init(hz);
        try std.testing.expect(scale.window() * 8 <= hz and scale.window() * 16 > hz);
        for ([_]u64{ 0, 1, 2, 47, 48, hz - 1, hz, hz + 1, hz * 3600 * 24 * 365 }) |ticks| {
            const exact: i64 = @intCast(@as(u128, ticks) * std.time.ns_per_s / hz);
            try std.testing.expectEqual(exact, scale.ns(ticks));
            try std.testing.expectEqual(exact, scale.moved(ticks));
            try std.testing.expectEqual(-exact, scale.moved(0 -% ticks));
        }
    }
}

test "host clock: it starts at the awake clock and has the counter's pace" {
    var host: TestHost = .{};
    const start = host.now();
    try std.testing.expectEqual(host.awake, start);
    for (0..10_000) |_| {
        host.run(24_000, 0); // 1 ms
        const elapsed = host.now() - start;
        try std.testing.expect(@abs(elapsed - (host.awake - start)) <= 1);
    }
    try std.testing.expectEqual(1, host.anchors());
}

test "host clock: it goes on when the counter starts again" {
    // In every part of the window, and with the counter near zero more than once.
    var phase: u64 = 0;
    while (phase < test_window + 10) : (phase += test_window / 9) {
        var host: TestHost = .{};
        _ = host.now();
        for (0..3) |again| {
            host.run(phase, 0);
            var last = host.now();
            const awake = host.awake;
            const before = last;
            host.cnt = 1000 + again;
            for (0..1000) |_| {
                const now = host.now();
                try std.testing.expect(now >= last);
                try std.testing.expect(now - before >= host.awake - awake);
                try std.testing.expect(now - before <= host.awake - awake + test_window_ns);
                last = now;
                host.run(24_000, 0);
            }
            try std.testing.expect(host.now() > last);
        }
        try std.testing.expectEqual(4, host.anchors());
    }
}

test "host clock: of each time the host sleeps it counts one window at most" {
    const day = 24 * 3600 * TestHost.hz;
    for ([_]u64{ 1, 24_000, test_window / 2, test_window - 1, test_window, test_window + 1, 5 * test_window, day, 400 * day }) |slept| {
        for ([_]u64{ 0, 1, test_window / 2, test_window - 1, test_window, 3 * test_window }) |phase| {
            var host: TestHost = .{};
            _ = host.now();
            host.run(phase, 0);
            const before = host.now();
            const awake = host.awake;
            host.sleep(slept);
            var last = before;
            for (0..500) |_| {
                const now = host.now();
                try std.testing.expect(now >= last);
                last = now;
                host.run(24_000, 0);
            }
            const counted = host.now() - before - (host.awake - awake);
            try std.testing.expect(counted >= -1);
            try std.testing.expect(counted <= @min(test_window_ns, TestHost.scale.ns(slept)) + 1);
        }
    }
}

test "host clock: a pace that the host adjusts sets no new anchor" {
    for ([_]i64{ -500, 500 }) |ppm| {
        var host: TestHost = .{};
        var last = host.now();
        for (0..600_000) |_| { // 30 minutes
            host.run(72_000, ppm);
            const now = host.now();
            try std.testing.expect(now > last);
            last = now;
        }
        try std.testing.expectEqual(1, host.anchors());
    }
    // As chrony may do it: the clock follows, and does not go back.
    for ([_]i64{ -83_333, 83_333 }) |ppm| {
        var host: TestHost = .{};
        const start = host.now();
        const awake = host.awake;
        var last = start;
        for (0..20_000) |_| {
            host.run(24_000, ppm);
            const now = host.now();
            try std.testing.expect(now > last);
            last = now;
        }
        const ahead = last - start - (host.awake - awake);
        try std.testing.expect(ahead >= -@divTrunc(test_window_ns, 10));
        if (ppm > 0) try std.testing.expect(ahead <= std.time.ns_per_ms);
    }
}

test "host clock: a sleep is found however long nobody read the clock" {
    var host: TestHost = .{};
    const start = host.now();
    const awake = host.awake;
    host.run(10 * 3600 * TestHost.hz, 100);
    host.sleep(30 * TestHost.hz);
    try std.testing.expect(@abs(host.now() - start - (host.awake - awake)) <= 1);
}

test "host clock: a host without a counter's frequency reads the awake clock" {
    var host: TestHost = .{ .frequency_reads = 0 };
    try std.testing.expectEqual(host.awake, host.now());
    host.awake += 5;
    try std.testing.expectEqual(host.awake, host.now());
}

test "host clock: cores with old copies of the anchor stay in one time" {
    var prng: std.Random.DefaultPrng = .init(0x7ea5);
    const r = prng.random();
    for (0..200) |_| {
        var host: TestHost = .{};
        var last = host.now();
        // Compiled code: a copy of the anchor, and when it was taken.
        var copies: [4]Anchor = @splat(host.clock.load().?);
        var ages: [4]u32 = @splat(0);
        for (0..5_000) |_| {
            switch (r.uintLessThan(u32, 1000)) {
                0 => host.cnt = r.uintLessThan(u64, 1 << 44),
                1...3 => host.sleep(r.uintLessThan(u64, @as(u64, 1) << r.intRangeAtMost(u6, 1, 45))),
                4...6 => host.run(r.uintLessThan(u64, 2 * test_window), 0),
                else => host.run(r.uintLessThan(u64, 12_000), r.intRangeAtMost(i64, -500, 500)),
            }
            const core = r.uintLessThan(usize, copies.len);
            ages[core] += 1;
            // A chunk of compiled code ends.
            if (ages[core] > r.uintLessThan(u32, 20)) {
                copies[core] = host.clock.load().?;
                ages[core] = 0;
            }
            const now = if (r.boolean() and host.clock.holds(copies[core], host.cnt))
                host.clock.at(copies[core], host.cnt)
            else
                host.now();
            try std.testing.expect(now >= last);
            last = now;
        }
    }
}

test "host clock: threads that synchronize see no time go back while the counter jumps" {
    if (comptime !uses_counter or builtin.single_threaded) return error.SkipZigTest;
    testing.restart(null);
    defer testing.restart(null);
    const io = std.testing.io;
    const Reader = struct {
        latest: std.atomic.Value(i64) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        went_back: std.atomic.Value(u64) = .init(0),
        reads: std.atomic.Value(u64) = .init(0),

        fn read(self: *@This()) void {
            var reads: u64 = 0;
            while (!self.stop.load(.acquire)) {
                const before = self.latest.load(.seq_cst);
                const now: i64 = @intCast(awakeNs(std.testing.io));
                if (now < before) _ = self.went_back.fetchAdd(1, .seq_cst);
                _ = self.latest.fetchMax(now, .seq_cst);
                reads += 1;
            }
            _ = self.reads.fetchAdd(reads, .seq_cst);
        }
    };
    var reader: Reader = .{};
    var threads: [3]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Reader.read, .{&reader});
    const start = awakeNs(io);
    const began = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    const jumps = 100;
    for (0..jumps) |i| {
        try io.sleep(.fromMilliseconds(2), .awake);
        switch (i % 4) {
            0 => testing.jump(1 << 42),
            1 => testing.jump(3 << 20),
            2 => testing.reset(),
            else => testing.jump(-(1 << 21)),
        }
    }
    const counted = awakeNs(io) - start;
    const awake = std.Io.Timestamp.now(io, .awake).toNanoseconds() - began;
    reader.stop.store(true, .release);
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(0, reader.went_back.load(.seq_cst));
    try std.testing.expect(reader.reads.load(.seq_cst) > 1000);
    try std.testing.expect(counted + std.time.ns_per_ms >= awake);
    try std.testing.expect(counted <= awake + (jumps + 1) * testing.windowNs());
}
