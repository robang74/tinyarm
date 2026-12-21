//! Machine snapshots: save a running VM to a file and resume it later, in a
//! new process, without booting again.
//!
//! File layout (little-endian):
//!
//!   0          Header (one 4 KB page)
//!   4096       state blob: core count, each core's Cpu (and on multi-core
//!              machines its power state and the GICv3), boot layout,
//!              device state, low RAM, runtime
//!   ram_offset guest RAM, ram_size bytes, 64 KB aligned
//!
//! RAM is a full-size image written sparsely: pages the guest never touched
//! (or that are all zero) stay holes, so the file is as big as the guest's
//! working set on disk. Restoring maps it copy-on-write, so a resumed VM
//! faults in only the pages it reads and never writes to the file.
//!
//! Saving a machine whose RAM is mapped from a snapshot (on Darwin) clones
//! that file (APFS: no data copied) and writes only the pages the guest
//! changed since, which mincore tells apart: a page written through the
//! private mapping is copied out of the file. The rest is already there.
//!
//! The Cpu and device state are stored as raw bytes, so a snapshot only loads
//! into the same tinyarm build layout (`layout_hash`) and the same guest pack
//! (`pack_identity`, computed by the embedder). Host resources (block device
//! files, open 9p files) are reopened by path on restore. A NIC's backend
//! (the proxy connection) is not captured: it connects afresh on resume.
const std = @import("std");
const builtin = @import("builtin");
const aarch64_cpu = @import("aarch64_cpu.zig");
const boot = @import("boot.zig");
const devmod = @import("devices.zig");
const virtio_runtime = @import("virtio_runtime.zig");
const gicv3 = @import("gicv3.zig");
const smp = @import("smp.zig");

const magic = "TASNAP01".*;
const header_size = 4096;
/// RAM offset alignment: a multiple of every host page size, so it can be mapped.
const ram_alignment = 64 * 1024;

pub const supported = !builtin.target.cpu.arch.isWasm();

const Header = extern struct {
    magic: [8]u8,
    layout_hash: u64,
    pack_identity: u64,
    ram_size: u64,
    ram_offset: u64,
    blob_offset: u64,
    blob_len: u64,
};

/// 2: 16 console channels and a 128-line GIC (was 8 consoles, 64 lines).
/// 3: multi-core machines (core count, every core, GICv3).
/// 4: consoles and the multiport console from the config, its port state.
const machine_format = 4;

/// Changes whenever the raw-saved types change shape, so a snapshot from
/// another build is rejected instead of misread.
pub const layout_hash: u64 = blk: {
    @setEvalBranchQuota(1_000_000);
    var hasher = std.hash.Wyhash.init(0);
    // Machine topology that is not visible in the saved types: the limits on
    // consoles and ports (how many there are is in the config, part of the
    // pack identity) and GIC lines. Bumping
    // `machine_format` rejects every older snapshot (SnapshotFromOtherBuild).
    hasher.update(std.fmt.comptimePrint("machine_format={d};max_consoles={d};max_ports={d};gic_irqs={d}", .{
        machine_format,
        @import("config.zig").max_console_devices,
        @import("config.zig").max_ports,
        devmod.gic_max_irqs,
    }));
    hashLayout(&hasher, aarch64_cpu.Cpu);
    hashLayout(&hasher, boot.Layout);
    hashLayout(&hasher, devmod.Htif);
    hashLayout(&hasher, devmod.Plic);
    hashLayout(&hasher, devmod.Gic);
    hashLayout(&hasher, devmod.VirtioDevice);
    hashLayout(&hasher, devmod.VirtioNotify);
    hashLayout(&hasher, gicv3.CpuState);
    hashLayout(&hasher, smp.Shared.SavedCore);
    hashLayout(&hasher, virtio_runtime.PortsState);
    break :blk hasher.final();
};

fn hashLayout(hasher: *std.hash.Wyhash, comptime T: type) void {
    hasher.update(@typeName(T));
    hasher.update(std.mem.asBytes(&@as(u64, @sizeOf(T))));
    switch (@typeInfo(T)) {
        .@"struct" => |info| for (info.field_names, info.field_types) |name, field_type| {
            hasher.update(name);
            if (info.layout != .@"packed") hasher.update(std.mem.asBytes(&@as(u64, @offsetOf(T, name))));
            hashLayout(hasher, field_type);
        },
        .array => |info| hashLayout(hasher, info.child),
        .optional => |info| hashLayout(hasher, info.child),
        else => {},
    }
}

/// Device state is saved as raw bytes, so it must not hold host pointers.
fn assertPlainData(comptime T: type) void {
    switch (@typeInfo(T)) {
        .pointer => @compileError("snapshot: " ++ @typeName(T) ++ " is a pointer"),
        .@"struct" => |info| for (info.field_types) |field_type| assertPlainData(field_type),
        .array => |info| assertPlainData(info.child),
        .optional => |info| assertPlainData(info.child),
        .@"union" => |info| for (info.field_types) |field_type| assertPlainData(field_type),
        else => {},
    }
}

comptime {
    assertPlainData(boot.Layout);
    assertPlainData(devmod.Htif);
    assertPlainData(devmod.Plic);
    assertPlainData(devmod.Gic);
    assertPlainData(devmod.VirtioDevice);
    assertPlainData(devmod.VirtioNotify);
    assertPlainData(gicv3.CpuState);
    assertPlainData(virtio_runtime.PortsState);
}

/// The parts of a VM a snapshot covers.
pub const Machine = struct {
    cpu: *aarch64_cpu.Cpu,
    /// Multi-core machines: every core (cpu is the boot core) and the GICv3.
    /// The other cores must be paused (Shared.pauseOthers) while saving.
    smp: ?*smp.Shared = null,
    image: boot.LoadedImage,
    devices: *devmod.DeviceBus,
    runtime: *virtio_runtime.Runtime,
};

/// The machine's multi-core part; comptime null where multi-core is not built.
inline fn smpOf(machine: Machine) ?*smp.Shared {
    if (comptime !smp.enabled) return null;
    return machine.smp;
}

/// What a save did, for the embedder's log: where the time went.
pub const SaveStats = struct {
    ram_bytes: u64 = 0,
    /// RAM pages read (resident, or every page of RAM mapped from a snapshot).
    pages_read: u64 = 0,
    bytes_written: u64 = 0,
    writes: u64 = 0,
    state_ns: u64 = 0,
    ram_ns: u64 = 0,
};

/// Writes the machine to `path`. The header goes in last, so a file cut short
/// by a crash is rejected on open.
pub fn save(allocator: std.mem.Allocator, io: std.Io, path: []const u8, machine: Machine, pack_identity: u64) !SaveStats {
    var stats: SaveStats = .{};
    const t0 = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    if (!supported) return error.SnapshotUnsupported;
    // The `virt` machine's UARTs, clock and transports are not in the file.
    if (machine.devices.virt_devices != null) return error.SnapshotMachineUnsupported;
    var blob: std.Io.Writer.Allocating = .init(allocator);
    defer blob.deinit();
    const w = &blob.writer;
    const cores: u32 = if (smpOf(machine)) |shared| shared.cpu_count else 1;
    try w.writeInt(u32, cores, .little);
    try w.writeAll(std.mem.asBytes(machine.cpu));
    if (smpOf(machine)) |shared| {
        for (1..cores) |index| {
            try w.writeAll(std.mem.asBytes(shared.cpus[index]));
            try w.writeAll(std.mem.asBytes(&shared.savedCore(@intCast(index))));
        }
        try shared.gic.writeState(w);
    }
    try w.writeAll(std.mem.asBytes(&machine.image.layout));
    const devices = machine.devices;
    try w.writeAll(std.mem.asBytes(&devices.htif));
    try w.writeAll(std.mem.asBytes(&devices.plic));
    try w.writeAll(std.mem.asBytes(&devices.gic));
    try w.writeInt(u32, @intCast(devices.virtio.len), .little);
    try w.writeAll(std.mem.sliceAsBytes(devices.virtio));
    try w.writeAll(std.mem.asBytes(&devices.pending_notifies));
    try w.writeInt(u64, devices.pending_notify_head, .little);
    try w.writeInt(u64, devices.pending_notify_len, .little);
    try w.writeInt(u64, machine.image.low_ram.len, .little);
    try w.writeAll(machine.image.low_ram);
    try machine.runtime.writeSnapshot(w);
    const state = blob.written();
    const t1 = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    stats.state_ns = @intCast(t1 - t0);

    const ram = machine.image.ram;
    const ram_offset = std.mem.alignForward(u64, header_size + state.len, ram_alignment);
    stats.ram_bytes = ram.len;
    const file = try saveOverSource(allocator, io, path, machine.image, state, ram_offset, &stats) orelse fresh: {
        var fresh = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        errdefer fresh.close(io);
        try fresh.setLength(io, ram_offset + ram.len);
        try fresh.writePositionalAll(io, state, header_size);
        try writeRam(allocator, io, fresh, ram, ram_offset, machine.image.ram_mapped, &stats);
        break :fresh fresh;
    };
    defer file.close(io);
    try writeHeader(io, file, pack_identity, ram.len, ram_offset, state.len);
    stats.ram_ns = @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds() - t1);
    return stats;
}

fn writeHeader(io: std.Io, file: std.Io.File, pack_identity: u64, ram_size: u64, ram_offset: u64, blob_len: u64) !void {
    const header: Header = .{
        .magic = magic,
        .layout_hash = layout_hash,
        .pack_identity = pack_identity,
        .ram_size = ram_size,
        .ram_offset = ram_offset,
        .blob_offset = header_size,
        .blob_len = blob_len,
    };
    try file.writePositionalAll(io, std.mem.asBytes(&header), 0);
}

/// mincore bits of a page that is not the file's own: written through the
/// private mapping (modified; copied out of the file into an anonymous
/// object), or such a page compressed or paged out since.
const page_changed: u8 = 0x04 | 0x20 | 0x40 | 0x80; // MODIFIED | PAGED_OUT | COPIED | ANONYMOUS

extern "c" fn fclonefileat(src_fd: c_int, dst_dir_fd: c_int, dst: [*:0]const u8, flags: u32) c_int;
const at_fdcwd: c_int = -2;

/// RAM mapped from a snapshot (Darwin): clones that file to `path`, then
/// writes the state and only the pages the guest changed since. Returns the
/// file, its header still zero (the caller writes it last), or null where
/// this does not apply or the clone fails: then the caller writes the whole
/// file.
fn saveOverSource(allocator: std.mem.Allocator, io: std.Io, path: []const u8, image: boot.LoadedImage, state: []const u8, ram_offset: u64, stats: *SaveStats) !?std.Io.File {
    if (comptime !builtin.target.os.tag.isDarwin()) return null;
    const source = image.ram_source orelse return null;
    // The RAM must start where it does in the source: the clone keeps it there.
    if (source.ram_offset != ram_offset) return null;
    const page = std.heap.pageSize();
    const ram = image.ram;
    const vec = try allocator.alloc(u8, std.math.divCeil(usize, ram.len, page) catch unreachable);
    defer allocator.free(vec);
    std.posix.mincore(@alignCast(ram.ptr), ram.len, vec.ptr) catch return null;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    _ = std.c.unlink(path_z);
    if (fclonefileat(source.fd, at_fdcwd, path_z, 0) != 0) return null;
    var file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch |err| {
        _ = std.c.unlink(path_z);
        return err;
    };
    errdefer file.close(io);
    // The clone has the source's valid header: zero it first, so a save cut
    // short is rejected on open like any other.
    const zero: [@sizeOf(Header)]u8 = @splat(0);
    try file.writePositionalAll(io, &zero, 0);
    try file.writePositionalAll(io, state, header_size);
    var run_start: ?usize = null;
    var at: usize = 0;
    while (at < ram.len) : (at += page) {
        if (vec[at / page] & page_changed != 0) {
            if (run_start == null) run_start = at;
        } else if (run_start) |start| {
            try writeRun(io, file, ram[start..at], ram_offset + start, stats);
            run_start = null;
        }
    }
    if (run_start) |start| try writeRun(io, file, ram[start..], ram_offset + start, stats);
    return file;
}

fn writeRun(io: std.Io, file: std.Io.File, bytes: []const u8, at: u64, stats: *SaveStats) !void {
    try file.writePositionalAll(io, bytes, at);
    stats.pages_read += bytes.len / std.heap.pageSize();
    stats.bytes_written += bytes.len;
    stats.writes += 1;
}

/// Writes the RAM pages that hold data, coalescing runs into one write.
fn writeRam(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File, ram: []u8, offset: u64, ram_mapped: bool, stats: *SaveStats) !void {
    const page = std.heap.pageSize();
    // On Darwin, pages the guest never touched are not in the VM's address
    // space at all; skip them without reading (reading would allocate them).
    // mincore also reports compressed and paged-out pages, which still hold
    // data. Elsewhere, and for RAM mapped from a snapshot (its untouched pages
    // live in the file), every page is read.
    var resident: ?[]u8 = null;
    defer if (resident) |vec| allocator.free(vec);
    if (comptime builtin.target.os.tag.isDarwin()) {
        if (!ram_mapped) {
            const vec = try allocator.alloc(u8, std.math.divCeil(usize, ram.len, page) catch unreachable);
            std.posix.mincore(@alignCast(ram.ptr), ram.len, vec.ptr) catch {
                allocator.free(vec);
                return writeRamPages(io, file, ram, offset, page, null, stats);
            };
            resident = vec;
        }
    }
    return writeRamPages(io, file, ram, offset, page, resident, stats);
}

fn writeRamPages(io: std.Io, file: std.Io.File, ram: []u8, offset: u64, page: usize, resident: ?[]const u8, stats: *SaveStats) !void {
    var run_start: ?usize = null;
    var at: usize = 0;
    while (at < ram.len) : (at += page) {
        const end = @min(at + page, ram.len);
        const present = if (resident) |vec| vec[at / page] != 0 else true;
        if (present) stats.pages_read += 1;
        const keep = present and !isZero(@alignCast(ram[at..end]));
        if (keep) {
            if (run_start == null) run_start = at;
        } else if (run_start) |start| {
            try file.writePositionalAll(io, ram[start..at], offset + start);
            stats.bytes_written += at - start;
            stats.writes += 1;
            run_start = null;
        }
    }
    if (run_start) |start| {
        try file.writePositionalAll(io, ram[start..], offset + start);
        stats.bytes_written += ram.len - start;
        stats.writes += 1;
    }
}

fn isZero(bytes: []align(8) const u8) bool {
    var acc: u64 = 0;
    for (std.mem.bytesAsSlice(u64, bytes)) |word| acc |= word;
    return acc == 0;
}

/// An opened snapshot: the header and state are read; RAM is mapped by
/// `loadImage`, and `restore` loads the rest into a freshly built machine.
pub const Snapshot = struct {
    file: std.Io.File,
    header: Header,
    blob: []u8,
    parts: Parts,

    const Parts = struct {
        cores: u32,
        cpu: []const u8,
        /// cores - 1 entries: Cpu bytes and SavedCore of each other core.
        secondaries: []const u8,
        gic3: []const u8,
        layout: []const u8,
        htif: []const u8,
        plic: []const u8,
        gic: []const u8,
        virtio_count: u32,
        virtio: []const u8,
        pending_notifies: []const u8,
        pending_notify_head: u64,
        pending_notify_len: u64,
        low_ram: []const u8,
        runtime: []const u8,
    };

    pub fn open(allocator: std.mem.Allocator, io: std.Io, path: []const u8, pack_identity: u64) !Snapshot {
        if (!supported) return error.SnapshotUnsupported;
        var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
        errdefer file.close(io);
        var header: Header = undefined;
        if (try file.readPositionalAll(io, std.mem.asBytes(&header), 0) != @sizeOf(Header)) return error.SnapshotTruncated;
        if (!std.mem.eql(u8, &header.magic, &magic)) return error.NotASnapshot;
        if (header.layout_hash != layout_hash) return error.SnapshotFromOtherBuild;
        if (header.pack_identity != pack_identity) return error.SnapshotFromOtherPack;
        if (header.ram_offset % ram_alignment != 0) return error.SnapshotCorrupt;
        const blob = try allocator.alloc(u8, std.math.cast(usize, header.blob_len) orelse return error.SnapshotCorrupt);
        errdefer allocator.free(blob);
        if (try file.readPositionalAll(io, blob, header.blob_offset) != blob.len) return error.SnapshotTruncated;
        return .{ .file = file, .header = header, .blob = blob, .parts = try parse(blob) };
    }

    pub fn close(self: *Snapshot, allocator: std.mem.Allocator, io: std.Io) void {
        self.file.close(io);
        allocator.free(self.blob);
    }

    fn parse(blob: []const u8) !Parts {
        var r: std.Io.Reader = .fixed(blob);
        var parts: Parts = undefined;
        parts.cores = try r.takeInt(u32, .little);
        if (parts.cores < 1 or parts.cores > smp.max_cpus) return error.SnapshotCorrupt;
        parts.cpu = try r.take(@sizeOf(aarch64_cpu.Cpu));
        parts.secondaries = try r.take((parts.cores - 1) * (@sizeOf(aarch64_cpu.Cpu) + @sizeOf(smp.Shared.SavedCore)));
        parts.gic3 = if (parts.cores > 1) try r.take(gicv3.Gic3.stateSize(parts.cores)) else &.{};
        parts.layout = try r.take(@sizeOf(boot.Layout));
        parts.htif = try r.take(@sizeOf(devmod.Htif));
        parts.plic = try r.take(@sizeOf(devmod.Plic));
        parts.gic = try r.take(@sizeOf(devmod.Gic));
        parts.virtio_count = try r.takeInt(u32, .little);
        parts.virtio = try r.take(@as(usize, parts.virtio_count) * @sizeOf(devmod.VirtioDevice));
        parts.pending_notifies = try r.take(@sizeOf(@FieldType(devmod.DeviceBus, "pending_notifies")));
        parts.pending_notify_head = try r.takeInt(u64, .little);
        parts.pending_notify_len = try r.takeInt(u64, .little);
        parts.low_ram = try r.take(std.math.cast(usize, try r.takeInt(u64, .little)) orelse return error.SnapshotCorrupt);
        parts.runtime = r.buffered();
        return parts;
    }

    /// Guest memory: low RAM copied from the snapshot, main RAM mapped
    /// copy-on-write from the file.
    pub fn loadImage(self: *Snapshot, allocator: std.mem.Allocator, io: std.Io) !boot.LoadedImage {
        var layout: boot.Layout = undefined;
        @memcpy(std.mem.asBytes(&layout), self.parts.layout);
        if (layout.ram_size != self.header.ram_size) return error.SnapshotCorrupt;
        const low_ram = try allocator.dupe(u8, self.parts.low_ram);
        errdefer allocator.free(low_ram);
        const ram_len = std.math.cast(usize, self.header.ram_size) orelse return error.SnapshotCorrupt;
        if (try self.file.length(io) < self.header.ram_offset + ram_len) return error.SnapshotTruncated;
        if (comptime !supported) return error.SnapshotUnsupported;
        const ram = try std.posix.mmap(null, ram_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE }, self.file.handle, self.header.ram_offset);
        return .{
            .ram = ram,
            .low_ram = low_ram,
            .layout = layout,
            .ram_mapped = true,
            .ram_source = .{ .fd = self.file.handle, .ram_offset = self.header.ram_offset },
        };
    }

    /// Cores the saved machine has; a multi-core one restores into a
    /// machine with as many (Machine.smp).
    pub fn cores(self: *const Snapshot) u32 {
        return self.parts.cores;
    }

    /// Loads the CPU, device and runtime state into a machine built for the
    /// same pack (DeviceBus.init and Runtime.init as for a cold boot).
    pub fn restore(self: *Snapshot, io: std.Io, machine: Machine) !void {
        const parts = self.parts;
        const machine_cores: u32 = if (smpOf(machine)) |shared| shared.cpu_count else 1;
        if (machine_cores != parts.cores) return error.SnapshotCoreCountMismatch;
        try machine.cpu.restoreSnapshotBytes(parts.cpu);
        machine.cpu.rebaseTimer(std.Io.Timestamp.now(io, .awake).toNanoseconds());
        if (smpOf(machine)) |shared| {
            var saved: [smp.max_cpus]smp.Shared.SavedCore = undefined;
            saved[0] = .{ .power = @backingInt(smp.PowerState.on), .entry = 0, .context = 0 };
            var r: std.Io.Reader = .fixed(parts.secondaries);
            for (1..parts.cores) |index| {
                try shared.cpus[index].restoreSnapshotBytes(try r.take(@sizeOf(aarch64_cpu.Cpu)));
                @memcpy(std.mem.asBytes(&saved[index]), try r.take(@sizeOf(smp.Shared.SavedCore)));
            }
            try shared.afterRestore(saved[0..parts.cores]);
            try shared.gic.readState(parts.gic3);
        }
        const devices = machine.devices;
        if (parts.virtio_count != devices.virtio.len) return error.SnapshotDeviceMismatch;
        @memcpy(std.mem.asBytes(&devices.htif), parts.htif);
        @memcpy(std.mem.asBytes(&devices.plic), parts.plic);
        @memcpy(std.mem.asBytes(&devices.gic), parts.gic);
        @memcpy(std.mem.sliceAsBytes(devices.virtio), parts.virtio);
        @memcpy(std.mem.asBytes(&devices.pending_notifies), parts.pending_notifies);
        if (parts.pending_notify_head >= devices.pending_notifies.len or parts.pending_notify_len > devices.pending_notifies.len) return error.SnapshotCorrupt;
        devices.pending_notify_head = @intCast(parts.pending_notify_head);
        devices.pending_notify_len = @intCast(parts.pending_notify_len);
        var r: std.Io.Reader = .fixed(parts.runtime);
        try machine.runtime.readSnapshot(&r);
    }
};
