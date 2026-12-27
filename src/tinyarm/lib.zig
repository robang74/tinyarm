//! C ABI entry point for embedding tinyarm in a host application.
//!
//! The library runs the exact CLI code path: `tinyarm_main` takes the same
//! arguments and environment variables as the `tinyarm` executable and
//! returns its exit status instead of exiting the host process. Guest console
//! output goes to the host process's stdout/stderr, unless the host installs a
//! console output sink (tinyarm_set_console_output); see include/tinyarm.h.
const std = @import("std");
const cli = @import("main.zig");
const embed = @import("embed.zig");
const host_device = @import("host_device.zig");
const machine_info = @import("machine_info.zig");
const snapshot = @import("snapshot.zig");

/// std resolves relative paths through this root hook (see main.zig).
pub const std_options_cwd = cli.std_options_cwd;

/// int tinyarm_main(int argc, const char *const *argv, const char *const *envp);
///
/// `argv[0]` is the program name. `envp` is a NULL-terminated array of
/// "NAME=value" strings, or NULL for an empty environment. Blocks until the
/// guest powers down. Not reentrant: run at most one VM per process.
export fn tinyarm_main(argc: c_int, argv: [*]const [*:0]const u8, envp: ?[*:null]const ?[*:0]const u8) c_int {
    embed.beginRun();
    defer embed.endRun();
    const status = runFromC(argc, argv, envp) catch |err| {
        std.log.err("tinyarm: {t}", .{err});
        if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        return 1;
    };
    return status;
}

/// int tinyarm_snapshot_save(const char *config_path, const char *snapshot_path,
///                           const char *warmup, const char *const *envp);
///
/// Boots the pack at `config_path` until init waits for its command, saves the
/// machine to `snapshot_path` and returns 0. A non-NULL `warmup` shell command
/// runs in the guest first, so the files it touches are cached in the
/// snapshot. Resume it with tinyarm_main and `-snapshot <path>` (plus the
/// usual -config and command arguments).
export fn tinyarm_snapshot_save(config_path: [*:0]const u8, snapshot_path: [*:0]const u8, warmup: ?[*:0]const u8, envp: ?[*:null]const ?[*:0]const u8) c_int {
    if (warmup) |command| {
        const argv = [_][*:0]const u8{ "tinyarm", "-config", config_path, "-no-stdin", "-snapshot-save", snapshot_path, "-snapshot-warmup", command };
        return tinyarm_main(argv.len, &argv, envp);
    }
    const argv = [_][*:0]const u8{ "tinyarm", "-config", config_path, "-no-stdin", "-snapshot-save", snapshot_path };
    return tinyarm_main(argv.len, &argv, envp);
}

/// int tinyarm_snapshot_loads(const char *path);
///
/// Thread-safe, also while a VM runs. Whether the snapshot at `path` is of a
/// format that this build loads: 1 yes, 0 no, -1 when it is no snapshot or
/// cannot be read. Only the file's first bytes are read.
export fn tinyarm_snapshot_loads(path: ?[*:0]const u8) c_int {
    const name = std.mem.sliceTo(path orelse return -1, 0);
    // Not `init`, which takes over signal handlers.
    var threaded: std.Io.Threaded = .init_single_threaded;
    const loads = snapshot.loads(threaded.io(), name) catch return -1;
    return @intFromBool(loads);
}

/// The VM's allocator: blocks of a megabyte or more from the page allocator,
/// the rest from malloc. The large ones (the kernel image, decoded-block
/// caches: ~28 MB a VM) are freed when the VM stops, and Apple's malloc kept
/// them dirty, charged to the host app, for good.
const split_allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &SplitAllocator.vtable };

const SplitAllocator = struct {
    const large = 1 << 20;

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn pick(len: usize) std.mem.Allocator {
        return if (len >= large) std.heap.page_allocator else std.heap.c_allocator;
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return pick(len).rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        if ((memory.len >= large) != (new_len >= large)) return false;
        return pick(memory.len).rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        if ((memory.len >= large) != (new_len >= large)) return null;
        return pick(memory.len).rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        pick(memory.len).rawFree(memory, alignment, ret_addr);
    }
};

fn runFromC(argc: c_int, argv: [*]const [*:0]const u8, envp: ?[*:null]const ?[*:0]const u8) !u8 {
    const gpa = split_allocator;
    const args: std.process.Args.Vector = argv[0..@intCast(argc)];
    const environ_block: std.process.Environ.Block = .{
        .slice = if (envp) |e| std.mem.sliceTo(e, null) else &.{},
    };

    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();

    var threaded: std.Io.Threaded = .init(gpa, .{
        .argv0 = .init(.{ .vector = args }),
        .environ = .{ .block = environ_block },
    });
    defer threaded.deinit();

    var environ_map = try std.process.Environ.createMap(.{ .block = environ_block }, gpa);
    defer environ_map.deinit();

    return cli.run(.{
        .minimal = .{
            .args = .{ .vector = args },
            .environ = .{ .block = environ_block },
        },
        .arena = &arena,
        .gpa = gpa,
        .io = threaded.io(),
        .environ_map = &environ_map,
        .preopens = try std.process.Preopens.init(arena.allocator()),
    });
}

/// void tinyarm_set_console_output(tinyarm_console_output_fn fn, void *ctx);
///
/// Guest console bytes go to `func` (raw, per channel) instead of MTMUX frames
/// on stdout; NULL restores stdout. Set it before each tinyarm_main call (it
/// is cleared when the run ends). Called on the VM thread.
export fn tinyarm_set_console_output(func: ?embed.OutputFn, ctx: ?*anyopaque) void {
    embed.setOutput(func, ctx);
}

/// const tinyarm_machine *tinyarm_machine_info(void);
///
/// Where the running machine's RAM and framebuffers are in this process.
export fn tinyarm_machine_info() *const machine_info.Info {
    return machine_info.get();
}

/// uint32_t tinyarm_host_device_wait(int index, uint32_t seen, uint64_t timeout_ns);
///
/// Thread-safe. Waits until the `kick` of the running machine's host device `index`
/// is not `seen`, at most `timeout_ns`, and returns it.
export fn tinyarm_host_device_wait(index: c_int, seen: u32, timeout_ns: u64) u32 {
    return host_device.wait(std.math.cast(usize, index) orelse return seen, seen, timeout_ns);
}

/// int tinyarm_host_device_interrupt(int index, uint32_t bits);
///
/// Thread-safe. Sets `bits` in the device's `interrupt` and interrupts the guest.
/// Returns 0, or -1 when no machine with such a device runs.
export fn tinyarm_host_device_interrupt(index: c_int, bits: u32) c_int {
    return if (host_device.interrupt(std.math.cast(usize, index) orelse return -1, bits)) 0 else -1;
}

/// void tinyarm_host_device_reset_done(int index, uint32_t resets);
///
/// Thread-safe. The host has given back what it had of the queues before the device's
/// reset number `resets`: the guest, which waits for that, goes on.
export fn tinyarm_host_device_reset_done(index: c_int, resets: u32) void {
    host_device.resetDone(std.math.cast(usize, index) orelse return, resets);
}

/// size_t tinyarm_console_input(int channel, const uint8_t *data, size_t len);

///
/// Thread-safe. Queues bytes for guest channel `channel` (a console, 0..15, or
/// a port, TINYARM_PORT_CHANNEL(n)) and returns how many were accepted (fewer
/// than `len` when its queue is full). Once used, the VM never reads process
/// stdin.
export fn tinyarm_console_input(channel: c_int, data: ?[*]const u8, len: usize) usize {
    if (channel < 0 or len == 0) return 0;
    const bytes = data orelse return 0;
    return embed.queueInput(@intCast(channel), bytes[0..len]);
}

/// int tinyarm_port_open(int port, const char *name);
///
/// Thread-safe. Adds port `port` of the multiport console (the config's
/// `ports`) to the guest, named `name`; its bytes go over channel
/// TINYARM_PORT_CHANNEL(port). Opening a port the guest has is a no-op.
/// Returns 0, -1 for a port out of range, -2 for a name over 64 bytes.
export fn tinyarm_port_open(port: c_int, name: ?[*:0]const u8) c_int {
    if (port < 0) return -1;
    const text = if (name) |n| std.mem.sliceTo(n, 0) else "";
    embed.openPort(@intCast(port), text) catch |err| return switch (err) {
        error.OutOfRange => -1,
        error.NameTooLong => -2,
    };
    return 0;
}

/// int tinyarm_port_close(int port);
///
/// Thread-safe. Removes port `port` from the guest and drops its queued
/// input. Returns 0, or -1 for a port out of range.
export fn tinyarm_port_close(port: c_int) c_int {
    if (port < 0) return -1;
    embed.closePort(@intCast(port)) catch return -1;
    return 0;
}

/// void tinyarm_request_stop(void);
///
/// Thread-safe. The running tinyarm_main returns promptly with 78; a no-op
/// when no VM runs.
export fn tinyarm_request_stop() void {
    embed.requestStop();
}

/// int tinyarm_snapshot_request(const char *path, int stop,
///                              tinyarm_snapshot_done_fn done, void *ctx);
///
/// Thread-safe. Asks the running VM to save itself to `path` at its next safe
/// point and then keep running (stop = 0) or return 0 (stop != 0). `done` is
/// called on the VM thread once the file is written and flushed (status 0) or
/// the save failed (< 0), while the machine is still paused. Returns 0 when
/// queued, -1 when no VM runs, -2 when a request is already pending, -3 for
/// a bad path.
export fn tinyarm_snapshot_request(path: ?[*:0]const u8, stop: c_int, done: ?embed.SnapshotDoneFn, ctx: ?*anyopaque) c_int {
    const p = path orelse return -3;
    embed.requestSnapshot(std.mem.sliceTo(p, 0), stop != 0, done, ctx) catch |err| return switch (err) {
        error.NotRunning => -1,
        error.Busy => -2,
        error.PathTooLong => -3,
    };
    return 0;
}
