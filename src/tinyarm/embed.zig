//! Process-wide state shared between an embedding host (lib.zig's C API) and
//! the running VM: a console output sink, per-channel console input queues
//! fed from host threads, and a stop request. The CLI never touches it, so
//! with nothing set the VM keeps its stdio behavior (MTMUX frames on stdout,
//! host stdin polled for input).
const std = @import("std");
const hostwake = @import("hostwake.zig");

pub const max_channels = @import("config.zig").max_console_devices;
/// Bytes a channel's input queue holds before tinyarm_console_input refuses more.
pub const max_queued_input = 256 * 1024;

pub const OutputFn = *const fn (ctx: ?*anyopaque, channel: c_int, data: [*]const u8, len: usize) callconv(.c) void;

var output_fn: ?OutputFn = null;
var output_ctx: ?*anyopaque = null;

/// Set once a host feeds console input; from then on stdin is never read.
var input_used: std.atomic.Value(bool) = .init(false);
var stop_requested: std.atomic.Value(bool) = .init(false);
var vm_running: std.atomic.Value(bool) = .init(false);

var input_lock: std.atomic.Mutex = .unlocked;

/// A live snapshot the host asked for (tinyarm_snapshot_request): saved by
/// the running VM at its next safe point, between two guest steps.
pub const SnapshotDoneFn = *const fn (ctx: ?*anyopaque, status: c_int) callconv(.c) void;

pub const max_snapshot_path = 4096;

pub const SnapshotRequest = struct {
    path_buf: [max_snapshot_path]u8 = undefined,
    path_len: usize = 0,
    stop: bool = false,
    done: ?SnapshotDoneFn = null,
    ctx: ?*anyopaque = null,

    pub fn path(self: *const SnapshotRequest) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Tells the host how the save went (0 = written; < 0 = failed).
    pub fn finish(self: *const SnapshotRequest, status: c_int) void {
        if (self.done) |func| func(self.ctx, status);
    }
};

var snapshot_lock: std.atomic.Mutex = .unlocked;
var snapshot_pending: std.atomic.Value(bool) = .init(false);
var snapshot_request: SnapshotRequest = .{};

pub const SnapshotRequestError = error{ NotRunning, Busy, PathTooLong };
var input_queues: [max_channels]Queue = @splat(.{});

const Queue = struct {
    buf: [max_queued_input]u8 = undefined,
    head: usize = 0,
    len: usize = 0,
};

fn lock() void {
    while (!input_lock.tryLock()) std.atomic.spinLoopHint();
}

fn unlock() void {
    input_lock.unlock();
}

pub fn setOutput(func: ?OutputFn, ctx: ?*anyopaque) void {
    lock();
    defer unlock();
    output_fn = func;
    output_ctx = ctx;
}

/// Delivers guest console bytes to the host sink. Returns false when no sink
/// is set (the caller then writes MTMUX frames to stdout).
pub fn deliverOutput(channel: usize, data: []const u8) bool {
    const func = output_fn orelse return false;
    if (data.len > 0) func(output_ctx, @intCast(channel), data.ptr, data.len);
    return true;
}

/// True when the host drives the console (an output sink is set or input was
/// queued): process stdin is then left alone.
pub fn hostConsole() bool {
    return output_fn != null or input_used.load(.acquire);
}

/// Thread-safe. Queues up to `data.len` bytes for `channel`; returns how many
/// fit in the queue.
pub fn queueInput(channel: usize, data: []const u8) usize {
    input_used.store(true, .release);
    if (channel >= max_channels or data.len == 0) return 0;
    lock();
    defer unlock();
    const queue = &input_queues[channel];
    const count = @min(data.len, max_queued_input - queue.len);
    var written: usize = 0;
    while (written < count) {
        const tail = (queue.head + queue.len) % max_queued_input;
        const chunk = @min(count - written, max_queued_input - tail);
        @memcpy(queue.buf[tail..][0..chunk], data[written..][0..chunk]);
        queue.len += chunk;
        written += chunk;
    }
    if (count > 0) hostwake.kick();
    return count;
}

/// Hands queued input for `channel` to `sink`, which returns how many bytes it
/// took (0 when the guest has no buffer ready); those bytes leave the queue.
pub fn drainInput(channel: usize, context: anytype, comptime sink: fn (@TypeOf(context), []const u8) anyerror!usize) !void {
    if (channel >= max_channels or !input_used.load(.acquire)) return;
    lock();
    defer unlock();
    const queue = &input_queues[channel];
    while (queue.len > 0) {
        const chunk = @min(queue.len, max_queued_input - queue.head);
        const taken = try sink(context, queue.buf[queue.head..][0..chunk]);
        if (taken == 0) return;
        queue.head = (queue.head + taken) % max_queued_input;
        queue.len -= taken;
    }
}

/// Clears queued input (a new VM starts with empty queues).
pub fn resetInput() void {
    lock();
    defer unlock();
    for (&input_queues) |*queue| queue.* = .{};
}

/// Thread-safe. Asks the running VM to stop; a no-op when none runs.
pub fn requestStop() void {
    if (vm_running.load(.acquire)) stop_requested.store(true, .release);
    hostwake.kick();
}

pub fn stopRequested() bool {
    return stop_requested.load(.monotonic);
}

/// Thread-safe. Queues a live snapshot of the running VM.
pub fn requestSnapshot(path: []const u8, stop: bool, done: ?SnapshotDoneFn, ctx: ?*anyopaque) SnapshotRequestError!void {
    if (path.len == 0 or path.len > max_snapshot_path) return error.PathTooLong;
    while (!snapshot_lock.tryLock()) std.atomic.spinLoopHint();
    defer snapshot_lock.unlock();
    if (!vm_running.load(.acquire)) return error.NotRunning;
    if (snapshot_pending.load(.acquire)) return error.Busy;
    @memcpy(snapshot_request.path_buf[0..path.len], path);
    snapshot_request.path_len = path.len;
    snapshot_request.stop = stop;
    snapshot_request.done = done;
    snapshot_request.ctx = ctx;
    snapshot_pending.store(true, .release);
    hostwake.kick();
}

/// Cheap check for the VM's step hook.
pub fn snapshotRequested() bool {
    return snapshot_pending.load(.monotonic);
}

/// Hands the pending request to the VM, which must `finish` it.
pub fn takeSnapshotRequest() ?SnapshotRequest {
    while (!snapshot_lock.tryLock()) std.atomic.spinLoopHint();
    defer snapshot_lock.unlock();
    if (!snapshot_pending.load(.acquire)) return null;
    snapshot_pending.store(false, .release);
    return snapshot_request;
}

/// Brackets one VM run (tinyarm_main).
pub fn beginRun() void {
    stop_requested.store(false, .release);
    vm_running.store(true, .release);
}

pub fn endRun() void {
    vm_running.store(false, .release);
    // A request the VM never reached (it stopped or failed first) still gets
    // its answer, so the host does not wait forever.
    if (takeSnapshotRequest()) |request| request.finish(-1);
    // Each run starts clean: queued input, the stdin takeover and the output
    // sink belong to the VM that just ended.
    resetInput();
    input_used.store(false, .release);
    setOutput(null, null);
    stop_requested.store(false, .release);
}

test "input queue wraps and drains partially" {
    resetInput();
    defer resetInput();
    defer input_used.store(false, .release);
    try std.testing.expectEqual(@as(usize, 5), queueInput(1, "hello"));
    try std.testing.expectEqual(@as(usize, 0), queueInput(max_channels, "x"));

    const Sink = struct {
        out: std.ArrayList(u8) = .empty,
        limit: usize,
        fn take(self: *@This(), bytes: []const u8) anyerror!usize {
            const n = @min(bytes.len, self.limit);
            self.limit -= n;
            try self.out.appendSlice(std.testing.allocator, bytes[0..n]);
            return n;
        }
    };
    var sink: Sink = .{ .limit = 3 };
    defer sink.out.deinit(std.testing.allocator);
    try drainInput(1, &sink, Sink.take);
    try std.testing.expectEqualStrings("hel", sink.out.items);
    sink.limit = 100;
    try drainInput(1, &sink, Sink.take);
    try std.testing.expectEqualStrings("hello", sink.out.items);

    // Fill to capacity: the rest is refused.
    const big = try std.testing.allocator.alloc(u8, max_queued_input + 10);
    defer std.testing.allocator.free(big);
    @memset(big, 'z');
    try std.testing.expectEqual(@as(usize, max_queued_input), queueInput(2, big));
    try std.testing.expectEqual(@as(usize, 0), queueInput(2, "more"));
}

test "snapshot requests need a running VM and are answered at the end of a run" {
    try std.testing.expectError(error.NotRunning, requestSnapshot("x.snap", false, null, null));
    beginRun();
    const Done = struct {
        var status: c_int = 1;
        fn done(_: ?*anyopaque, s: c_int) callconv(.c) void {
            status = s;
        }
    };
    try requestSnapshot("x.snap", true, Done.done, null);
    try std.testing.expect(snapshotRequested());
    try std.testing.expectError(error.Busy, requestSnapshot("y.snap", false, null, null));
    endRun();
    try std.testing.expectEqual(@as(c_int, -1), Done.status);
    try std.testing.expect(!snapshotRequested());
}

test "stop is a no-op without a running VM" {
    requestStop();
    try std.testing.expect(!stopRequested());
    beginRun();
    requestStop();
    try std.testing.expect(stopRequested());
    endRun();
    try std.testing.expect(!stopRequested());
}
