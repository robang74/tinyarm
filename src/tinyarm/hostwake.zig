//! Idle waiting for emulated cores: sleep until a deadline (the core's next
//! guest timer), or until another thread kicks the core, or until host fds
//! have input.
//!
//! The core that runs the device hooks (the boot core) waits on the
//! process-global waker (`open`, `kick`, `wait`), which also watches the
//! network socket and stdin: it is kicked by console input and stop or
//! snapshot requests from an embedder, and by other cores' interrupts and
//! virtqueue notifies. One VM runs per process (see lib.zig). The other cores
//! of a multi-core machine each have a `Waker` of their own, kicked by
//! interrupts (smp.zig).
//!
//! Timeouts are exact (nanoseconds, no timer coalescing), so guest
//! high-resolution timers fire on time: poll takes milliseconds, and Darwin
//! adds coalescing leeway to poll, nanosleep and futex timeouts that grows
//! with the timeout. Darwin waits in a kqueue with a critical (uncoalesced)
//! nanosecond timer, Linux in ppoll. WASI has neither pipes nor poll on
//! arbitrary fds here: `wait` just sleeps.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const supported = builtin.target.os.tag != .wasi;

/// The longest idle sleep: everything that should end it kicks or polls, so
/// this only bounds the cost of a missed wakeup.
pub const max_idle_ns: u64 = std.time.ns_per_s;

/// A wake pipe (and on Darwin a kqueue watching it).
pub const Waker = struct {
    pipe: [2]posix.fd_t = .{ -1, -1 },
    kq: c_int = -1,
    pending: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),

    const timer_ident: usize = 0x7477_616b; // "twak"

    /// Returns false when the host cannot provide one; `wait` then sleeps
    /// at most a millisecond at a time, so kicks are never missed.
    pub fn open(self: *Waker) bool {
        if (!supported) return false;
        var fds: [2]i32 = undefined;
        if (builtin.target.os.tag == .linux) {
            const rc = std.os.linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
            if (posix.errno(rc) != .SUCCESS) return false;
        } else {
            if (std.c.pipe(&fds) != 0) return false;
            for (fds) |fd| {
                const flags = std.c.fcntl(fd, std.c.F.GETFL);
                _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
                _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
            }
        }
        self.pipe = .{ fds[0], fds[1] };
        if (comptime builtin.target.os.tag.isDarwin()) {
            self.kq = std.c.kqueue();
            const change: std.c.Kevent = .{ .ident = @intCast(fds[0]), .filter = std.c.EVFILT.READ, .flags = std.c.EV.ADD, .fflags = 0, .data = 0, .udata = 0 };
            var none: [1]std.c.Kevent = undefined;
            if (self.kq < 0 or std.c.kevent(self.kq, @ptrCast(&change), 1, &none, 0, null) < 0) {
                self.close();
                return false;
            }
        }
        self.ready.store(true, .release);
        return true;
    }

    pub fn close(self: *Waker) void {
        if (!supported) return;
        self.ready.store(false, .release);
        for (self.pipe) |fd| if (fd >= 0) closeFd(fd);
        if (self.kq >= 0) closeFd(self.kq);
        self.pipe = .{ -1, -1 };
        self.kq = -1;
    }

    /// Ends a `wait` in progress (or makes the next one return at once).
    /// Thread-safe and cheap when a kick is already pending.
    pub fn kick(self: *Waker) void {
        if (!supported or !self.ready.load(.acquire)) return;
        if (self.pending.swap(true, .acq_rel)) return;
        const byte = [1]u8{1};
        if (builtin.target.os.tag == .linux) {
            _ = std.os.linux.write(self.pipe[1], &byte, 1);
        } else {
            _ = std.c.write(self.pipe[1], &byte, 1);
        }
    }

    /// Sleeps up to `max_ns`, or until a kick or until one of `fds` reports
    /// one of its events. `fds` has room for the wake pipe at index 0.
    pub fn wait(self: *Waker, max_ns: u64, fds: []posix.pollfd) void {
        if (max_ns == 0) return;
        if (!supported or !self.ready.load(.acquire)) return sleepNanos(@min(max_ns, std.time.ns_per_ms));
        fds[0] = .{ .fd = self.pipe[0], .events = posix.POLL.IN, .revents = 0 };
        const woken = if (comptime builtin.target.os.tag.isDarwin())
            self.waitKqueue(max_ns, fds[1..])
        else
            waitPoll(max_ns, fds);
        if (woken) {
            var buf: [64]u8 = undefined;
            while (posix.read(self.pipe[0], &buf) catch 0 > 0) {}
            // After draining: a kick that lands between the two finds
            // `pending` set and writes nothing, but the core is awake and
            // rechecks what it waits for.
            self.pending.store(false, .release);
        }
    }

    /// Darwin. `fds` are the caller's (the pipe is registered once, in
    /// open). Returns whether the wake pipe is readable.
    fn waitKqueue(self: *Waker, max_ns: u64, fds: []const posix.pollfd) bool {
        const c = std.c;
        var changes: [9]c.Kevent = undefined;
        var n: usize = 0;
        changes[n] = .{
            .ident = timer_ident,
            .filter = c.EVFILT.TIMER,
            .flags = c.EV.ADD | c.EV.ONESHOT,
            .fflags = c.NOTE.NSECONDS | c.NOTE.CRITICAL,
            .data = @intCast(@min(max_ns, std.math.maxInt(isize))),
            .udata = 0,
        };
        n += 1;
        for (fds) |pfd| {
            if (n + 2 > changes.len) break;
            if (pfd.events & posix.POLL.IN != 0) {
                changes[n] = .{ .ident = @intCast(pfd.fd), .filter = c.EVFILT.READ, .flags = c.EV.ADD | c.EV.ONESHOT, .fflags = 0, .data = 0, .udata = 0 };
                n += 1;
            }
            if (pfd.events & posix.POLL.OUT != 0) {
                changes[n] = .{ .ident = @intCast(pfd.fd), .filter = c.EVFILT.WRITE, .flags = c.EV.ADD | c.EV.ONESHOT, .fflags = 0, .data = 0, .udata = 0 };
                n += 1;
            }
        }
        var events: [9]c.Kevent = undefined;
        const got = c.kevent(self.kq, &changes, @intCast(n), &events, @intCast(events.len), null);
        var woken = false;
        var fired: [9]bool = @splat(false);
        if (got > 0) {
            for (events[0..@intCast(got)]) |event| {
                if (event.filter == c.EVFILT.READ and event.ident == @as(usize, @intCast(self.pipe[0]))) woken = true;
                for (changes[0..n], 0..) |change, i| {
                    if (change.ident == event.ident and change.filter == event.filter) fired[i] = true;
                }
            }
        }
        // One-shot registrations that did not fire would end a later wait,
        // and an armed timer keeps its deadline when re-added, so a kicked
        // wait deletes its timer too.
        var deletes: [9]c.Kevent = undefined;
        var d: usize = 0;
        for (changes[0..n], 0..) |change, i| {
            if (fired[i]) continue;
            deletes[d] = change;
            deletes[d].flags = c.EV.DELETE;
            d += 1;
        }
        if (d > 0) _ = c.kevent(self.kq, &deletes, @intCast(d), &events, 0, null);
        return woken;
    }
};

/// Returns whether the wake pipe (fds[0]) is readable.
fn waitPoll(max_ns: u64, fds: []posix.pollfd) bool {
    if (builtin.target.os.tag == .linux) {
        var timeout: std.os.linux.timespec = .{ .sec = @intCast(max_ns / std.time.ns_per_s), .nsec = @intCast(max_ns % std.time.ns_per_s) };
        _ = std.os.linux.ppoll(fds.ptr, @intCast(fds.len), &timeout, null);
    } else {
        // Round up: waking early would only make the caller wait again.
        const timeout_ms: i32 = @intCast(@min(std.math.divCeil(u64, max_ns, std.time.ns_per_ms) catch unreachable, std.math.maxInt(i32)));
        _ = posix.poll(fds, timeout_ms) catch return false;
    }
    return fds[0].revents & posix.POLL.IN != 0;
}

fn closeFd(fd: posix.fd_t) void {
    if (builtin.target.os.tag == .linux) {
        _ = std.os.linux.close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

var global: Waker = .{};
var open_lock: std.atomic.Mutex = .unlocked;

/// Creates the process-global waker of the device core (idempotent).
pub fn open() void {
    if (!supported or global.ready.load(.acquire)) return;
    while (!open_lock.tryLock()) std.atomic.spinLoopHint();
    defer open_lock.unlock();
    if (global.ready.load(.acquire)) return;
    _ = global.open();
}

/// Kicks the device core. Thread-safe.
pub fn kick() void {
    global.kick();
}

/// The device core's wait.
pub fn wait(max_ns: u64, fds: []posix.pollfd) void {
    global.wait(max_ns, fds);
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
    var waker: Waker = .{};
    try std.testing.expect(waker.open());
    defer waker.close();
    var fds: [1]posix.pollfd = undefined;
    waker.kick();
    const io = std.testing.io;
    var start = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    waker.wait(5 * std.time.ns_per_s, &fds);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toNanoseconds() - start < std.time.ns_per_s);
    try std.testing.expect(!waker.pending.load(.acquire));
    // No kick: waits out its time, and not much longer (no coalescing).
    start = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    waker.wait(20 * std.time.ns_per_ms, &fds);
    const waited = std.Io.Timestamp.now(io, .awake).toNanoseconds() - start;
    try std.testing.expect(waited >= 20 * std.time.ns_per_ms);
    try std.testing.expect(waited < 30 * std.time.ns_per_ms);
}
