const std = @import("std");
const builtin = @import("builtin");
const boot = @import("boot.zig");
const cfgmod = @import("config.zig");
const embed = @import("embed.zig");
const embedded_pack = @import("embedded_pack");
const cpu_profile_options = @import("cpu_profile_options");
const devmod = @import("devices.zig");
const memory = @import("memory.zig");
const netmod = @import("network.zig");
const profile = @import("profile.zig");
const aarch64_cpu = @import("aarch64_cpu.zig");
const runtime_info = @import("info.zig");
const snapshot = @import("snapshot.zig");
const virtio_runtime = @import("virtio_runtime.zig");
const smp = @import("smp.zig");
const hostwake = @import("hostwake.zig");
const machine_info = @import("machine_info.zig");
const virt = @import("virt.zig");
const wasm_allocator = @import("wasm_allocator.zig");

const default_config_path = "/pack/config";

var wasi_cwd_fd: std.Io.Dir.Handle = 3;

pub fn std_options_cwd() std.Io.Dir {
    if (builtin.target.os.tag == .wasi) return .{ .handle = wasi_cwd_fd };
    return .{ .handle = std.posix.AT.FDCWD };
}

const CliOptions = struct {
    config_path: []const u8 = default_config_path,
    inspect: bool = false,
    no_stdin: bool = false,
    console_input: []const u8 = &.{},
    console_channel: usize = 0,
    entrypoint: ?[]const u8 = null,
    net: ?[]const u8 = null,
    mac: ?[]const u8 = null,
    external_bundle: ?[]const u8 = null,
    mounts: []const []const u8 = &.{},
    command_args: []const []const u8 = &.{},
    /// Boot to init's console handshake, save the machine here and exit.
    snapshot_save: ?[]const u8 = null,
    /// Resume the machine saved here instead of booting.
    snapshot: ?[]const u8 = null,
    /// With snapshot_save: a shell command init runs before the save.
    snapshot_warmup: ?[]const u8 = null,
    /// Run the command without a container runtime (see info.zig).
    direct: bool = false,
    /// Cores of the emulated chip, one host thread each (see smp.zig).
    smp: u32 = 1,
    /// -smp was given (a resumed snapshot must then have that many cores).
    smp_given: bool = false,
    /// Scheduling class of the host threads that run the cores.
    host_qos: smp.HostQos = .default,
    /// Enable JIT compilation (default true when compiled with JIT support).
    jit: bool = true,
    /// `virt` machine: keep guest RAM in this file (created, or emptied), mapped
    /// shared, so other processes can read the guest's framebuffer and exchange
    /// data with it while it runs, as with QEMU's memory-backend-file.
    ram_file: ?[]const u8 = null,
};

const DriveRuntime = struct {
    path: []const u8,
    size: u64,
    writable: bool,

    fn deinit(self: DriveRuntime, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

var snapshot_state: ?*SnapshotState = null;
var snapshot_threaded: std.Io.Threaded = undefined;

const SnapshotState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loaded: LoadedVm,
    runtime_devices: boot.RuntimeDevices,
    boot_cmdline: []const u8,
    image: boot.LoadedImage,
    drive_sizes: []u64,
    block_specs: []virtio_runtime.BlockSpec,
    net_device_specs: []devmod.NetDeviceSpec,
    device_bus: devmod.DeviceBus,
    runtime: virtio_runtime.Runtime,
    mem: memory.MachineMemory,
    cpu: aarch64_cpu.Cpu,
    info_text: []const u8,
    bios_start_counter: u64,

    fn create(allocator: std.mem.Allocator, io: std.Io) !*SnapshotState {
        const state = try allocator.create(SnapshotState);
        errdefer allocator.destroy(state);
        state.* = undefined;
        state.allocator = allocator;
        state.io = io;
        state.info_text = &.{};

        state.loaded = try loadVm(allocator, io, default_config_path, true);
        if (state.loaded.machine != .aarch64) return error.SnapshotMachineUnsupported;

        const network_config = try netmod.buildRuntimeConfig(allocator, state.loaded.config.eths, null, null);
        defer network_config.deinit(allocator);

        state.runtime_devices = state.loaded.devices;
        state.runtime_devices.eth_count = @intCast(network_config.devices.len);

        state.boot_cmdline = try state.loaded.config.getBootCmdline(allocator);
        state.image = try boot.loadRawImages(
            allocator,
            state.loaded.config.ram_size,
            state.loaded.config.bios.data orelse &.{},
            state.loaded.config.kernel.data orelse &.{},
            state.loaded.config.initrd.data orelse &.{},
            state.boot_cmdline,
            state.runtime_devices,
        );

        state.drive_sizes = try allocator.alloc(u64, state.loaded.drives.len);
        for (state.loaded.drives, 0..) |drive, index| state.drive_sizes[index] = drive.size;

        state.block_specs = try allocator.alloc(virtio_runtime.BlockSpec, state.loaded.drives.len);
        for (state.loaded.drives, 0..) |drive, index| {
            state.block_specs[index] = .{
                .path = drive.path,
                .size = drive.size,
                .writable = drive.writable,
            };
        }

        state.net_device_specs = try allocator.alloc(devmod.NetDeviceSpec, network_config.devices.len);
        for (network_config.devices, 0..) |network_device, index| {
            state.net_device_specs[index] = .{ .mac = network_device.mac };
        }

        state.device_bus = try devmod.DeviceBus.initWithConsoles(allocator, consolesOf(state.runtime_devices), state.drive_sizes, state.net_device_specs);
        for (state.loaded.drives, 0..) |drive, index| {
            if (drive.writable) state.device_bus.enableBlockDiscard(index);
        }
        state.info_text = try runtime_info.buildInfo(allocator, .{
            .timestamp = 0,
        });
        state.runtime = try virtio_runtime.Runtime.init(allocator, io, state.block_specs, null, state.info_text, .{
            .host_stdin = false,
        });
        state.mem = .{
            .low_ram = state.image.low_ram,
            .ram = state.image.ram,
            .devices = &state.device_bus,
        };
        state.cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, state.image.layout.kernel_addr, state.image.layout.fdt_addr);
        state.cpu.updateTimer(io);
        state.bios_start_counter = state.cpu.insn_counter;
        return state;
    }

    fn preboot(self: *SnapshotState) !void {
        const result = self.cpu.runForWithHooks(&self.mem, std.math.maxInt(u64), .{
            .context = &self.runtime,
            .after_step = virtio_runtime.Runtime.prebootStepHook,
            .interval = runtime_hook_interval,
            .idle_wait = runtime_idle_wait,
        });
        if (!self.runtime.initHandshakeStarted()) {
            if (result) |_| return error.WizerPrebootHandshakeNotReached else |err| return err;
        }
        self.cpu.power_down = false;
    }

    fn resumeFromSnapshot(self: *SnapshotState, init: std.process.Init) !void {
        const io = init.io;
        const allocator = init.gpa;
        const args = try init.minimal.args.toSlice(init.arena.allocator());

        const options = parseArgs(allocator, args) catch |err| {
            if (err == error.HelpRequested) {
                try usage(io, .stdout);
                return;
            }
            try usage(io, .stderr);
            return err;
        };
        defer allocator.free(options.command_args);
        defer allocator.free(options.mounts);

        if (!std.mem.eql(u8, options.config_path, default_config_path)) return error.SnapshotConfigPathUnsupported;
        if (options.net != null or options.mac != null) return error.SnapshotNetworkUnsupported;

        const info_text = try runtime_info.buildInfo(allocator, .{
            .entrypoint = options.entrypoint,
            .args = options.command_args,
            .mounts = options.mounts,
            .external_bundle = options.external_bundle,
            .timestamp = std.Io.Timestamp.now(io, .real).toSeconds(),
        });
        defer allocator.free(info_text);

        if (options.inspect) {
            try printInspection(self.allocator, io, self.loaded, self.runtime_devices, options, info_text);
            return;
        }

        self.io = io;
        self.runtime.setIo(io);
        self.runtime.setInfoText(info_text);
        self.runtime.configureWorkspace(try workspaceOptionsFromEnv(init));
        if (options.mounts.len > 0) self.runtime.shareHostRoot();
        self.runtime.configureShares(self.loaded.config.shares);
        self.runtime.configureConsole(.{
            .console_input = options.console_input,
            .host_stdin = !options.no_stdin,
            .console_channel = options.console_channel,
        });
        self.cpu.updateTimer(io);

        const max_steps = try optionalEnvU64(init, "TINYARM_MAX_STEPS") orelse std.math.maxInt(u64);
        const result = self.cpu.runForWithHooks(&self.mem, max_steps, .{
            .context = &self.runtime,
            .after_step = virtio_runtime.Runtime.stepHook,
            .interval = runtime_hook_interval,
            .idle_wait = runtime_idle_wait,
        });
        if (self.runtime.acceptanceComplete() or self.cpu.power_down or self.device_bus.htif.power_down) return;
        if (result) |_| return error.VmStoppedBeforePowerDown else |err| return err;
    }
};

const runtime_hook_interval = 10_000;
/// Idle cores wait for host input instead of polling (hostwake.zig); WASI
/// keeps the timed poll.
const runtime_idle_wait: ?*const fn (*anyopaque, *aarch64_cpu.Cpu, *memory.MachineMemory, u64) void =
    if (hostwake.supported) virtio_runtime.Runtime.idleWait else null;

fn mainDefault(init: std.process.Init) !u8 {
    embed.beginRun();
    defer embed.endRun();
    if (snapshot_state) |state| {
        try state.resumeFromSnapshot(init);
        return 0;
    }
    return run(init);
}

fn mainWasm(minimal: std.process.Init.Minimal) !u8 {
    embed.beginRun();
    defer embed.endRun();
    const gpa = wasm_allocator.allocator;
    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();

    var threaded: std.Io.Threaded = .init(gpa, .{
        .argv0 = .init(minimal.args),
        .environ = minimal.environ,
    });
    defer threaded.deinit();

    var environ_map = try minimal.environ.createMap(gpa);
    defer environ_map.deinit();

    const preopens = try std.process.Preopens.init(arena_allocator.allocator());

    const init: std.process.Init = .{
        .minimal = minimal,
        .arena = &arena_allocator,
        .gpa = gpa,
        .io = threaded.io(),
        .environ_map = &environ_map,
        .preopens = preopens,
    };
    if (snapshot_state) |state| {
        try state.resumeFromSnapshot(init);
        return 0;
    }
    return run(init);
}

pub const debug = if (builtin.target.cpu.arch.isWasm()) struct {
    pub fn getDebugInfoAllocator() std.mem.Allocator {
        return wasm_allocator.allocator;
    }
} else struct {};

pub const main = if (builtin.target.cpu.arch.isWasm()) mainWasm else mainDefault;

fn wizerInitialize() callconv(.c) void {
    snapshotInitialize() catch |err| std.debug.panic("wizer.initialize failed: {t}", .{err});
}

comptime {
    if (builtin.target.os.tag == .wasi and !smp.is_wasm_smp) {
        @export(&wizerInitialize, .{ .name = "wizer.initialize" });
    }
    if (builtin.target.cpu.arch.isWasm()) {
        @export(&machine_info.get, .{ .name = "tinyarm_machine_info" });
    }
}

fn snapshotInitialize() !void {
    if (snapshot_state != null) return;
    const allocator = if (comptime builtin.target.cpu.arch.isWasm()) wasm_allocator.allocator else std.heap.page_allocator;
    snapshot_threaded = std.Io.Threaded.init(allocator, .{});
    const io = snapshot_threaded.io();
    const state = try SnapshotState.create(allocator, io);
    try state.preboot();
    snapshot_state = state;
}

/// Exit status when the VM stops before the guest powers down.
pub const exit_vm_stopped: u8 = 78;

/// Runs one VM to completion with CLI semantics and returns the process exit
/// status. Embedders (see lib.zig) call this instead of `main`.
pub fn run(init: std.process.Init) !u8 {
    const io = init.io;
    hostwake.open();
    const profile_enabled = cpu_profile_options.runtime_profile_enabled and try containsUnemptyEnv(init, "TINYARM_PROFILE");
    const insn_profile_enabled = cpu_profile_options.enabled and try containsUnemptyEnv(init, "TINYARM_INSN_PROFILE");
    const trace_execve_enabled = cpu_profile_options.runtime_debug_trace_enabled and try containsUnemptyEnv(init, "TINYARM_TRACE_EXECVE");
    const trace_syscalls_enabled = cpu_profile_options.runtime_debug_trace_enabled and try containsUnemptyEnv(init, "TINYARM_TRACE_SYSCALLS");
    const trace_user_enabled = cpu_profile_options.runtime_debug_trace_enabled and try containsUnemptyEnv(init, "TINYARM_TRACE_USER");
    const dump_exit_enabled = try containsUnemptyEnv(init, "TINYARM_DUMP_EXIT");
    var profile_counters: profile.Counters = .{};
    var insn_profile: profile.InsnProfile = .{};
    var counting_allocator = profile.CountingAllocator.init(init.gpa, &profile_counters);
    const allocator = if (profile_enabled) counting_allocator.allocator() else init.gpa;
    if (profile_enabled) profile_counters.start(io);
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    const options = parseArgs(allocator, args) catch |err| {
        if (err == error.HelpRequested) {
            try usage(io, .stdout);
            return 0;
        }
        try usage(io, .stderr);
        return err;
    };
    defer allocator.free(options.command_args);
    defer allocator.free(options.mounts);

    configureWasiCwd(options.net);

    // A snapshot already holds the kernel and initrd in guest RAM.
    var loaded = try loadVm(allocator, io, options.config_path, options.snapshot == null);
    defer loaded.deinit(allocator);
    const is_virt = loaded.machine == .virt;
    if (is_virt) {
        // It stops at the handshake with init of the other machine's Linux guest. This
        // one is saved while it runs (tinyarm_snapshot_request).
        if (options.snapshot_save != null) return error.SnapshotMachineUnsupported;
        if (!smp.enabled) return error.VirtMachineNeedsThreads; // its GICv3 is smp.zig's
    } else if (options.ram_file != null) return error.RamFileNeedsVirtMachine;

    const network_config = try netmod.buildRuntimeConfig(allocator, loaded.config.eths, options.net, options.mac);
    defer network_config.deinit(allocator);

    var runtime_devices = loaded.devices;
    runtime_devices.eth_count = @intCast(network_config.devices.len);
    const configured_cores = if (options.smp_given) options.smp else loaded.config.cpus;
    if (configured_cores > smp.max_cpus) return error.InvalidCoreCount;
    runtime_devices.cpu_count = @intCast(configured_cores);
    smp.applyHostQos(options.host_qos);

    var effective_mac_buf: [17]u8 = undefined;
    const effective_network_enabled = network_config.devices.len > 0;
    const effective_mac = if (effective_network_enabled)
        try netmod.formatMac(&effective_mac_buf, network_config.devices[0].mac)
    else
        null;

    const info_text = try runtime_info.buildInfo(allocator, .{
        .entrypoint = options.entrypoint,
        .args = options.command_args,
        .mounts = options.mounts,
        .net = if (effective_network_enabled) options.net orelse "config" else null,
        .mac = effective_mac,
        .external_bundle = options.external_bundle,
        .timestamp = std.Io.Timestamp.now(io, .real).toSeconds(),
        .direct = options.direct,
    });
    defer allocator.free(info_text);

    if (options.inspect) {
        try printInspection(allocator, io, loaded, runtime_devices, options, info_text);
        return 0;
    }

    var snapshot_file: ?snapshot.Snapshot = if (options.snapshot) |path|
        try snapshot.Snapshot.openKind(allocator, io, path, if (is_virt) .virt else .linux, loaded.identity)
    else
        null;
    defer if (snapshot_file) |*file| file.close(allocator, io);
    // A snapshot has the cores it was taken with. The `virt` machine's may have others:
    // Snapshot.restore looks whether its guest can do with them.
    const cores: u32 = if (snapshot_file) |*file| (if (is_virt) configured_cores else file.cores()) else configured_cores;
    if (options.smp_given and cores != options.smp) return error.SnapshotCoreCountMismatch;
    if (cores > 1 and !smp.enabled) return error.MultiCoreUnsupported;

    const boot_cmdline = try loaded.config.getBootCmdline(allocator);
    defer allocator.free(boot_cmdline);

    boot.releaseRetiredRam();
    const image = if (is_virt) try loadVirtMachine(allocator, io, &loaded, options.ram_file, if (snapshot_file) |*file| file else null) else if (snapshot_file) |*file| try file.loadImage(allocator, io) else try boot.loadRawImages(
        allocator,
        loaded.config.ram_size,
        loaded.config.bios.data orelse &.{},
        loaded.config.kernel.data orelse &.{},
        loaded.config.initrd.data orelse &.{},
        boot_cmdline,
        runtime_devices,
    );
    defer image.deinit(allocator);
    loaded.config.bios.releaseData(allocator);
    loaded.config.kernel.releaseData(allocator);
    loaded.config.initrd.releaseData(allocator);
    try virt.checkDisplays(image.ram.len, loaded.config.displays);

    const drive_sizes = try allocator.alloc(u64, loaded.drives.len);
    defer allocator.free(drive_sizes);
    for (loaded.drives, 0..) |drive, index| drive_sizes[index] = drive.size;

    const block_specs = try allocator.alloc(virtio_runtime.BlockSpec, loaded.drives.len);
    defer allocator.free(block_specs);
    for (loaded.drives, 0..) |drive, index| {
        block_specs[index] = .{
            .path = drive.path,
            .size = drive.size,
            .writable = drive.writable,
        };
    }

    const net_device_specs = try allocator.alloc(devmod.NetDeviceSpec, network_config.devices.len);
    defer allocator.free(net_device_specs);
    for (network_config.devices, 0..) |network_device, index| {
        net_device_specs[index] = .{ .mac = network_device.mac };
    }

    var device_bus = if (is_virt)
        try virtDeviceBus(allocator, io, &loaded, net_device_specs)
    else
        try devmod.DeviceBus.initWithConsoles(allocator, consolesOf(loaded.devices), drive_sizes, net_device_specs);
    defer device_bus.deinit(allocator);
    // Writable drives (data disks) take discard: the guest's fstrim gives the
    // space of deleted files back to the host.
    for (loaded.drives, 0..) |drive, index| {
        if (drive.writable) device_bus.enableBlockDiscard(index);
    }
    const debug_options = virtio_runtime.DebugOptions{
        .profile = if (profile_enabled) &profile_counters else null,
        .console_input = options.console_input,
        .host_stdin = !options.no_stdin,
        .console_channel = options.console_channel,
    };
    // The NIC is part of the machine (a snapshot taken with -net only resumes
    // with -net), but its backend is host state: saving a snapshot stops before
    // init brings eth0 up and needs no proxy, and a resumed machine connects
    // afresh. Init configures eth0 and runs DHCP after the handshake.
    const network_backend_spec: ?netmod.DeviceSpec = if (network_config.devices.len > 0 and options.snapshot_save == null) network_config.devices[0] else null;
    var runtime = try virtio_runtime.Runtime.init(allocator, io, block_specs, network_backend_spec, info_text, debug_options);
    defer runtime.deinit();
    runtime.configureWorkspace(try workspaceOptionsFromEnv(init));
    if (options.mounts.len > 0) runtime.shareHostRoot();
    runtime.configureShares(loaded.config.shares);
    if (is_virt) runtime.openConsoles();

    var mem = memory.MachineMemory{
        .low_ram = image.low_ram,
        .ram = image.ram,
        .devices = &device_bus,
        .profile = if (profile_enabled) &profile_counters else null,
    };
    var cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, image.layout.kernel_addr, image.layout.fdt_addr);
    defer cpu.deinit();
    if (insn_profile_enabled) cpu.insn_profile = &insn_profile;
    const aot_profile_path: ?[]u8 = if (aarch64_cpu.aot_profile_enabled) try optionalEnvAlloc(allocator, init, "TINYARM_AOT_PROFILE") else null;
    defer if (aot_profile_path) |path| allocator.free(path);
    if (aot_profile_path != null) {
        const aot_profile = try allocator.create(aarch64_cpu.AotProfile);
        aot_profile.reset();
        cpu.aot_profile = aot_profile;
        // AOT blocks would hide the blocks they replace from the profile.
        cpu.aot_enabled = false;
    }
    defer if (cpu.aot_profile) |aot_profile| {
        writeAotProfile(io, aot_profile_path.?, aot_profile) catch |err| std.log.err("tinyarm: writing AOT profile failed: {t}", .{err});
        allocator.destroy(aot_profile);
    };
    cpu.debug_trace_execve = trace_execve_enabled;
    cpu.debug_trace_syscalls = trace_syscalls_enabled;
    cpu.debug_user_trace_enabled = trace_user_enabled;
    cpu.jit_enabled = options.jit;
    cpu.jit_stats_enabled = try containsUnemptyEnv(init, "TINYARM_JIT_STATS");
    cpu.jit_profile_enabled = try containsUnemptyEnv(init, "TINYARM_JIT_PROFILE");
    if (try optionalEnvAlloc(allocator, init, "TINYARM_JIT_THRESHOLD")) |thr_str| {
        defer allocator.free(thr_str);
        if (std.fmt.parseInt(u32, thr_str, 10)) |v| {
            cpu.jit_threshold = v;
        } else |_| {}
    }
    const machine_smp: ?*smp.Shared = if (comptime !smp.enabled) null else if (cores > 1 or is_virt) try smp.Shared.create(allocator, io, cores, &cpu, &mem, &device_bus) else null;
    defer if (machine_smp) |shared| shared.destroy();
    const machine: snapshot.Machine = .{ .cpu = &cpu, .smp = machine_smp, .image = image, .devices = &device_bus, .runtime = &runtime };
    if (snapshot_file) |*file| {
        try file.restore(io, machine);
        for (loaded.drives, 0..) |drive, index| {
            if (drive.writable) device_bus.updateBlockCapacity(index, drive.size);
        }
        if (is_virt) if (loaded.config.generation) |generation| {
            // An edge: the line is up for as long as it takes to say so.
            const shared = machine_smp.?;
            for ([_]bool{ true, false }) |level| shared.gic.setSpiLevel(32 + generation.irq, level);
        };
    }
    cpu.updateTimer(io);
    machine_info.publish(image.ram, loaded.config.displays, device_bus.hosts, if (comptime smp.is_wasm_smp) (if (machine_smp) |shared| &shared.per_cpu[0].wake.raw else null) else null, if (comptime smp.is_wasm_smp) embed.stopByte() else null);
    if (machine_smp) |shared| shared.core_info = machine_info.publishCores(shared.cpu_count);
    defer machine_info.withdraw();
    var smp_hooks: smp.Shared.HookContext = undefined;
    var smp_preboot_hooks: smp.Shared.HookContext = undefined;
    if (machine_smp) |shared| {
        shared.host_qos = options.host_qos;
        try shared.start();
    }
    // The boot core's hooks; on a multi-core machine wrapped so the devices
    // run under the device lock.
    const preboot_hooks: aarch64_cpu.Cpu.StepHooks = blk: {
        const inner: aarch64_cpu.Cpu.StepHooks = .{
            .context = &runtime,
            .after_step = virtio_runtime.Runtime.prebootStepHook,
            .interval = runtime_hook_interval,
            .idle_wait = runtime_idle_wait,
        };
        const shared = machine_smp orelse break :blk inner;
        smp_preboot_hooks = .{ .shared = shared, .inner = inner };
        break :blk smp_preboot_hooks.hooks();
    };

    const max_steps = try optionalEnvU64(init, "TINYARM_MAX_STEPS") orelse std.math.maxInt(u64);
    if (options.snapshot_save) |path| {
        // Boot until init asks the host for its command, the point every run
        // shares, and save the machine there.
        const preboot_result = cpu.runForWithHooks(&mem, max_steps, preboot_hooks);
        if (runtime.stopped) return exit_vm_stopped;
        if (!runtime.initHandshakeStarted()) {
            try preboot_result;
            return error.SnapshotHandshakeNotReached;
        }
        if (options.snapshot_warmup) |command| {
            // Warm the guest first: init runs this command like any other,
            // then asks for the next one, and the machine is saved there with
            // the command's files in the guest page cache.
            const warmup_info = try runtime_info.buildInfo(allocator, .{
                .entrypoint = "/bin/sh",
                .args = &.{ "-c", command },
                .mounts = options.mounts,
                .timestamp = std.Io.Timestamp.now(io, .real).toSeconds(),
                .again = true,
                .direct = options.direct,
            });
            defer allocator.free(warmup_info);
            runtime.setInfoText(warmup_info);
            runtime.rearm_handshake = true;
            cpu.power_down = false;
            const warmup_result = cpu.runForWithHooks(&mem, max_steps, preboot_hooks);
            if (runtime.stopped) return exit_vm_stopped;
            if (runtime.rearm_handshake or !runtime.initHandshakeStarted() or runtime.initHandshakeDone()) {
                try warmup_result;
                return error.SnapshotWarmupHandshakeNotReached;
            }
        }
        if (machine_smp) |shared| {
            // Not running guest code: other cores' TLB shootdowns must not
            // wait for this one while they are paused.
            shared.beginHostWait(0);
            shared.pauseOthers();
        }
        _ = try snapshot.save(allocator, io, path, machine, loaded.identity);
        return 0;
    }
    const bios_start_counter = cpu.insn_counter;
    var run_hooks: aarch64_cpu.Cpu.StepHooks = .{
        .context = &runtime,
        .after_step = virtio_runtime.Runtime.stepHook,
        .interval = runtime_hook_interval,
        .idle_wait = runtime_idle_wait,
    };
    if (machine_smp) |shared| {
        smp_hooks = .{ .shared = shared, .inner = run_hooks };
        run_hooks = smp_hooks.hooks();
    }
    var bios_result = cpu.runForWithHooks(&mem, max_steps, run_hooks);
    // Live snapshots (tinyarm_snapshot_request): the step hook paused the
    // machine between two steps; save it, then go on or stop.
    while (runtime.snapshot_pending and !runtime.stopped) {
        runtime.snapshot_pending = false;
        const request = embed.takeSnapshotRequest() orelse break;
        if (machine_smp) |shared| {
            shared.beginHostWait(0);
            shared.pauseOthers();
        }
        const status: c_int = if (saveLive(allocator, io, request.path(), machine, loaded.identity)) 0 else |err| blk: {
            std.log.err("tinyarm: live snapshot to {s} failed: {t}", .{ request.path(), err });
            break :blk -1;
        };
        // The host may copy the writable drives while the machine is paused.
        request.finish(status);
        if (machine_smp) |shared| {
            shared.resumeOthers();
            shared.endHostWait(0);
        }
        if (request.stop and status == 0) return 0;
        cpu.power_down = false;
        bios_result = cpu.runForWithHooks(&mem, max_steps, run_hooks);
    }
    var smp_failure_cpu: ?u32 = null;
    if (machine_smp) |shared| {
        shared.stopAll();
        if (shared.takeFailure()) |failure| {
            smp_failure_cpu = failure.cpu;
            if (bios_result) |_| bios_result = failure.err else |_| {}
        }
    }

    // What the guest printed just before the end.
    try runtime.serviceUartOutput(&mem, null);

    // Stopped on the host's request (tinyarm_request_stop): not a fault.
    if (runtime.stopped) return exit_vm_stopped;

    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    if (try containsUnemptyEnv(init, "TINYARM_JIT_STATS")) {
        if (machine_smp) |shared| {
            for (shared.cpus[0..shared.cpu_count]) |c| try c.printJitStats(&stderr.interface);
        } else {
            try cpu.printJitStats(&stderr.interface);
        }
    }
    if (machine_smp) |shared| {
        if (try containsUnemptyEnv(init, "TINYARM_SMP_STATS")) try shared.printStats(&stderr.interface);
        if (smp_failure_cpu) |index| {
            const failed = shared.cpus[index];
            try stderr.interface.print("tinyarm: core {d} failed at pc=0x{x} insn=0x{x} el={d}.\n", .{ index, failed.pc, failed.debug_insn, failed.current_el });
            try printExtendedCpuState(&stderr.interface, failed.*);
        }
    }
    if (runtime.acceptanceComplete() or cpu.power_down or device_bus.htif.power_down) {
        if (dump_exit_enabled) {
            try stderr.interface.print(
                \\tinyarm: exit dump steps={d} pc=0x{x} power_down={any} htif_power_down={any}.
                \\tinyarm: decoded blocks fills={d} conflicts={d} revalidations={d} aot_installed={d} aot_slow={d} code_writes={d} tlbi_pages={d} fused={d}.
                \\
            , .{ cpu.insn_counter - bios_start_counter, cpu.pc, cpu.power_down, device_bus.htif.power_down, cpu.decoded_fills, cpu.decoded_conflicts, cpu.decoded_revalidations, cpu.aot_blocks_installed, cpu.aot_slow_steps, cpu.decoded_code_writes, cpu.tlbi_pages, cpu.fused_installed });
            try printExtendedCpuState(&stderr.interface, cpu);
        }
        if (profile_enabled) {
            profile_counters.stop(io);
            try profile.printReport(&stderr.interface, profile_counters, "ok", cpu.insn_counter - bios_start_counter);
        }
        if (insn_profile_enabled) try printInsnProfileReports(allocator, io, init, &stderr.interface, insn_profile);
        try stderr.end();
        return 0;
    }

    if (bios_result) |_| {
        const console_q0: devmod.VirtioDevice.Queue = if (device_bus.virtio.len > 0) device_bus.virtio[0].queues[0] else .{};
        const console_q0_avail = if (console_q0.avail_addr != 0)
            mem.readInt(u16, console_q0.avail_addr + 2, .read) catch 0
        else
            0;
        const console_q1: devmod.VirtioDevice.Queue = if (device_bus.virtio.len > 0) device_bus.virtio[0].queues[1] else .{};
        const console_q1_avail = if (console_q1.avail_addr != 0)
            mem.readInt(u16, console_q1.avail_addr + 2, .read) catch 0
        else
            0;
        try stderr.interface.print(
            \\tinyarm: kernel ran {d} AArch64 CPU steps; pc=0x{x}.
            \\tinyarm: x0=0x{x} x1=0x{x} x29=0x{x} x30=0x{x} sp=0x{x} nzcv=0x{x}.
            \\
        , .{ cpu.insn_counter - bios_start_counter, cpu.pc, cpu.regs[0], cpu.regs[1], cpu.regs[29], cpu.regs[30], cpu.sp, cpu.nzcv });
        try printExtendedCpuState(&stderr.interface, cpu);
        try stderr.interface.print(
            \\tinyarm: watched stores={d} last_pc=0x{x} vaddr=0x{x} paddr=0x{x} size={d} value=0x{x}.
            \\tinyarm: htif tohost=0x{x} fromhost=0x{x}.
            \\tinyarm: power_down={any} htif_power_down={any} init_handshake_started={any} init_handshake_done={any} init_handshake_bytes={d}.
            \\
        , .{ cpu.debug_watch_writes, cpu.debug_last_watch_pc, cpu.debug_last_watch_vaddr, cpu.debug_last_watch_addr, cpu.debug_last_watch_size, cpu.debug_last_watch_value, device_bus.htif.tohost, device_bus.htif.fromhost, cpu.power_down, device_bus.htif.power_down, runtime.initHandshakeStarted(), runtime.initHandshakeDone(), runtime.initHandshakeBytesSent() });
        try stderr.interface.print(
            \\tinyarm: daif=0x{x} icc_pmr=0x{x} cntp_ctl=0x{x} cntp_cval=0x{x} cntv_ctl=0x{x} cntv_cval=0x{x}.
            \\tinyarm: gic dist_ctlr=0x{x} cpu_ctlr=0x{x} enabled0=0x{x} enabled1=0x{x} pending0=0x{x} pending1=0x{x} active0=0x{x} active1=0x{x}.
            \\
        , .{ cpu.daif, cpu.icc_pmr_el1, cpu.cntp_ctl_el0, cpu.cntp_cval_el0, cpu.cntv_ctl_el0, cpu.cntv_cval_el0, device_bus.gic.dist_ctlr, device_bus.gic.cpu_ctlr, device_bus.gic.enabled[0], device_bus.gic.enabled[1], device_bus.gic.pending[0], device_bus.gic.pending[1], device_bus.gic.active[0], device_bus.gic.active[1] });
        try stderr.interface.print(
            \\tinyarm: console0q0 ready={d} num={d} last_avail={d} avail={d} desc=0x{x} avail_addr=0x{x} used=0x{x}.
            \\tinyarm: console0q1 ready={d} num={d} last_avail={d} avail={d} desc=0x{x} avail_addr=0x{x} used=0x{x}.
            \\
        , .{ console_q0.ready, console_q0.num, console_q0.last_avail_idx, console_q0_avail, console_q0.desc_addr, console_q0.avail_addr, console_q0.used_addr, console_q1.ready, console_q1.num, console_q1.last_avail_idx, console_q1_avail, console_q1.desc_addr, console_q1.avail_addr, console_q1.used_addr });
        try printDebugCString(&stderr.interface, &cpu, &mem, "panic_buffer", cpu.regs[19] +% 0x29);
        try printDebugCString(&stderr.interface, &cpu, &mem, "x22_string", cpu.regs[22]);
        try printDebugWords(&stderr.interface, &cpu, &mem, "last_lower_x21", cpu.debug_last_lower_sync_regs[21], 5);
        try printFrameTrace(&stderr.interface, &cpu, &mem);
        try stderr.interface.print(
            \\tinyarm: VM stopped before guest power-down or acceptance markers.
            \\tinyarm: this binary loaded the AArch64 pack natively.
            \\
        , .{});
        if (profile_enabled) {
            profile_counters.stop(io);
            try profile.printReport(&stderr.interface, profile_counters, "stopped", cpu.insn_counter - bios_start_counter);
        }
        if (insn_profile_enabled) try printInsnProfileReports(allocator, io, init, &stderr.interface, insn_profile);
    } else |err| {
        try stderr.interface.print(
            \\tinyarm: kernel advanced {d} AArch64 CPU steps.
            \\tinyarm: stopped at pc=0x{x} with {t}; current_insn=0x{x}.
            \\tinyarm: x0=0x{x} x1=0x{x} x29=0x{x} x30=0x{x} sp=0x{x}.
            \\
        , .{ cpu.insn_counter - bios_start_counter, cpu.pc, err, cpu.debug_insn, cpu.regs[0], cpu.regs[1], cpu.regs[29], cpu.regs[30], cpu.sp });
        try printExtendedCpuState(&stderr.interface, cpu);
        try stderr.interface.print(
            \\tinyarm: fault addr=0x{x} access={any} sysreg=0x{x}.
            \\tinyarm: last pt level={d} desc_addr=0x{x} desc=0x{x}.
            \\tinyarm: watched stores={d} last_pc=0x{x} vaddr=0x{x} paddr=0x{x} size={d} value=0x{x}.
            \\tinyarm: htif tohost=0x{x} fromhost=0x{x}.
            \\tinyarm: ARM64 MMU, exception return, timer, and interrupt completion are the next boot blockers.
            \\
        , .{ cpu.debug_fault_addr, cpu.debug_fault_access, cpu.debug_sysreg, cpu.debug_pt_level, cpu.debug_pt_addr, cpu.debug_pt_desc, cpu.debug_watch_writes, cpu.debug_last_watch_pc, cpu.debug_last_watch_vaddr, cpu.debug_last_watch_addr, cpu.debug_last_watch_size, cpu.debug_last_watch_value, device_bus.htif.tohost, device_bus.htif.fromhost });
        try printDebugCString(&stderr.interface, &cpu, &mem, "panic_buffer", cpu.regs[19] +% 0x29);
        try printDebugCString(&stderr.interface, &cpu, &mem, "x22_string", cpu.regs[22]);
        try printDebugWords(&stderr.interface, &cpu, &mem, "last_lower_x21", cpu.debug_last_lower_sync_regs[21], 5);
        try printFrameTrace(&stderr.interface, &cpu, &mem);
        if (profile_enabled) {
            profile_counters.stop(io);
            try profile.printReport(&stderr.interface, profile_counters, "error", cpu.insn_counter - bios_start_counter);
        }
        if (insn_profile_enabled) try printInsnProfileReports(allocator, io, init, &stderr.interface, insn_profile);
    }
    try stderr.end();
    return exit_vm_stopped;
}

/// Saves a running machine and flushes the file, so it survives the host
/// process being killed right after.
fn saveLive(allocator: std.mem.Allocator, io: std.Io, path: []const u8, machine: snapshot.Machine, identity: u64) !void {
    const stats = try snapshot.save(allocator, io, path, machine, identity);
    const t0 = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    var file = try std.Io.Dir.cwd().openFile(io, hostPath(path), .{ .mode = .read_only });
    defer file.close(io);
    try file.sync(io);
    const sync_ns: u64 = @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds() - t0);
    // One line for the embedder's log (VibeDuo's lifecycle.log).
    std.debug.print("tinyarm: snapshot saved: {d} MB written in {d} writes, {d} of {d} MB RAM read; state {d} ms, RAM {d} ms, sync {d} ms\n", .{
        stats.bytes_written >> 20,
        stats.writes,
        (stats.pages_read * std.heap.pageSize()) >> 20,
        stats.ram_bytes >> 20,
        stats.state_ns / std.time.ns_per_ms,
        stats.ram_ns / std.time.ns_per_ms,
        sync_ns / std.time.ns_per_ms,
    });
}

fn writeAotProfile(io: std.Io, path: []const u8, aot_profile: *const aarch64_cpu.AotProfile) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    try aot_profile.write(&writer.interface);
    try writer.interface.flush();
}

fn consolesOf(devices: boot.RuntimeDevices) devmod.DeviceBus.Consoles {
    return .{ .count = devices.console_count, .ports = devices.port_count };
}

/// Guest RAM of the `virt` machine with the config's images and words in it, or what was
/// saved of it, and the words.
fn loadVirtMachine(allocator: std.mem.Allocator, io: std.Io, loaded: *const LoadedVm, ram_file: ?[]const u8, saved: ?*snapshot.Snapshot) !boot.LoadedImage {
    const cfg = &loaded.config;
    var file: ?std.Io.File = null;
    defer if (file) |open_file| open_file.close(io); // the mapping keeps it
    if (ram_file) |path| {
        file = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = true });
        try file.?.setLength(io, cfg.ram_size);
    }
    const Loader = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: *const cfgmod.Config,

        fn loadAll(self: @This(), ram: []u8) anyerror!void {
            for (self.cfg.images) |image| {
                const path = try cfgmod.resolvePath(self.allocator, self.cfg.cfg_filename, image.file);
                defer self.allocator.free(path);
                if (embedded_pack.file(path)) |bytes| {
                    @memcpy(try virt.ramRange(ram, image.addr, bytes.len), bytes);
                    continue;
                }
                var source = try std.Io.Dir.cwd().openFile(self.io, hostPath(path), .{ .mode = .read_only, .allow_directory = false });
                defer source.close(self.io);
                const dest = try virt.ramRange(ram, image.addr, (try source.stat(self.io)).size);
                if (try source.readPositionalAll(self.io, dest, 0) != dest.len) return error.EndOfStream;
            }
            try storeAll(self.io, ram, self.cfg);
        }

        fn storeAll(loader_io: std.Io, ram: []u8, config: *const cfgmod.Config) !void {
            try virt.storeWords(ram, config.words);
            if (config.generation) |generation| try loader_io.randomSecure(try virt.ramRange(ram, generation.addr, 16));
        }
    };
    if (saved) |snapshot_file| {
        const image = try snapshot_file.loadImageInto(allocator, io, cfg.ram_size, if (file) |open_file| open_file.handle else null);
        errdefer image.deinit(allocator);
        try Loader.storeAll(io, image.ram, cfg);
        return image;
    }
    return boot.loadVirtImages(allocator, cfg.ram_size, cfg.entry.?, if (file) |open_file| open_file.handle else null, Loader{ .allocator = allocator, .io = io, .cfg = cfg }, Loader.loadAll);
}

/// Drives first, then the NIC and the entropy device: the order the runtime
/// numbers them in. Their transports come from the config.
fn virtDeviceBus(allocator: std.mem.Allocator, io: std.Io, loaded: *const LoadedVm, nets: []const devmod.NetDeviceSpec) !devmod.DeviceBus {
    const cfg = &loaded.config;
    var specs: std.ArrayList(devmod.DeviceBus.VirtSpec) = .empty;
    defer specs.deinit(allocator);
    for (loaded.drives, cfg.drives) |drive, configured| {
        try specs.append(allocator, .{ .slot = configured.slot, .kind = .{ .block = .{ .size = drive.size, .writable = drive.writable } } });
    }
    for (nets, 0..) |net, index| {
        // -net adds a NIC the config does not have.
        const slot = if (index < cfg.eths.len) cfg.eths[index].slot else null;
        try specs.append(allocator, .{ .slot = slot, .kind = .{ .net = net } });
    }
    if (cfg.rng) try specs.append(allocator, .{ .slot = cfg.rng_slot, .kind = .rng });
    for (cfg.host_devices) |device| try specs.append(allocator, .{ .slot = device.slot, .kind = .{ .host = device } });
    return devmod.DeviceBus.initVirt(allocator, io, cfg.uarts, specs.items);
}

const LoadedVm = struct {
    machine: cfgmod.Machine,
    config: cfgmod.Config,
    devices: boot.RuntimeDevices,
    drives: []DriveRuntime,
    /// Identifies the pack (config text, sizes and mtimes of the files it
    /// names), so a snapshot is only resumed with the pack it was taken from.
    identity: u64,

    fn deinit(self: *LoadedVm, allocator: std.mem.Allocator) void {
        for (self.drives) |drive| drive.deinit(allocator);
        allocator.free(self.drives);
        self.config.deinit(allocator);
    }
};

fn loadVm(allocator: std.mem.Allocator, io: std.Io, config_path: []const u8, load_images: bool) !LoadedVm {
    const source = try readEntireFile(allocator, io, config_path);
    defer allocator.free(source);
    var cfg = try cfgmod.Config.parse(allocator, config_path, source);
    errdefer cfg.deinit(allocator);
    var identity = std.hash.Wyhash.init(0);
    cfg.hashIdentitySource(&identity, source);

    const machine = cfg.machineKind() orelse return error.UnsupportedMachine;
    switch (machine) {
        .aarch64 => {
            if (cfg.kernel.filename == null) return error.MissingKernel;
            if (cfg.host_devices.len != 0) return error.HostDevicesNeedVirtMachine;
        },
        .virt => {
            if (cfg.entry == null) return error.MissingEntry;
            if (cfg.kernel.filename != null or cfg.initrd.filename != null or cfg.cmdline != null) return error.VirtMachineLoadsImages;
        },
    }
    for ([_]*cfgmod.FileEntry{ &cfg.bios, &cfg.kernel, &cfg.initrd }) |entry| {
        const resolved = try cfgmod.resolvePath(allocator, cfg.cfg_filename, entry.filename orelse continue);
        defer allocator.free(resolved);
        try identifyFile(&identity, io, resolved);
        if (load_images) entry.data = try readEntireFile(allocator, io, resolved);
    }

    var drives: std.ArrayList(DriveRuntime) = .empty;
    errdefer {
        for (drives.items) |drive| drive.deinit(allocator);
        drives.deinit(allocator);
    }
    for (cfg.drives, 0..) |drive, index| {
        const resolved = try cfgmod.resolvePath(allocator, cfg.cfg_filename, drive.file);
        errdefer allocator.free(resolved);
        const embedded = embedded_pack.file(resolved);
        const size: u64 = if (embedded) |data|
            @as(u64, @intCast(data.len))
        else blk: {
            const stat = try std.Io.Dir.cwd().statFile(io, hostPath(resolved), .{});
            break :blk stat.size;
        };
        const writable = embedded == null and !drive.isReadOnly(index);
        // A writable data disk changes under the guest by design; only its
        // name identifies the pack. (Init mounts it only for the command,
        // after the handshake where snapshots are saved, so a resumed guest
        // reads it afresh.)
        if (writable) identity.update(resolved) else try identifyFile(&identity, io, resolved);
        try drives.append(allocator, .{
            .path = resolved,
            .size = size,
            .writable = writable,
        });
    }

    const devices = boot.RuntimeDevices.fromConfig(cfg);
    return .{
        .machine = machine,
        .config = cfg,
        .devices = devices,
        .drives = try drives.toOwnedSlice(allocator),
        .identity = if (machine == .virt) virtIdentity(&cfg) else identity.final(),
    };
}

/// What a guest of the `virt` machine has found, and must find again when it goes on: which
/// devices it has and where. Not what is in RAM and on the drives, which the config names
/// anew each time (`words`): whoever keeps the files knows which of them belong together.
/// Nor the size of RAM and the number of cores: Snapshot.restore looks at those.
fn virtIdentity(cfg: *const cfgmod.Config) u64 {
    var hasher = std.hash.Wyhash.init(0);
    const add = struct {
        fn add(to: *std.hash.Wyhash, value: anytype) void {
            to.update(std.mem.asBytes(&@as(u64, value)));
        }
    }.add;
    const none: u64 = 0xffff;
    hasher.update("virt");
    add(&hasher, cfg.uarts);
    for (cfg.drives, 0..) |drive, index| {
        hasher.update("drive");
        add(&hasher, if (drive.slot) |slot| slot else none);
        add(&hasher, @intFromBool(drive.isReadOnly(index)));
    }
    for (cfg.eths) |eth| {
        hasher.update("eth");
        add(&hasher, if (eth.slot) |slot| slot else none);
        hasher.update(eth.mac orelse "");
    }
    if (cfg.rng) {
        hasher.update("rng");
        add(&hasher, if (cfg.rng_slot) |slot| slot else none);
    }
    for (cfg.host_devices) |device| {
        hasher.update("host");
        add(&hasher, if (device.slot) |slot| slot else none);
        add(&hasher, device.device_id);
        add(&hasher, device.features);
        add(&hasher, device.queues);
        add(&hasher, device.queue_size);
    }
    if (cfg.generation) |generation| {
        hasher.update("generation");
        add(&hasher, generation.addr);
        add(&hasher, generation.irq);
    }
    return hasher.final();
}

fn identifyFile(identity: *std.hash.Wyhash, io: std.Io, path: []const u8) !void {
    identity.update(path);
    if (embedded_pack.file(path)) |data| {
        identity.update(std.mem.asBytes(&@as(u64, data.len)));
        return;
    }
    const stat = try std.Io.Dir.cwd().statFile(io, hostPath(path), .{});
    identity.update(std.mem.asBytes(&stat.size));
    identity.update(std.mem.asBytes(&stat.mtime.toNanoseconds()));
}

fn readEntireFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (embedded_pack.file(path)) |bytes| {
        return allocator.dupe(u8, bytes);
    }
    const cwd = std.Io.Dir.cwd();
    const stat = try cwd.statFile(io, hostPath(path), .{});
    const size: usize = @intCast(stat.size);
    var file = try cwd.openFile(io, hostPath(path), .{ .mode = .read_only, .allow_directory = false });
    defer file.close(io);

    const buffer = try allocator.alloc(u8, size);
    errdefer allocator.free(buffer);
    const read_count = try file.readPositionalAll(io, buffer, 0);
    if (read_count != buffer.len) return error.EndOfStream;
    return buffer;
}

fn containsUnemptyEnv(init: std.process.Init, comptime name: []const u8) !bool {
    if (builtin.target.os.tag == .wasi and !builtin.link_libc) {
        return try init.minimal.environ.containsUnempty(init.gpa, name);
    }
    return init.minimal.environ.containsUnemptyConstant(name);
}

fn printDebugCString(
    writer: *std.Io.Writer,
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    label: []const u8,
    addr: u64,
) !void {
    var buffer: [512]u8 = undefined;
    const len = cpu.debugReadCString(mem, addr, &buffer);
    if (len == 0) return;
    try writer.print("tinyarm: {s}@0x{x}=\"{s}\"\n", .{ label, addr, buffer[0..len] });
}

fn printDebugWords(
    writer: *std.Io.Writer,
    cpu: *aarch64_cpu.Cpu,
    mem: *memory.MachineMemory,
    label: []const u8,
    addr: u64,
    count: usize,
) !void {
    if (addr == 0) return;
    try writer.print("tinyarm: {s}@0x{x}", .{ label, addr });
    if (cpu.debugTranslateRead(mem, addr)) |paddr| {
        try writer.print(" paddr=0x{x}", .{paddr});
    }
    for (0..count) |index| {
        const value = cpu.debugReadU64(mem, addr +% (index * 8)) orelse break;
        try writer.print(" +0x{x}=0x{x}", .{ index * 8, value });
    }
    try writer.print("\n", .{});
}

fn printExtendedCpuState(writer: *std.Io.Writer, cpu: aarch64_cpu.Cpu) !void {
    try writer.print(
        \\tinyarm: x2=0x{x} x3=0x{x} x4=0x{x} x5=0x{x} x6=0x{x} x7=0x{x}.
        \\tinyarm: x19=0x{x} x20=0x{x} x21=0x{x} x22=0x{x} x23=0x{x} x24=0x{x} x25=0x{x} x26=0x{x} x27=0x{x} x28=0x{x}.
        \\tinyarm: current_el={d} nzcv=0x{x} sctlr_el1=0x{x} tcr_el1=0x{x} ttbr0_el1=0x{x}.
        \\tinyarm: elr_el1=0x{x} spsr_el1=0x{x} esr_el1=0x{x} far_el1=0x{x} par_el1=0x{x} vbar_el1=0x{x}.
        \\tinyarm: last_lower_sync count={d} pc=0x{x} insn=0x{x} esr=0x{x} far=0x{x}.
        \\
    , .{ cpu.regs[2], cpu.regs[3], cpu.regs[4], cpu.regs[5], cpu.regs[6], cpu.regs[7], cpu.regs[19], cpu.regs[20], cpu.regs[21], cpu.regs[22], cpu.regs[23], cpu.regs[24], cpu.regs[25], cpu.regs[26], cpu.regs[27], cpu.regs[28], cpu.current_el, cpu.nzcv, cpu.sctlr_el1, cpu.tcr_el1, cpu.ttbr0_el1, cpu.elr_el1, cpu.spsr_el1, cpu.esr_el1, cpu.far_el1, cpu.par_el1, cpu.vbar_el1, cpu.debug_lower_sync_count, cpu.debug_last_lower_sync_pc, cpu.debug_last_lower_sync_insn, cpu.debug_last_lower_sync_esr, cpu.debug_last_lower_sync_far });
    try writer.print(
        \\tinyarm: fault addr=0x{x} access={any} last_pt level={d} desc_addr=0x{x} desc=0x{x}.
        \\
    , .{ cpu.debug_fault_addr, cpu.debug_fault_access, cpu.debug_pt_level, cpu.debug_pt_addr, cpu.debug_pt_desc });
    try writer.print(
        \\tinyarm: last_unknown pc=0x{x} insn=0x{x} x0=0x{x} x1=0x{x} x2=0x{x} sp=0x{x}.
        \\tinyarm: last_branch pc=0x{x} insn=0x{x} target=0x{x}.
        \\tinyarm: last_user_branch pc=0x{x} insn=0x{x} target=0x{x}.
        \\
    , .{ cpu.debug_last_unknown_pc, cpu.debug_last_unknown_insn, cpu.debug_last_unknown_regs[0], cpu.debug_last_unknown_regs[1], cpu.debug_last_unknown_regs[2], cpu.debug_last_unknown_sp, cpu.debug_last_branch_pc, cpu.debug_last_branch_insn, cpu.debug_last_branch_target, cpu.debug_last_user_branch_pc, cpu.debug_last_user_branch_insn, cpu.debug_last_user_branch_target });
    try writer.print(
        \\tinyarm: last_lower_sync fault_access={any} pt_level={d} pt_addr=0x{x} pt_desc=0x{x}.
        \\tinyarm: last_lower_sync branch pc=0x{x} insn=0x{x} target=0x{x}; user_branch pc=0x{x} insn=0x{x} target=0x{x}.
        \\tinyarm: last_lower_sync x0=0x{x} x1=0x{x} x2=0x{x} x3=0x{x} x4=0x{x} x5=0x{x} x6=0x{x} x7=0x{x} x8=0x{x} x19=0x{x} x21=0x{x} x30=0x{x} sp=0x{x}.
        \\
    , .{ cpu.debug_last_lower_sync_fault_access, cpu.debug_last_lower_sync_pt_level, cpu.debug_last_lower_sync_pt_addr, cpu.debug_last_lower_sync_pt_desc, cpu.debug_last_lower_sync_branch_pc, cpu.debug_last_lower_sync_branch_insn, cpu.debug_last_lower_sync_branch_target, cpu.debug_last_lower_sync_user_branch_pc, cpu.debug_last_lower_sync_user_branch_insn, cpu.debug_last_lower_sync_user_branch_target, cpu.debug_last_lower_sync_regs[0], cpu.debug_last_lower_sync_regs[1], cpu.debug_last_lower_sync_regs[2], cpu.debug_last_lower_sync_regs[3], cpu.debug_last_lower_sync_regs[4], cpu.debug_last_lower_sync_regs[5], cpu.debug_last_lower_sync_regs[6], cpu.debug_last_lower_sync_regs[7], cpu.debug_last_lower_sync_regs[8], cpu.debug_last_lower_sync_regs[19], cpu.debug_last_lower_sync_regs[21], cpu.debug_last_lower_sync_regs[30], cpu.debug_last_lower_sync_sp });
    try printLowerTrace(writer, cpu);
    try printUserTrace(writer, cpu);
}

fn printLowerTrace(writer: *std.Io.Writer, cpu: aarch64_cpu.Cpu) !void {
    const count: usize = cpu.debug_lower_trace_count;
    if (count == 0) return;
    const start = if (count == aarch64_cpu.debug_lower_trace_len)
        cpu.debug_lower_trace_index
    else
        0;
    try writer.print("tinyarm: last_lower_trace", .{});
    for (0..count) |offset| {
        const slot = (start + offset) % aarch64_cpu.debug_lower_trace_len;
        try writer.print(" #{d}:pc=0x{x}:insn=0x{x}:esr=0x{x}:far=0x{x}:branch=0x{x}->0x{x}:x0=0x{x}:x1=0x{x}:x2=0x{x}:x19=0x{x}", .{
            offset,
            cpu.debug_lower_trace_pc[slot],
            cpu.debug_lower_trace_insn[slot],
            cpu.debug_lower_trace_esr[slot],
            cpu.debug_lower_trace_far[slot],
            cpu.debug_lower_trace_branch_pc[slot],
            cpu.debug_lower_trace_branch_target[slot],
            cpu.debug_lower_trace_x0[slot],
            cpu.debug_lower_trace_x1[slot],
            cpu.debug_lower_trace_x2[slot],
            cpu.debug_lower_trace_x19[slot],
        });
    }
    try writer.print("\n", .{});
}

fn printUserTrace(writer: *std.Io.Writer, cpu: aarch64_cpu.Cpu) !void {
    const count: usize = cpu.debug_user_trace_count;
    if (count == 0) return;
    const start = if (count == aarch64_cpu.debug_user_trace_len)
        cpu.debug_user_trace_index
    else
        0;
    try writer.print("tinyarm: last_el0_trace", .{});
    for (0..count) |offset| {
        const slot = (start + offset) % aarch64_cpu.debug_user_trace_len;
        try writer.print(" #{d}:pc=0x{x}:insn=0x{x}:sp=0x{x}:lr=0x{x}:x8=0x{x}:x0=0x{x}:x1=0x{x}:x2=0x{x}:x16=0x{x}:x17=0x{x}", .{
            offset,
            cpu.debug_user_trace_pc[slot],
            cpu.debug_user_trace_insn[slot],
            cpu.debug_user_trace_sp[slot],
            cpu.debug_user_trace_lr[slot],
            cpu.debug_user_trace_x8[slot],
            cpu.debug_user_trace_x0[slot],
            cpu.debug_user_trace_x1[slot],
            cpu.debug_user_trace_x2[slot],
            cpu.debug_user_trace_x16[slot],
            cpu.debug_user_trace_x17[slot],
        });
    }
    try writer.print("\n", .{});
}

fn printFrameTrace(writer: *std.Io.Writer, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) !void {
    var fp = cpu.regs[29];
    try writer.print("tinyarm: frame_trace", .{});
    var depth: u8 = 0;
    while (depth < 16 and fp != 0) : (depth += 1) {
        const next_fp = cpu.debugReadU64(mem, fp) orelse break;
        const lr = cpu.debugReadU64(mem, fp + 8) orelse break;
        try writer.print(" #{d}:fp=0x{x}:lr=0x{x}", .{ depth, fp, lr });
        if (next_fp <= fp) break;
        fp = next_fp;
    }
    try writer.print("\n", .{});
}

fn printInsnProfileReports(
    allocator: std.mem.Allocator,
    io: std.Io,
    init: std.process.Init,
    writer: *std.Io.Writer,
    insn_profile: profile.InsnProfile,
) !void {
    try profile.printInsnReport(writer, insn_profile);
    const symbol_map_path = try optionalEnvAlloc(allocator, init, "TINYARM_SYMBOL_MAP") orelse return;
    defer allocator.free(symbol_map_path);
    const bytes = readEntireFile(allocator, io, symbol_map_path) catch |err| {
        try writer.print("tinyarm decoded-profile: symbol_map path={s} error={s}\n", .{ symbol_map_path, @errorName(err) });
        return;
    };
    var symbol_map = profile.SymbolMap.parse(allocator, bytes) catch |err| {
        allocator.free(bytes);
        try writer.print("tinyarm decoded-profile: symbol_map path={s} error={s}\n", .{ symbol_map_path, @errorName(err) });
        return;
    };
    defer symbol_map.deinit(allocator);
    try profile.printSymbolizedReport(writer, insn_profile, symbol_map);
}

fn optionalEnvU64(init: std.process.Init, comptime name: []const u8) !?u64 {
    const value = try optionalEnvAlloc(init.gpa, init, name) orelse return null;
    defer init.gpa.free(value);
    return try std.fmt.parseUnsigned(u64, value, 0);
}

fn workspaceOptionsFromEnv(init: std.process.Init) !virtio_runtime.WorkspaceOptions {
    return .{
        .quota_bytes = try optionalEnvU64Lenient(init, "WORKSPACE_QUOTA_BYTES"),
        .usage_bytes = try optionalEnvU64Lenient(init, "WORKSPACE_USAGE_BYTES"),
    };
}

fn optionalEnvU64Lenient(init: std.process.Init, comptime name: []const u8) !?u64 {
    const value = try optionalEnvAlloc(init.gpa, init, name) orelse return null;
    defer init.gpa.free(value);
    return std.fmt.parseUnsigned(u64, value, 0) catch null;
}

fn optionalEnvAlloc(allocator: std.mem.Allocator, init: std.process.Init, comptime name: []const u8) !?[]u8 {
    if (builtin.target.os.tag == .windows) return null;
    if (builtin.target.os.tag == .wasi and !builtin.link_libc) {
        const value = init.minimal.environ.getAlloc(allocator, name) catch |err| switch (err) {
            error.EnvironmentVariableMissing => return null,
            else => return err,
        };
        if (value.len == 0) {
            allocator.free(value);
            return null;
        }
        return value;
    }
    const value = init.minimal.environ.getPosix(name) orelse return null;
    if (value.len == 0) return null;
    return try allocator.dupe(u8, value);
}

fn hostPath(path: []const u8) []const u8 {
    if (builtin.target.os.tag != .wasi) return path;
    if (path.len == 0) return path;
    if (path[0] != '/') return path;
    const relative = path[1..];
    return if (relative.len == 0) "." else relative;
}

fn configureWasiCwd(cli_net: ?[]const u8) void {
    if (builtin.target.os.tag != .wasi) return;
    wasi_cwd_fd = wasiCwdFdForNetworkMode(cli_net);
}

fn wasiCwdFdForNetworkMode(cli_net: ?[]const u8) std.Io.Dir.Handle {
    const default_cwd_fd: std.Io.Dir.Handle = 3;
    const wasmtime_listenfd_cwd_fd: std.Io.Dir.Handle = 4;
    const net_text = cli_net orelse return default_cwd_fd;
    const backend = netmod.parseBackendSpec(net_text) catch return default_cwd_fd;
    return switch (backend) {
        .socket => |socket| if (socket.listen_fd == 3) wasmtime_listenfd_cwd_fd else default_cwd_fd,
        else => default_cwd_fd,
    };
}

fn printInspection(
    allocator: std.mem.Allocator,
    io: std.Io,
    loaded: LoadedVm,
    runtime_devices: boot.RuntimeDevices,
    options: CliOptions,
    info_text: []const u8,
) !void {
    const cfg = loaded.config;
    if (loaded.machine == .virt) return printVirtInspection(allocator, io, loaded, runtime_devices);
    const layout = try boot.Layout.compute(
        cfg.ram_size,
        if (cfg.bios.data) |bios| bios.len else 0,
        if (cfg.kernel.data) |kernel| kernel.len else 0,
        if (cfg.initrd.data) |initrd| initrd.len else 0,
        runtime_devices,
    );

    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print(
        \\tinyarm_loader_ok
        \\machine={s}
        \\ram_size={d}
        \\bios={s} bytes={d} addr=0x{x}
        \\kernel={s} bytes={d} addr=0x{x}
        \\initrd_bytes={d}
        \\drive_count={d}
        \\net_count={d}
        \\virtio_count={d}
        \\entrypoint={s}
        \\no_stdin={any}
        \\runtime_info_bytes={d}
        \\
    , .{
        cfg.machine,
        cfg.ram_size,
        cfg.bios.filename orelse "",
        if (cfg.bios.data) |bios| bios.len else 0,
        layout.bios_addr,
        cfg.kernel.filename orelse "",
        if (cfg.kernel.data) |kernel| kernel.len else 0,
        layout.kernel_addr,
        if (cfg.initrd.data) |initrd| initrd.len else 0,
        loaded.drives.len,
        runtime_devices.eth_count,
        layout.virtio_count,
        options.entrypoint orelse "",
        options.no_stdin,
        info_text.len,
    });
    for (loaded.drives, 0..) |drive, index| {
        try stdout.interface.print("drive{d}={s} bytes={d}\n", .{ index, drive.path, drive.size });
    }
    try stdout.interface.writeAll("runtime_info:\n");
    try stdout.interface.writeAll(info_text);
    try stdout.end();
}

/// The errors a start would give for what the config puts in RAM.
fn checkVirtImages(allocator: std.mem.Allocator, io: std.Io, cfg: *const cfgmod.Config) !void {
    try boot.checkVirtRam(cfg.ram_size, cfg.entry.?);
    for (cfg.images) |image| {
        const path = try cfgmod.resolvePath(allocator, cfg.cfg_filename, image.file);
        defer allocator.free(path);
        const size = if (embedded_pack.file(path)) |bytes| bytes.len else blk: {
            var source = try std.Io.Dir.cwd().openFile(io, hostPath(path), .{ .mode = .read_only, .allow_directory = false });
            defer source.close(io);
            break :blk (try source.stat(io)).size;
        };
        _ = try virt.ramOffset(cfg.ram_size, image.addr, size);
    }
    for (cfg.words) |word| _ = try virt.ramOffset(cfg.ram_size, word.addr, 4);
    try virt.checkDisplays(cfg.ram_size, cfg.displays);
}

fn printVirtInspection(allocator: std.mem.Allocator, io: std.Io, loaded: LoadedVm, runtime_devices: boot.RuntimeDevices) !void {
    const cfg = loaded.config;
    try checkVirtImages(allocator, io, &cfg);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("tinyarm_loader_ok\nmachine={s}\nram_size={d}\ncpus={d}\nentry=0x{x}\nuarts={d}\nnet_count={d}\nwords={d}\n", .{
        cfg.machine, cfg.ram_size, runtime_devices.cpu_count, cfg.entry.?, cfg.uarts, runtime_devices.eth_count, cfg.words.len,
    });
    for (cfg.images, 0..) |image, index| try stdout.interface.print("image{d}={s} addr=0x{x}\n", .{ index, image.file, image.addr });
    for (loaded.drives, 0..) |drive, index| {
        try stdout.interface.print("drive{d}={s} bytes={d} writable={any}\n", .{ index, drive.path, drive.size, drive.writable });
    }
    for (cfg.displays, 0..) |display, index| {
        try stdout.interface.print("display{d}={d}x{d} addr=0x{x} stride={d} format={s}\n", .{ index, display.width, display.height, display.addr, display.rowBytes(), std.mem.asBytes(&display.format) });
    }
    for (cfg.host_devices, 0..) |device, index| {
        try stdout.interface.print("host{d}=device {d} features=0x{x} queues={d}\n", .{ index, device.device_id, device.features, device.queues });
    }
    try stdout.end();
}

fn parseArgs(allocator: std.mem.Allocator, args: []const [:0]const u8) !CliOptions {
    var options: CliOptions = .{};
    var command_args: std.ArrayList([]const u8) = .empty;
    var mounts: std.ArrayList([]const u8) = .empty;
    errdefer command_args.deinit(allocator);
    errdefer mounts.deinit(allocator);

    var i: usize = 1;
    var positional_mode = false;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (positional_mode) {
            try command_args.append(allocator, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            positional_mode = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-help")) {
            return error.HelpRequested;
        }
        if (std.mem.eql(u8, arg, "--inspect") or std.mem.eql(u8, arg, "-inspect")) {
            options.inspect = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-stdin") or std.mem.eql(u8, arg, "-no-stdin")) {
            options.no_stdin = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--console-input") or std.mem.eql(u8, arg, "-console-input")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.console_input = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--console-channel") or std.mem.eql(u8, arg, "-console-channel")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.console_channel = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidConsoleChannel;
            continue;
        }
        if (std.mem.eql(u8, arg, "--ram-file") or std.mem.eql(u8, arg, "-ram-file")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.ram_file = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-config")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.config_path = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--entrypoint") or std.mem.eql(u8, arg, "-entrypoint")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.entrypoint = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--net") or std.mem.eql(u8, arg, "-net")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.net = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--net=")) {
            options.net = arg["--net=".len..];
            if (options.net.?.len == 0) return error.MissingOptionValue;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-net=")) {
            options.net = arg["-net=".len..];
            if (options.net.?.len == 0) return error.MissingOptionValue;
            continue;
        }
        if (std.mem.eql(u8, arg, "--mac") or std.mem.eql(u8, arg, "-mac")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.mac = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--mac=")) {
            options.mac = arg["--mac=".len..];
            if (options.mac.?.len == 0) return error.MissingOptionValue;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-mac=")) {
            options.mac = arg["-mac=".len..];
            if (options.mac.?.len == 0) return error.MissingOptionValue;
            continue;
        }
        if (std.mem.eql(u8, arg, "--external-bundle") or std.mem.eql(u8, arg, "-external-bundle")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.external_bundle = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--snapshot-save") or std.mem.eql(u8, arg, "-snapshot-save")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.snapshot_save = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--smp") or std.mem.eql(u8, arg, "-smp")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.smp = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidCoreCount;
            options.smp_given = true;
            if (options.smp < 1 or options.smp > smp.max_cpus) return error.InvalidCoreCount;
            if (options.smp > 1 and !smp.enabled) return error.MultiCoreUnsupported;
            continue;
        }
        if (std.mem.eql(u8, arg, "--host-qos") or std.mem.eql(u8, arg, "-host-qos")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.host_qos = smp.HostQos.parse(args[i]) orelse return error.InvalidHostQos;
            continue;
        }
        if (std.mem.eql(u8, arg, "--direct") or std.mem.eql(u8, arg, "-direct")) {
            options.direct = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--jit") or std.mem.eql(u8, arg, "-jit")) {
            options.jit = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-jit") or std.mem.eql(u8, arg, "-no-jit")) {
            options.jit = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--snapshot-warmup") or std.mem.eql(u8, arg, "-snapshot-warmup")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.snapshot_warmup = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--snapshot") or std.mem.eql(u8, arg, "-snapshot")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            options.snapshot = args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--mount") or std.mem.eql(u8, arg, "-mount")) {
            i += 1;
            if (i >= args.len) return error.MissingOptionValue;
            try mounts.append(allocator, args[i]);
            continue;
        }
        try command_args.append(allocator, arg);
    }

    options.command_args = try command_args.toOwnedSlice(allocator);
    errdefer allocator.free(options.command_args);
    options.mounts = try mounts.toOwnedSlice(allocator);
    return options;
}

const UsageTarget = enum { stdout, stderr };

fn usage(io: std.Io, target: UsageTarget) !void {
    const text =
        \\USAGE: tinyarm [options] [--] [COMMAND] [ARG...]
        \\
        \\Options:
        \\  -entrypoint <command>      entrypoint command
        \\  -no-stdin                  disable stdin
        \\  -console-input <text>      scripted virtio-console stdin
        \\  -console-channel <n>       virtio-console channel for host stdin (default: 0)
        \\  -config <path>             TinyARM config path (default: /pack/config)
        \\  -inspect                   load pack and print Zig loader details
        \\  -net <mode>                enable networking (wsproxy/layers-net[=<host:port>], socket=listenfd=<fd>)
        \\  -mac <mac address>         VM MAC address (default: 02:00:00:00:00:01)
        \\  -external-bundle <address> external bundle mount passed to the guest
        \\  -mount <path>              bind host path into the guest container (the host
        \\                             root share, wasi0, is empty without -mount)
        \\  -direct                    run the command in a chroot, without runc (faster start;
        \\                             no container namespaces inside the VM)
        \\  -snapshot-save <file>      boot to init, save the machine to <file> and exit
        \\  -snapshot-warmup <command> with -snapshot-save: run <command> in the guest first,
        \\                             so its files are cached in the snapshot
        \\  -snapshot <file>           resume the machine saved in <file> instead of booting
        \\  -smp <n>                   emulate <n> cores, each on its own host thread (default: the
        \\                             config's `cpus`, 1 without, or what a resumed -snapshot
        \\                             has, which must match -smp)
        \\  -ram-file <file>           `virt` machine: keep guest RAM in <file>, mapped shared, for
        \\                             host programs that read the framebuffer or talk to the guest
        \\                             through memory (docs/VIRT.md)
        \\  -host-qos <class>          host thread class: default, interactive, initiated, utility,
        \\                             background (Darwin: background keeps to efficiency cores)
        \\  -jit / -no-jit             enable or disable JIT compilation (default: enabled)
        \\
    ;
    switch (target) {
        .stdout => try std.Io.File.stdout().writeStreamingAll(io, text),
        .stderr => try std.Io.File.stderr().writeStreamingAll(io, text),
    }
}

test "parse equals-form network flags" {
    const allocator = std.testing.allocator;
    const args = [_][:0]const u8{
        "tinyarm",
        "--net=socket=listenfd=4",
        "--mac=02:4c:88:a6:a1:2c",
    };
    const options = try parseArgs(allocator, &args);
    defer allocator.free(options.command_args);
    defer allocator.free(options.mounts);

    try std.testing.expectEqualStrings("socket=listenfd=4", options.net.?);
    try std.testing.expectEqualStrings("02:4c:88:a6:a1:2c", options.mac.?);
    try std.testing.expectEqual(@as(usize, 0), options.command_args.len);
}

test "WASI cwd fd shifts only for listenfd 3 socket networking" {
    try std.testing.expectEqual(@as(std.Io.Dir.Handle, 3), wasiCwdFdForNetworkMode(null));
    try std.testing.expectEqual(@as(std.Io.Dir.Handle, 3), wasiCwdFdForNetworkMode("none"));
    try std.testing.expectEqual(@as(std.Io.Dir.Handle, 3), wasiCwdFdForNetworkMode("wsproxy=127.0.0.1:8888"));
    try std.testing.expectEqual(@as(std.Io.Dir.Handle, 4), wasiCwdFdForNetworkMode("socket"));
    try std.testing.expectEqual(@as(std.Io.Dir.Handle, 4), wasiCwdFdForNetworkMode("socket=listenfd=3"));
    try std.testing.expectEqual(@as(std.Io.Dir.Handle, 3), wasiCwdFdForNetworkMode("socket=listenfd=4"));
}
