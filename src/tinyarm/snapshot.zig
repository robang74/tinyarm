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
//! into a build of tinyarm that lays them out alike and knows the format of the
//! rest: one that has the file's id in its list (`loaded_formats`). Released ids
//! stay the same from version to version (`released_ids`). And it only loads with
//! the same guest pack (`pack_identity`, computed by the embedder). Host resources (block device
//! files, open 9p files) are reopened by path on restore. A NIC's backend
//! (the proxy connection) is not captured: it connects afresh on resume.
const std = @import("std");
const builtin = @import("builtin");
const aarch64_cpu = @import("aarch64_cpu.zig");
const host_clock = @import("host_clock.zig");
const boot = @import("boot.zig");
const devmod = @import("devices.zig");
const virtio_runtime = @import("virtio_runtime.zig");
const gicv3 = @import("gicv3.zig");
const virt = @import("virt.zig");
const host_device = @import("host_device.zig");
const memory = @import("memory.zig");
const smp = @import("smp.zig");
const cpu_profile_options = @import("cpu_profile_options");
const wasm_jit = @import("wasm_jit/runtime.zig");
const arm64_jit = @import("arm64_jit/runtime.zig");
const x86_jit = @import("x86_jit/runtime.zig");

pub const magic = "TASNAP01".*;
/// Packed sparse RAM snapshot format used on WebAssembly (OPFS files are not
/// guaranteed sparse on all browser filesystems and Wasm cannot mmap files).
pub const sparse_magic = "TASNAP02".*;
pub const header_size = 4096;
/// RAM offset alignment: a multiple of every host page size, so it can be mapped.
pub const ram_alignment = 64 * 1024;
/// Page granularity for packed sparse RAM runs (matches Linux guest 4 KiB pages).
const sparse_page_size = 4096;
const sparse_write_size = 4 << 20;

const is_wasm = builtin.target.cpu.arch.isWasm();
pub const supported = true;

fn hostPath(path: []const u8) []const u8 {
    if (builtin.target.os.tag != .wasi) return path;
    if (path.len == 0 or path[0] != '/') return path;
    const relative = path[1..];
    return if (relative.len == 0) "." else relative;
}

pub const Header = extern struct {
    magic: [8]u8,
    layout_hash: u64,
    pack_identity: u64,
    ram_size: u64,
    ram_offset: u64,
    blob_offset: u64,
    blob_len: u64,
};

/// The format that `save` writes. Any change that a running guest or the file can
/// notice takes the next number: docs/DEVELOPMENT.md, "Saved Machines".
///
/// 2: 16 console channels and a 128-line GIC (was 8 consoles, 64 lines).
/// 3: multi-core machines (core count, every core, GICv3).
/// 4: consoles and the multiport console from the config, its port state.
/// 5: which file a 9p fid had open (its inode number), and whether the guest
/// deleted it. No version was released with it.
/// 6: what a copy of that file looks like (its size and time), and which folder
/// the share was. And the boot core of a multi-core machine may be off.
pub const machine_format = 6;

/// The format of the `virt` machine's files, a count of its own: what the two machines
/// have in common may change for one of them only. 1: the first.
///
/// Not in a release yet, so its ids are not in a table that the build checks. The release
/// that has it needs one, as `released_ids`.
pub const virt_format = 1;
const loaded_virt_formats = [_]LoadedFormat{.{ .format = virt_format, .id = virtLayoutHash(virt_format) }};

/// The machines whose files this build tells apart (`machine` in the config).
pub const Kind = enum { linux, virt };

fn formatsOf(kind: Kind) []const LoadedFormat {
    return switch (kind) {
        .linux => &loaded_formats,
        .virt => &loaded_virt_formats,
    };
}

/// The builds whose saved types are laid out differently. The mode, the CPU model and
/// the C library do not matter, nor does the system: `arm64_jit` is macOS and Linux.
const BuildKind = enum {
    /// `zig build web`: 32 bit, threads, the browser JIT.
    web,
    /// 64 bit without JIT, arm64 and x86-64: iOS, and -Djit=false.
    no_jit,
    arm64_jit,
    x86_64_jit,
};

const ReleasedIds = struct { format: u32, web: u64, no_jit: u64, arm64_jit: u64, x86_64_jit: u64 };

/// The formats that this version loads, the one that `save` writes first, with the id
/// that a file of each has (`layoutHash`). A build that gives other ids does not
/// compile (`checkReleasedIds`): sessions that people have saved would be lost.
///
/// A row goes only when its machines must not go on here (docs/DEVELOPMENT.md), and
/// with it all the older ones: a machine of format 4 that was resumed and saved again
/// is a file of format 6.
const released_ids = [_]ReleasedIds{
    .{
        .format = machine_format,
        .web = 0x2f42b1a221520cdf,
        .no_jit = 0x95c903839569499f,
        .arm64_jit = 0x21c5b4a3da87ccd8,
        .x86_64_jit = 0xde4cc12a8fa13f28,
    },
    .{ // v1.7.10 to v1.7.14
        .format = 4,
        .web = 0x9c59b3cda5b1f4e4,
        .no_jit = 0x764bfde29617053f,
        .arm64_jit = 0x7b6cacb301449bc3,
        .x86_64_jit = 0xd7ba298fca68c18d,
    },
};

/// Null: a build that is not in the table, for another system or with options that
/// change the saved types. Its files have ids too, but nobody watches over them.
const build_kind: ?BuildKind = kind: {
    if (!cpu_profile_options.decode_cache_enabled or cpu_profile_options.page_fast_slots_enabled) break :kind null;
    break :kind switch (builtin.target.os.tag) {
        .wasi => if (smp.is_wasm_smp and wasm_jit.enabled) .web else null,
        .linux, .macos, .ios => switch (builtin.target.cpu.arch) {
            .aarch64 => if (arm64_jit.enabled) .arm64_jit else .no_jit,
            .x86_64 => if (x86_jit.enabled) .x86_64_jit else .no_jit,
            else => null,
        },
        else => null,
    };
};

pub const LoadedFormat = struct { format: u32, id: u64 };

/// What `Snapshot.open` takes; `save` writes the first. A file with another id is
/// refused (SnapshotFromOtherBuild).
pub const loaded_formats = blk: {
    var formats: [released_ids.len]LoadedFormat = undefined;
    for (released_ids, &formats) |released, *loaded| loaded.* = .{ .format = released.format, .id = layoutHash(released.format) };
    break :blk formats;
};

comptime {
    checkReleasedIds();
    if (is_wasm) {
        asm (formatsSection("tinyarm.snapshots", &loaded_formats));
        asm (formatsSection("tinyarm.virt_snapshots", &loaded_virt_formats));
    }
}

fn checkReleasedIds() void {
    const kind = @tagName(build_kind orelse return);
    var changed: []const u8 = "";
    var is_new = true;
    for (released_ids, loaded_formats) |released, loaded| {
        const id = @field(released, kind);
        if (id == loaded.id) continue;
        if (id != 0) is_new = false;
        changed = changed ++ std.fmt.comptimePrint("\n    format {d}: .{s} = 0x{x:0>16}, and the table has 0x{x:0>16}", .{ loaded.format, kind, loaded.id, id });
    }
    if (changed.len == 0) return;
    if (is_new) @compileError("the id of a new format is missing in released_ids (src/tinyarm/snapshot.zig):" ++ changed ++
        "\nEach of these builds says one: zig build web, zig build lib -Djit=false, zig build lib -Dtarget=aarch64-linux, zig build lib -Dtarget=x86_64-linux");
    @compileError("machines that people have saved would not load any more, because the saved types have changed:" ++ changed ++
        \\
        \\Leave the table as it is, and
        \\  - for a counter, a cache or a setting of the engine, which the guest does not see: put the new field into
        \\    DecodedCacheStorage instead of Cpu. Each core reaches it as cpu.decoded_cache, and it is not saved.
        \\  - for a new register or other state of the guest: put it there too, raise machine_format, write it at the
        \\    end of the state (writeState) from that format on, and give it a value in files of the older ones.
        \\  - for another order, type or alignment of what is there: keep the old struct as a type that only the file
        \\    uses (SavedCpu), and copy it field by field when a machine is saved and restored.
        \\  - where a type of Zig's library has got another name: hash the old name (hashLayout).
        \\Only the ids of a format that no other machine than yours has seen may be replaced.
        \\More about it: docs/DEVELOPMENT.md, "Saved Machines".
    );
}

/// The section `tinyarm.snapshots` of the wasm: a line per format with its id and its
/// number, "9c59b3cda5b1f4e4 4". A page compares the 8 bytes at offset 8 of a file with
/// them (a little-endian number) and knows without a start whether this build takes it.
/// `tinyarm.virt_snapshots` has the ones of the `virt` machine.
fn formatsSection(comptime name: []const u8, comptime formats: []const LoadedFormat) []const u8 {
    var section: []const u8 = ".section .custom_section." ++ name ++ ",\"\",@\n";
    for (formats) |loaded| section = section ++ std.fmt.comptimePrint(".ascii \"{x:0>16} {d}\\n\"\n", .{ loaded.id, loaded.format });
    return section ++ ".text\n";
}

/// Everything besides the RAM that is saved as raw bytes.
pub const saved_types = .{
    aarch64_cpu.Cpu,
    boot.Layout,
    devmod.Htif,
    devmod.Plic,
    devmod.Gic,
    devmod.VirtioDevice,
    devmod.VirtioNotify,
    gicv3.CpuState,
    smp.Shared.SavedCore,
    virtio_runtime.PortsState,
};

/// The id of a file: its format and the shape of the saved types, so that one of a
/// build with other types is refused instead of misread.
fn layoutHash(comptime format: u32) u64 {
    @setEvalBranchQuota(1_000_000);
    var hasher = std.hash.Wyhash.init(0);
    // Machine topology that is not visible in the saved types: the limits on
    // consoles and ports (how many there are is in the config, part of the
    // pack identity) and GIC lines.
    hasher.update(std.fmt.comptimePrint("machine_format={d};max_consoles={d};max_ports={d};gic_irqs={d}", .{
        format,
        @import("config.zig").max_console_devices,
        @import("config.zig").max_ports,
        devmod.gic_max_irqs,
    }));
    for (saved_types) |T| hashLayout(&hasher, T);
    return hasher.final();
}

/// The same for the `virt` machine.
fn virtLayoutHash(comptime format: u32) u64 {
    @setEvalBranchQuota(1_000_000);
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.fmt.comptimePrint("virt_format={d};max_uarts={d};gic_irqs={d};host_queues={d}", .{
        format,
        @import("config.zig").max_uarts,
        devmod.gic_max_irqs,
        host_device.max_queues,
    }));
    for (saved_types) |T| hashLayout(&hasher, T);
    return hasher.final();
}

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

/// Everything but the RAM. `Snapshot.parse` and `restore` read it, and guest-view.txt
/// says where everything is.
pub fn writeState(io: std.Io, w: *std.Io.Writer, machine: Machine) !void {
    const cores: u32 = if (smpOf(machine)) |shared| shared.cpu_count else 1;
    try w.writeInt(u32, cores, .little);
    {
        // Only in the file: the machine may go on after the save.
        const last_ns = machine.cpu.timer_last_ns;
        defer machine.cpu.timer_last_ns = last_ns;
        machine.cpu.timer_last_ns = machine.cpu.snapshotTimerNs(io);
        try w.writeAll(std.mem.asBytes(machine.cpu));
    }
    if (smpOf(machine)) |shared| {
        for (1..cores) |index| {
            try w.writeAll(std.mem.asBytes(shared.cpus[index]));
            // SavedCore field by field: between them there is what the host's stack had.
            const core = shared.savedCore(@intCast(index));
            comptime std.debug.assert(@offsetOf(smp.Shared.SavedCore, "entry") == 8 and @offsetOf(smp.Shared.SavedCore, "context") == 16);
            try w.writeInt(u64, core.power, .little);
            try w.writeInt(u64, core.entry, .little);
            try w.writeInt(u64, core.context, .little);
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
    if (devices.virt_devices != null) try devices.writeVirtState(w);
}

/// Writes the machine to `path`. The header goes in last, so a file cut short
/// by a crash is rejected on open.
pub fn save(allocator: std.mem.Allocator, io: std.Io, path: []const u8, machine: Machine, pack_identity: u64) !SaveStats {
    var stats: SaveStats = .{};
    const t0 = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    if (!supported) return error.SnapshotUnsupported;
    const kind: Kind = if (machine.devices.virt_devices != null) .virt else .linux;
    const id = formatsOf(kind)[0].id;
    var blob: std.Io.Writer.Allocating = .init(allocator);
    defer blob.deinit();
    try writeState(io, &blob.writer, machine);
    const state = blob.written();
    const t1 = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    stats.state_ns = @intCast(t1 - t0);

    const ram = machine.image.ram;
    const ram_offset = std.mem.alignForward(u64, header_size + state.len, ram_alignment);
    stats.ram_bytes = ram.len;
    const rel_path = hostPath(path);
    if (comptime is_wasm) {
        var fresh = try std.Io.Dir.cwd().createFile(io, rel_path, .{ .truncate = true });
        defer fresh.close(io);
        const zero: [@sizeOf(Header)]u8 = @splat(0);
        try fresh.writePositionalAll(io, &zero, 0);
        try fresh.writePositionalAll(io, state, header_size);
        try writeRamSparse(io, fresh, ram, ram_offset, &stats);
        try writeHeader(io, fresh, sparse_magic, id, pack_identity, ram.len, ram_offset, state.len);
        stats.ram_ns = @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds() - t1);
        return stats;
    }
    const file = try saveOverSource(allocator, io, rel_path, machine.image, state, ram_offset, &stats) orelse fresh: {
        var fresh = try std.Io.Dir.cwd().createFile(io, rel_path, .{ .truncate = true });
        errdefer fresh.close(io);
        try fresh.setLength(io, ram_offset + ram.len);
        try fresh.writePositionalAll(io, state, header_size);
        try writeRam(allocator, io, fresh, ram, ram_offset, machine.image.ram_mapped, &stats);
        break :fresh fresh;
    };
    defer file.close(io);
    try writeHeader(io, file, magic, id, pack_identity, ram.len, ram_offset, state.len);
    stats.ram_ns = @intCast(std.Io.Timestamp.now(io, .awake).toNanoseconds() - t1);
    return stats;
}

fn writeHeader(io: std.Io, file: std.Io.File, file_magic: [8]u8, id: u64, pack_identity: u64, ram_size: u64, ram_offset: u64, blob_len: u64) !void {
    const header: Header = .{
        .magic = file_magic,
        .layout_hash = id,
        .pack_identity = pack_identity,
        .ram_size = ram_size,
        .ram_offset = ram_offset,
        .blob_offset = header_size,
        .blob_len = blob_len,
    };
    try file.writePositionalAll(io, std.mem.asBytes(&header), 0);
}

fn writeRamSparse(io: std.Io, file: std.Io.File, ram: []const u8, ram_offset: u64, stats: *SaveStats) !void {
    var file_pos: u64 = ram_offset;
    var run_start: ?usize = null;
    var at: usize = 0;
    stats.pages_read = ram.len / std.heap.pageSize();
    while (at < ram.len) : (at += sparse_page_size) {
        const end = @min(at + sparse_page_size, ram.len);
        const keep = !isZero(@alignCast(ram[at..end]));
        if (keep) {
            if (run_start == null) run_start = at;
        } else if (run_start) |start| {
            file_pos = try writeSparseRun(io, file, file_pos, start, ram[start..at], stats);
            run_start = null;
        }
    }
    if (run_start) |start| {
        file_pos = try writeSparseRun(io, file, file_pos, start, ram[start..], stats);
    }
    const sentinel: [16]u8 = @splat(0);
    try file.writePositionalAll(io, &sentinel, file_pos);
    file_pos += sentinel.len;
    try file.setLength(io, file_pos);
}

fn writeSparseRun(io: std.Io, file: std.Io.File, file_pos: u64, ram_off: usize, bytes: []const u8, stats: *SaveStats) !u64 {
    var hdr: [16]u8 = undefined;
    std.mem.writeInt(u64, hdr[0..8], @intCast(ram_off), .little);
    std.mem.writeInt(u64, hdr[8..16], @intCast(bytes.len), .little);
    try file.writePositionalAll(io, &hdr, file_pos);
    // The page copies what it is given before it writes it.
    var at: usize = 0;
    while (at < bytes.len) : (at += sparse_write_size) {
        try file.writePositionalAll(io, bytes[at..@min(at + sparse_write_size, bytes.len)], file_pos + hdr.len + at);
        stats.writes += 1;
    }
    stats.bytes_written += hdr.len + bytes.len;
    stats.writes += 1;
    return file_pos + hdr.len + bytes.len;
}

fn readRamSparse(io: std.Io, file: std.Io.File, ram_offset: u64, ram: []u8) !void {
    const file_len = try file.length(io);
    var file_pos: u64 = ram_offset;
    while (true) {
        if (file_pos + 16 > file_len) return error.SnapshotTruncated;
        var hdr: [16]u8 = undefined;
        if (try file.readPositionalAll(io, &hdr, file_pos) != hdr.len) return error.SnapshotTruncated;
        file_pos += hdr.len;
        const run_off = std.mem.readInt(u64, hdr[0..8], .little);
        const run_len = std.mem.readInt(u64, hdr[8..16], .little);
        if (run_off == 0 and run_len == 0) return;
        if (run_len == 0 or run_off > ram.len or run_len > ram.len - run_off) return error.SnapshotCorrupt;
        if (file_pos + run_len > file_len) return error.SnapshotTruncated;
        const dst = ram[@intCast(run_off)..][0..@intCast(run_len)];
        if (try file.readPositionalAll(io, dst, file_pos) != dst.len) return error.SnapshotTruncated;
        file_pos += run_len;
    }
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

fn formatOf(kind: Kind, id: u64) ?u32 {
    return for (formatsOf(kind)) |loaded| {
        if (loaded.id == id) break loaded.format;
    } else null;
}

fn isMagic(bytes: [8]u8) bool {
    return std.mem.eql(u8, &bytes, &magic) or std.mem.eql(u8, &bytes, &sparse_magic);
}

/// Whether the file at `path` is of a format that this build loads. `Snapshot.open` may
/// still refuse it, for its pack or because it is damaged.
pub fn loads(io: std.Io, path: []const u8) !bool {
    const file = try std.Io.Dir.cwd().openFile(io, hostPath(path), .{ .mode = .read_only });
    defer file.close(io);
    var header: Header = undefined;
    if (try file.readPositionalAll(io, std.mem.asBytes(&header), 0) != @sizeOf(Header)) return error.SnapshotTruncated;
    if (!isMagic(header.magic)) return error.NotASnapshot;
    return formatOf(.linux, header.layout_hash) != null or formatOf(.virt, header.layout_hash) != null;
}

/// An opened snapshot: the header and state are read; RAM is mapped by
/// `loadImage`, and `restore` loads the rest into a freshly built machine.
pub const Snapshot = struct {
    file: std.Io.File,
    header: Header,
    kind: Kind,
    /// One that the build loads for this kind of machine.
    format: u32,
    is_sparse: bool,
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
        return openKind(allocator, io, path, .linux, pack_identity);
    }

    pub fn openKind(allocator: std.mem.Allocator, io: std.Io, path: []const u8, kind: Kind, pack_identity: u64) !Snapshot {
        if (!supported) return error.SnapshotUnsupported;
        var file = try std.Io.Dir.cwd().openFile(io, hostPath(path), .{ .mode = .read_only });
        errdefer file.close(io);
        var header: Header = undefined;
        if (try file.readPositionalAll(io, std.mem.asBytes(&header), 0) != @sizeOf(Header)) return error.SnapshotTruncated;
        if (!isMagic(header.magic)) return error.NotASnapshot;
        const format = formatOf(kind, header.layout_hash) orelse return error.SnapshotFromOtherBuild;
        if (header.pack_identity != pack_identity) return error.SnapshotFromOtherPack;
        if (header.ram_offset % ram_alignment != 0) return error.SnapshotCorrupt;
        const blob = try allocator.alloc(u8, std.math.cast(usize, header.blob_len) orelse return error.SnapshotCorrupt);
        errdefer allocator.free(blob);
        if (try file.readPositionalAll(io, blob, header.blob_offset) != blob.len) return error.SnapshotTruncated;
        return .{ .file = file, .header = header, .kind = kind, .format = format, .is_sparse = std.mem.eql(u8, &header.magic, &sparse_magic), .blob = blob, .parts = try parse(kind, blob) };
    }

    pub fn close(self: *Snapshot, allocator: std.mem.Allocator, io: std.Io) void {
        self.file.close(io);
        allocator.free(self.blob);
    }

    fn parse(kind: Kind, blob: []const u8) !Parts {
        var r: std.Io.Reader = .fixed(blob);
        var parts: Parts = undefined;
        parts.cores = try r.takeInt(u32, .little);
        if (parts.cores < 1 or parts.cores > smp.max_cpus) return error.SnapshotCorrupt;
        parts.cpu = try r.take(@sizeOf(aarch64_cpu.Cpu));
        parts.secondaries = try r.take((parts.cores - 1) * (@sizeOf(aarch64_cpu.Cpu) + @sizeOf(smp.Shared.SavedCore)));
        parts.gic3 = if (parts.cores > 1 or kind == .virt) try r.take(gicv3.Gic3.stateSize(parts.cores)) else &.{};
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

    /// Guest memory: low RAM copied from the snapshot; main RAM restored from
    /// packed sparse runs (TASNAP02 / Wasm) or mapped copy-on-write (TASNAP01 native).
    pub fn loadImage(self: *Snapshot, allocator: std.mem.Allocator, io: std.Io) !boot.LoadedImage {
        return self.loadImageInto(allocator, io, self.header.ram_size, null);
    }

    /// `ram_size`: the `virt` machine may have more than the one that was saved. Its guest
    /// finds zeros there, and does not know of it unless somebody tells it.
    /// `ram_file`: keeps the RAM, as in boot.loadVirtImages.
    pub fn loadImageInto(self: *Snapshot, allocator: std.mem.Allocator, io: std.Io, ram_size: u64, ram_file: ?std.posix.fd_t) !boot.LoadedImage {
        var layout: boot.Layout = undefined;
        @memcpy(std.mem.asBytes(&layout), self.parts.layout);
        if (layout.ram_size != self.header.ram_size) return error.SnapshotCorrupt;
        const low_ram = try allocator.alignedAlloc(u8, .@"16", self.parts.low_ram.len);
        errdefer allocator.free(low_ram);
        @memcpy(low_ram, self.parts.low_ram);
        const ram_len = std.math.cast(usize, self.header.ram_size) orelse return error.SnapshotCorrupt;
        if (ram_size != self.header.ram_size or ram_file != null) {
            if (self.kind != .virt or ram_size < self.header.ram_size) return error.SnapshotRamSizeMismatch;
            const new_len = std.math.cast(usize, ram_size) orelse return error.RamTooLarge;
            const ram = if (ram_file) |fd| blk: {
                if (comptime is_wasm) return error.RamFileUnsupported;
                break :blk try std.posix.mmap(null, new_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
            } else try boot.allocGuestRam(new_len);
            if (self.is_sparse) {
                try readRamSparse(io, self.file, self.header.ram_offset, ram[0..ram_len]);
            } else if (try self.file.readPositionalAll(io, ram[0..ram_len], self.header.ram_offset) != ram_len) return error.SnapshotTruncated;
            layout.ram_size = ram_size;
            return .{ .ram = ram, .low_ram = low_ram, .layout = layout, .ram_mapped = ram_file != null };
        }
        if (self.is_sparse) {
            const ram = try boot.allocGuestRam(ram_len);
            errdefer boot.freeGuestRam(ram);
            try readRamSparse(io, self.file, self.header.ram_offset, ram);
            return .{
                .ram = ram,
                .low_ram = low_ram,
                .layout = layout,
                .ram_mapped = false,
                .ram_source = null,
            };
        }
        if (try self.file.length(io) < self.header.ram_offset + ram_len) return error.SnapshotTruncated;
        if (comptime is_wasm) {
            const ram = try boot.allocGuestRam(ram_len);
            errdefer boot.freeGuestRam(ram);
            if (try self.file.readPositionalAll(io, ram, self.header.ram_offset) != ram.len) return error.SnapshotTruncated;
            return .{
                .ram = ram,
                .low_ram = low_ram,
                .layout = layout,
                .ram_mapped = false,
                .ram_source = null,
            };
        }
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
        // The `virt` machine's guest brings its own list of cores, and some of them may be
        // off: it can go on with fewer or more of them.
        if (machine_cores != parts.cores and self.kind != .virt) return error.SnapshotCoreCountMismatch;
        try machine.cpu.restoreSnapshotBytes(parts.cpu);
        machine.cpu.rebaseTimer(host_clock.awakeNs(io));
        if (smpOf(machine)) |shared| {
            var saved: [smp.max_cpus]smp.Shared.SavedCore = @splat(.{ .power = @backingInt(smp.PowerState.off), .entry = 0, .context = 0 });
            saved[0] = .{ .power = @backingInt(smp.PowerState.on), .entry = 0, .context = 0 };
            var r: std.Io.Reader = .fixed(parts.secondaries);
            for (1..parts.cores) |index| {
                const cpu_bytes = try r.take(@sizeOf(aarch64_cpu.Cpu));
                @memcpy(std.mem.asBytes(&saved[index]), try r.take(@sizeOf(smp.Shared.SavedCore)));
                if (index < machine_cores) {
                    try shared.cpus[index].restoreSnapshotBytes(cpu_bytes);
                } else if (saved[index].power != @backingInt(smp.PowerState.off)) return error.SnapshotCoreCountMismatch;
            }
            try shared.afterRestore(saved[0..machine_cores]);
            try shared.gic.readState(parts.cores, parts.gic3);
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
        try machine.runtime.readSnapshot(&r, self.kind == .virt or self.format > 4);
        if (devices.virt_devices != null) try devices.readVirtState(&r);
    }
};

test "packed sparse RAM roundtrip preserves non-zero runs and holes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(io, "sparse.bin", .{ .read = true, .truncate = true });
    defer file.close(io);

    const ram_len: usize = 128 * 1024;
    const src = try allocator.alignedAlloc(u8, .@"8", ram_len);
    defer allocator.free(src);
    @memset(src, 0);
    // Run 1: two contiguous 4 KiB pages at offset 4 KiB
    @memset(src[4096..12288], 0xAB);
    // Run 2: single byte inside page at 96 KiB
    src[96 * 1024 + 17] = 0x42;

    var stats: SaveStats = .{};
    try writeRamSparse(io, file, src, ram_alignment, &stats);
    try std.testing.expectEqual(@as(u64, 4), stats.writes); // 2 runs * (hdr + data)
    try std.testing.expectEqual(@as(u64, 2 * 16 + 8192 + 4096), stats.bytes_written);

    const dst = try allocator.alignedAlloc(u8, .@"8", ram_len);
    defer allocator.free(dst);
    @memset(dst, 0);
    try readRamSparse(io, file, ram_alignment, dst);
    try std.testing.expectEqualSlices(u8, src, dst);
}

/// A machine without a guest, for tests.
pub const TestMachine = struct {
    cpu: aarch64_cpu.Cpu,
    bus: devmod.DeviceBus,
    mem: memory.MachineMemory,
    runtime: virtio_runtime.Runtime,
    machine: Machine,

    pub fn init(self: *TestMachine, cores: u32, image: boot.LoadedImage) !void {
        const allocator = std.testing.allocator;
        const io = std.testing.io;
        self.bus = try .init(allocator, &.{}, &.{});
        errdefer self.bus.deinit(allocator);
        self.mem = .{ .low_ram = image.low_ram, .ram = image.ram, .devices = &self.bus };
        self.runtime = try .init(allocator, io, &.{}, null, &.{}, .{});
        errdefer self.runtime.deinit();
        self.cpu = try .initWithAllocator(allocator, boot.ram_base_addr, 0);
        errdefer self.cpu.deinit();
        self.machine = .{
            .cpu = &self.cpu,
            .smp = if (cores > 1) try smp.Shared.create(allocator, io, cores, &self.cpu, &self.mem, &self.bus) else null,
            .image = image,
            .devices = &self.bus,
            .runtime = &self.runtime,
        };
    }

    pub fn deinit(self: *TestMachine) void {
        if (self.machine.smp) |shared| shared.destroy();
        self.cpu.deinit();
        self.runtime.deinit();
        self.bus.deinit(std.testing.allocator);
    }

    pub fn imageOf(ram: []align(std.heap.page_size_min) u8) boot.LoadedImage {
        return .{ .ram = ram, .low_ram = &.{}, .layout = .{
            .ram_size = ram.len,
            .kernel_offset = 0,
            .kernel_addr = 0,
            .kernel_size = 0,
            .initrd_offset = 0,
            .initrd_addr = 0,
            .initrd_size = 0,
            .fdt_addr = 0,
            .virtio_count = 0,
        } };
    }

    /// The counter when the boot core last looked at the clock.
    fn counterThen(cpu: *const aarch64_cpu.Cpu) u64 {
        return cpu.timer_start_insn + @as(u64, @intCast((cpu.timer_last_ns - cpu.timer_start_ns) >> 4));
    }
};

test "a snapshot of another machine format is loaded if it is a known one, and refused otherwise" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "session.snap" });
    defer allocator.free(path);
    const ram = try allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), 1 << 20);
    defer allocator.free(ram);
    @memset(ram, 0);
    const image = TestMachine.imageOf(ram);

    var saved: TestMachine = undefined;
    try saved.init(1, image);
    defer saved.deinit();
    saved.runtime.console.init_str_pos = 7;
    _ = try save(allocator, io, path, saved.machine, 7);

    // Without 9p fids the state of formats 4 and 6 is the same.
    const Case = struct { hash: u64, format: ?u32 };
    for ([_]Case{
        .{ .hash = comptime layoutHash(6), .format = 6 },
        .{ .hash = comptime layoutHash(4), .format = 4 },
        .{ .hash = comptime layoutHash(3), .format = null },
        .{ .hash = comptime layoutHash(5), .format = null },
        .{ .hash = comptime layoutHash(7), .format = null },
        .{ .hash = comptime layoutHash(6) +% 1, .format = null },
        .{ .hash = 0, .format = null },
    }) |case| {
        const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.writePositionalAll(io, std.mem.asBytes(&case.hash), @offsetOf(Header, "layout_hash"));
        try std.testing.expectEqual(case.format != null, try loads(io, path));
        try std.testing.expectError(if (case.format == null) error.SnapshotFromOtherBuild else error.SnapshotFromOtherPack, Snapshot.open(allocator, io, path, 8));
        const format = case.format orelse {
            try std.testing.expectError(error.SnapshotFromOtherBuild, Snapshot.open(allocator, io, path, 7));
            continue;
        };
        var snapshot = try Snapshot.open(allocator, io, path, 7);
        defer snapshot.close(allocator, io);
        try std.testing.expectEqual(format, snapshot.format);
        var restored: TestMachine = undefined;
        try restored.init(1, image);
        defer restored.deinit();
        try snapshot.restore(io, restored.machine);
        try std.testing.expectEqual(@as(u8, 7), restored.runtime.console.init_str_pos);
    }

    const other = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "other" });
    defer allocator.free(other);
    try std.testing.expectError(error.FileNotFound, loads(io, other));
    for ([_]struct { []const u8, anyerror }{
        .{ "", error.SnapshotTruncated },
        .{ "TASNAP01", error.SnapshotTruncated },
        .{ "This is a text, and it is longer than the header of a snapshot.\n", error.NotASnapshot },
        // A save that was cut short.
        .{ &@as([header_size]u8, @splat(0)), error.NotASnapshot },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = case[0] });
        try std.testing.expectError(case[1], loads(io, other));
    }
}

test "the counter of a restored machine is not behind any that the saved one gave its guest" {
    if (comptime !smp.enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "session.snap" });
    defer allocator.free(path);
    const ram = try allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), 1 << 20);
    defer allocator.free(ram);
    @memset(ram, 0);
    const image = TestMachine.imageOf(ram);

    for ([_]u64{ 0, 500_000 }) |ahead| {
        var saved: TestMachine = undefined;
        try saved.init(2, image);
        defer saved.deinit();
        // The boot core looks at the clock, and then the other one goes on for a while.
        saved.cpu.updateTimer(io);
        const shared = saved.machine.smp.?;
        try shared.afterRestore(&.{ shared.savedCore(0), shared.savedCore(0) });
        var given: u64 = 0;
        while (given < TestMachine.counterThen(&saved.cpu) + 1000) given = shared.cpus[1].genericTimerCounter();
        // In a browser it may be ahead of the clock.
        given += ahead;
        if (ahead != 0) shared.timer_max_ticks.store(given, .seq_cst);
        const last_ns = saved.cpu.timer_last_ns;
        _ = try save(allocator, io, path, saved.machine, 7);
        try std.testing.expectEqual(last_ns, saved.cpu.timer_last_ns);

        var snapshot = try Snapshot.open(allocator, io, path, 7);
        defer snapshot.close(allocator, io);
        var restored: TestMachine = undefined;
        try restored.init(2, image);
        defer restored.deinit();
        try snapshot.restore(io, restored.machine);
        try std.testing.expect(TestMachine.counterThen(&restored.cpu) >= given);
        for (restored.machine.smp.?.cpus[0..2]) |cpu| try std.testing.expect(cpu.genericTimerCounter() >= given);
    }
}
