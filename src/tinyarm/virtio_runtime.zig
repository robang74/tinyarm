const std = @import("std");
const builtin = @import("builtin");
const boot = @import("boot.zig");
const cpu_profile_options = @import("cpu_profile_options");
const devices = @import("devices.zig");
const embed = @import("embed.zig");
const hostwake = @import("hostwake.zig");
const embedded_pack = @import("embedded_pack");
const memory = @import("memory.zig");
const network = @import("network.zig");
const ninep = @import("ninep.zig");
const profile = @import("profile.zig");
const aarch64_cpu = @import("aarch64_cpu.zig");
const simd = @import("simd.zig");
const virt = @import("virt.zig");
const virtq = @import("virtio_queue.zig");

const sector_size = 512;
const virtio_blk_t_in = 0;
const virtio_blk_t_out = 1;
const virtio_blk_t_flush = 4;
const virtio_blk_t_discard = 11;
const virtio_blk_t_write_zeroes = 13;
/// struct virtio_blk_discard_write_zeroes: le64 sector, le32 num_sectors,
/// le32 flags.
const discard_segment_size = 16;
const virtio_blk_wz_flag_unmap = 1;
/// Holes are punched in whole host file system blocks (4 KiB on APFS and
/// ext4); the guest is told the same granularity.
const punch_alignment = devices.VirtioDevice.blk_discard_sector_alignment * sector_size;
const virtio_blk_s_ok = 0;
const virtio_blk_s_ioerr = 1;
const virtio_blk_s_unsupp = 2;
const virtio_net_header_size = 12;
/// Most random bytes one virtio-rng request gets (the used length says how
/// many; drivers ask again).
const entropy_request_max = 64 * 1024;
const config = @import("config.zig");
const max_console_channels = config.max_console_devices;
/// How much of an unfinished line of UART output the runtime holds (for
/// virt.uart_line_wait_ns).
const uart_line_max = 1024;
const mux_record_separator = 0x1e;
const max_stdin_mux_frame_bytes = 64 * 1024;
const max_pending_console_input_bytes = 256 * 1024;
/// Stdin is left alone while a UART has this much to read, so that input the
/// guest takes slowly waits in the pipe instead of overflowing the queue.
const uart_input_backlog = 64 * 1024;

pub const BlockSpec = struct {
    path: []const u8,
    size: u64,
    /// Opened read-write so guest writes reach the file.
    writable: bool = false,
};

pub const DebugOptions = struct {
    profile: ?*profile.Counters = null,
    console_input: []const u8 = &.{},
    host_stdin: bool = true,
    console_channel: usize = 0,
};

pub const WorkspaceOptions = ninep.WorkspaceOptions;

const BlockBackend = struct {
    file: ?std.Io.File = null,
    data: ?[]const u8 = null,
    size: u64,
    /// Opened read-write: discard and write-zeroes are served.
    writable: bool = false,

    fn close(self: *BlockBackend, io: std.Io) void {
        if (self.file) |file| file.close(io);
        self.file = null;
    }

    fn readSectors(self: *BlockBackend, io: std.Io, sector: u64, dest: []u8) !bool {
        if (dest.len == 0) return true;
        const offset = std.math.mul(u64, sector, sector_size) catch return false;
        if (offset > self.size or dest.len > self.size - offset) return false;
        if (self.data) |data| {
            const start: usize = @intCast(offset);
            @memcpy(dest, data[start..][0..dest.len]);
            return true;
        }
        return try self.file.?.readPositionalAll(io, dest, offset) == dest.len;
    }

    /// Guest writes are in the host's file already; this puts them on its
    /// disk. Returns whether there was anything to do.
    fn flush(self: *BlockBackend, io: std.Io) !bool {
        if (!self.writable) return false;
        const file = self.file orelse return false;
        try file.sync(io);
        return true;
    }

    /// Gives the whole host file system blocks inside the range back to the
    /// host. Discarded data is undefined to the guest (virtio does not promise
    /// zeroes), so the unaligned edges are left alone, and a host that cannot
    /// punch holes does nothing: writing zeros would allocate, the opposite
    /// of what a discard asks for.
    fn discard(self: *BlockBackend, offset: u64, len: u64) void {
        const file = self.file orelse return;
        const inner = alignInward(offset, len) orelse return;
        _ = punchHole(file, inner.offset, inner.len);
    }

    /// Makes the range read back as zeros: unmapped (a hole) where the guest
    /// allows it and the host can, written zeros elsewhere.
    fn writeZeroes(self: *BlockBackend, io: std.Io, offset: u64, len: u64, unmap: bool) !void {
        const file = self.file orelse return error.ReadOnly;
        if (unmap) {
            if (alignInward(offset, len)) |inner| {
                if (punchHole(file, inner.offset, inner.len)) {
                    try writeZeroBytes(io, file, offset, inner.offset - offset);
                    const inner_end = inner.offset + inner.len;
                    try writeZeroBytes(io, file, inner_end, offset + len - inner_end);
                    return;
                }
            }
        }
        try writeZeroBytes(io, file, offset, len);
    }

    fn readAt(self: *BlockBackend, io: std.Io, dest: []u8, offset: u64) !usize {
        if (self.data) |data| {
            const data_len_u64: u64 = @intCast(data.len);
            const start_u64 = @min(offset, data_len_u64);
            const start: usize = @intCast(start_u64);
            const available = data[start..];
            const count = @min(dest.len, available.len);
            @memcpy(dest[0..count], available[0..count]);
            return count;
        }
        return try self.file.?.readPositionalAll(io, dest, offset);
    }
};

/// The multiport console's ports, as the host and the guest's driver see
/// them (plain data: saved in snapshots as is).
///
/// The host opens port N (tinyarm_port_open, an MTMUX `O` frame); once the
/// driver is ready (DEVICE_READY) the guest is told PORT_ADD, answers
/// PORT_READY, and gets the port's name (PORT_NAME) and "host connected"
/// (PORT_OPEN 1). Input waits until a guest program opens the port (PORT_OPEN
/// 1 from the driver), since the driver drops data nobody reads; once that
/// program closes it again, input is dropped. Closing on the host side sends
/// PORT_REMOVE.
pub const PortsState = struct {
    driver_ready: bool = false,
    ports: [config.max_ports]Port = @splat(.{}),
    /// Control messages for the guest, sent as it posts control buffers.
    outbox: [max_port_outbox]PortControl = @splat(.{}),
    outbox_head: u16 = 0,
    outbox_len: u16 = 0,

    pub const Port = struct {
        /// The host asked for it and has not closed it.
        open: bool = false,
        /// PORT_ADD sent since the driver became ready, and no PORT_REMOVE.
        added: bool = false,
        /// A guest program has it open.
        guest_open: bool = false,
        /// It was open in the guest and is closed now.
        guest_closed: bool = false,
        name_len: u8 = 0,
        name: [config.max_port_name]u8 = @splat(0),
    };

    fn push(self: *PortsState, message: PortControl) void {
        // Three per port at most are ever waiting (add, name, open), so a
        // full outbox means a guest that stopped reading: drop the oldest.
        if (self.outbox_len == max_port_outbox) {
            self.outbox_head = (self.outbox_head + 1) % max_port_outbox;
            self.outbox_len -= 1;
        }
        self.outbox[(self.outbox_head + self.outbox_len) % max_port_outbox] = message;
        self.outbox_len += 1;
    }
};

/// struct virtio_console_control: le32 id, le16 event, le16 value.
const PortControl = struct {
    id: u32 = 0,
    event: u16 = 0,
    value: u16 = 0,
};
const port_control_size = 8;
const max_port_outbox = 4 * config.max_ports;
const console_device_ready = 0;
const console_port_add = 1;
const console_port_remove = 2;
const console_port_ready = 3;
const console_port_open = 6;
const console_port_name = 7;

const ConsoleState = struct {
    init_start: bool = false,
    init_done: bool = false,
    init_str_pos: u8 = 0,
    init_done_pos: u8 = 0,
    pending_equals: [10]u8 = @splat('='),
    scripted_input: []const u8 = &.{},
    scripted_pos: usize = 0,
    host_stdin: bool = true,
    host_stdin_eof: bool = false,
    input_channel: usize = 0,
};

pub const Runtime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    blocks: []BlockBackend,
    net: ?network.Backend = null,
    ninep_backends: [3]ninep.Backend,
    console: ConsoleState = .{},
    block_scratch: std.ArrayList(u8) = .empty,
    mux_scratch: std.ArrayList(u8) = .empty,
    stdin_mux_scratch: std.ArrayList(u8) = .empty,
    /// When the hooks last read host stdin (host nanoseconds).
    stdin_read_ns: ?i96 = null,
    /// A console or port transmit request's bytes (reused, not allocated
    /// per request).
    tx_scratch: std.ArrayList(u8) = .empty,
    console_input_queues: [max_console_channels]std.ArrayList(u8) = @splat(.empty),
    /// Input for ports from host stdin (MTMUX `I` frames); the C API's is in embed.
    port_input_queues: [config.max_ports]std.ArrayList(u8) = @splat(.empty),
    ports: PortsState = .{},
    /// max_nr_ports of the multiport console (the config's `ports`).
    port_count: usize = 0,
    /// The guest output's current line (its first acceptance_line.len bytes),
    /// for the acceptance markers.
    acceptance_line: [256]u8 = undefined,
    acceptance_line_len: usize = 0,
    acceptance_seen_boot: bool = false,
    acceptance_seen_arch: bool = false,
    acceptance_seen_alpine: bool = false,
    /// Once the host answers the current handshake, expect another one: the
    /// guest runs a warm-up command and asks again.
    rearm_handshake: bool = false,
    /// The host asked the VM to stop (tinyarm_request_stop).
    stopped: bool = false,
    /// The host asked for a live snapshot (tinyarm_snapshot_request): the
    /// run loop returns to save it, then continues or stops.
    snapshot_pending: bool = false,
    profile: ?*profile.Counters = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        specs: []const BlockSpec,
        network_spec: ?network.DeviceSpec,
        info_text: []const u8,
        debug: DebugOptions,
    ) !Runtime {
        const blocks = try allocator.alloc(BlockBackend, specs.len);
        var initialized: usize = 0;
        errdefer {
            for (blocks[0..initialized]) |*block| block.close(io);
            allocator.free(blocks);
        }

        for (specs, 0..) |spec, index| {
            if (embedded_pack.file(spec.path)) |data| {
                blocks[index] = .{
                    .data = data,
                    .size = @intCast(data.len),
                };
            } else {
                blocks[index] = .{
                    .file = try std.Io.Dir.cwd().openFile(io, hostPath(spec.path), .{
                        .mode = if (spec.writable) .read_write else .read_only,
                        .allow_directory = false,
                    }),
                    .size = spec.size,
                    .writable = spec.writable,
                };
            }
            initialized += 1;
        }

        var net_backend: ?network.Backend = null;
        errdefer if (net_backend) |*backend| backend.deinit(allocator, io);
        if (network_spec) |spec| {
            net_backend = try network.Backend.init(allocator, io, spec);
        }

        return .{
            .allocator = allocator,
            .io = io,
            .blocks = blocks,
            .net = net_backend,
            .ninep_backends = defaultNinePBackends(io, info_text),
            .console = .{
                .scripted_input = debug.console_input,
                .host_stdin = debug.host_stdin,
                .input_channel = debug.console_channel,
            },
            .profile = debug.profile,
        };
    }

    pub fn deinit(self: *Runtime) void {
        for (self.blocks) |*block| block.close(self.io);
        self.allocator.free(self.blocks);
        if (self.net) |*net_backend| net_backend.deinit(self.allocator, self.io);
        for (&self.ninep_backends) |*backend| backend.deinit(self.allocator, self.io);
        self.block_scratch.deinit(self.allocator);
        self.mux_scratch.deinit(self.allocator);
        self.stdin_mux_scratch.deinit(self.allocator);
        self.tx_scratch.deinit(self.allocator);
        for (&self.console_input_queues) |*queue| queue.deinit(self.allocator);
        for (&self.port_input_queues) |*queue| queue.deinit(self.allocator);
    }

    /// Snapshot support: the console handshake, acceptance markers and the 9p
    /// fid tables. Other runtime state is either rebuilt from the config
    /// (block devices) or transient (scratch buffers, captured output).
    pub fn writeSnapshot(self: *const Runtime, w: *std.Io.Writer) !void {
        try w.writeByte(@intFromBool(self.console.init_start));
        try w.writeByte(@intFromBool(self.console.init_done));
        try w.writeByte(self.console.init_str_pos);
        try w.writeByte(self.console.init_done_pos);
        try w.writeAll(&self.console.pending_equals);
        try w.writeByte(@as(u8, @intFromBool(self.acceptance_seen_boot)) |
            @as(u8, @intFromBool(self.acceptance_seen_arch)) << 1 |
            @as(u8, @intFromBool(self.acceptance_seen_alpine)) << 2);
        for (&self.ninep_backends) |*backend| try backend.writeSnapshot(self.io, w);
        try w.writeAll(std.mem.asBytes(&self.ports));
    }

    /// `has_inodes`: see ninep.Backend.readSnapshot.
    pub fn readSnapshot(self: *Runtime, r: *std.Io.Reader, has_inodes: bool) !void {
        self.console.init_start = try r.takeByte() != 0;
        self.console.init_done = try r.takeByte() != 0;
        self.console.init_str_pos = try r.takeByte();
        self.console.init_done_pos = try r.takeByte();
        @memcpy(&self.console.pending_equals, try r.take(self.console.pending_equals.len));
        const seen = try r.takeByte();
        self.acceptance_seen_boot = seen & 1 != 0;
        self.acceptance_seen_arch = seen & 2 != 0;
        self.acceptance_seen_alpine = seen & 4 != 0;
        for (&self.ninep_backends) |*backend| try backend.readSnapshot(self.allocator, self.io, r, has_inodes);
        @memcpy(std.mem.asBytes(&self.ports), try r.take(@sizeOf(PortsState)));
    }

    pub fn setIo(self: *Runtime, io: std.Io) void {
        self.io = io;
    }

    pub fn setInfoText(self: *Runtime, info_text: []const u8) void {
        self.ninep_backends[1].info_text = info_text;
    }

    pub fn configureConsole(self: *Runtime, debug: DebugOptions) void {
        self.console.scripted_input = debug.console_input;
        self.console.scripted_pos = 0;
        self.console.host_stdin = debug.host_stdin;
        self.console.host_stdin_eof = false;
        self.console.input_channel = debug.console_channel;
    }

    pub fn configureWorkspace(self: *Runtime, options: WorkspaceOptions) void {
        for (&self.ninep_backends) |*backend| {
            backend.configureWorkspace(options);
        }
    }

    /// The `virt` machine: its consoles are UARTs, with no init on the other end
    /// to shake hands with, so bytes pass from the start.
    pub fn openConsoles(self: *Runtime) void {
        self.console.init_start = true;
        self.console.init_done = true;
    }

    /// -mount: the host root share (wasi0) serves the host's files, for
    /// init to bind the mounted paths from. Otherwise it is empty.
    pub fn shareHostRoot(self: *Runtime) void {
        self.ninep_backends[0].deinit(self.allocator, self.io);
        self.ninep_backends[0] = ninep.Backend.init("/", null, &.{});
    }

    /// Share options from the config (`fsN` configures the share with tag
    /// `wasiN`).
    pub fn configureShares(self: *Runtime, shares: [config.max_fs_devices]config.Share) void {
        for (&self.ninep_backends, 0..) |*backend, index| backend.configureShare(shares[index]);
    }

    pub fn stepHook(context: *anyopaque, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) !void {
        const self: *Runtime = @ptrCast(@alignCast(context));
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.runtime_hooks +|= 1;
        }
        if (self.checkStopRequest(cpu)) return;
        cpu.updateTimer(self.io);
        try self.drainHtifConsole(mem);
        try self.serviceUartOutput(mem, cpu.timer_last_ns);
        try self.drainNotifications(mem);
        try self.pollReadyQueues(mem);
        try self.pollNetwork(mem);
        try self.servicePorts(mem);
        try self.serviceConsoleInput(mem, self.stdinDue(cpu));
        if (self.acceptanceComplete()) {
            cpu.power_down = true;
            return;
        }
        // Every device request the guest has queued so far is serviced
        // (block writes are on the host file), so the machine and its
        // writable drives agree here.
        if (embed.snapshotRequested()) {
            self.snapshot_pending = true;
            cpu.power_down = true;
        }
    }

    pub fn prebootStepHook(context: *anyopaque, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) !void {
        const self: *Runtime = @ptrCast(@alignCast(context));
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.runtime_hooks +|= 1;
        }
        if (self.checkStopRequest(cpu)) return;
        cpu.updateTimer(self.io);
        try self.drainHtifConsole(mem);
        try self.drainNotifications(mem);
        try self.pollReadyQueues(mem);
        try self.pollNetwork(mem);
        if (self.initHandshakeStarted() and !self.initHandshakeDone() and !self.rearm_handshake) {
            cpu.power_down = true;
            return;
        }
        try self.serviceConsoleInput(mem, self.stdinDue(cpu));
        if (self.acceptanceComplete()) {
            cpu.power_down = true;
            return;
        }
    }

    /// Idle wait of the core that runs these hooks (Cpu.StepHooks.idle_wait):
    /// up to `max_ns` (its next guest timer), ended early by host input:
    /// stdin, the network socket, or a kick (hostwake.zig).
    pub fn idleWait(context: *anyopaque, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, max_ns: u64) void {
        _ = cpu;
        const self: *Runtime = @ptrCast(@alignCast(context));
        if (embed.stopRequested() or embed.snapshotRequested()) return;
        var wait_ns = max_ns;
        if (mem.devices) |bus| {
            if (bus.host_work.load(.seq_cst)) return;
            // An unfinished line waits for the rest of it, not for a timer.
            for (bus.uarts()) |uart| {
                if (uart.output_len > 0) wait_ns = @min(wait_ns, virt.uart_line_wait_ns);
            }
        }
        var fds: [3]std.posix.pollfd = undefined;
        var count: usize = 1; // fds[0]: the wake pipe
        if (hostwake.supported) {
            // Stdin is read into the console queues whether or not the guest
            // has buffers, so readable stdin never ends waits unread. The
            // exception is a UART's backlog, where the guest's reads do.
            if (self.console.host_stdin and !self.console.host_stdin_eof and !embed.hostConsole() and !self.uartBacklogged(mem)) {
                fds[count] = .{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (self.net) |*backend| {
                const rx_room = netRxRoom(mem);
                // Packets read but not yet delivered: deliver them now.
                if (rx_room and backend.hasQueuedPacket()) return;
                if (backend.idlePollFd(rx_room)) |pfd| {
                    fds[count] = pfd;
                    count += 1;
                }
            }
        }
        hostwake.wait(wait_ns, fds[0..count]);
    }

    /// Whether the guest posted network receive buffers.
    fn netRxRoom(mem: *memory.MachineMemory) bool {
        const bus = mem.devices orelse return false;
        const virtio_index = netDeviceIndex(bus) orelse return false;
        return virtq.hasAvailable(mem, &bus.virtio[virtio_index].queues[0]) catch false;
    }

    fn checkStopRequest(self: *Runtime, cpu: *aarch64_cpu.Cpu) bool {
        if (!embed.stopRequested()) return false;
        self.stopped = true;
        cpu.power_down = true;
        return true;
    }

    fn drainHtifConsole(self: *Runtime, mem: *memory.MachineMemory) !void {
        const bus = mem.devices orelse return;
        const bytes = bus.htif.pendingConsole();
        if (bytes.len == 0) return;
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.htif_console_bytes +|= @intCast(bytes.len);
        }
        try self.writeConsoleFrame(0, bytes);
        bus.htif.clearConsole();
    }

    /// Passes on what the guest wrote to its UARTs (channels 0 and 1): whole
    /// lines at once, the start of one after a short wait for its end, so
    /// output written a byte at a time does not become a frame per byte.
    /// `now_ns` null: the machine has stopped, nothing is held.
    pub fn serviceUartOutput(self: *Runtime, mem: *memory.MachineMemory, now_ns: ?i96) !void {
        const bus = mem.devices orelse return;
        const uarts = bus.uarts();
        if (uarts.len == 0) return;
        bus.host_work.store(false, .seq_cst);
        for (uarts, 0..) |*uart, channel| {
            const output = uart.pendingOutput();
            if (output.len == 0) continue;
            // Channel 1 carries signals, not text: never held.
            if (channel == 0 and output[output.len - 1] != '\n' and output.len < uart_line_max) if (now_ns) |now| {
                const seen_ns = uart.output_seen_ns orelse now;
                uart.output_seen_ns = seen_ns;
                if (now - seen_ns < virt.uart_line_wait_ns) continue;
            };
            var frames = std.mem.window(u8, output, virt.Pl011.output_full, virt.Pl011.output_full);
            while (frames.next()) |frame| try self.writeConsoleFrame(channel, frame);
            bus.uartOutputTaken(channel);
        }
    }

    pub fn drainNotifications(self: *Runtime, mem: *memory.MachineMemory) !void {
        const bus = mem.devices orelse return;
        var guard: usize = 0;
        while (bus.takePendingNotify()) |notify| {
            try self.serviceNotify(mem, bus, notify);
            guard += 1;
            if (guard > 64) return error.VirtioNotifyLoop;
        }
    }

    fn pollReadyQueues(self: *Runtime, mem: *memory.MachineMemory) !void {
        const bus = mem.devices orelse return;
        for (bus.virtio, 0..) |*dev, virtio_index| {
            // servicePorts polls the queues of the ports in use.
            if (dev.kind == .ports) continue;
            var queue_index: u32 = 0;
            while (queue_index < dev.queue_count) : (queue_index += 1) {
                const queue = &bus.virtio[virtio_index].queues[@intCast(queue_index)];
                if (queue.ready == 0 or queue.manual_recv) continue;
                if (!try virtq.hasAvailable(mem, queue)) continue;
                try self.serviceNotify(mem, bus, .{
                    .virtio_index = virtio_index,
                    .queue_index = queue_index,
                });
            }
        }
    }

    fn serviceNotify(
        self: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        notify: devices.VirtioNotify,
    ) !void {
        if (notify.virtio_index >= bus.virtio.len) return;
        const dev = &bus.virtio[notify.virtio_index];
        if (notify.queue_index >= dev.queue_count) return;
        const queue = &dev.queues[@intCast(notify.queue_index)];
        if (queue.manual_recv) return;
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.virtio_notifies +|= 1;
        }

        while (try virtq.nextAvailable(mem, queue)) |desc_index| {
            const stats = virtq.chainStats(mem, queue, desc_index) catch {
                queue.last_avail_idx +%= 1;
                return;
            };
            switch (dev.kind) {
                .block => try self.serviceBlock(mem, bus, notify.virtio_index, dev, queue, desc_index, stats),
                .net => if (!try self.serviceNetworkTx(mem, bus, dev, queue, desc_index, stats)) break,
                .console => try self.serviceConsoleOutput(mem, bus, notify.virtio_index, dev, queue, desc_index, stats),
                .rng => try self.serviceEntropy(mem, bus, dev, queue, desc_index, stats),
                .ports => try self.servicePortTransmit(mem, bus, dev, notify.queue_index, queue, desc_index, stats),
                .@"9p" => {
                    if (cpu_profile_options.runtime_profile_enabled) {
                        if (self.profile) |counters| counters.virtio_9p_reqs +|= 1;
                    }
                    const backend_index = ninePIndexFor(bus, notify.virtio_index) orelse return;
                    if (backend_index >= self.ninep_backends.len) return;
                    try ninep.service(
                        self.allocator,
                        self.io,
                        &self.ninep_backends[backend_index],
                        mem,
                        bus,
                        dev,
                        queue,
                        desc_index,
                        stats,
                        self.profile,
                    );
                },
            }
        }
    }

    /// virtio-rng: fills the guest's buffer with the host's random bytes.
    fn serviceEntropy(
        self: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        dev: *devices.VirtioDevice,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        stats: virtq.ChainStats,
    ) !void {
        const len: usize = @min(stats.write_size, entropy_request_max);
        try self.tx_scratch.resize(self.allocator, len);
        const bytes = self.tx_scratch.items;
        // No answer is better than a predictable one: a failure stops the VM.
        try self.io.randomSecure(bytes);
        try virtq.copyToChain(mem, queue, desc_index, 0, bytes);
        std.crypto.secureZero(u8, bytes);
        try virtq.consume(mem, queue, desc_index, @intCast(len));
        bus.raiseVirtioUsedBufferInterrupt(dev);
    }

    fn serviceNetworkTx(
        self: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        dev: *devices.VirtioDevice,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        stats: virtq.ChainStats,
    ) !bool {
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.virtio_net_tx_reqs +|= 1;
        }
        if (stats.read_size <= virtio_net_header_size) {
            try virtq.consume(mem, queue, desc_index, 0);
            bus.raiseVirtioUsedBufferInterrupt(dev);
            return true;
        }

        const packet_len: usize = @intCast(stats.read_size - virtio_net_header_size);
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.virtio_net_tx_bytes +|= @intCast(packet_len);
        }
        const packet = try self.allocator.alloc(u8, packet_len);
        defer self.allocator.free(packet);
        try virtq.copyFromChain(mem, queue, desc_index, virtio_net_header_size, packet);
        if (self.net) |*net_backend| {
            net_backend.sendPacket(self.allocator, packet) catch |err| switch (err) {
                error.WouldBlock => return false,
                else => return err,
            };
        }
        try virtq.consume(mem, queue, desc_index, 0);
        bus.raiseVirtioUsedBufferInterrupt(dev);
        return true;
    }

    fn pollNetwork(self: *Runtime, mem: *memory.MachineMemory) !void {
        const bus = mem.devices orelse return;
        const net_backend = if (self.net) |*backend| backend else return;
        net_backend.flush() catch {};
        const virtio_index = netDeviceIndex(bus) orelse return;
        const dev = &bus.virtio[virtio_index];
        const queue = &dev.queues[0];

        var guard: usize = 0;
        while (guard < 16) {
            if ((try virtq.nextAvailable(mem, queue)) == null) break;
            // In the backend's buffer until the next poll.
            const packet = (try net_backend.pollPacket(self.allocator)) orelse break;
            try self.writeNetworkRx(mem, bus, dev, queue, packet);
            guard += 1;
        }
    }

    fn writeNetworkRx(
        self: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        dev: *devices.VirtioDevice,
        queue: *devices.VirtioDevice.Queue,
        packet: []const u8,
    ) !void {
        const desc_index = (try virtq.nextAvailable(mem, queue)) orelse return;
        const stats = try virtq.chainStats(mem, queue, desc_index);
        const frame_len = virtio_net_header_size + packet.len;
        if (frame_len > stats.write_size) return;
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| {
                counters.virtio_net_rx_reqs +|= 1;
                counters.virtio_net_rx_bytes +|= @intCast(packet.len);
            }
        }

        // The header (zeros) and the packet straight into the guest's buffer.
        const header: [virtio_net_header_size]u8 = @splat(0);
        try virtq.copyToChain(mem, queue, desc_index, 0, &header);
        try virtq.copyToChain(mem, queue, desc_index, virtio_net_header_size, packet);
        try virtq.consume(mem, queue, desc_index, @intCast(frame_len));
        bus.raiseVirtioUsedBufferInterrupt(dev);
    }

    fn serviceBlock(
        self: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        virtio_index: usize,
        dev: *devices.VirtioDevice,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        stats: virtq.ChainStats,
    ) !void {
        const block_index = blockIndexFor(bus, virtio_index) orelse return;
        if (block_index >= self.blocks.len) return;
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.virtio_block_reqs +|= 1;
        }
        if (stats.read_size < 16 or stats.write_size == 0) {
            try completeBlockStatus(mem, queue, desc_index, virtio_blk_s_ioerr, 1);
            bus.raiseVirtioUsedBufferInterrupt(dev);
            return;
        }

        var header: [16]u8 = undefined;
        try virtq.copyFromChain(mem, queue, desc_index, 0, &header);
        const req_type = std.mem.readInt(u32, header[0..4], .little);
        const sector = std.mem.readInt(u64, header[8..16], .little);

        switch (req_type) {
            virtio_blk_t_in => {
                const write_size: usize = @intCast(stats.write_size);
                const data_len = ((write_size - 1) / sector_size) * sector_size;
                if (cpu_profile_options.runtime_profile_enabled) {
                    if (self.profile) |counters| counters.virtio_block_bytes +|= @intCast(data_len);
                }
                _ = try self.copyBlockReadToChain(
                    mem,
                    queue,
                    desc_index,
                    &self.blocks[block_index],
                    sector,
                    data_len,
                    write_size,
                );
                try virtq.consume(mem, queue, desc_index, @intCast(write_size));
            },
            virtio_blk_t_out => {
                const data_len: usize = @intCast(stats.read_size - 16);
                if (cpu_profile_options.runtime_profile_enabled) {
                    if (self.profile) |counters| counters.virtio_block_bytes +|= @intCast(data_len);
                }
                const ok = try self.writeChainToBlock(mem, queue, desc_index, &self.blocks[block_index], sector, data_len);
                try completeBlockStatus(mem, queue, desc_index, if (ok) virtio_blk_s_ok else virtio_blk_s_ioerr, 1);
            },
            virtio_blk_t_flush => {
                const status: u8 = if (self.blocks[block_index].flush(self.io)) |_| virtio_blk_s_ok else |_| virtio_blk_s_ioerr;
                try completeBlockStatus(mem, queue, desc_index, status, 1);
            },
            virtio_blk_t_discard, virtio_blk_t_write_zeroes => {
                const status = try self.serviceBlockDiscard(mem, queue, desc_index, &self.blocks[block_index], req_type, stats);
                try completeBlockStatus(mem, queue, desc_index, status, 1);
            },
            else => try completeBlockStatus(mem, queue, desc_index, virtio_blk_s_unsupp, 1),
        }
        bus.raiseVirtioUsedBufferInterrupt(dev);
    }

    /// Serves a discard or write-zeroes request: validates every segment
    /// first (a bad request changes nothing), then applies them.
    fn serviceBlockDiscard(
        self: *Runtime,
        mem: *memory.MachineMemory,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        block: *BlockBackend,
        req_type: u32,
        stats: virtq.ChainStats,
    ) !u8 {
        if (!block.writable or block.file == null) return virtio_blk_s_unsupp;
        const data_len = stats.read_size - 16;
        if (data_len == 0 or data_len % discard_segment_size != 0) return virtio_blk_s_ioerr;
        if (data_len / discard_segment_size > devices.VirtioDevice.blk_max_discard_seg) return virtio_blk_s_ioerr;
        try self.block_scratch.resize(self.allocator, @intCast(data_len));
        const data = self.block_scratch.items[0..@intCast(data_len)];
        try virtq.copyFromChain(mem, queue, desc_index, 16, data);
        const kind: DiscardKind = if (req_type == virtio_blk_t_discard) .discard else .write_zeroes;

        var segments = std.mem.window(u8, data, discard_segment_size, discard_segment_size);
        while (segments.next()) |segment| {
            _ = parseDiscardSegment(segment[0..discard_segment_size], kind, block.size) catch |err| return discardStatus(err);
        }
        segments.reset();
        while (segments.next()) |segment| {
            const range = parseDiscardSegment(segment[0..discard_segment_size], kind, block.size) catch unreachable;
            if (cpu_profile_options.runtime_profile_enabled) {
                if (self.profile) |counters| counters.virtio_block_bytes +|= range.len;
            }
            switch (kind) {
                .discard => block.discard(range.offset, range.len),
                .write_zeroes => block.writeZeroes(self.io, range.offset, range.len, range.unmap) catch return virtio_blk_s_ioerr,
            }
        }
        return virtio_blk_s_ok;
    }

    /// A write request's data, from the guest's buffers straight to the disk
    /// file (no copy through a scratch buffer), as reads go the other way.
    fn writeChainToBlock(
        self: *Runtime,
        mem: *memory.MachineMemory,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        block: *BlockBackend,
        sector: u64,
        data_len: usize,
    ) !bool {
        if (data_len == 0) return true;
        const offset = std.math.mul(u64, sector, sector_size) catch return false;
        if (offset > block.size or data_len > block.size - offset) return false;
        if (!block.writable) return false; // VIRTIO_BLK_F_RO, or data in memory
        const file = block.file.?;
        var index = desc_index;
        var skip: u64 = 16;
        var done: usize = 0;
        var seen: u16 = 0;
        while (true) {
            const desc = try virtq.readDescriptor(mem, queue, index);
            if (desc.isWrite()) return error.UnexpectedWriteDescriptor;
            seen += 1;
            if (skip >= desc.len) {
                skip -= desc.len;
            } else {
                const off = skip;
                skip = 0;
                const take = @min(data_len - done, @as(usize, @intCast(desc.len - off)));
                const src = try mem.slice(desc.addr + off, take, .read);
                try file.writePositionalAll(self.io, src, offset + done);
                done += take;
            }
            if (done == data_len) return true;
            if (!desc.hasNext()) return error.ChainTooShort;
            if (seen >= queue.num) return error.DescriptorLoop;
            index = desc.next;
        }
    }

    fn copyBlockReadToChain(
        self: *Runtime,
        mem: *memory.MachineMemory,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        block: *BlockBackend,
        sector: u64,
        data_len: usize,
        write_size: usize,
    ) !bool {
        const file_offset = std.math.mul(u64, sector, sector_size) catch return self.zeroBlockReadResponse(mem, queue, desc_index, write_size);
        var ok = file_offset <= block.size and data_len <= block.size - file_offset;
        const status_offset = write_size - 1;
        var write_offset: usize = 0;
        var index = desc_index;
        var seen: u16 = 0;

        while (write_offset < write_size) {
            const desc = try virtq.readDescriptor(mem, queue, index);
            seen += 1;
            if (desc.isWrite()) {
                var desc_offset: u64 = 0;
                while (desc_offset < desc.len and write_offset < write_size) {
                    if (write_offset < data_len) {
                        const take = @min(data_len - write_offset, @as(usize, @intCast(desc.len - desc_offset)));
                        const dest = try mem.slice(desc.addr + desc_offset, take, .write);
                        if (ok) {
                            const read_count = try block.readAt(self.io, dest, file_offset + write_offset);
                            if (read_count != take) {
                                @memset(dest[read_count..], 0);
                                ok = false;
                            }
                        } else {
                            @memset(dest, 0);
                        }
                        write_offset += take;
                        desc_offset += @intCast(take);
                    } else if (write_offset < status_offset) {
                        const take = @min(status_offset - write_offset, @as(usize, @intCast(desc.len - desc_offset)));
                        const dest = try mem.slice(desc.addr + desc_offset, take, .write);
                        @memset(dest, 0);
                        write_offset += take;
                        desc_offset += @intCast(take);
                    } else {
                        const status = try mem.slice(desc.addr + desc_offset, 1, .write);
                        status[0] = if (ok) virtio_blk_s_ok else virtio_blk_s_ioerr;
                        write_offset += 1;
                        desc_offset += 1;
                    }
                }
            }
            if (write_offset >= write_size) return ok;
            if (!desc.hasNext()) return error.ChainTooShort;
            if (seen >= queue.num) return error.DescriptorLoop;
            index = desc.next;
        }
        return ok;
    }

    fn zeroBlockReadResponse(
        self: *Runtime,
        mem: *memory.MachineMemory,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        write_size: usize,
    ) !bool {
        try self.block_scratch.resize(self.allocator, write_size);
        const response = self.block_scratch.items[0..write_size];
        @memset(response, 0);
        response[write_size - 1] = virtio_blk_s_ioerr;
        try virtq.copyToChain(mem, queue, desc_index, 0, response);
        return false;
    }

    fn serviceConsoleOutput(
        self: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        virtio_index: usize,
        dev: *devices.VirtioDevice,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        stats: virtq.ChainStats,
    ) !void {
        if (stats.read_size == 0) {
            try virtq.consume(mem, queue, desc_index, 0);
            bus.raiseVirtioUsedBufferInterrupt(dev);
            return;
        }
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| {
                counters.virtio_console_tx_reqs +|= 1;
                counters.virtio_console_bytes +|= @intCast(stats.read_size);
            }
        }
        try self.tx_scratch.resize(self.allocator, stats.read_size);
        const data = self.tx_scratch.items;
        try virtq.copyFromChain(mem, queue, desc_index, 0, data);
        try self.writeConsoleFrame(consoleChannelFor(bus, virtio_index), data);
        try virtq.consume(mem, queue, desc_index, 0);
        bus.raiseVirtioUsedBufferInterrupt(dev);
    }

    // Ports: the multiport console (PortsState).

    fn servicePorts(self: *Runtime, mem: *memory.MachineMemory) !void {
        const bus = mem.devices orelse return;
        const index = portsDeviceIndex(bus) orelse {
            // No such device: requests have nothing to act on.
            if (embed.portRequestsPending()) try embed.takePortRequests(self, ignorePortRequest);
            return;
        };
        self.port_count = std.mem.readInt(u32, bus.virtio[index].config_space[4..8], .little);
        if (embed.portRequestsPending()) try embed.takePortRequests(self, applyPortRequest);
        // Polled like the other devices' queues (a notification can be
        // dropped), but only the control queue and the ports in use.
        try self.pollPortQueue(mem, bus, index, devices.VirtioDevice.port_control_transmit_queue);
        for (&self.ports.ports, 0..) |*port, n| {
            if (port.added) try self.pollPortQueue(mem, bus, index, devices.VirtioDevice.portTransmitQueue(@intCast(n)));
        }
        try self.sendPortControl(mem, bus, &bus.virtio[index]);
        try self.servicePortInput(mem, bus, &bus.virtio[index]);
    }

    fn pollPortQueue(self: *Runtime, mem: *memory.MachineMemory, bus: *devices.DeviceBus, virtio_index: usize, queue_index: u32) !void {
        const queue = &bus.virtio[virtio_index].queues[queue_index];
        if (queue.ready == 0 or !try virtq.hasAvailable(mem, queue)) return;
        try self.serviceNotify(mem, bus, .{ .virtio_index = virtio_index, .queue_index = queue_index });
    }

    fn ignorePortRequest(_: *Runtime, _: usize, _: *const embed.PortRequest) anyerror!void {}

    fn applyPortRequest(self: *Runtime, n: usize, request: *const embed.PortRequest) anyerror!void {
        if (n >= self.port_count) return;
        const port = &self.ports.ports[n];
        switch (request.action) {
            .none => {},
            .open => {
                if (port.open) return;
                port.* = .{ .open = true, .name_len = request.name_len };
                @memcpy(port.name[0..request.name_len], request.nameSlice());
                if (self.ports.driver_ready) self.addPort(n);
            },
            .close => {
                if (port.added) self.ports.push(.{ .id = @intCast(n), .event = console_port_remove });
                port.* = .{};
                self.port_input_queues[n].clearRetainingCapacity();
            },
        }
    }

    fn addPort(self: *Runtime, n: usize) void {
        self.ports.ports[n].added = true;
        self.ports.push(.{ .id = @intCast(n), .event = console_port_add, .value = 1 });
    }

    fn servicePortTransmit(
        self: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        dev: *devices.VirtioDevice,
        queue_index: u32,
        queue: *devices.VirtioDevice.Queue,
        desc_index: u16,
        stats: virtq.ChainStats,
    ) !void {
        try self.tx_scratch.resize(self.allocator, stats.read_size);
        const data = self.tx_scratch.items;
        try virtq.copyFromChain(mem, queue, desc_index, 0, data);
        if (queue_index == devices.VirtioDevice.port_control_transmit_queue) {
            if (data.len >= port_control_size) self.handlePortControl(.{
                .id = std.mem.readInt(u32, data[0..4], .little),
                .event = std.mem.readInt(u16, data[4..6], .little),
                .value = std.mem.readInt(u16, data[6..8], .little),
            });
        } else if (devices.VirtioDevice.portOfTransmitQueue(queue_index)) |n| {
            if (n < config.max_ports and self.ports.ports[n].open and data.len > 0) {
                if (cpu_profile_options.runtime_profile_enabled) {
                    if (self.profile) |counters| {
                        counters.virtio_console_tx_reqs +|= 1;
                        counters.virtio_console_bytes +|= @intCast(data.len);
                    }
                }
                try self.writeConsoleFrame(config.port_channel_base + n, data);
            }
        }
        try virtq.consume(mem, queue, desc_index, 0);
        bus.raiseVirtioUsedBufferInterrupt(dev);
    }

    fn handlePortControl(self: *Runtime, message: PortControl) void {
        switch (message.event) {
            console_device_ready => {
                if (message.value != 1) return;
                // A (re)probed driver knows no ports yet.
                self.ports.driver_ready = true;
                for (&self.ports.ports, 0..) |*port, n| {
                    port.added = false;
                    port.guest_open = false;
                    port.guest_closed = false;
                    if (port.open) self.addPort(n);
                }
            },
            console_port_ready => {
                if (message.value != 1 or message.id >= config.max_ports) return;
                const port = &self.ports.ports[message.id];
                if (!port.open) return;
                if (port.name_len > 0) self.ports.push(.{ .id = message.id, .event = console_port_name });
                self.ports.push(.{ .id = message.id, .event = console_port_open, .value = 1 });
            },
            console_port_open => {
                if (message.id >= config.max_ports) return;
                const port = &self.ports.ports[message.id];
                if (message.value == 1) {
                    port.guest_open = true;
                    port.guest_closed = false;
                } else {
                    if (port.guest_open) port.guest_closed = true;
                    port.guest_open = false;
                }
            },
            else => {},
        }
    }

    /// Sends waiting control messages into the guest's control buffers.
    fn sendPortControl(self: *Runtime, mem: *memory.MachineMemory, bus: *devices.DeviceBus, dev: *devices.VirtioDevice) !void {
        const queue = &dev.queues[devices.VirtioDevice.port_control_receive_queue];
        while (self.ports.outbox_len > 0) {
            const desc_index = (try virtq.nextAvailable(mem, queue)) orelse return;
            const stats = try virtq.chainStats(mem, queue, desc_index);
            const message = self.ports.outbox[self.ports.outbox_head];
            var buf: [port_control_size + config.max_port_name]u8 = undefined;
            std.mem.writeInt(u32, buf[0..4], message.id, .little);
            std.mem.writeInt(u16, buf[4..6], message.event, .little);
            std.mem.writeInt(u16, buf[6..8], message.value, .little);
            var len: usize = port_control_size;
            if (message.event == console_port_name and message.id < config.max_ports) {
                const port = &self.ports.ports[message.id];
                @memcpy(buf[len..][0..port.name_len], port.name[0..port.name_len]);
                len += port.name_len;
            }
            len = @min(len, stats.write_size);
            try virtq.copyToChain(mem, queue, desc_index, 0, buf[0..len]);
            try virtq.consume(mem, queue, desc_index, @intCast(len));
            bus.raiseVirtioUsedBufferInterrupt(dev);
            self.ports.outbox_head = (self.ports.outbox_head + 1) % max_port_outbox;
            self.ports.outbox_len -= 1;
        }
    }

    fn servicePortInput(self: *Runtime, mem: *memory.MachineMemory, bus: *devices.DeviceBus, dev: *devices.VirtioDevice) !void {
        for (&self.ports.ports, 0..) |*port, n| {
            if (!port.added) continue;
            if (port.guest_closed) {
                // Nobody reads it any more: what the host types goes.
                self.port_input_queues[n].clearRetainingCapacity();
                embed.dropPortInput(n);
                continue;
            }
            if (!port.guest_open) continue;
            const local = &self.port_input_queues[n];
            if (local.items.len > 0) {
                const count = try self.writePortInput(mem, bus, dev, n, local.items);
                if (count > 0) discardInputPrefix(local, count);
                if (local.items.len > 0) continue;
            }
            var sink: PortInputSink = .{ .runtime = self, .mem = mem, .bus = bus, .dev = dev, .port = n };
            try embed.drainInput(config.port_channel_base + n, &sink, PortInputSink.take);
        }
    }

    const PortInputSink = struct {
        runtime: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        dev: *devices.VirtioDevice,
        port: usize,

        fn take(self: *PortInputSink, bytes: []const u8) anyerror!usize {
            return self.runtime.writePortInput(self.mem, self.bus, self.dev, self.port, bytes);
        }
    };

    fn writePortInput(self: *Runtime, mem: *memory.MachineMemory, bus: *devices.DeviceBus, dev: *devices.VirtioDevice, n: usize, source: []const u8) !usize {
        const queue = &dev.queues[devices.VirtioDevice.portReceiveQueue(@intCast(n))];
        var total: usize = 0;
        while (total < source.len) {
            const desc_index = (try virtq.nextAvailable(mem, queue)) orelse break;
            const stats = try virtq.chainStats(mem, queue, desc_index);
            if (stats.write_size == 0) break;
            const count = @min(source.len - total, @as(usize, @intCast(stats.write_size)));
            if (cpu_profile_options.runtime_profile_enabled) {
                if (self.profile) |counters| {
                    counters.virtio_console_rx_reqs +|= 1;
                    counters.virtio_console_bytes +|= @intCast(count);
                }
            }
            try virtq.copyToChain(mem, queue, desc_index, 0, source[total..][0..count]);
            try virtq.consume(mem, queue, desc_index, @intCast(count));
            total += count;
        }
        if (total > 0) bus.raiseVirtioUsedBufferInterrupt(dev);
        return total;
    }

    /// Asking the host for input is a system call, which can take longer than
    /// the guest code between two hooks: a busy core asks once a millisecond.
    /// An idle one asks each time, as input is what may have woken it.
    fn stdinDue(self: *Runtime, cpu: *const aarch64_cpu.Cpu) bool {
        const now = cpu.timer_last_ns;
        if (!cpu.wfi_wait) if (self.stdin_read_ns) |last| if (now - last < std.time.ns_per_ms) return false;
        self.stdin_read_ns = now;
        return true;
    }

    fn serviceConsoleInput(self: *Runtime, mem: *memory.MachineMemory, stdin_due: bool) !void {
        if (!self.console.init_start) return;
        const bus = mem.devices orelse return;

        if (!self.console.init_done) {
            const init_done = "=\n";
            const remaining = init_done[self.console.init_done_pos..];
            if (remaining.len == 0) return;
            const count = try self.writeConsoleInput(mem, bus, 0, remaining);
            if (count == 0) return;
            self.consumeConsoleInput(count);
            return;
        }

        const scripted_remaining = self.console.scripted_input[self.console.scripted_pos..];
        if (scripted_remaining.len > 0) {
            const count = try self.writeConsoleInput(mem, bus, self.console.input_channel, scripted_remaining);
            if (count > 0) self.consumeConsoleInput(count);
            return;
        }

        if (stdin_due and !self.uartBacklogged(mem)) try self.pollHostStdinMux();
        for (0..max_console_channels) |channel| {
            try self.servicePendingConsoleInput(mem, bus, channel);
            var sink: EmbedInputSink = .{ .runtime = self, .mem = mem, .bus = bus, .channel = channel };
            try embed.drainInput(channel, &sink, EmbedInputSink.take);
        }
    }

    /// Moves host-queued input (tinyarm_console_input) into a guest buffer.
    const EmbedInputSink = struct {
        runtime: *Runtime,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
        channel: usize,

        fn take(self: *EmbedInputSink, bytes: []const u8) anyerror!usize {
            // Bytes the CLI queued (stdin, MTMUX) go first.
            if (self.runtime.console_input_queues[self.channel].items.len > 0) return 0;
            return self.runtime.writeConsoleInput(self.mem, self.bus, self.channel, bytes);
        }
    };

    fn writeConsoleInput(self: *Runtime, mem: *memory.MachineMemory, bus: *devices.DeviceBus, channel: usize, source: []const u8) !usize {
        if (source.len == 0) return 0;
        if (channel < bus.uarts().len) return bus.uartInput(channel, source);
        const virtio_index = consoleVirtioIndexForChannel(bus, channel) orelse return 0;
        const dev = &bus.virtio[virtio_index];
        const queue = &dev.queues[0];
        const desc_index = (try virtq.nextAvailable(mem, queue)) orelse return 0;
        const stats = try virtq.chainStats(mem, queue, desc_index);
        if (stats.write_size == 0) return 0;

        const count = @min(source.len, @as(usize, @intCast(stats.write_size)));
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| {
                counters.virtio_console_rx_reqs +|= 1;
                counters.virtio_console_bytes +|= @intCast(count);
            }
        }
        try virtq.copyToChain(mem, queue, desc_index, 0, source[0..count]);
        try virtq.consume(mem, queue, desc_index, @intCast(count));
        bus.raiseVirtioUsedBufferInterrupt(dev);
        return count;
    }

    fn servicePendingConsoleInput(self: *Runtime, mem: *memory.MachineMemory, bus: *devices.DeviceBus, channel: usize) !void {
        if (channel >= self.console_input_queues.len) return;
        const queue = &self.console_input_queues[channel];
        if (queue.items.len == 0) return;
        const count = try self.writeConsoleInput(mem, bus, channel, queue.items);
        if (count == 0) return;
        discardInputPrefix(queue, count);
    }

    fn consumeConsoleInput(self: *Runtime, count: usize) void {
        if (!self.console.init_done) {
            self.console.init_done_pos += @intCast(count);
            if (self.console.init_done_pos >= "=\n".len) {
                self.console.init_done = true;
                if (self.rearm_handshake) {
                    self.rearm_handshake = false;
                    self.console.init_start = false;
                    self.console.init_done = false;
                    self.console.init_done_pos = 0;
                    self.console.init_str_pos = 0;
                }
            }
            return;
        }

        if (self.console.scripted_pos < self.console.scripted_input.len) {
            self.console.scripted_pos += count;
        }
    }

    /// Only UARTs hold stdin back. On the other machine one stdin feeds many
    /// consoles, and one that nobody reads must not block the rest.
    fn uartBacklogged(self: *const Runtime, mem: *memory.MachineMemory) bool {
        const bus = mem.devices orelse return false;
        for (self.console_input_queues[0..bus.uarts().len]) |queue| {
            if (queue.items.len >= uart_input_backlog) return true;
        }
        return false;
    }

    fn pollHostStdinMux(self: *Runtime) !void {
        var read_buf: [1024]u8 = undefined;
        var reads: usize = 0;
        while (reads < 8) : (reads += 1) {
            const count = try self.readHostStdin(read_buf[0..]);
            if (count == 0) return;
            try self.consumeHostStdinBytes(read_buf[0..count]);
            if (count < read_buf.len) return;
        }
    }

    fn consumeHostStdinBytes(self: *Runtime, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            if (self.stdin_mux_scratch.items.len == 0) {
                const rs_index = std.mem.indexOfScalar(u8, rest, mux_record_separator) orelse {
                    try self.enqueueConsoleInput(self.console.input_channel, rest);
                    return;
                };
                if (rs_index > 0) {
                    try self.enqueueConsoleInput(self.console.input_channel, rest[0..rs_index]);
                }
                try self.stdin_mux_scratch.append(self.allocator, mux_record_separator);
                rest = rest[rs_index + 1 ..];
                continue;
            }

            const newline_index = std.mem.indexOfScalar(u8, rest, '\n') orelse {
                try self.appendStdinMuxFragment(rest);
                return;
            };
            try self.appendStdinMuxFragment(rest[0..newline_index]);
            try self.consumeStdinMuxFrame(self.stdin_mux_scratch.items);
            self.stdin_mux_scratch.clearRetainingCapacity();
            rest = rest[newline_index + 1 ..];
        }
    }

    fn appendStdinMuxFragment(self: *Runtime, bytes: []const u8) !void {
        if (self.stdin_mux_scratch.items.len + bytes.len > max_stdin_mux_frame_bytes) {
            self.stdin_mux_scratch.clearRetainingCapacity();
            return;
        }
        try self.stdin_mux_scratch.appendSlice(self.allocator, bytes);
    }

    fn consumeStdinMuxFrame(self: *Runtime, frame: []const u8) !void {
        if (frame.len == 0 or frame[0] != mux_record_separator) {
            try self.enqueueConsoleInput(self.console.input_channel, frame);
            return;
        }
        var line = frame[1..];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        if (!std.mem.startsWith(u8, line, "MTMUX1|")) {
            try self.enqueueConsoleInput(self.console.input_channel, line);
            return;
        }

        var parts = std.mem.splitScalar(u8, line, '|');
        const prefix = parts.next() orelse return;
        const kind = parts.next() orelse return;
        if (!std.mem.eql(u8, prefix, "MTMUX1")) return;

        // Live snapshot request: `S|<stop:0|1>|<path>` pauses SMP cores at the
        // next safe point, writes a snapshot, and emits `MTMUX1|S|<status>`.
        if (std.mem.eql(u8, kind, "S")) {
            const stop_text = parts.next() orelse return;
            const path = parts.next() orelse return;
            if (path.len == 0) return;
            const stop = std.mem.eql(u8, stop_text, "1");
            embed.requestSnapshot(path, stop, muxSnapshotDone, self) catch {
                self.emitMuxSnapshotDone(-1);
            };
            return;
        }

        const channel_text = parts.next() orelse return;
        const channel = std.fmt.parseInt(usize, channel_text, 10) catch return;
        const port = embed.portOfChannel(channel);
        if (channel >= max_console_channels and port == null) return;

        // Ports: `O|<channel>|<name>` opens one, `C|<channel>|` closes it.
        if (std.mem.eql(u8, kind, "O")) {
            embed.openPort(port orelse return, parts.next() orelse "") catch return;
            return;
        }
        if (std.mem.eql(u8, kind, "C")) {
            embed.closePort(port orelse return) catch return;
            return;
        }

        if (std.mem.eql(u8, kind, "I")) {
            const payload_hex = parts.next() orelse return;
            const payload = self.decodeMuxHex(payload_hex) catch |err| switch (err) {
                error.InvalidMuxInput => return,
                else => return err,
            };
            defer self.allocator.free(payload);
            try self.enqueueConsoleInput(channel, payload);
            return;
        }

        // Resize frames are accepted for protocol compatibility. TinyARM does
        // not currently resize virtio-console devices at runtime.
        if (std.mem.eql(u8, kind, "R")) return;
    }

    fn muxSnapshotDone(ctx: ?*anyopaque, status: c_int) callconv(.c) void {
        const self: *Runtime = @ptrCast(@alignCast(ctx orelse return));
        self.emitMuxSnapshotDone(status);
    }

    fn emitMuxSnapshotDone(self: *Runtime, status: c_int) void {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "\x1eMTMUX1|S|{d}\n", .{status}) catch return;
        std.Io.File.stdout().writeStreamingAll(self.io, line) catch {};
    }

    fn decodeMuxHex(self: *Runtime, hex: []const u8) ![]u8 {
        if ((hex.len & 1) != 0) return error.InvalidMuxInput;
        const out = try self.allocator.alloc(u8, hex.len / 2);
        errdefer self.allocator.free(out);
        var i: usize = 0;
        while (i < hex.len) : (i += 2) {
            const hi = hexNibble(hex[i]) orelse return error.InvalidMuxInput;
            const lo = hexNibble(hex[i + 1]) orelse return error.InvalidMuxInput;
            out[i / 2] = (hi << 4) | lo;
        }
        return out;
    }

    fn enqueueConsoleInput(self: *Runtime, channel: usize, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const queue = if (embed.portOfChannel(channel)) |port|
            &self.port_input_queues[port]
        else if (channel < self.console_input_queues.len)
            &self.console_input_queues[channel]
        else
            return;
        if (queue.items.len + bytes.len > max_pending_console_input_bytes) {
            const overflow = queue.items.len + bytes.len - max_pending_console_input_bytes;
            discardInputPrefix(queue, @min(overflow, queue.items.len));
        }
        try queue.appendSlice(self.allocator, bytes);
    }

    fn readHostStdin(self: *Runtime, dest: []u8) !usize {
        if (!self.console.host_stdin or self.console.host_stdin_eof or dest.len == 0) return 0;
        // A host that drives the console through the C API owns it.
        if (embed.hostConsole()) return 0;

        if (builtin.target.os.tag == .wasi) {
            if (!wasiStdinReady()) return 0;
            const count = std.Io.File.stdin().readStreaming(self.io, &.{dest}) catch |err| switch (err) {
                error.EndOfStream => return 0,
                else => return 0,
            };
            return count;
        }

        var fds = [_]std.posix.pollfd{.{
            .fd = std.posix.STDIN_FILENO,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 0) catch return 0;
        if (ready == 0) return 0;

        const events = fds[0].revents;
        if ((events & std.posix.POLL.NVAL) != 0) {
            self.console.host_stdin_eof = true;
            return 0;
        }
        if ((events & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) == 0) return 0;

        const count = std.posix.read(std.posix.STDIN_FILENO, dest) catch |err| switch (err) {
            error.WouldBlock => return 0,
            else => {
                self.console.host_stdin_eof = true;
                return 0;
            },
        };
        if (count == 0) {
            self.console.host_stdin_eof = true;
            return 0;
        }

        return count;
    }

    fn wasiStdinReady() bool {
        const wasi = std.os.wasi;
        var subscriptions = [_]wasi.subscription_t{
            .{
                .userdata = 1,
                .u = .{
                    .tag = .FD_READ,
                    .u = .{ .fd_read = .{ .fd = 0 } },
                },
            },
            .{
                .userdata = 2,
                .u = .{
                    .tag = .CLOCK,
                    .u = .{ .clock = .{
                        .id = .MONOTONIC,
                        .timeout = 0,
                        .precision = 0,
                        .flags = 0,
                    } },
                },
            },
        };
        var events: [subscriptions.len]wasi.event_t = undefined;
        var event_count: usize = 0;
        if (wasi.poll_oneoff(&subscriptions[0], &events[0], subscriptions.len, &event_count) != .SUCCESS) return false;

        for (events[0..event_count]) |event| {
            if (event.userdata != 1 or event.type != .FD_READ) continue;
            if (event.@"error" == .SUCCESS) return true;
            if (event.fd_readwrite.flags & wasi.EVENT_FD_READWRITE_HANGUP != 0) return true;
        }
        return false;
    }

    fn writeConsoleFrame(self: *Runtime, channel: usize, data: []const u8) !void {
        const payload = if (channel == 0 and !self.console.init_start)
            try self.filterInitMarker(data)
        else
            data;
        defer if (payload.ptr != data.ptr) self.allocator.free(payload);
        try self.appendGuestOutput(payload);
        if (embed.deliverOutput(channel, payload)) return;

        self.mux_scratch.clearRetainingCapacity();
        try self.mux_scratch.appendSlice(self.allocator, "\x1eMTMUX1|D|");
        var channel_buf: [20]u8 = undefined;
        const channel_text = try std.fmt.bufPrint(&channel_buf, "{d}", .{channel});
        try self.mux_scratch.appendSlice(self.allocator, channel_text);
        try self.mux_scratch.append(self.allocator, '|');
        const hex_start = self.mux_scratch.items.len;
        try self.mux_scratch.resize(self.allocator, hex_start + payload.len * 2 + 1);
        simd.hexEncodeLower(self.mux_scratch.items[hex_start..][0 .. payload.len * 2], payload);
        self.mux_scratch.items[self.mux_scratch.items.len - 1] = '\n';
        try std.Io.File.stdout().writeStreamingAll(self.io, self.mux_scratch.items);
    }

    fn filterInitMarker(self: *Runtime, data: []const u8) ![]const u8 {
        if (self.console.init_str_pos == 0 and simd.findByte(data, '=') == null) return data;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        for (data) |byte| {
            if (!self.console.init_start and byte == '=') {
                if (self.console.init_str_pos < self.console.pending_equals.len) {
                    self.console.init_str_pos += 1;
                    if (self.console.init_str_pos == self.console.pending_equals.len) {
                        self.console.init_start = true;
                        self.console.init_str_pos = 0;
                    }
                    continue;
                }
            }
            if (!self.console.init_start and self.console.init_str_pos > 0) {
                try out.appendSlice(self.allocator, self.console.pending_equals[0..self.console.init_str_pos]);
                self.console.init_str_pos = 0;
            }
            try out.append(self.allocator, byte);
        }
        return try out.toOwnedSlice(self.allocator);
    }

    /// Looks for the acceptance markers line by line. (It kept the last
    /// 64 KiB of output and searched all of it on every write: once full, a
    /// 64 KiB move and three scans per console write, for the whole run.)
    fn appendGuestOutput(self: *Runtime, data: []const u8) !void {
        if (data.len == 0) return;
        if (cpu_profile_options.runtime_profile_enabled) {
            if (self.profile) |counters| counters.guest_output_bytes +|= @intCast(data.len);
        }
        if (self.acceptanceComplete()) return;
        var rest = data;
        while (rest.len > 0) {
            const end = simd.findByte(rest, '\n');
            const piece = rest[0 .. end orelse rest.len];
            const room = self.acceptance_line.len - self.acceptance_line_len;
            const kept = piece[0..@min(piece.len, room)];
            @memcpy(self.acceptance_line[self.acceptance_line_len..][0..kept.len], kept);
            self.acceptance_line_len += kept.len;
            // A line in progress counts too, as the whole output did.
            self.updateAcceptanceMarkers(self.acceptance_line[0..self.acceptance_line_len]);
            if (end) |i| {
                self.acceptance_line_len = 0;
                rest = rest[i + 1 ..];
            } else break;
        }
    }

    pub fn acceptanceComplete(self: Runtime) bool {
        return self.acceptance_seen_boot and self.acceptance_seen_arch and self.acceptance_seen_alpine;
    }

    fn updateAcceptanceMarkers(self: *Runtime, line: []const u8) void {
        if (!self.acceptance_seen_boot and std.mem.indexOf(u8, line, "TINYARM_AARCH64_BOOT_OK") != null) {
            self.acceptance_seen_boot = true;
        }
        if (!self.acceptance_seen_arch and containsLine(line, "aarch64")) {
            self.acceptance_seen_arch = true;
        }
        if (!self.acceptance_seen_alpine and containsAlpineVersion(line)) {
            self.acceptance_seen_alpine = true;
        }
    }

    pub fn initHandshakeStarted(self: Runtime) bool {
        return self.console.init_start;
    }

    pub fn initHandshakeDone(self: Runtime) bool {
        return self.console.init_done;
    }

    pub fn initHandshakeBytesSent(self: Runtime) u8 {
        return self.console.init_done_pos;
    }
};

fn hostPath(path: []const u8) []const u8 {
    if (builtin.target.os.tag != .wasi) return path;
    if (path.len == 0) return path;
    if (path[0] != '/') return path;
    const relative = path[1..];
    return if (relative.len == 0) "." else relative;
}

const DiscardKind = enum { discard, write_zeroes };

const DiscardRange = struct {
    offset: u64,
    len: u64,
    /// Write-zeroes may leave a hole instead of written zeros.
    unmap: bool,
};

const DiscardError = error{
    /// Reserved flags, or unmap on a discard: VIRTIO_BLK_S_UNSUPP.
    Unsupported,
    /// Empty, too long or past the end of the disk: VIRTIO_BLK_S_IOERR.
    BadRange,
};

fn discardStatus(err: DiscardError) u8 {
    return switch (err) {
        error.Unsupported => virtio_blk_s_unsupp,
        error.BadRange => virtio_blk_s_ioerr,
    };
}

/// Decodes one struct virtio_blk_discard_write_zeroes segment into a byte
/// range of a disk of `disk_size` bytes.
fn parseDiscardSegment(segment: *const [discard_segment_size]u8, kind: DiscardKind, disk_size: u64) DiscardError!DiscardRange {
    const sector = std.mem.readInt(u64, segment[0..8], .little);
    const num_sectors = std.mem.readInt(u32, segment[8..12], .little);
    const flags = std.mem.readInt(u32, segment[12..16], .little);
    if (flags & ~@as(u32, virtio_blk_wz_flag_unmap) != 0) return error.Unsupported;
    if (kind == .discard and flags != 0) return error.Unsupported;
    if (num_sectors == 0 or num_sectors > devices.VirtioDevice.blk_max_discard_sectors) return error.BadRange;
    const offset = std.math.mul(u64, sector, sector_size) catch return error.BadRange;
    const len = @as(u64, num_sectors) * sector_size;
    if (offset > disk_size or len > disk_size - offset) return error.BadRange;
    return .{ .offset = offset, .len = len, .unmap = flags & virtio_blk_wz_flag_unmap != 0 };
}

const AlignedRange = struct { offset: u64, len: u64 };

/// The whole `punch_alignment` blocks inside [offset, offset + len), if any.
fn alignInward(offset: u64, len: u64) ?AlignedRange {
    const start = std.mem.alignForward(u64, offset, punch_alignment);
    const end = std.mem.alignBackward(u64, offset + len, punch_alignment);
    if (end <= start) return null;
    return .{ .offset = start, .len = end - start };
}

/// struct fpunchhole for fcntl(F_PUNCHHOLE) on Darwin.
const FPunchhole = extern struct {
    fp_flags: u32 = 0,
    reserved: u32 = 0,
    fp_offset: i64,
    fp_length: i64,
};

/// Deallocates [offset, offset + len) of the file, keeping its size; the
/// range reads back as zeros. False when the host cannot (no such call,
/// unsupported file system or alignment).
fn punchHole(file: std.Io.File, offset: u64, len: u64) bool {
    if (len == 0) return true;
    const off = std.math.cast(i64, offset) orelse return false;
    const length = std.math.cast(i64, len) orelse return false;
    if (comptime builtin.os.tag.isDarwin()) {
        var arg: FPunchhole = .{ .fp_offset = off, .fp_length = length };
        return std.c.fcntl(file.handle, std.c.F.PUNCHHOLE, &arg) == 0;
    } else if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const rc = linux.fallocate(file.handle, linux.FALLOC.FL_PUNCH_HOLE | linux.FALLOC.FL_KEEP_SIZE, off, length);
        return linux.errno(rc) == .SUCCESS;
    } else {
        return false;
    }
}

const zero_chunk: [64 * 1024]u8 = @splat(0);

fn writeZeroBytes(io: std.Io, file: std.Io.File, offset: u64, len: u64) !void {
    var done: u64 = 0;
    while (done < len) {
        const take: usize = @intCast(@min(len - done, zero_chunk.len));
        try file.writePositionalAll(io, zero_chunk[0..take], offset + done);
        done += take;
    }
}

fn completeBlockStatus(
    mem: *memory.MachineMemory,
    queue: *devices.VirtioDevice.Queue,
    desc_index: u16,
    status: u8,
    used_len: u32,
) !void {
    var status_buf = [_]u8{status};
    try virtq.copyToChain(mem, queue, desc_index, 0, &status_buf);
    try virtq.consume(mem, queue, desc_index, used_len);
}

fn blockIndexFor(bus: *devices.DeviceBus, virtio_index: usize) ?usize {
    if (virtio_index >= bus.virtio.len or bus.virtio[virtio_index].kind != .block) return null;
    var index: usize = 0;
    for (bus.virtio[0..virtio_index]) |dev| {
        if (dev.kind == .block) index += 1;
    }
    return index;
}

fn netDeviceIndex(bus: *devices.DeviceBus) ?usize {
    for (bus.virtio, 0..) |dev, index| {
        if (dev.kind == .net) return index;
    }
    return null;
}

fn portsDeviceIndex(bus: *devices.DeviceBus) ?usize {
    for (bus.virtio, 0..) |dev, index| {
        if (dev.kind == .ports) return index;
    }
    return null;
}

fn consoleChannelFor(bus: *devices.DeviceBus, virtio_index: usize) usize {
    var channel: usize = 0;
    const end = @min(virtio_index, bus.virtio.len);
    for (bus.virtio[0..end]) |dev| {
        if (dev.kind == .console) channel += 1;
    }
    return channel;
}

fn consoleVirtioIndexForChannel(bus: *devices.DeviceBus, wanted_channel: usize) ?usize {
    var channel: usize = 0;
    for (bus.virtio, 0..) |dev, index| {
        if (dev.kind != .console) continue;
        if (channel == wanted_channel) return index;
        channel += 1;
    }
    return null;
}

fn discardInputPrefix(queue: *std.ArrayList(u8), count: usize) void {
    if (count == 0) return;
    if (count >= queue.items.len) {
        queue.clearRetainingCapacity();
        return;
    }
    std.mem.copyForwards(u8, queue.items[0..], queue.items[count..]);
    queue.shrinkRetainingCapacity(queue.items.len - count);
}

fn hexNibble(ch: u8) ?u8 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return null;
}

fn ninePIndexFor(bus: *devices.DeviceBus, virtio_index: usize) ?usize {
    if (virtio_index >= bus.virtio.len or bus.virtio[virtio_index].kind != .@"9p") return null;
    var index: usize = 0;
    for (bus.virtio[0..virtio_index]) |dev| {
        if (dev.kind == .@"9p") index += 1;
    }
    return index;
}

fn defaultNinePBackends(io: std.Io, info_text: []const u8) [3]ninep.Backend {
    return .{
        // The host root only for -mount (shareHostRoot).
        ninep.Backend.initEmpty(),
        ninep.Backend.init("pack", "pack/info", info_text),
        // The `workspace` directory next to the config, or the one a symlink
        // of that name leads to, if there is one; otherwise no share (an empty
        // root path would serve the cwd).
        if (hasWorkspaceDir(io)) ninep.Backend.initWorkspace("workspace") else ninep.Backend.initAbsent(),
    };
}

fn hasWorkspaceDir(io: std.Io) bool {
    const stat = std.Io.Dir.cwd().statFile(io, hostPath("workspace"), .{ .follow_symlinks = true }) catch return false;
    return stat.kind == .directory;
}

fn containsAlpineVersion(output: []const u8) bool {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, "\r");
        if (trimmed.len < 5 or !std.mem.startsWith(u8, trimmed, "3.")) continue;
        var dots: usize = 0;
        var valid = true;
        for (trimmed) |c| {
            if (c == '.') {
                dots += 1;
            } else if (c < '0' or c > '9') {
                valid = false;
                break;
            }
        }
        if (valid and dots >= 2) return true;
    }
    return false;
}

fn containsLine(output: []const u8, needle: []const u8) bool {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), needle)) return true;
    }
    return false;
}

fn writeDesc(mem: *memory.MachineMemory, queue: devices.VirtioDevice.Queue, index: u16, desc: virtq.Descriptor) !void {
    const base = queue.desc_addr + @as(u64, index) * 16;
    try mem.writeInt(u64, base + 0, desc.addr);
    try mem.writeInt(u32, base + 8, desc.len);
    try mem.writeInt(u16, base + 12, desc.flags);
    try mem.writeInt(u16, base + 14, desc.next);
}

test "virtio runtime services block read requests" {
    const allocator = std.testing.allocator;
    const base = boot.ram_base_addr;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var disk: [sector_size]u8 = @splat(0);
    for (&disk, 0..) |*byte, index| byte.* = @truncate(index);
    var file = try tmp.dir.createFile(std.testing.io, "disk.bin", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, &disk);

    var block_storage = try allocator.alloc(BlockBackend, 1);
    block_storage[0] = .{ .file = file, .size = disk.len };
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = block_storage,
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();

    var bus = try devices.DeviceBus.init(allocator, &.{disk.len}, &.{});
    defer bus.deinit(allocator);
    var low: [16]u8 = @splat(0);
    var ram: [4096]u8 = @splat(0);
    var mem = memory.MachineMemory{
        .low_ram = &low,
        .ram = &ram,
        .devices = &bus,
    };
    const dev = &bus.virtio[config.default_console_devices];
    dev.queues[0] = .{
        .ready = 1,
        .num = 4,
        .desc_addr = base,
        .avail_addr = base + 0x100,
        .used_addr = base + 0x200,
    };
    const queue = dev.queues[0];
    try writeDesc(&mem, queue, 0, .{ .addr = base + 0x300, .len = 16, .flags = virtq.desc_f_next, .next = 1 });
    try writeDesc(&mem, queue, 1, .{ .addr = base + 0x320, .len = sector_size, .flags = virtq.desc_f_next | virtq.desc_f_write, .next = 2 });
    try writeDesc(&mem, queue, 2, .{ .addr = base + 0x520, .len = 1, .flags = virtq.desc_f_write, .next = 0 });
    try mem.writeInt(u32, base + 0x300, virtio_blk_t_in);
    try mem.writeInt(u64, base + 0x308, 0);
    try mem.writeInt(u16, queue.avail_addr + 2, 1);
    try mem.writeInt(u16, queue.avail_addr + 4, 0);
    bus.pushPendingNotify(.{ .virtio_index = config.default_console_devices, .queue_index = 0 });

    try runtime.drainNotifications(&mem);

    try std.testing.expectEqualSlices(u8, &disk, try mem.slice(base + 0x320, sector_size, .read));
    try std.testing.expectEqual(@as(u8, virtio_blk_s_ok), try mem.readInt(u8, base + 0x520, .read));
    try std.testing.expectEqual(@as(u16, 1), dev.queues[0].last_avail_idx);
    try std.testing.expectEqual(@as(u16, 1), try mem.readInt(u16, queue.used_addr + 2, .read));
    try std.testing.expect(dev.int_status != 0);
}

test "virtio runtime services block write requests" {
    const allocator = std.testing.allocator;
    const base = boot.ram_base_addr;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var disk: [sector_size]u8 = @splat(0);
    var file = try tmp.dir.createFile(std.testing.io, "disk.bin", .{ .read = true });
    try file.writeStreamingAll(std.testing.io, &disk);

    var block_storage = try allocator.alloc(BlockBackend, 1);
    block_storage[0] = .{ .file = file, .size = disk.len, .writable = true };
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = block_storage,
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();

    var bus = try devices.DeviceBus.init(allocator, &.{disk.len}, &.{});
    defer bus.deinit(allocator);
    var low: [16]u8 = @splat(0);
    var ram: [4096]u8 = @splat(0);
    var mem = memory.MachineMemory{
        .low_ram = &low,
        .ram = &ram,
        .devices = &bus,
    };
    const dev = &bus.virtio[config.default_console_devices];
    dev.queues[0] = .{
        .ready = 1,
        .num = 4,
        .desc_addr = base,
        .avail_addr = base + 0x100,
        .used_addr = base + 0x200,
    };
    const queue = dev.queues[0];
    try writeDesc(&mem, queue, 0, .{ .addr = base + 0x300, .len = 16, .flags = virtq.desc_f_next, .next = 1 });
    try writeDesc(&mem, queue, 1, .{ .addr = base + 0x320, .len = sector_size, .flags = virtq.desc_f_next, .next = 2 });
    try writeDesc(&mem, queue, 2, .{ .addr = base + 0x520, .len = 1, .flags = virtq.desc_f_write, .next = 0 });
    try mem.writeInt(u32, base + 0x300, virtio_blk_t_out);
    try mem.writeInt(u64, base + 0x308, 0);
    var pattern: [sector_size]u8 = @splat(0);
    for (&pattern, 0..) |*byte, index| byte.* = @truncate(255 - (index & 0xff));
    @memcpy(try mem.slice(base + 0x320, sector_size, .write), &pattern);
    try mem.writeInt(u16, queue.avail_addr + 2, 1);
    try mem.writeInt(u16, queue.avail_addr + 4, 0);
    bus.pushPendingNotify(.{ .virtio_index = config.default_console_devices, .queue_index = 0 });

    try runtime.drainNotifications(&mem);

    var written: [sector_size]u8 = @splat(0);
    try std.testing.expectEqual(sector_size, try file.readPositionalAll(std.testing.io, &written, 0));
    try std.testing.expectEqualSlices(u8, &pattern, &written);
    try std.testing.expectEqual(@as(u8, virtio_blk_s_ok), try mem.readInt(u8, base + 0x520, .read));
    try std.testing.expectEqual(@as(u16, 1), dev.queues[0].last_avail_idx);
    try std.testing.expect(dev.int_status != 0);
}

test "a write to a read-only disk fails, the machine goes on" {
    const allocator = std.testing.allocator;
    const base = boot.ram_base_addr;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "disk.bin", .data = &@as([sector_size]u8, @splat(7)) });
    const file = try tmp.dir.openFile(std.testing.io, "disk.bin", .{});
    const block_storage = try allocator.alloc(BlockBackend, 1);
    block_storage[0] = .{ .file = file, .size = sector_size, .writable = false };
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = block_storage,
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();
    var bus = try devices.DeviceBus.initVirt(allocator, std.testing.io, 1, &.{.{ .slot = 31, .kind = .{ .block = .{ .size = sector_size, .writable = false } } }});
    defer bus.deinit(allocator);
    var low: [16]u8 = @splat(0);
    var ram: [4096]u8 = @splat(0);
    var mem = memory.MachineMemory{ .low_ram = &low, .ram = &ram, .devices = &bus };
    bus.virtio[0].queues[0] = .{ .ready = 1, .num = 4, .desc_addr = base, .avail_addr = base + 0x100, .used_addr = base + 0x200 };
    const queue = bus.virtio[0].queues[0];
    try writeDesc(&mem, queue, 0, .{ .addr = base + 0x300, .len = 16, .flags = virtq.desc_f_next, .next = 1 });
    try writeDesc(&mem, queue, 1, .{ .addr = base + 0x320, .len = sector_size, .flags = virtq.desc_f_next, .next = 2 });
    try writeDesc(&mem, queue, 2, .{ .addr = base + 0x520, .len = 1, .flags = virtq.desc_f_write, .next = 0 });
    try mem.writeInt(u32, base + 0x300, virtio_blk_t_out);
    try mem.writeInt(u16, queue.avail_addr + 2, 1);
    bus.pushPendingNotify(.{ .virtio_index = 0, .queue_index = 0 });
    try runtime.drainNotifications(&mem);

    try std.testing.expectEqual(@as(u8, virtio_blk_s_ioerr), try mem.readInt(u8, base + 0x520, .read));
    try std.testing.expectEqual(@as(u16, 1), try mem.readInt(u16, queue.used_addr + 2, .read));
}

test "virtio runtime serves entropy" {
    const allocator = std.testing.allocator;
    const base = boot.ram_base_addr;
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = &.{},
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();
    var bus = try devices.DeviceBus.initVirt(allocator, std.testing.io, 1, &.{.{ .slot = 7, .kind = .rng }});
    defer bus.deinit(allocator);
    var low: [16]u8 = @splat(0);
    var ram: [4096]u8 = @splat(0);
    var mem = memory.MachineMemory{ .low_ram = &low, .ram = &ram, .devices = &bus };
    const dev = &bus.virtio[0];
    dev.queues[0] = .{ .ready = 1, .num = 4, .desc_addr = base, .avail_addr = base + 0x100, .used_addr = base + 0x200 };
    const queue = dev.queues[0];
    // One request over two buffers, with a byte after each.
    try writeDesc(&mem, queue, 0, .{ .addr = base + 0x300, .len = 48, .flags = virtq.desc_f_next | virtq.desc_f_write, .next = 1 });
    try writeDesc(&mem, queue, 1, .{ .addr = base + 0x400, .len = 32, .flags = virtq.desc_f_write, .next = 0 });
    try mem.writeInt(u16, queue.avail_addr + 2, 1);
    try mem.writeInt(u16, queue.avail_addr + 4, 0);
    bus.pushPendingNotify(.{ .virtio_index = 0, .queue_index = 0 });
    try runtime.drainNotifications(&mem);

    try std.testing.expectEqual(@as(u16, 1), try mem.readInt(u16, queue.used_addr + 2, .read));
    try std.testing.expectEqual(@as(u32, 80), try mem.readInt(u32, queue.used_addr + 8, .read));
    // 16 zero bytes in a row do not happen (2^-128).
    for ([_]u64{ 0x300, 0x310, 0x320, 0x400, 0x410 }) |offset| {
        try std.testing.expect(!std.mem.allEqual(u8, ram[offset..][0..16], 0));
    }
    try std.testing.expect(std.mem.allEqual(u8, ram[0x330..0x400], 0));
    try std.testing.expect(std.mem.allEqual(u8, ram[0x420..], 0));
    // Nothing of it stays behind in the host's buffer.
    try std.testing.expect(std.mem.allEqual(u8, runtime.tx_scratch.items, 0));
    try std.testing.expect(dev.int_status != 0);
}

test "UART output is passed on a line at a time" {
    const allocator = std.testing.allocator;
    const Sink = struct {
        var text: [64]u8 = undefined;
        var len: usize = 0;
        fn take(_: ?*anyopaque, channel: c_int, data: [*]const u8, count: usize) callconv(.c) void {
            text[len] = '0' + @as(u8, @intCast(channel));
            @memcpy(text[len + 1 ..][0..count], data[0..count]);
            len += count + 1;
        }
        fn seen() []const u8 {
            defer len = 0;
            return text[0..len];
        }
    };
    embed.setOutput(Sink.take, null);
    defer embed.setOutput(null, null);
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = &.{},
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();
    runtime.openConsoles();
    var bus = try devices.DeviceBus.initVirt(allocator, std.testing.io, 2, &.{});
    defer bus.deinit(allocator);
    var low: [16]u8 = @splat(0);
    var ram: [16]u8 = @splat(0);
    var mem = memory.MachineMemory{ .low_ram = &low, .ram = &ram, .devices = &bus };
    const Guest = struct {
        fn print(b: *devices.DeviceBus, uart: u64, bytes: []const u8) void {
            for (bytes) |byte| _ = b.write(uart, byte, .u32);
        }
    };

    Guest.print(&bus, virt.uart0_base, "hel");
    try runtime.serviceUartOutput(&mem, 1000);
    try std.testing.expectEqualStrings("", Sink.seen());
    try std.testing.expect(!bus.host_work.load(.seq_cst));
    Guest.print(&bus, virt.uart0_base, "lo\n");
    try runtime.serviceUartOutput(&mem, 1001);
    try std.testing.expectEqualStrings("0hello\n", Sink.seen());
    // A prompt has no line end: it is held for a moment only.
    Guest.print(&bus, virt.uart0_base, "$ ");
    try runtime.serviceUartOutput(&mem, 2000);
    try runtime.serviceUartOutput(&mem, 2000 + virt.uart_line_wait_ns - 1);
    try std.testing.expectEqualStrings("", Sink.seen());
    try runtime.serviceUartOutput(&mem, 2000 + virt.uart_line_wait_ns);
    try std.testing.expectEqualStrings("0$ ", Sink.seen());
    // The second UART carries signals: never held.
    Guest.print(&bus, virt.uart1_base, "!");
    try runtime.serviceUartOutput(&mem, 0);
    try std.testing.expectEqualStrings("1!", Sink.seen());
    // Nor is anything once the machine has stopped.
    Guest.print(&bus, virt.uart0_base, "bye");
    try runtime.serviceUartOutput(&mem, null);
    try std.testing.expectEqualStrings("0bye", Sink.seen());
    // Input goes to the UART of its channel.
    try std.testing.expectEqual(@as(usize, 2), try runtime.writeConsoleInput(&mem, &bus, 1, "ok"));
    try std.testing.expectEqual(@as(?u64, 'o'), bus.read(virt.uart1_base, .u32));

    // The transmit interrupt that a full UART withheld comes with the room.
    _ = bus.write(virt.uart0_base + 0x038, 1 << 5, .u32);
    for (0..virt.Pl011.output_full) |_| _ = bus.write(virt.uart0_base, '\n', .u32);
    const pending = &bus.gic.pending[1];
    const line = @as(u32, 1) << virt.uart_irqs[0];
    pending.* &= ~line;
    try std.testing.expectEqual(@as(?u64, 0), bus.read(virt.uart0_base + 0x040, .u32));
    Sink.len = 0;
    bus.uartOutputTaken(0);
    try std.testing.expect(pending.* & line != 0);
}

test "a busy core reads stdin once a millisecond, an idle one each time" {
    var runtime = Runtime{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .blocks = &.{},
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();
    var cpu = aarch64_cpu.Cpu.init(0, 0);
    defer cpu.deinit();
    cpu.timer_last_ns = 5;
    try std.testing.expect(runtime.stdinDue(&cpu));
    try std.testing.expect(!runtime.stdinDue(&cpu));
    cpu.wfi_wait = true;
    cpu.timer_last_ns += 10;
    try std.testing.expect(runtime.stdinDue(&cpu));
    cpu.wfi_wait = false;
    cpu.timer_last_ns += std.time.ns_per_ms - 1;
    try std.testing.expect(!runtime.stdinDue(&cpu));
    cpu.timer_last_ns += 1;
    try std.testing.expect(runtime.stdinDue(&cpu));
}

test "stdin waits while a UART has a backlog" {
    const allocator = std.testing.allocator;
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = &.{},
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();
    var bus = try devices.DeviceBus.initVirt(allocator, std.testing.io, 1, &.{});
    defer bus.deinit(allocator);
    var low: [16]u8 = @splat(0);
    var ram: [16]u8 = @splat(0);
    var mem = memory.MachineMemory{ .low_ram = &low, .ram = &ram, .devices = &bus };
    const bytes: [uart_input_backlog]u8 = @splat('x');
    // Channel 1 has no UART here: whatever it holds, stdin goes on.
    try runtime.enqueueConsoleInput(1, &bytes);
    try std.testing.expect(!runtime.uartBacklogged(&mem));
    try runtime.enqueueConsoleInput(0, &bytes);
    try std.testing.expect(runtime.uartBacklogged(&mem));
    try runtime.servicePendingConsoleInput(&mem, &bus, 0);
    try std.testing.expect(!runtime.uartBacklogged(&mem));
}

test "a flush syncs the file of a writable disk" {
    var bytes: [sector_size]u8 = @splat(0);
    var in_memory: BlockBackend = .{ .data = &bytes, .size = bytes.len, .writable = true };
    try std.testing.expect(!try in_memory.flush(std.testing.io));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(std.testing.io, "disk.bin", .{ .read = true });
    var on_disk: BlockBackend = .{ .file = file, .size = 0, .writable = true };
    defer on_disk.close(std.testing.io);
    const Host = struct {
        var syncs: u32 = 0;
        fn sync(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
            syncs += 1;
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.fileSync = Host.sync;
    const host: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    try std.testing.expect(try on_disk.flush(host));
    try std.testing.expectEqual(@as(u32, 1), Host.syncs);
    on_disk.writable = false;
    try std.testing.expect(!try on_disk.flush(host));
    try std.testing.expectEqual(@as(u32, 1), Host.syncs);
}

test "console init marker filter spans writes" {
    const allocator = std.testing.allocator;
    const blocks = try allocator.alloc(BlockBackend, 0);
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = blocks,
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();

    const first = "====";
    const first_payload = try runtime.filterInitMarker(first);
    defer if (first_payload.ptr != first.ptr) allocator.free(first_payload);
    try std.testing.expectEqualSlices(u8, "", first_payload);
    try std.testing.expect(!runtime.initHandshakeStarted());

    const second = "======hello";
    const second_payload = try runtime.filterInitMarker(second);
    defer if (second_payload.ptr != second.ptr) allocator.free(second_payload);
    try std.testing.expectEqualSlices(u8, "hello", second_payload);
    try std.testing.expect(runtime.initHandshakeStarted());
}

test "acceptance markers tolerate CRLF console output" {
    const allocator = std.testing.allocator;
    const blocks = try allocator.alloc(BlockBackend, 0);
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = blocks,
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();

    try runtime.appendGuestOutput("TINYARM_AARCH64_BOOT_OK\r\naarch64\r\n3.23.4\r\n");

    try std.testing.expect(runtime.acceptanceComplete());
}

test "acceptance markers split across console writes" {
    const allocator = std.testing.allocator;
    const blocks = try allocator.alloc(BlockBackend, 0);
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = blocks,
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();

    var noise: [4096]u8 = @splat('x');
    noise[noise.len - 1] = '\n';
    for (0..100) |_| try runtime.appendGuestOutput(&noise);
    for ([_][]const u8{ "boot: TINYARM_AARCH64_", "BOOT_OK\r\naarc", "h64\r\n3.2", "3.4\r\n" }) |piece| {
        try std.testing.expect(!runtime.acceptanceComplete());
        try runtime.appendGuestOutput(piece);
    }
    try std.testing.expect(runtime.acceptanceComplete());
}

test "stdin mux frames address two-digit console channels" {
    const allocator = std.testing.allocator;
    const blocks = try allocator.alloc(BlockBackend, 0);
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = blocks,
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();

    try std.testing.expectEqual(@as(usize, 16), max_console_channels);
    // "hi\n" on 12, "x" on 15 (split across reads), 16 is out of range,
    // and plain bytes go to the default input channel (0).
    try runtime.consumeHostStdinBytes("\x1eMTMUX1|I|12|68690a\n\x1eMTMUX1|I|1");
    try runtime.consumeHostStdinBytes("5|78\n\x1eMTMUX1|I|16|79\nplain");
    try runtime.consumeHostStdinBytes("\x1eMTMUX1|R|12|80|24\n");
    try std.testing.expectEqualStrings("hi\n", runtime.console_input_queues[12].items);
    try std.testing.expectEqualStrings("x", runtime.console_input_queues[15].items);
    try std.testing.expectEqualStrings("plain", runtime.console_input_queues[0].items);
    for (runtime.console_input_queues, 0..) |queue, channel| {
        if (channel == 0 or channel == 12 or channel == 15) continue;
        try std.testing.expectEqual(@as(usize, 0), queue.items.len);
    }
}

fn discardSegment(sector: u64, num_sectors: u32, flags: u32) [discard_segment_size]u8 {
    var segment: [discard_segment_size]u8 = undefined;
    std.mem.writeInt(u64, segment[0..8], sector, .little);
    std.mem.writeInt(u32, segment[8..12], num_sectors, .little);
    std.mem.writeInt(u32, segment[12..16], flags, .little);
    return segment;
}

test "virtio block discard segments decode and validate" {
    const disk = 1 << 20;
    const ok = try parseDiscardSegment(&discardSegment(8, 16, 0), .discard, disk);
    try std.testing.expectEqual(@as(u64, 4096), ok.offset);
    try std.testing.expectEqual(@as(u64, 8192), ok.len);
    try std.testing.expect(!ok.unmap);
    const wz = try parseDiscardSegment(&discardSegment(0, 2048, virtio_blk_wz_flag_unmap), .write_zeroes, disk);
    try std.testing.expectEqual(@as(u64, disk), wz.len);
    try std.testing.expect(wz.unmap);
    // Discard must not carry unmap; neither may carry reserved flags.
    try std.testing.expectError(error.Unsupported, parseDiscardSegment(&discardSegment(0, 1, virtio_blk_wz_flag_unmap), .discard, disk));
    try std.testing.expectError(error.Unsupported, parseDiscardSegment(&discardSegment(0, 1, 2), .write_zeroes, disk));
    try std.testing.expectError(error.BadRange, parseDiscardSegment(&discardSegment(0, 0, 0), .discard, disk));
    try std.testing.expectError(error.BadRange, parseDiscardSegment(&discardSegment(2047, 2, 0), .discard, disk));
    try std.testing.expectError(error.BadRange, parseDiscardSegment(&discardSegment(std.math.maxInt(u64) / 256, 1, 0), .discard, disk));
    try std.testing.expectError(error.BadRange, parseDiscardSegment(&discardSegment(0, devices.VirtioDevice.blk_max_discard_sectors + 1, 0), .discard, 1 << 40));
}

test "virtio block discard aligns ranges inward to host blocks" {
    try std.testing.expectEqual(AlignedRange{ .offset = 4096, .len = 8192 }, alignInward(512, 4096 * 3).?);
    try std.testing.expectEqual(AlignedRange{ .offset = 0, .len = 4096 }, alignInward(0, 4096).?);
    try std.testing.expectEqual(@as(?AlignedRange, null), alignInward(512, 4096));
    try std.testing.expectEqual(@as(?AlignedRange, null), alignInward(4096, 512));
}

/// Bytes the host file system has allocated for the file (st_blocks * 512).
fn allocatedBytes(file: std.Io.File) !u64 {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx: linux.Statx = undefined;
        const rc = linux.statx(file.handle, "", 0x1000, .{ .BLOCKS = true }, &stx); // AT_EMPTY_PATH
        if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
        return stx.blocks * 512;
    } else if (comptime builtin.os.tag.isDarwin()) {
        var st: std.c.Stat = undefined;
        if (std.c.fstat(file.handle, &st) != 0) return error.Unexpected;
        return @intCast(st.blocks * 512);
    } else {
        return error.SkipZigTest;
    }
}

/// A runtime with one block device backed by `file` and a 4-entry queue in
/// guest RAM: header at 0x300, segments from 0x320, status at 0x700.
const DiscardHarness = struct {
    const base = boot.ram_base_addr;

    runtime: Runtime,
    bus: devices.DeviceBus,
    low: [16]u8 = @splat(0),
    ram: [4096]u8 = @splat(0),
    requests: u16 = 0,

    fn init(self: *DiscardHarness, file: std.Io.File, size: u64, writable: bool) !void {
        const allocator = std.testing.allocator;
        const block_storage = try allocator.alloc(BlockBackend, 1);
        block_storage[0] = .{ .file = file, .size = size, .writable = writable };
        self.* = .{
            .runtime = .{
                .allocator = allocator,
                .io = std.testing.io,
                .blocks = block_storage,
                .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
            },
            .bus = try devices.DeviceBus.init(allocator, &.{size}, &.{}),
        };
        self.bus.virtio[config.default_console_devices].queues[0] = .{
            .ready = 1,
            .num = 4,
            .desc_addr = base,
            .avail_addr = base + 0x100,
            .used_addr = base + 0x200,
        };
    }

    fn deinit(self: *DiscardHarness) void {
        self.bus.deinit(std.testing.allocator);
        // The test owns the file.
        self.runtime.blocks[0].file = null;
        self.runtime.deinit();
    }

    fn submit(self: *DiscardHarness, req_type: u32, segments: []const [discard_segment_size]u8) !u8 {
        var mem = memory.MachineMemory{ .low_ram = &self.low, .ram = &self.ram, .devices = &self.bus };
        const queue = self.bus.virtio[config.default_console_devices].queues[0];
        const data_len: u32 = @intCast(segments.len * discard_segment_size);
        try writeDesc(&mem, queue, 0, .{ .addr = base + 0x300, .len = 16, .flags = virtq.desc_f_next, .next = 1 });
        try writeDesc(&mem, queue, 1, .{ .addr = base + 0x320, .len = data_len, .flags = virtq.desc_f_next, .next = 2 });
        try writeDesc(&mem, queue, 2, .{ .addr = base + 0x700, .len = 1, .flags = virtq.desc_f_write, .next = 0 });
        try mem.writeInt(u32, base + 0x300, req_type);
        try mem.writeInt(u64, base + 0x308, 0);
        for (segments, 0..) |segment, index| {
            @memcpy(try mem.slice(base + 0x320 + index * discard_segment_size, discard_segment_size, .write), &segment);
        }
        try mem.writeInt(u8, base + 0x700, 0xff);
        try mem.writeInt(u16, queue.avail_addr + 4 + 2 * @as(u64, self.requests % 4), 0);
        self.requests += 1;
        try mem.writeInt(u16, queue.avail_addr + 2, self.requests);
        self.bus.pushPendingNotify(.{ .virtio_index = config.default_console_devices, .queue_index = 0 });
        try self.runtime.drainNotifications(&mem);
        try std.testing.expectEqual(self.requests, self.bus.virtio[config.default_console_devices].queues[0].last_avail_idx);
        return mem.readInt(u8, base + 0x700, .read);
    }
};

const discard_test_disk = 1 << 20;

/// A 1 MiB disk file full of 0xa5, flushed so its blocks are allocated.
fn createFilledDisk(dir: std.Io.Dir) !std.Io.File {
    var file = try dir.createFile(std.testing.io, "disk.bin", .{ .read = true });
    errdefer file.close(std.testing.io);
    var chunk: [64 * 1024]u8 = @splat(0xa5);
    var offset: u64 = 0;
    while (offset < discard_test_disk) : (offset += chunk.len) {
        try file.writePositionalAll(std.testing.io, &chunk, offset);
    }
    try file.sync(std.testing.io);
    return file;
}

fn expectBytes(file: std.Io.File, offset: u64, len: usize, value: u8) !void {
    const buf = try std.testing.allocator.alloc(u8, len);
    defer std.testing.allocator.free(buf);
    try std.testing.expectEqual(len, try file.readPositionalAll(std.testing.io, buf, offset));
    for (buf) |byte| try std.testing.expectEqual(value, byte);
}

test "virtio block discard punches holes in the disk file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try createFilledDisk(tmp.dir);
    defer file.close(std.testing.io);
    const before = try allocatedBytes(file);
    try std.testing.expect(before >= discard_test_disk);

    var harness: DiscardHarness = undefined;
    try harness.init(file, discard_test_disk, true);
    defer harness.deinit();
    // Two segments: 256 KiB at 64 KiB, and 128 KiB + 1 sector at 512 KiB - 1
    // sector (its unaligned edges stay allocated).
    const status = try harness.submit(virtio_blk_t_discard, &.{
        discardSegment(128, 512, 0),
        discardSegment(1023, 257, 0),
    });
    try std.testing.expectEqual(@as(u8, virtio_blk_s_ok), status);
    try file.sync(std.testing.io);

    // 380 KiB of whole blocks were discarded; allow file system slack.
    const after = try allocatedBytes(file);
    try std.testing.expect(after + 256 * 1024 <= before);
    try expectBytes(file, 64 * 1024 - 512, 512, 0xa5);
    try expectBytes(file, 64 * 1024, 256 * 1024, 0);
    try expectBytes(file, 320 * 1024, 512, 0xa5);
    // 512 KiB - 512: the leading unaligned sector keeps its data.
    try expectBytes(file, 512 * 1024 - 512, 512, 0xa5);
    try expectBytes(file, 512 * 1024, 128 * 1024, 0);
    try expectBytes(file, 640 * 1024, 4096, 0xa5);
}

test "virtio block write-zeroes zeroes unaligned edges and unmaps the rest" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try createFilledDisk(tmp.dir);
    defer file.close(std.testing.io);
    const before = try allocatedBytes(file);

    var harness: DiscardHarness = undefined;
    try harness.init(file, discard_test_disk, true);
    defer harness.deinit();
    // 512 B .. 512 KiB + 1 KiB, may unmap.
    try std.testing.expectEqual(@as(u8, virtio_blk_s_ok), try harness.submit(virtio_blk_t_write_zeroes, &.{
        discardSegment(1, 1024 + 1, virtio_blk_wz_flag_unmap),
    }));
    // A range that must stay allocated is written as zeros.
    try std.testing.expectEqual(@as(u8, virtio_blk_s_ok), try harness.submit(virtio_blk_t_write_zeroes, &.{
        discardSegment(1536, 8, 0),
    }));
    try file.sync(std.testing.io);

    try expectBytes(file, 0, 512, 0xa5);
    try expectBytes(file, 512, 512 * 1024 + 512, 0);
    try expectBytes(file, 512 * 1024 + 1024, 512, 0xa5);
    try expectBytes(file, 768 * 1024 - 512, 512, 0xa5);
    try expectBytes(file, 768 * 1024, 4096, 0);
    try expectBytes(file, 768 * 1024 + 4096, 512, 0xa5);
    // 508 KiB were unmapped. Copy-on-write file systems (APFS) may allocate
    // a little for the rewritten edge blocks; half is a safe floor.
    const after = try allocatedBytes(file);
    try std.testing.expect(after + 256 * 1024 <= before);
}

test "virtio block discard rejects bad requests without changing the disk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try createFilledDisk(tmp.dir);
    defer file.close(std.testing.io);

    var harness: DiscardHarness = undefined;
    try harness.init(file, discard_test_disk, true);
    defer harness.deinit();
    // The second segment runs past the end: nothing is discarded.
    try std.testing.expectEqual(@as(u8, virtio_blk_s_ioerr), try harness.submit(virtio_blk_t_discard, &.{
        discardSegment(0, 64, 0),
        discardSegment(2040, 16, 0),
    }));
    try std.testing.expectEqual(@as(u8, virtio_blk_s_unsupp), try harness.submit(virtio_blk_t_discard, &.{
        discardSegment(0, 64, virtio_blk_wz_flag_unmap),
    }));
    try std.testing.expectEqual(@as(u8, virtio_blk_s_unsupp), try harness.submit(virtio_blk_t_write_zeroes, &.{
        discardSegment(0, 64, 4),
    }));
    var too_many: [devices.VirtioDevice.blk_max_discard_seg + 1][discard_segment_size]u8 = undefined;
    for (&too_many, 0..) |*segment, index| segment.* = discardSegment(index * 8, 8, 0);
    try std.testing.expectEqual(@as(u8, virtio_blk_s_ioerr), try harness.submit(virtio_blk_t_discard, &too_many));
    try expectBytes(file, 0, discard_test_disk, 0xa5);

    // A read-only drive takes neither request.
    var ro: DiscardHarness = undefined;
    try ro.init(file, discard_test_disk, false);
    defer ro.deinit();
    try std.testing.expectEqual(@as(u8, virtio_blk_s_unsupp), try ro.submit(virtio_blk_t_discard, &.{discardSegment(0, 64, 0)}));
    try std.testing.expectEqual(@as(u8, virtio_blk_s_unsupp), try ro.submit(virtio_blk_t_write_zeroes, &.{discardSegment(0, 64, 1)}));
    try expectBytes(file, 0, discard_test_disk, 0xa5);
}

test "multiport console: a port is added, named, opened, carries bytes both ways and is removed" {
    const allocator = std.testing.allocator;
    const base = boot.ram_base_addr;
    var runtime = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = &.{},
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer runtime.deinit();
    defer embed.endRun();

    var bus = try devices.DeviceBus.initWithConsoles(allocator, .{ .count = 1, .ports = 4 }, &.{}, &.{});
    defer bus.deinit(allocator);
    var low: [16]u8 = @splat(0);
    const ram = try allocator.alloc(u8, 64 * 1024);
    defer allocator.free(ram);
    @memset(ram, 0);
    var mem = memory.MachineMemory{ .low_ram = &low, .ram = ram, .devices = &bus };
    const dev = &bus.virtio[1];
    try std.testing.expectEqual(devices.VirtioKind.ports, dev.kind);

    // The driver's rings: queues 2 and 3 (control), 4 and 5 (port 1).
    const Guest = struct {
        mem: *memory.MachineMemory,
        dev: *devices.VirtioDevice,
        posted: [10]u16 = @splat(0),

        fn ring(index: u32) u64 {
            return base + index * 0x800;
        }
        fn buffer(index: u32, slot: u16) u64 {
            return base + 0x8000 + index * 0x800 + @as(u64, slot) * 0x80;
        }
        fn setUp(self: *@This(), index: u32) void {
            self.dev.queues[index] = .{
                .ready = 1,
                .num = 4,
                .desc_addr = ring(index),
                .avail_addr = ring(index) + 0x100,
                .used_addr = ring(index) + 0x200,
                .manual_recv = index % 2 == 0,
            };
        }
        /// Posts buffer `slot` (0x80 bytes): device-writable for receive
        /// queues, holding `data` for transmit queues.
        fn post(self: *@This(), index: u32, data: []const u8) !void {
            const queue = self.dev.queues[index];
            const slot = self.posted[index];
            const addr = buffer(index, slot);
            const receive = index % 2 == 0;
            if (!receive) @memcpy(try self.mem.slice(addr, data.len, .write), data);
            try writeDesc(self.mem, queue, slot % 4, .{
                .addr = addr,
                .len = if (receive) 0x80 else @intCast(data.len),
                .flags = if (receive) virtq.desc_f_write else 0,
                .next = 0,
            });
            try self.mem.writeInt(u16, queue.avail_addr + 4 + 2 * @as(u64, slot % 4), slot % 4);
            self.posted[index] = slot + 1;
            try self.mem.writeInt(u16, queue.avail_addr + 2, slot + 1);
        }
        fn control(self: *@This(), id: u32, event: u16, value: u16) !void {
            var msg: [8]u8 = undefined;
            std.mem.writeInt(u32, msg[0..4], id, .little);
            std.mem.writeInt(u16, msg[4..6], event, .little);
            std.mem.writeInt(u16, msg[6..8], value, .little);
            try self.post(3, &msg);
        }
        fn used(self: *@This(), index: u32) !u16 {
            return self.mem.readInt(u16, self.dev.queues[index].used_addr + 2, .read);
        }
        /// What the device wrote into receive buffer `slot`.
        fn received(self: *@This(), index: u32, slot: u16) ![]const u8 {
            const elem = self.dev.queues[index].used_addr + 4 + @as(u64, slot % 4) * 8;
            const len = try self.mem.readInt(u32, elem + 4, .read);
            return self.mem.slice(buffer(index, slot), len, .read);
        }
    };
    var guest: Guest = .{ .mem = &mem, .dev = dev };
    for ([_]u32{ 2, 3, 4, 5 }) |index| guest.setUp(index);

    const Output = struct {
        var channel: c_int = -1;
        var data: [64]u8 = undefined;
        var len: usize = 0;
        fn sink(_: ?*anyopaque, ch: c_int, bytes: [*]const u8, n: usize) callconv(.c) void {
            channel = ch;
            @memcpy(data[0..n], bytes[0..n]);
            len = n;
        }
    };
    embed.setOutput(Output.sink, null);

    // The host opens port 1 before the driver is ready: nothing is sent yet.
    try embed.openPort(1, "term-1");
    try runtime.servicePorts(&mem);
    try std.testing.expect(runtime.ports.ports[1].open and !runtime.ports.ports[1].added);
    for (0..4) |_| try guest.post(2, "");

    // DEVICE_READY: the port is added.
    try guest.control(0xffff_ffff, console_device_ready, 1);
    try runtime.servicePorts(&mem);
    try std.testing.expectEqual(@as(u16, 1), try guest.used(2));
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, console_port_add, 0, 1, 0 }, try guest.received(2, 0));

    // PORT_READY: its name, and the host side open.
    try guest.control(1, console_port_ready, 1);
    try runtime.servicePorts(&mem);
    try std.testing.expectEqual(@as(u16, 3), try guest.used(2));
    try std.testing.expectEqualSlices(u8, "\x01\x00\x00\x00\x07\x00\x00\x00term-1", try guest.received(2, 1));
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, console_port_open, 0, 1, 0 }, try guest.received(2, 2));

    // Input waits until a guest program opens the port.
    for (0..2) |_| try guest.post(4, "");
    try std.testing.expectEqual(@as(usize, 3), embed.queueInput(config.port_channel_base + 1, "ls\n"));
    try runtime.servicePorts(&mem);
    try std.testing.expectEqual(@as(u16, 0), try guest.used(4));
    try guest.control(1, console_port_open, 1);
    try runtime.servicePorts(&mem);
    try std.testing.expectEqual(@as(u16, 1), try guest.used(4));
    try std.testing.expectEqualStrings("ls\n", try guest.received(4, 0));

    // Output reaches the host on the port's channel.
    try guest.post(5, "hi");
    try runtime.servicePorts(&mem);
    try std.testing.expectEqual(@as(c_int, config.port_channel_base + 1), Output.channel);
    try std.testing.expectEqualStrings("hi", Output.data[0..Output.len]);
    try std.testing.expectEqual(@as(u16, 1), try guest.used(5));

    // The snapshot carries the port state.
    var saved: std.Io.Writer.Allocating = .init(allocator);
    defer saved.deinit();
    try runtime.writeSnapshot(&saved.writer);
    var restored = Runtime{
        .allocator = allocator,
        .io = std.testing.io,
        .blocks = &.{},
        .ninep_backends = defaultNinePBackends(std.testing.io, &.{}),
    };
    defer restored.deinit();
    var reader: std.Io.Reader = .fixed(saved.written());
    try restored.readSnapshot(&reader, true);
    try std.testing.expect(restored.ports.driver_ready);
    try std.testing.expect(restored.ports.ports[1].guest_open);
    try std.testing.expectEqualStrings("term-1", restored.ports.ports[1].name[0..restored.ports.ports[1].name_len]);

    // Closing on the host removes it from the guest.
    try embed.closePort(1);
    try runtime.servicePorts(&mem);
    try std.testing.expectEqual(@as(u16, 4), try guest.used(2));
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, console_port_remove, 0, 0, 0 }, try guest.received(2, 3));
    try std.testing.expect(!runtime.ports.ports[1].open);
}
