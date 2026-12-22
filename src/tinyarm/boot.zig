const std = @import("std");
const config = @import("config.zig");
const fdt = @import("fdt.zig");

pub const low_ram_size: u64 = 0x0001_0000;
pub const ram_base_addr: u64 = 0x4000_0000;
pub const kernel_text_offset: u64 = 0x0008_0000;
pub const kernel_load_addr: u64 = ram_base_addr + kernel_text_offset;
pub const initrd_align: u64 = 0x0020_0000;
pub const fdt_align: u64 = 0x0000_1000;
pub const fdt_reserve_size: u64 = 0x0002_0000;

pub const default_htif_base_addr: u64 = 0x0f00_0000;
pub const clint_base_addr: u64 = 0x0f10_0000;
pub const clint_size: u64 = 0x0001_0000;
pub const plic_base_addr: u64 = 0x0f20_0000;
pub const plic_size: u64 = 0x0001_0000;
pub const virtio_base_addr: u64 = 0x0a00_0000;
pub const virtio_size: u64 = 0x1000;
pub const virtio_irq: u32 = 16;
pub const gic_dist_base_addr: u64 = 0x0800_0000;
pub const gic_cpu_base_addr: u64 = 0x0801_0000;
/// GICv3 redistributors (SMP machines), 128 KiB per CPU, as on QEMU virt.
pub const gic_redist_base_addr: u64 = 0x080a_0000;
pub const arch_timer_freq: u32 = 62_500_000;
pub const devram_page_size: u64 = 4096;

pub const RuntimeDevices = struct {
    console_count: u8 = config.default_console_devices,
    /// Ports of the multiport console device (after the consoles); 0: none.
    port_count: u8 = 0,
    drive_count: u8 = 0,
    fs_count: u8 = 3,
    eth_count: u8 = 0,
    /// CPUs in the device tree; more than one selects the GICv3.
    cpu_count: u8 = 1,

    pub fn fromConfig(cfg: config.Config) RuntimeDevices {
        return .{
            .console_count = cfg.consoles,
            .port_count = cfg.ports,
            .drive_count = @intCast(@min(cfg.drives.len, config.max_drive_devices)),
            .eth_count = @intCast(@min(cfg.eths.len, config.max_eth_devices)),
        };
    }

    pub fn virtioCount(self: RuntimeDevices) u8 {
        return self.console_count + @intFromBool(self.port_count > 0) + self.eth_count + self.drive_count + self.fs_count;
    }
};

pub const Layout = struct {
    ram_size: u64,
    bios_offset: u64 = 0,
    bios_addr: u64 = 0,
    bios_size: u64 = 0,
    kernel_offset: u64,
    kernel_addr: u64,
    kernel_size: u64,
    initrd_offset: u64,
    initrd_addr: u64,
    initrd_size: u64,
    fdt_addr: u64,
    virtio_count: u8,

    pub fn compute(ram_size: u64, bios_size: u64, kernel_size: u64, initrd_size: u64, devices: RuntimeDevices) !Layout {
        _ = bios_size;
        if (ram_size < 64 * 1024 * 1024) return error.RamTooSmall;
        if (kernel_size == 0) return error.MissingKernel;

        const kernel_offset = kernel_text_offset;
        if (kernel_offset + kernel_size > ram_size) return error.KernelTooLarge;

        var next_offset = alignForward(kernel_offset + kernel_size, initrd_align);
        var initrd_offset: u64 = 0;
        if (initrd_size > 0) {
            initrd_offset = next_offset;
            if (initrd_offset + initrd_size > ram_size) return error.InitrdTooLarge;
            next_offset = alignForward(initrd_offset + initrd_size, fdt_align);
        }

        const minimum_fdt_offset = alignForward(next_offset, fdt_align);
        const preferred_fdt_offset = if (ram_size > 128 * 1024 * 1024)
            alignForward(128 * 1024 * 1024, fdt_align)
        else
            alignForward(ram_size - fdt_reserve_size, fdt_align);
        const fdt_offset = @max(minimum_fdt_offset, @min(preferred_fdt_offset, ram_size - fdt_reserve_size));
        if (fdt_offset + fdt_reserve_size > ram_size) return error.FdtTooLarge;

        return .{
            .ram_size = ram_size,
            .kernel_offset = kernel_offset,
            .kernel_addr = ram_base_addr + kernel_offset,
            .kernel_size = kernel_size,
            .initrd_offset = initrd_offset,
            .initrd_addr = if (initrd_size > 0) ram_base_addr + initrd_offset else 0,
            .initrd_size = initrd_size,
            .fdt_addr = ram_base_addr + fdt_offset,
            .virtio_count = devices.virtioCount(),
        };
    }
};

const is_wasm = @import("builtin").target.cpu.arch.isWasm();
const wasm_allocator = @import("wasm_allocator.zig");
const guest_ram_allocator = if (is_wasm) wasm_allocator.allocator else std.heap.page_allocator;

/// Zeroed guest RAM. It comes straight from the OS (anonymous mmap) or from
/// memory.grow, both zero-filled lazily, page by page, so a VM only pays for
/// the memory its guest actually uses.
pub fn allocGuestRam(len: usize) ![]u8 {
    return if (is_wasm) wasm_allocator.allocZeroed(len) else guest_ram_allocator.alloc(u8, len);
}

pub fn freeGuestRam(ram: []u8) void {
    guest_ram_allocator.free(ram);
}

/// Address space of the last machine's RAM, with nothing in it (native hosts).
var retired_ram: ?[]align(std.heap.page_size_min) u8 = null;

/// Frees a machine's RAM but keeps its addresses readable until the next
/// machine starts: a host thread that is drawing a frame when the guest powers
/// off reads zeros then, not unmapped memory.
fn retireRam(ram: []u8) void {
    const pages: []align(std.heap.page_size_min) u8 = @alignCast(ram);
    _ = std.posix.mmap(pages.ptr, pages.len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true, .NORESERVE = true }, -1, 0) catch {};
    releaseRetiredRam();
    retired_ram = pages;
}

pub fn releaseRetiredRam() void {
    if (comptime is_wasm) return;
    if (retired_ram) |pages| std.posix.munmap(pages);
    retired_ram = null;
}

pub const LoadedImage = struct {
    ram: []u8,
    /// Aligned like `ram`: the engines run a guest's 16-byte atomic as one of the host's, which
    /// faults unless the host address is aligned too.
    low_ram: []align(16) u8,
    layout: Layout,

    /// Guest RAM mapped from a snapshot file rather than allocated.
    ram_mapped: bool = false,
    /// With ram_mapped: that file (open for the whole run) and where its RAM
    /// starts, so a save can clone it and write only the pages that changed.
    ram_source: ?RamSource = null,

    pub const RamSource = struct { fd: std.posix.fd_t, ram_offset: u64 };

    pub fn deinit(self: LoadedImage, allocator: std.mem.Allocator) void {
        if (comptime is_wasm) guest_ram_allocator.free(self.ram) else retireRam(self.ram);
        allocator.free(self.low_ram);
    }
};

pub fn loadRawImages(
    allocator: std.mem.Allocator,
    ram_size: u64,
    bios: []const u8,
    kernel: []const u8,
    initrd: []const u8,
    cmdline: []const u8,
    devices: RuntimeDevices,
) !LoadedImage {
    const layout = try Layout.compute(ram_size, bios.len, kernel.len, initrd.len, devices);
    const ram_len: usize = @intCast(layout.ram_size);
    var ram = try allocGuestRam(ram_len);
    errdefer guest_ram_allocator.free(ram);

    const low_len: usize = @intCast(low_ram_size);
    const low_ram = try allocator.alignedAlloc(u8, .@"16", low_len);
    errdefer allocator.free(low_ram);
    @memset(low_ram, 0);

    const kernel_start: usize = @intCast(layout.kernel_offset);
    @memcpy(ram[kernel_start .. kernel_start + kernel.len], kernel);

    if (initrd.len > 0) {
        const initrd_start: usize = @intCast(layout.initrd_offset);
        @memcpy(ram[initrd_start .. initrd_start + initrd.len], initrd);
    }

    const fdt_bytes = try fdt.build(allocator, .{
        .ram_size = layout.ram_size,
        .kernel_addr = layout.kernel_addr,
        .kernel_size = layout.kernel_size,
        .cmdline = cmdline,
        .initrd_addr = layout.initrd_addr,
        .initrd_size = layout.initrd_size,
        .virtio_count = layout.virtio_count,
        .cpu_count = devices.cpu_count,
    });
    defer allocator.free(fdt_bytes);

    const fdt_start: usize = @intCast(layout.fdt_addr - ram_base_addr);
    if (fdt_start + fdt_bytes.len > ram.len) return error.FdtTooLarge;
    @memcpy(ram[fdt_start .. fdt_start + fdt_bytes.len], fdt_bytes);

    return .{
        .ram = ram,
        .low_ram = low_ram,
        .layout = layout,
    };
}

/// The `virt` machine's memory at power-on: RAM, zeroed or in `ram_file`, with
/// the config's images and words in it. `images` are paths next to the
/// config's (resolved by the caller), read straight into RAM.
pub fn loadVirtImages(
    allocator: std.mem.Allocator,
    ram_size: u64,
    entry: u64,
    ram_file: ?std.posix.fd_t,
    context: anytype,
    comptime loadAll: fn (@TypeOf(context), ram: []u8) anyerror!void,
) !LoadedImage {
    try checkVirtRam(ram_size, entry);
    const ram_len: usize = @intCast(ram_size);

    const ram: []u8 = if (ram_file) |fd| blk: {
        if (comptime @import("builtin").target.os.tag == .wasi) return error.RamFileUnsupported;
        break :blk try std.posix.mmap(null, ram_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    } else try allocGuestRam(ram_len);
    const low_ram = try allocator.alignedAlloc(u8, .@"16", 0);
    const image: LoadedImage = .{
        .ram = ram,
        .low_ram = low_ram,
        .layout = .{
            .ram_size = ram_size,
            .kernel_offset = entry - ram_base_addr,
            .kernel_addr = entry,
            .kernel_size = 0,
            .initrd_offset = 0,
            .initrd_addr = 0,
            .initrd_size = 0,
            .fdt_addr = 0,
            .virtio_count = 0,
        },
        .ram_mapped = ram_file != null,
    };
    errdefer image.deinit(allocator);
    try loadAll(context, ram);
    return image;
}

pub fn checkVirtRam(ram_size: u64, entry: u64) !void {
    if (ram_size == 0 or ram_size % devram_page_size != 0) return error.InvalidRamSize;
    if (std.math.cast(usize, ram_size) == null) return error.RamTooLarge;
    if (entry < ram_base_addr or entry - ram_base_addr >= ram_size or entry % 4 != 0) return error.InvalidEntry;
}

fn alignForward(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

test "the RAM of a machine that ended reads as zeros" {
    if (comptime is_wasm) return;
    const allocator = std.testing.allocator;
    const Nothing = struct {
        fn load(_: void, _: []u8) anyerror!void {}
    };
    const image = try loadVirtImages(allocator, 4 * devram_page_size, ram_base_addr, null, {}, Nothing.load);
    @memset(image.ram, 0xaa);
    image.deinit(allocator);
    try std.testing.expect(std.mem.allEqual(u8, image.ram, 0));
    releaseRetiredRam();
    try std.testing.expect(retired_ram == null);
}

test "layout follows arm64 Image boot placement" {
    const layout = try Layout.compute(
        320 * 1024 * 1024,
        0,
        12 * 1024 * 1024,
        0,
        .{ .drive_count = 1 },
    );
    try std.testing.expectEqual(@as(u64, kernel_load_addr), layout.kernel_addr);
    try std.testing.expect(layout.fdt_addr >= ram_base_addr + 128 * 1024 * 1024);
    try std.testing.expectEqual(@as(u8, config.default_console_devices + 1 + 3), layout.virtio_count);
    const with_ports = try Layout.compute(320 * 1024 * 1024, 0, 12 * 1024 * 1024, 0, .{ .console_count = 3, .port_count = 64, .drive_count = 1 });
    try std.testing.expectEqual(@as(u8, 3 + 1 + 1 + 3), with_ports.virtio_count);
}

test "loaded arm64 image writes FDT into RAM" {
    const allocator = std.testing.allocator;
    const kernel = [_]u8{ 0x1f, 0x20, 0x03, 0xd5 };
    const image = try loadRawImages(
        allocator,
        64 * 1024 * 1024,
        &.{},
        &kernel,
        &.{},
        "console=hvc0",
        .{ .drive_count = 1 },
    );
    defer image.deinit(allocator);

    const kernel_start: usize = @intCast(kernel_text_offset);
    try std.testing.expectEqualSlices(u8, &kernel, image.ram[kernel_start .. kernel_start + kernel.len]);
    const fdt_start: usize = @intCast(image.layout.fdt_addr - ram_base_addr);
    try std.testing.expectEqual(@as(u32, 0xd00dfeed), std.mem.readInt(u32, image.ram[fdt_start..][0..4], .big));
}
