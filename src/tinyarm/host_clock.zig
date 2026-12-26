//! The host's awake clock, which the guest's generic timer runs on.
//!
//! Reading that clock takes a call and a division. An AArch64 host's own counter (CNTVCT_EL0)
//! is one instruction, but it is not the awake clock: on Apple silicon it goes on while the
//! Mac sleeps, and starts again near zero when the Mac wakes from hibernation; a virtual
//! machine may be stopped and moved. So the counter only measures from a base that comes from
//! the awake clock, and for one window at a time (a sixteenth to an eighth of a second). Outside
//! the window, the next core that wants the time compares how far the counter and the awake
//! clock have moved since it was opened, and opens the next one. If they agree, the base stays.
//! If not, the next window has a new one.
//!
//! What this gives:
//! - The time does not go back, neither on one core nor from one core to another that it
//!   synchronizes with. A window has no time after its end, and the next one has none before
//!   that. Each has a number, and whoever has read the counter then looks if the number is
//!   still the current one: a window that another has followed is not used, even if the counter
//!   is in it again. Compiled code, which has a copy of the window, does the same.
//! - The time does not stand still while the host is awake. A counter that starts again is
//!   outside the window too.
//! - Each time the host sleeps, at most one window of it is counted.
//! - No core waits for one that the host has stopped. Each may open the next window, without a
//!   lock, and the first to do so wins.
//!
//! Two things are not corrected:
//! - The clock has the counter's pace, so it drifts slowly from an awake clock that the host
//!   adjusts (NTP).
//! - A counter that starts again is noticed by the first core that finds it outside the current
//!   window. If it is inside, or gets there within the microsecond or two that this takes, the
//!   time goes back by less than a window, and is late until the window ends. That takes a host
//!   that hibernates again as soon as it has woken, or a guest that is stopped until the counter
//!   is where it was.
//!
//! All cores of the host must have the same counter, as Arm requires. A difference of a
//! microsecond only shows in the time. With more, a window that one core has opened looks to
//! another as if the counter had started again, and the clock runs much too fast.
//!
//! Hosts of other architectures read the awake clock each time.
const std = @import("std");
const builtin = @import("builtin");
const aot_options = @import("aot_options");

pub const uses_counter = builtin.target.cpu.arch == .aarch64;

/// The awake clock in nanoseconds.
pub inline fn awakeNs(io: std.Io) i96 {
    if (comptime !uses_counter) return std.Io.Timestamp.now(io, .awake).toNanoseconds();
    if (comptime builtin.is_test) {
        if (testing.on_read) |on_read| on_read();
    }
    return process.now(.{ .io = io });
}

/// What compiled code needs to read the clock itself; null if it has not started, or the host
/// has no counter for it. The window may be used while `current_number` has its number.
pub fn current() ?struct { window: Window, scale: Scale } {
    if (comptime !uses_counter) return null;
    const window = process.load() orelse return null;
    return .{ .window = window, .scale = process.loadScale() };
}

pub const current_number: *const u64 = &process.number.raw;

/// A number that no window has.
pub const no_window: u64 = std.math.maxInt(u64);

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

pub const Window = struct {
    number: u64,
    /// The time at `base_cnt`.
    base_ns: i64,
    base_cnt: u64,
    /// Where the window starts.
    opened_cnt: u64,

    /// How many windows `cnt` is after this one: 0 if it is in it. A counter that went back is
    /// very far.
    inline fn distance(self: Window, scale: Scale, cnt: u64) u64 {
        return (cnt -% self.opened_cnt) >> @intCast(scale.window_shift);
    }

    inline fn at(self: Window, scale: Scale, cnt: u64) i64 {
        return self.base_ns +% scale.ns(cnt -% self.base_cnt);
    }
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

        /// The current window's, 0 before the first. The low bits are the index of its slot.
        number: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
        /// Written before the first window, and always with the same values.
        scale: Scale = .{},
        /// A bit for each slot in use: the current window's, and those that a core is writing.
        taken: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
        slots: [32]Slot = @splat(.{}),

        const Index = u5;
        const Slot = extern struct {
            base_ns: std.atomic.Value(i64) = .init(0),
            base_cnt: std.atomic.Value(u64) = .init(0),
            opened_cnt: std.atomic.Value(u64) = .init(0),
            /// The awake clock at `opened_cnt`.
            opened_ns: std.atomic.Value(i64) = .init(0),
        };

        /// How far the counter and the awake clock may differ from one window to the next: more
        /// than adjusting the clock does in one (0.05%), or an interruption between the two
        /// readings. A new base for less would do no harm, only cost time.
        const tolerance_ns = std.time.ns_per_ms;

        inline fn now(self: *Self, host: Host) i64 {
            while (true) {
                const number = self.number.load(.acquire);
                const window = self.read(number);
                const cnt = host.counter();
                // The processor may do these two in the other order, but not with a stop of the
                // host in between.
                const other = self.number.load(.monotonic) ^ number;
                const scale = self.loadScale();
                if (other | window.distance(scale, cnt) == 0 and number != 0) {
                    @branchHint(.likely);
                    return window.at(scale, cnt);
                }
                if (other != 0) continue;
                if (self.open(host, number, cnt)) |ns| return ns;
            }
        }

        /// The current window; null before the first.
        fn load(self: *const Self) ?Window {
            while (true) {
                const number = self.number.load(.acquire);
                if (number == 0) return null;
                const window = self.read(number);
                if (self.number.load(.monotonic) == number) return window;
            }
        }

        /// The window with this number, but only if that is the current one after the call too:
        /// its slot may have been given to another. Whoever finds something of that here
        /// (acquire) also finds the number changed.
        inline fn read(self: *const Self, number: u64) Window {
            const slot = self.slotOf(number);
            return .{
                .number = number,
                .base_ns = slot.base_ns.load(.acquire),
                .base_cnt = slot.base_cnt.load(.acquire),
                .opened_cnt = slot.opened_cnt.load(.acquire),
            };
        }

        inline fn slotOf(self: *const Self, number: u64) *const Slot {
            return &self.slots[@as(Index, @truncate(number))];
        }

        inline fn loadScale(self: *const Self) Scale {
            return .{
                .mult_hi = @atomicLoad(u64, &self.scale.mult_hi, .monotonic),
                .mult_lo = @atomicLoad(u64, &self.scale.mult_lo, .monotonic),
                .window_shift = @atomicLoad(u32, &self.scale.window_shift, .monotonic),
            };
        }

        /// For a core that found the counter at `found`, outside the window `number`: opens the
        /// next, unless another core is first. Returns the time itself on a host without a
        /// usable counter.
        noinline fn open(self: *Self, host: Host, number: u64, found: u64) ?i64 {
            const frequency = host.frequency();
            if (frequency == 0) return host.awakeNs();

            if (number == 0) {
                const scale: Scale = .init(frequency);
                @atomicStore(u64, &self.scale.mult_hi, scale.mult_hi, .monotonic);
                @atomicStore(u64, &self.scale.mult_lo, scale.mult_lo, .monotonic);
                @atomicStore(u32, &self.scale.window_shift, scale.window_shift, .monotonic);
                const start = sample(host, scale);
                self.replace(.{ .number = 0, .base_ns = start.ns, .base_cnt = start.cnt, .opened_cnt = start.cnt }, start.ns);
                return null;
            }
            const last = self.read(number);
            const last_ns = self.slotOf(number).opened_ns.load(.acquire);
            if (self.number.load(.monotonic) != number) return null;

            const scale = self.loadScale();
            const sampled = sample(host, scale);
            const ticks = sampled.cnt -% last.opened_cnt;
            // Up to 1 us before the window is nothing: another core has just opened it, and the
            // processor had read the counter before it had the window.
            const little = scale.window() >> 16;
            const started_again = @as(i64, @bitCast(last.opened_cnt -% found)) > little;
            if (!started_again and ticks +% little < scale.window() + little) return null;

            const counted = scale.moved(ticks);
            const awake = @max(sampled.ns -| last_ns, 0);
            var next = last;
            next.opened_cnt = sampled.cnt;
            if (started_again or counted < 0 or @abs(counted -| awake) > tolerance_ns) {
                // Nobody was given a time after the end of the window.
                const end = last.at(scale, last.opened_cnt +% scale.window());
                next.base_ns = @max(end, last.at(scale, last.opened_cnt) +| awake);
                next.base_cnt = sampled.cnt;
            }
            self.replace(next, sampled.ns);
            return null;
        }

        /// Opens `next` in the place of the window whose number it has, and gives it one of its
        /// own. Does nothing if that is no longer the current one.
        fn replace(self: *Self, next: Window, opened_ns: i64) void {
            // None is left if that many cores have been stopped below: the caller comes again.
            const index = self.take() orelse return std.Thread.yield() catch {};
            const slot = &self.slots[index];
            // Release: see read().
            slot.base_ns.store(next.base_ns, .release);
            slot.base_cnt.store(next.base_cnt, .release);
            slot.opened_cnt.store(next.opened_cnt, .release);
            slot.opened_ns.store(opened_ns, .release);
            const number = (next.number | std.math.maxInt(Index)) + 1 + index;
            if (self.number.cmpxchgStrong(next.number, number, .release, .monotonic) != null) {
                self.give(index);
            } else if (next.number != 0) {
                self.give(@truncate(next.number));
            }
        }

        fn take(self: *Self) ?Index {
            var taken = self.taken.load(.monotonic);
            while (taken != std.math.maxInt(u32)) {
                const index: Index = @intCast(@ctz(~taken));
                const bit = @as(u32, 1) << index;
                taken = self.taken.fetchOr(bit, .acquire);
                if (taken & bit == 0) return index;
            }
            return null;
        }

        /// Not for the current window's slot: another core would write the next window there, and
        /// others would read it with the old number.
        fn give(self: *Self, index: Index) void {
            std.debug.assert(@as(Index, @truncate(self.number.load(.monotonic))) != index);
            _ = self.taken.fetchAnd(~(@as(u32, 1) << index), .release);
        }

        /// Both clocks at one time, as nearly as the host's scheduler lets us.
        fn sample(host: Host, scale: Scale) struct { ns: i64, cnt: u64 } {
            var ns: i64 = undefined;
            var cnt: u64 = undefined;
            var best: ?u64 = null;
            for (0..8) |_| {
                const before = host.counter();
                const between = host.awakeNs();
                const after = host.counter();
                const took = after -% before;
                if (best) |least| if (took >= least) continue;
                best = took;
                ns = between;
                cnt = after;
                // Some 20 us; it takes a tenth of one if nothing comes between.
                if (took <= scale.window() >> 12) break;
            }
            return .{ .ns = ns, .cnt = cnt };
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
        if (comptime builtin.is_test) return cnt +% testing.counter_offset.load(.acquire);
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
    /// Called each time the interpreter or the host itself wants the time.
    pub var on_read: ?*const fn () void = null;

    /// The counter goes on from another value. Forward: the host has slept for `ticks`.
    pub fn jump(ticks: i64) void {
        _ = counter_offset.fetchAdd(@bitCast(ticks), .seq_cst);
    }

    /// The counter goes on from `cnt`. Near zero: the host has been in hibernation.
    pub fn place(cnt: u64) void {
        const machine: Machine = undefined;
        _ = counter_offset.fetchAdd(cnt -% machine.counter(), .seq_cst);
    }

    /// The `i`th of `count` changes that a host makes while cores read the clock: it hibernates,
    /// sleeps, is moved, sleeps for half a window. None takes the counter where it has been
    /// before: if no core got to run since, it could be in the current window again, and what
    /// the clock then does is not promised.
    pub fn change(i: usize, count: usize) void {
        switch (i % 4) {
            0 => place((count - i) * 8 * window()),
            1 => jump(1 << 42),
            2 => jump(-(1 << 41)),
            else => jump(@intCast(window() / 2)),
        }
    }

    /// Starts the clock again, with the counter and the frequency (null: its own) as given.
    /// Not while anybody reads it.
    pub fn restart(hz: ?u64) void {
        counter_offset.store(0, .seq_cst);
        frequency = hz;
        on_read = null;
        main_process = .{};
    }

    pub fn window() u64 {
        return main_process.scale.window();
    }

    pub fn windowNs() i64 {
        return main_process.scale.ns(window());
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
    /// Called at each reading of the host: what happens there while a core wants the time.
    during: ?*const fn (*TestHost) void = null,

    fn counter(self: *TestHost) u64 {
        if (self.during) |during| during(self);
        return self.cnt;
    }

    fn frequency(self: *TestHost) u64 {
        return self.frequency_reads;
    }

    fn awakeNs(self: *TestHost) i64 {
        if (self.during) |during| during(self);
        return self.awake;
    }

    fn now(self: *TestHost) i64 {
        return self.clock.now(self);
    }

    /// What compiled code does with its copy of a window (arm64_jit/compiler.zig). Null: it
    /// leaves the read to the interpreter.
    fn compiledNow(self: *TestHost, copy: Window) ?i64 {
        const cnt = self.counter();
        if ((self.clock.number.raw ^ copy.number) | copy.distance(scale, cnt) != 0) return null;
        return copy.at(scale, cnt);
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

    fn base(self: *const TestHost) u64 {
        return self.clock.load().?.base_cnt;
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
    const base = host.base();
    try std.testing.expectEqual(host.awake, start);
    for (0..10_000) |_| {
        host.run(24_000, 0); // 1 ms
        const elapsed = host.now() - start;
        try std.testing.expect(@abs(elapsed - (host.awake - start)) <= 1);
    }
    try std.testing.expectEqual(base, host.base());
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
            // It took one new base.
            try std.testing.expectEqual(1000 + again, host.base());
        }
    }
}

test "host clock: a counter that starts again just before the window is noticed" {
    for ([_]u64{ 100, 1000, 24_000, test_window / 2, test_window, 2 * test_window }) |ticks| {
        var host: TestHost = .{};
        _ = host.now();
        host.run(ticks / 2, 0);
        const last = host.now();
        host.cnt = host.clock.load().?.opened_cnt - ticks;
        try std.testing.expect(host.now() >= last);
        host.run(2 * ticks, 0);
        try std.testing.expect(host.now() > last);
    }
    // The counter gets into the window while the core looks.
    const Runs = struct {
        fn during(host: *TestHost) void {
            host.run(40, 0);
        }
    };
    var host: TestHost = .{};
    _ = host.now();
    host.run(1000, 0);
    const last = host.now();
    host.cnt = host.clock.load().?.opened_cnt - 80;
    host.during = Runs.during;
    try std.testing.expect(host.now() >= last);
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

test "host clock: a pace that the host adjusts takes no new base" {
    for ([_]i64{ -500, 500 }) |ppm| {
        var host: TestHost = .{};
        var last = host.now();
        const base = host.base();
        for (0..600_000) |_| { // 30 minutes
            host.run(72_000, ppm);
            const now = host.now();
            try std.testing.expect(now > last);
            last = now;
        }
        try std.testing.expectEqual(base, host.base());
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

test "host clock: cores whose counters differ by a microsecond take no new base" {
    const Runs = struct {
        fn during(host: *TestHost) void {
            host.run(3, 0); // 125 ns
        }
    };
    const microsecond = TestHost.hz / 1_000_000;
    var host: TestHost = .{ .during = Runs.during };
    const start = host.now();
    const awake = host.awake;
    const base = host.base();
    for (0..20_000) |_| { // 1 s
        // The first opens the windows, and the other finds itself before them.
        for ([_]u64{ microsecond, 0 }) |ahead| {
            host.cnt += ahead;
            const elapsed = host.now() - start;
            host.cnt -= ahead;
            try std.testing.expect(@abs(elapsed - (host.awake - awake)) <= 2 * std.time.ns_per_us);
        }
        host.run(1200, 0);
    }
    try std.testing.expectEqual(base, host.base());
}

test "host clock: a host without a counter's frequency reads the awake clock" {
    var host: TestHost = .{ .frequency_reads = 0 };
    try std.testing.expectEqual(host.awake, host.now());
    host.awake += 5;
    try std.testing.expectEqual(host.awake, host.now());
}

test "host clock: a window that another has followed is not used when the counter is in it again" {
    // The counter starts again, another core notices, and the counter comes to where it was
    // before, all while the host has stopped a core that has read the window but not the counter.
    const Stopped = struct {
        var old: Window = undefined;
        var latest: i64 = undefined;

        fn during(host: *TestHost) void {
            host.during = null;
            for ([_]u64{ old.opened_cnt - 10 * test_window, old.opened_cnt - 100 }) |cnt| {
                host.cnt = cnt;
                latest = host.now();
            }
            host.cnt = old.opened_cnt + 1000;
        }
    };
    var host: TestHost = .{};
    _ = host.now();
    host.run(test_window / 2, 0);
    for ([_]bool{ false, true }) |compiled| {
        _ = host.now();
        Stopped.old = host.clock.load().?;
        host.during = Stopped.during;
        const now = if (compiled) host.compiledNow(Stopped.old) orelse host.now() else host.now();
        try std.testing.expect(host.during == null);
        try std.testing.expect(now >= Stopped.latest);
        host.run(3 * test_window, 0);
    }
}

test "host clock: no core waits for one that is stopped while it opens a window" {
    const Stopped = struct {
        var others: anyerror!void = undefined;

        fn during(host: *TestHost) void {
            host.during = null;
            others = othersRead(host);
        }

        fn othersRead(host: *TestHost) !void {
            var last = host.now();
            const start = last;
            const awake = host.awake;
            for (0..5000) |i| {
                if (i == 1000) host.sleep(3600 * TestHost.hz);
                if (i == 3000) host.cnt = 0;
                host.run(2400, 0); // 0.1 ms
                const now = host.now();
                try std.testing.expect(now >= last);
                last = now;
            }
            const elapsed = host.awake - awake;
            try std.testing.expect(last - start >= elapsed - 1 and last - start <= elapsed + 2 * test_window_ns);
        }
    };
    // The first window as well.
    for ([_]bool{ true, false }) |first| {
        var host: TestHost = .{};
        if (!first) {
            _ = host.now();
            host.run(2 * test_window, 0);
        }
        Stopped.others = error.NotStopped;
        host.during = Stopped.during;
        const before = host.awake;
        const now = host.now();
        try Stopped.others;
        // The one that was stopped comes too late with its window, and uses theirs.
        try std.testing.expect(now >= before);
        try std.testing.expect(host.now() >= now);
        try std.testing.expectEqual(2400, host.base());
        // One slot is the current window's, the others are free.
        try std.testing.expectEqual(1, @popCount(host.clock.taken.raw));
    }
}

test "host clock: a core that finds no free slot for a window comes again" {
    var host: TestHost = .{};
    var last = host.now();
    const window = host.clock.load().?;
    var indexes: [31]u5 = undefined;
    for (&indexes) |*index| index.* = host.clock.take().?;
    try std.testing.expectEqual(null, host.clock.take());
    host.clock.replace(window, host.awake);
    try std.testing.expectEqual(window.number, host.clock.number.raw);
    for (indexes) |index| {
        host.clock.give(index);
        host.run(test_window + 1, 0);
        const now = host.now();
        try std.testing.expect(now > last);
        try std.testing.expect(host.clock.number.raw != window.number);
        last = now;
    }
    try std.testing.expectEqual(1, @popCount(host.clock.taken.raw));
}

/// Cores that read the clock, with the interpreter or with a copy as compiled code has it, while
/// anything happens to the host between two of their readings of it, other cores' reads included.
const Model = struct {
    host: TestHost = .{ .during = during },
    prng: std.Random.DefaultPrng = .init(0x7ea5),
    /// The latest time that a core was given.
    latest: i64 = std.math.minInt(i64),
    failed: bool = false,
    /// Cores that are reading now.
    reading: u32 = 0,
    copies: [4]Window = undefined,
    /// Windows from before.
    old: [16]Window = undefined,
    /// Times that the host slept or the counter started again.
    changes: u32 = 0,

    fn during(host: *TestHost) void {
        const self: *Model = @alignCast(@fieldParentPtr("host", host));
        const r = self.prng.random();
        host.run(r.intRangeAtMost(u64, 1, 20), 0);
        if (r.uintLessThan(u32, 4) == 0) self.happens();
    }

    fn happens(self: *Model) void {
        const r = self.prng.random();
        switch (r.uintLessThan(u32, 1000)) {
            0...9 => self.host.run(r.uintLessThan(u64, 2 * test_window), 0),
            10...14 => {
                self.host.sleep(r.uintLessThan(u64, @as(u64, 1) << r.intRangeAtMost(u6, 1, 40)));
                self.changes += 1;
            },
            15...24 => self.startAgain(),
            25...600 => self.host.run(r.uintLessThan(u64, 12_000), r.intRangeAtMost(i64, -500, 500)),
            else => if (self.reading < 6) self.read(),
        }
    }

    /// The counter goes on from anywhere, or from a window that some core may still have.
    fn startAgain(self: *Model) void {
        const r = self.prng.random();
        const window = self.host.clock.load() orelse return;
        const old = self.old[r.uintLessThan(usize, self.old.len)];
        const cnt = switch (r.uintLessThan(u32, 3)) {
            0 => r.uintLessThan(u64, 1 << 62),
            1 => window.opened_cnt -% (1000 + r.uintLessThan(u64, @as(u64, 1) << r.intRangeAtMost(u6, 1, 22))),
            else => old.opened_cnt +% r.uintLessThan(u64, test_window),
        };
        // The clock does not promise to notice that.
        if (window.distance(TestHost.scale, cnt) == 0 or window.distance(TestHost.scale, cnt +% 1000) == 0) return;
        self.host.cnt = cnt;
        self.changes += 1;
        // It is on its way there: somebody has to look before.
        if (window.opened_cnt -% cnt < 1 << 50) {
            self.host.during = null;
            defer self.host.during = during;
            self.latest = @max(self.latest, self.host.now());
        }
    }

    fn read(self: *Model) void {
        const r = self.prng.random();
        self.reading += 1;
        defer self.reading -= 1;
        // What this core knows, as it synchronizes with those that have read before.
        const latest = self.latest;
        const copy = &self.copies[r.uintLessThan(usize, self.copies.len)];
        // A chunk of compiled code starts.
        if (r.uintLessThan(u32, 20) == 0) copy.* = self.host.clock.load().?;
        const now = (if (r.boolean()) self.host.compiledNow(copy.*) else null) orelse self.host.now();
        if (now < latest) self.failed = true;
        self.latest = @max(self.latest, now);
        if (r.uintLessThan(u32, 200) == 0) self.old[r.uintLessThan(usize, self.old.len)] = self.host.clock.load().?;
    }
};

test "host clock: no core is behind another whatever happens to the host while they read" {
    var model: Model = .{};
    const start = model.host.clock.now(&model.host);
    const awake = model.host.awake;
    model.latest = start;
    model.copies = @splat(model.host.clock.load().?);
    model.old = @splat(model.host.clock.load().?);
    for (0..1_000_000) |_| {
        model.happens();
        try std.testing.expect(!model.failed);
    }
    // It has all the time the host was awake, and one window at most for each change.
    const counted = model.host.now() - start;
    const elapsed = model.host.awake - awake;
    const drift = @divTrunc(elapsed, 2000) + std.time.ns_per_ms;
    try std.testing.expect(counted >= elapsed - drift);
    try std.testing.expect(counted <= elapsed + drift + model.changes * test_window_ns);
    try std.testing.expect(model.changes > 1000);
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
    const before = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    const start = awakeNs(io);
    const began = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    var reader: Reader = .{};
    var threads: [3]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Reader.read, .{&reader});
    const changes = 100;
    for (0..changes) |i| {
        try io.sleep(.fromMilliseconds(2), .awake);
        testing.change(i, changes);
    }
    const ended = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    const counted = awakeNs(io) - start;
    const after = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    reader.stop.store(true, .release);
    for (threads) |thread| thread.join();
    try std.testing.expectEqual(0, reader.went_back.load(.seq_cst));
    try std.testing.expect(reader.reads.load(.seq_cst) > 1000);
    try std.testing.expect(counted + std.time.ns_per_ms >= ended - began);
    try std.testing.expect(counted <= after - before + (changes + 1) * testing.windowNs());
}
