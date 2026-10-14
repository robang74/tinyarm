const std = @import("std");
const boot = @import("boot.zig");
const gicv3 = @import("gicv3.zig");

const magic: u32 = 0xd00d_feed;
const version: u32 = 17;
const begin_node: u32 = 1;
const end_node: u32 = 2;
const prop: u32 = 3;
const end: u32 = 9;

/// The emulated CPU's name, as the guest sees it in the device tree (the
/// root and cpu node `compatible`, and `model`). ARMv8.0-A: the ID registers
/// (aarch64_cpu.zig, readSysReg) advertise the v8.0 base plus a few optional
/// extensions (CRC32, AES/PMULL/SHA1/SHA2/SHA3/SHA512, LSE atomics from v8.1,
/// JSCVT from v8.3), not a later level: there is no PAN, RDM, LOR or VHE
/// (v8.1), no PAuth, FCMA or LRCPC (v8.3).
pub const cpu_name = "tinyarm64-v8a";

pub const Params = struct {
    ram_size: u64,
    kernel_addr: u64,
    kernel_size: u64,
    cmdline: []const u8,
    initrd_addr: u64 = 0,
    initrd_size: u64 = 0,
    virtio_count: u8,
    /// Cores of the emulated chip; more than one selects the GICv3.
    cpu_count: u8 = 1,
};

pub fn build(allocator: std.mem.Allocator, params: Params) ![]u8 {
    var builder = Builder{
        .allocator = allocator,
    };
    defer builder.deinit();
    try builder.buildMachine(params);
    return builder.output();
}

const Builder = struct {
    allocator: std.mem.Allocator,
    struct_block: std.ArrayList(u8) = .empty,
    strings: std.ArrayList(u8) = .empty,
    open_nodes: u32 = 0,

    fn deinit(self: *Builder) void {
        self.struct_block.deinit(self.allocator);
        self.strings.deinit(self.allocator);
    }

    fn buildMachine(self: *Builder, params: Params) !void {
        var phandle: u32 = 1;
        // Core phandles, for the cpu-map; other phandles count up from 1.
        const cpu_phandle_base: u32 = 0x100;

        try self.beginNode("");
        try self.propU32("#address-cells", 2);
        try self.propU32("#size-cells", 2);
        // Board, then SoC: tools that name the CPU from the device tree
        // (fastfetch, neofetch) take the last "vendor,model" entry. No
        // "linux,dummy-virt" (QEMU virt's): arm64 Linux does no machine
        // matching and nothing in the kernel looks for it, and as the last
        // entry it named the CPU "dummy-virt".
        try self.propStrings("compatible", &.{ "tinyarm,virt", "tinyarm," ++ cpu_name });
        try self.propString("model", "TinyARM " ++ cpu_name);

        try self.beginNode("cpus");
        try self.propU32("#address-cells", 2);
        try self.propU32("#size-cells", 0);

        for (0..params.cpu_count) |index| {
            // reg: the CPU's MPIDR_EL1 affinity.
            const reg = gicv3.affinity(@intCast(index));
            try self.beginNodeNum("cpu", reg);
            try self.propString("device_type", "cpu");
            // "arm,armv8": the generic binding for software models.
            try self.propStrings("compatible", &.{ "tinyarm," ++ cpu_name, "arm,armv8" });
            try self.propString("enable-method", "psci");
            try self.propU64("reg", reg);
            try self.propU32("phandle", cpu_phandle_base + @as(u32, @intCast(index)));
            try self.endNode();
        }
        if (params.cpu_count > 1) {
            // One chip: a single socket and cluster holding every core, so
            // the guest reports N cores, not N packages.
            try self.beginNode("cpu-map");
            try self.beginNode("socket0");
            try self.beginNode("cluster0");
            for (0..params.cpu_count) |index| {
                var name_buf: [16]u8 = undefined;
                const name = try std.fmt.bufPrint(&name_buf, "core{d}", .{index});
                try self.beginNode(name);
                try self.propU32("cpu", cpu_phandle_base + @as(u32, @intCast(index)));
                try self.endNode();
            }
            try self.endNode();
            try self.endNode();
            try self.endNode();
        }
        try self.endNode();

        try self.beginNodeNum("memory", boot.ram_base_addr);
        try self.propString("device_type", "memory");
        try self.propU64Pair("reg", boot.ram_base_addr, params.ram_size);
        try self.endNode();

        try self.beginNode("psci");
        try self.propString("compatible", "arm,psci-0.2");
        try self.propString("method", "hvc");
        try self.propU32("cpu_suspend", 0x8400_0001);
        try self.propU32("cpu_off", 0x8400_0002);
        try self.propU32("cpu_on", 0x8400_0003);
        try self.propU32("system_off", 0x8400_0008);
        try self.propU32("system_reset", 0x8400_0009);
        try self.endNode();

        try self.beginNodeNum("intc", boot.gic_dist_base_addr);
        try self.propU32("#interrupt-cells", 3);
        try self.propEmpty("interrupt-controller");
        if (params.cpu_count > 1) {
            try self.propString("compatible", "arm,gic-v3");
            try self.propU32("#redistributor-regions", 1);
            try self.propU64List("reg", &.{
                boot.gic_dist_base_addr,
                gicv3.dist_size,
                boot.gic_redist_base_addr,
                gicv3.redist_stride * params.cpu_count,
            });
        } else {
            try self.propStrings("compatible", &.{ "arm,cortex-a15-gic", "arm,cortex-a9-gic" });
            try self.propU64List("reg", &.{
                boot.gic_dist_base_addr,
                0x0001_0000,
                boot.gic_cpu_base_addr,
                0x0001_0000,
            });
        }
        const gic_phandle = phandle;
        phandle += 1;
        try self.propU32("phandle", gic_phandle);
        try self.endNode();

        try self.beginNode("timer");
        try self.propString("compatible", "arm,armv8-timer");
        try self.propU32("clock-frequency", boot.arch_timer_freq);
        try self.propU32("interrupt-parent", gic_phandle);
        try self.propU32List("interrupts", &.{
            1, 13, 0x104,
            1, 14, 0x104,
            1, 11, 0x104,
            1, 10, 0x104,
        });
        try self.endNode();

        try self.beginNode("soc");
        try self.propU32("#address-cells", 2);
        try self.propU32("#size-cells", 2);
        try self.propStrings("compatible", &.{"simple-bus"});
        try self.propEmpty("ranges");

        var virtio_index: u8 = 0;
        while (virtio_index < params.virtio_count) : (virtio_index += 1) {
            const addr = boot.virtio_base_addr + @as(u64, virtio_index) * boot.virtio_size;
            try self.beginNodeNum("virtio", addr);
            try self.propString("compatible", "virtio,mmio");
            try self.propU64Pair("reg", addr, boot.virtio_size);
            try self.propU32("interrupt-parent", gic_phandle);
            try self.propU32List("interrupts", &.{ 0, boot.virtio_irq + virtio_index, 4 });
            try self.endNode();
        }

        try self.endNode();

        try self.beginNode("chosen");
        try self.propString("bootargs", params.cmdline);
        if (params.initrd_size > 0) {
            try self.propU64("linux,initrd-start", params.initrd_addr);
            try self.propU64("linux,initrd-end", params.initrd_addr + params.initrd_size);
        }
        if (params.kernel_size > 0) {
            try self.propU64("linux,kernel-start", params.kernel_addr);
            try self.propU64("linux,kernel-end", params.kernel_addr + params.kernel_size);
        }
        try self.endNode();
        try self.endNode();
    }

    fn output(self: *Builder) ![]u8 {
        if (self.open_nodes != 0) return error.UnclosedFdtNode;
        try self.putStructU32(end);

        const header_size = 40;
        const reserve_size = 16;
        const struct_size = self.struct_block.items.len;
        const strings_size = self.strings.items.len;
        const off_dt_struct = header_size;
        const off_mem_rsvmap = alignForward(off_dt_struct + struct_size, 8);
        const off_dt_strings = off_mem_rsvmap + reserve_size;
        const total_size = alignForward(off_dt_strings + strings_size, 8);

        const output_bytes = try self.allocator.alloc(u8, total_size);
        @memset(output_bytes, 0);
        writeBe32(output_bytes, 0, magic);
        writeBe32(output_bytes, 4, @intCast(total_size));
        writeBe32(output_bytes, 8, @intCast(off_dt_struct));
        writeBe32(output_bytes, 12, @intCast(off_dt_strings));
        writeBe32(output_bytes, 16, @intCast(off_mem_rsvmap));
        writeBe32(output_bytes, 20, version);
        writeBe32(output_bytes, 24, 16);
        writeBe32(output_bytes, 28, 0);
        writeBe32(output_bytes, 32, @intCast(strings_size));
        writeBe32(output_bytes, 36, @intCast(struct_size));
        @memcpy(output_bytes[off_dt_struct..][0..struct_size], self.struct_block.items);
        @memcpy(output_bytes[off_dt_strings..][0..strings_size], self.strings.items);
        return output_bytes;
    }

    fn beginNode(self: *Builder, name: []const u8) !void {
        try self.putStructU32(begin_node);
        try self.putStructData(name);
        try self.struct_block.append(self.allocator, 0);
        try self.padStruct();
        self.open_nodes += 1;
    }

    fn beginNodeNum(self: *Builder, name: []const u8, n: u64) !void {
        const full_name = try self.allocator.print("{s}@{x}", .{ name, n });
        defer self.allocator.free(full_name);
        try self.beginNode(full_name);
    }

    fn endNode(self: *Builder) !void {
        try self.putStructU32(end_node);
        self.open_nodes -= 1;
    }

    fn propEmpty(self: *Builder, name: []const u8) !void {
        try self.propBytes(name, "");
    }

    fn propString(self: *Builder, name: []const u8, value: []const u8) !void {
        var bytes = try self.allocator.alloc(u8, value.len + 1);
        defer self.allocator.free(bytes);
        @memcpy(bytes[0..value.len], value);
        bytes[value.len] = 0;
        try self.propBytes(name, bytes);
    }

    fn propStrings(self: *Builder, name: []const u8, values: []const []const u8) !void {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.allocator);
        for (values) |value| {
            try bytes.appendSlice(self.allocator, value);
            try bytes.append(self.allocator, 0);
        }
        try self.propBytes(name, bytes.items);
    }

    fn propU32(self: *Builder, name: []const u8, value: u32) !void {
        try self.propU32List(name, &.{value});
    }

    fn propU32List(self: *Builder, name: []const u8, values: []const u32) !void {
        try self.putStructU32(prop);
        try self.putStructU32(@intCast(values.len * @sizeOf(u32)));
        try self.putStructU32(try self.stringOffset(name));
        for (values) |value| try self.putStructU32(value);
    }

    fn propU64(self: *Builder, name: []const u8, value: u64) !void {
        try self.propU32List(name, &.{ @intCast(value >> 32), @truncate(value) });
    }

    fn propU64Pair(self: *Builder, name: []const u8, first: u64, second: u64) !void {
        try self.propU32List(name, &.{
            @intCast(first >> 32),
            @truncate(first),
            @intCast(second >> 32),
            @truncate(second),
        });
    }

    fn propU64List(self: *Builder, name: []const u8, values: []const u64) !void {
        try self.putStructU32(prop);
        try self.putStructU32(@intCast(values.len * @sizeOf(u64)));
        try self.putStructU32(try self.stringOffset(name));
        for (values) |value| {
            try self.putStructU32(@intCast(value >> 32));
            try self.putStructU32(@truncate(value));
        }
    }

    fn propBytes(self: *Builder, name: []const u8, bytes: []const u8) !void {
        try self.putStructU32(prop);
        try self.putStructU32(@intCast(bytes.len));
        try self.putStructU32(try self.stringOffset(name));
        try self.putStructData(bytes);
        try self.padStruct();
    }

    fn stringOffset(self: *Builder, name: []const u8) !u32 {
        var pos: usize = 0;
        while (pos < self.strings.items.len) {
            const end_pos = std.mem.indexOfScalarPos(u8, self.strings.items, pos, 0) orelse return error.InvalidFdtStringTable;
            if (std.mem.eql(u8, self.strings.items[pos..end_pos], name)) return @intCast(pos);
            pos = end_pos + 1;
        }
        const offset: u32 = @intCast(self.strings.items.len);
        try self.strings.appendSlice(self.allocator, name);
        try self.strings.append(self.allocator, 0);
        return offset;
    }

    fn putStructU32(self: *Builder, value: u32) !void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .big);
        try self.struct_block.appendSlice(self.allocator, &bytes);
    }

    fn putStructData(self: *Builder, bytes: []const u8) !void {
        try self.struct_block.appendSlice(self.allocator, bytes);
    }

    fn padStruct(self: *Builder) !void {
        while ((self.struct_block.items.len & 3) != 0) {
            try self.struct_block.append(self.allocator, 0);
        }
    }
};

fn writeBe32(buffer: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, buffer[offset..][0..4], value, .big);
}

fn alignForward(value: usize, alignment: usize) usize {
    return (value + alignment - 1) & ~(alignment - 1);
}

test "builds an arm64 virt FDT" {
    const allocator = std.testing.allocator;
    const blob = try build(allocator, .{
        .ram_size = 128 * 1024 * 1024,
        .kernel_addr = boot.kernel_load_addr,
        .kernel_size = 4096,
        .cmdline = "console=hvc0",
        .virtio_count = 2,
    });
    defer allocator.free(blob);

    try std.testing.expectEqual(@as(u32, 0xd00dfeed), std.mem.readInt(u32, blob[0..4], .big));
    try std.testing.expect(std.mem.indexOf(u8, blob, "virtio,mmio") != null);
}

test "names the machine and the CPU tinyarm64-v8a" {
    const allocator = std.testing.allocator;
    const blob = try build(allocator, .{
        .ram_size = 128 * 1024 * 1024,
        .kernel_addr = boot.kernel_load_addr,
        .kernel_size = 4096,
        .cmdline = "console=hvc0",
        .virtio_count = 1,
    });
    defer allocator.free(blob);

    // Property values are NUL-terminated (string lists NUL-separated).
    const root_compatible = "tinyarm,virt\x00tinyarm,tinyarm64-v8a\x00";
    try std.testing.expect(std.mem.indexOf(u8, blob, root_compatible) != null);
    try std.testing.expect(std.mem.indexOf(u8, blob, "TinyARM tinyarm64-v8a\x00") != null);
    try std.testing.expect(std.mem.indexOf(u8, blob, "tinyarm,tinyarm64-v8a\x00arm,armv8\x00") != null);
    try std.testing.expect(std.mem.indexOf(u8, blob, "dummy-virt") == null);
}
