//! Process-wide state shared between an embedding host (lib.zig's C API) and
//! the running VM: a console output sink, per-channel input queues fed from
//! host threads, port open and close requests, and a stop request. The CLI
//! never touches it, so with nothing set the VM keeps its stdio behavior
//! (MTMUX frames on stdout, host stdin polled for input).
//!
//! Channels: 0..15 are the consoles (hvcN), port_channel_base + N is port N
//! of the multiport console.
const std = @import("std");
const config = @import("config.zig");
const hostwake = @import("hostwake.zig");

pub const max_channels = config.max_console_devices;
pub const port_channel_base = config.port_channel_base;
/// Bytes a console channel's input queue holds before tinyarm_console_input
/// refuses more.
pub const max_queued_input = 256 * 1024;
/// A port's (terminal input: keystrokes and pastes, which the host retries).
pub const max_queued_port_input = 64 * 1024;
pub const max_port_name = config.max_port_name;

/// The port behind `channel`, or null for a console channel.
pub fn portOfChannel(channel: usize) ?usize {
    if (channel < port_channel_base or channel >= port_channel_base + config.max_ports) return null;
    return channel - port_channel_base;
}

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
var input_queues: [max_channels]Queue(max_queued_input) = @splat(.{});
var port_input_queues: [config.max_ports]Queue(max_queued_port_input) = @splat(.{});

fn Queue(comptime capacity: usize) type {
    return struct {
        /// Empties the queue. (Assigning `.{}` wrote the whole buffer: the
        /// queues are static, 8 MiB in all, dirtied on every VM start.)
        fn clear(self: *@This()) void {
            self.head = 0;
            self.len = 0;
        }

        buf: [capacity]u8 = undefined,
        head: usize = 0,
        len: usize = 0,

        fn push(self: *@This(), data: []const u8) usize {
            const count = @min(data.len, capacity - self.len);
            var written: usize = 0;
            while (written < count) {
                const tail = (self.head + self.len) % capacity;
                const chunk = @min(count - written, capacity - tail);
                @memcpy(self.buf[tail..][0..chunk], data[written..][0..chunk]);
                self.len += chunk;
                written += chunk;
            }
            return count;
        }

        fn drain(self: *@This(), context: anytype, comptime sink: fn (@TypeOf(context), []const u8) anyerror!usize) !void {
            while (self.len > 0) {
                const chunk = @min(self.len, capacity - self.head);
                const taken = try sink(context, self.buf[self.head..][0..chunk]);
                if (taken == 0) return;
                self.head = (self.head + taken) % capacity;
                self.len -= taken;
            }
        }
    };
}

/// What the host asked for a port since the VM last looked: the last
/// request wins.
pub const PortRequest = struct {
    action: enum(u8) { none, open, close } = .none,
    name_len: u8 = 0,
    name: [max_port_name]u8 = undefined,

    pub fn nameSlice(self: *const PortRequest) []const u8 {
        return self.name[0..self.name_len];
    }
};

var port_requests: [config.max_ports]PortRequest = @splat(.{});
var port_requests_pending: std.atomic.Value(bool) = .init(false);

pub const PortRequestError = error{ OutOfRange, NameTooLong };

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
    if (data.len == 0) return 0;
    lock();
    defer unlock();
    const count = if (portOfChannel(channel)) |port|
        port_input_queues[port].push(data)
    else if (channel < max_channels)
        input_queues[channel].push(data)
    else
        0;
    if (count > 0) hostwake.kick();
    return count;
}

/// Hands queued input for `channel` to `sink`, which returns how many bytes it
/// took (0 when the guest has no buffer ready); those bytes leave the queue.
pub fn drainInput(channel: usize, context: anytype, comptime sink: fn (@TypeOf(context), []const u8) anyerror!usize) !void {
    if (!input_used.load(.acquire)) return;
    lock();
    defer unlock();
    if (portOfChannel(channel)) |port| return port_input_queues[port].drain(context, sink);
    if (channel < max_channels) try input_queues[channel].drain(context, sink);
}

/// Thread-safe. Asks for port `port` of the multiport console, named `name`
/// in the guest (/sys/class/virtio-ports/vportXpN/name). The running VM adds
/// it once the guest's driver is ready; asking for a port the guest has is
/// a no-op (a host reattaching after a snapshot resumes).
pub fn openPort(port: usize, name: []const u8) PortRequestError!void {
    if (port >= config.max_ports) return error.OutOfRange;
    if (name.len > max_port_name) return error.NameTooLong;
    lock();
    defer unlock();
    const request = &port_requests[port];
    request.action = .open;
    @memcpy(request.name[0..name.len], name);
    request.name_len = @intCast(name.len);
    port_requests_pending.store(true, .release);
    hostwake.kick();
}

/// Thread-safe. Removes port `port` from the guest; its queued input goes.
pub fn closePort(port: usize) PortRequestError!void {
    if (port >= config.max_ports) return error.OutOfRange;
    lock();
    defer unlock();
    port_requests[port].action = .close;
    port_input_queues[port].clear();
    port_requests_pending.store(true, .release);
    hostwake.kick();
}

/// Cheap check for the VM's step hook.
pub fn portRequestsPending() bool {
    return port_requests_pending.load(.monotonic);
}

/// Hands every pending request to `handler(context, port, request)`.
pub fn takePortRequests(context: anytype, comptime handler: fn (@TypeOf(context), usize, *const PortRequest) anyerror!void) !void {
    if (!port_requests_pending.load(.acquire)) return;
    var taken: [config.max_ports]PortRequest = undefined;
    {
        lock();
        defer unlock();
        taken = port_requests;
        for (&port_requests) |*request| request.action = .none;
        port_requests_pending.store(false, .release);
    }
    for (&taken, 0..) |*request, port| {
        if (request.action != .none) try handler(context, port, request);
    }
}

/// Drops the input queued for `port` (the guest closed it: nobody reads).
pub fn dropPortInput(port: usize) void {
    if (port >= config.max_ports) return;
    lock();
    defer unlock();
    port_input_queues[port].clear();
}

/// Clears queued input and port requests (a new VM starts with none).
pub fn resetInput() void {
    lock();
    defer unlock();
    for (&input_queues) |*queue| queue.clear();
    for (&port_input_queues) |*queue| queue.clear();
    port_requests = @splat(.{});
    port_requests_pending.store(false, .release);
}

/// Thread-safe. Asks the running VM to stop; a no-op when none runs.
pub fn requestStop() void {
    if (vm_running.load(.acquire)) stop_requested.store(true, .release);
    hostwake.kick();
}

/// The byte behind it, for hosts that share memory with the VM but cannot call it.
pub fn stopByte() *const u8 {
    return @ptrCast(&stop_requested.raw);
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
    try std.testing.expectEqual(@as(usize, 0), queueInput(port_channel_base + config.max_ports, "x"));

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

test "port channels queue apart; requests collapse to the last and go with a close" {
    resetInput();
    defer resetInput();
    defer input_used.store(false, .release);
    const channel = port_channel_base + 5;
    try std.testing.expectEqual(@as(?usize, 5), portOfChannel(channel));
    try std.testing.expectEqual(@as(?usize, null), portOfChannel(5));
    try std.testing.expectEqual(@as(usize, 3), queueInput(channel, "abc"));
    const big = try std.testing.allocator.alloc(u8, max_queued_port_input);
    defer std.testing.allocator.free(big);
    try std.testing.expectEqual(@as(usize, max_queued_port_input - 3), queueInput(channel, big));

    try openPort(5, "term-5");
    try closePort(7);
    try openPort(7, "term-7");
    try std.testing.expectError(error.OutOfRange, openPort(config.max_ports, "x"));
    const long: [max_port_name + 1]u8 = @splat('x');
    try std.testing.expectError(error.NameTooLong, openPort(1, &long));
    try closePort(5);
    try std.testing.expect(portRequestsPending());

    const Seen = struct {
        actions: [config.max_ports]u8 = @splat(0),
        fn handle(self: *@This(), port: usize, request: *const PortRequest) anyerror!void {
            self.actions[port] = @backingInt(request.action);
            if (port == 7) try std.testing.expectEqualStrings("term-7", request.nameSlice());
        }
    };
    var seen: Seen = .{};
    try takePortRequests(&seen, Seen.handle);
    try std.testing.expectEqual(@as(u8, 2), seen.actions[5]); // close
    try std.testing.expectEqual(@as(u8, 1), seen.actions[7]); // open
    try std.testing.expect(!portRequestsPending());

    // The close dropped port 5's input.
    const Sink = struct {
        n: usize = 0,
        fn take(self: *@This(), bytes: []const u8) anyerror!usize {
            self.n += bytes.len;
            return bytes.len;
        }
    };
    var sink: Sink = .{};
    try drainInput(channel, &sink, Sink.take);
    try std.testing.expectEqual(@as(usize, 0), sink.n);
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
