//! Idle waiting for the core that runs the device hooks (the boot core).
//!
//! An idle guest sleeps until its next timer, unless the host has something
//! for it: data on the network socket or stdin (`wait` polls those fds), or
//! an event from another thread, which calls `kick`: console input and stop
//! or snapshot requests from an embedder, interrupts and virtqueue notifies
//! from other cores. Without this the core had to wake every millisecond to
//! poll its devices.
//!
//! One VM runs per process (see lib.zig), so the wake pipe is process-global.
//! WASI has neither pipes nor poll on arbitrary fds here: `wait` just sleeps.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const supported = builtin.target.os.tag != .wasi;

/// The longest idle sleep: everything that should end it kicks or polls, so
/// this only bounds the cost of a missed wakeup.
pub const max_idle_ns: u64 = std.time.ns_per_s;

var pipe_fds: [2]posix.fd_t = .{ -1, -1 };
var pending: std.atomic.Value(bool) = .init(false);
var opened: std.atomic.Value(bool) = .init(false);
var open_lock: std.atomic.Mutex = .unlocked;

/// Creates the wake pipe (idempotent). On failure `wait` falls back to a
/// plain sleep, capped as before, so kicks cannot be missed.
pub fn open() void {
    if (!supported or opened.load(.acquire)) return;
    while (!open_lock.tryLock()) std.atomic.spinLoopHint();
    defer open_lock.unlock();
    if (opened.load(.acquire)) return;
    var fds: [2]i32 = undefined;
    if (builtin.target.os.tag == .linux) {
        const rc = std.os.linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
        if (posix.errno(rc) != .SUCCESS) return;
    } else {
        if (std.c.pipe(&fds) != 0) return;
        for (fds) |fd| {
            const flags = std.c.fcntl(fd, std.c.F.GETFL);
            _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
        }
    }
    pipe_fds = .{ fds[0], fds[1] };
    opened.store(true, .release);
}

/// Ends a `wait` in progress (or makes the next one return at once).
/// Thread-safe and cheap when a kick is already pending.
pub fn kick() void {
    if (!supported or !opened.load(.acquire)) return;
    if (pending.swap(true, .acq_rel)) return;
    const byte = [1]u8{1};
    if (builtin.target.os.tag == .linux) {
        _ = std.os.linux.write(pipe_fds[1], &byte, 1);
    } else {
        _ = std.c.write(pipe_fds[1], &byte, 1);
    }
}

/// Sleeps up to `max_ns`, or until a kick or until one of `fds` reports one
/// of its events. `fds` has room for the wake pipe at index 0.
pub fn wait(max_ns: u64, fds: []posix.pollfd) void {
    if (max_ns == 0) return;
    if (!supported or !opened.load(.acquire)) return sleepNanos(@min(max_ns, std.time.ns_per_ms));
    // poll takes milliseconds: sleep a shorter remainder outright (it
    // cannot be kicked, but is less than a millisecond).
    if (max_ns < std.time.ns_per_ms) return sleepNanos(max_ns);
    fds[0] = .{ .fd = pipe_fds[0], .events = posix.POLL.IN, .revents = 0 };
    const timeout_ms: i32 = @intCast(@min(max_ns / std.time.ns_per_ms, std.math.maxInt(i32)));
    _ = posix.poll(fds, timeout_ms) catch return sleepNanos(std.time.ns_per_ms);
    if (fds[0].revents & posix.POLL.IN != 0) {
        var buf: [64]u8 = undefined;
        while (posix.read(pipe_fds[0], &buf) catch 0 > 0) {}
        // After draining: a kick that lands between the two finds `pending`
        // set and writes nothing, but this core is awake and rechecks.
        pending.store(false, .release);
    }
}

pub fn sleepNanos(ns: u64) void {
    if (ns == 0) return;
    switch (builtin.target.os.tag) {
        .wasi => {
            const wasi = std.os.wasi;
            var subscription: wasi.subscription_t = .{
                .userdata = 0,
                .u = .{ .tag = .CLOCK, .u = .{ .clock = .{ .id = .MONOTONIC, .timeout = ns, .precision = 0, .flags = 0 } } },
            };
            var event: wasi.event_t = undefined;
            var nevents: usize = 0;
            _ = wasi.poll_oneoff(&subscription, &event, 1, &nevents);
        },
        .linux => {
            var req: std.os.linux.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
            _ = std.os.linux.nanosleep(&req, null);
        },
        else => {
            var req: std.c.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
            _ = std.c.nanosleep(&req, null);
        },
    }
}

test "a kick ends a wait at once and does not leave it pending" {
    if (!supported) return error.SkipZigTest;
    open();
    var fds: [1]posix.pollfd = undefined;
    kick();
    const io = std.testing.io;
    var start = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    wait(5 * std.time.ns_per_s, &fds);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toNanoseconds() - start < std.time.ns_per_s);
    try std.testing.expect(!pending.load(.acquire));
    // No kick: waits out its time.
    start = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    wait(20 * std.time.ns_per_ms, &fds);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toNanoseconds() - start >= 15 * std.time.ns_per_ms);
}
