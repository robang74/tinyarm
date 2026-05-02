const std = @import("std");

const linux = std.os.linux;

const ProbeError = error{
    ClockFailed,
    TimerFailed,
    TimerTimeout,
    TimerReadFailed,
    TimerDidNotAdvance,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    try expectMonotonicClock(io);
    try expectNanosleep(io);
    try expectTimerFdPoll(io);

    try std.Io.File.stdout().writeStreamingAll(io, "TINYARM_PROBE_TIMER_OK\n");
}

fn expectMonotonicClock(io: std.Io) !void {
    const before = try monotonicNs(io);
    const after = try monotonicNs(io);
    if (after < before) return fail(io, "tinyarm-probe-timer: monotonic clock moved backwards\n", ProbeError.TimerDidNotAdvance);
}

fn expectNanosleep(io: std.Io) !void {
    const before = try monotonicNs(io);
    var req: linux.timespec = .{ .sec = 0, .nsec = 5 * 1000 * 1000 };
    var rem: linux.timespec = undefined;
    const rc = linux.nanosleep(&req, &rem);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => return fail(io, "tinyarm-probe-timer: nanosleep failed\n", ProbeError.TimerFailed),
    }
    const after = try monotonicNs(io);
    if (after <= before) return fail(io, "tinyarm-probe-timer: nanosleep did not advance clock\n", ProbeError.TimerDidNotAdvance);
}

fn expectTimerFdPoll(io: std.Io) !void {
    const fd_rc = linux.timerfd_create(.MONOTONIC, .{ .CLOEXEC = true });
    switch (linux.errno(fd_rc)) {
        .SUCCESS => {},
        else => return fail(io, "tinyarm-probe-timer: timerfd_create failed\n", ProbeError.TimerFailed),
    }
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const spec: linux.itimerspec = .{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = 0, .nsec = 20 * 1000 * 1000 },
    };
    const set_rc = linux.timerfd_settime(fd, .{}, &spec, null);
    switch (linux.errno(set_rc)) {
        .SUCCESS => {},
        else => return fail(io, "tinyarm-probe-timer: timerfd_settime failed\n", ProbeError.TimerFailed),
    }

    var fds = [_]linux.pollfd{.{
        .fd = fd,
        .events = linux.POLL.IN,
        .revents = 0,
    }};
    const poll_rc = linux.poll(fds[0..].ptr, fds.len, 1000);
    switch (linux.errno(poll_rc)) {
        .SUCCESS => {},
        else => return fail(io, "tinyarm-probe-timer: poll failed\n", ProbeError.TimerFailed),
    }
    if (poll_rc == 0 or (fds[0].revents & linux.POLL.IN) == 0) {
        return fail(io, "tinyarm-probe-timer: timerfd poll timed out\n", ProbeError.TimerTimeout);
    }

    var expirations_buf: [8]u8 = undefined;
    const read_rc = linux.read(fd, &expirations_buf, expirations_buf.len);
    switch (linux.errno(read_rc)) {
        .SUCCESS => {},
        else => return fail(io, "tinyarm-probe-timer: timerfd read failed\n", ProbeError.TimerReadFailed),
    }
    if (read_rc != expirations_buf.len) {
        return fail(io, "tinyarm-probe-timer: short timerfd read\n", ProbeError.TimerReadFailed);
    }
    const expirations = std.mem.readInt(u64, &expirations_buf, .little);
    if (expirations == 0) {
        return fail(io, "tinyarm-probe-timer: timerfd reported zero expirations\n", ProbeError.TimerFailed);
    }
}

fn monotonicNs(io: std.Io) !i128 {
    _ = io;
    var ts: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &ts);
    switch (linux.errno(rc)) {
        .SUCCESS => return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec,
        else => return ProbeError.ClockFailed,
    }
}

fn fail(io: std.Io, message: []const u8, err: ProbeError) ProbeError {
    std.Io.File.stdout().writeStreamingAll(io, message) catch {};
    return err;
}
