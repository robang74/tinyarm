//! Writes guest-view.txt: what a guest sees of the Linux machine, and what a saved
//! machine consists of, asked of the running code. The test at the end compares it with
//! the file in the repository, so whoever changes one of these sees it, and so does who
//! reads the pull request. When to change the file: docs/DEVELOPMENT.md, "Saved Machines".
//! Only the tests use this.
//!
//! The text is the same on every host, in every mode, and with and without JIT.
const std = @import("std");
const aarch64_cpu = @import("aarch64_cpu.zig");
const boot = @import("boot.zig");
const config = @import("config.zig");
const devices = @import("devices.zig");
const fdt = @import("fdt.zig");
const gicv3 = @import("gicv3.zig");
const memory = @import("memory.zig");
const ninep = @import("ninep.zig");
const smp = @import("smp.zig");
const snapshot = @import("snapshot.zig");

const Cpu = aarch64_cpu.Cpu;
const Writer = std.Io.Writer;
const allocator = std.testing.allocator;
const io = std.testing.io;

fn writeView(w: *Writer) !void {
    try w.writeAll(
        \\What a guest sees of the machine, and what a saved machine consists of.
        \\
        \\A unit test writes this text from the running code (guest_view.zig). A guest that was
        \\saved by an earlier version goes on with what it saw there. So when a line below is
        \\another one, raise machine_format in snapshot.zig, and decide there which older formats
        \\this version still loads: docs/DEVELOPMENT.md, "Saved Machines".
        \\
        \\Numbers are hexadecimal, except for sizes, counts and offsets, which are decimal.
        \\
        \\
    );
    try w.print("machine_format {d}\nloads", .{snapshot.machine_format});
    for (snapshot.loaded_formats) |loaded| try w.print(" {d}", .{loaded.format});
    try w.writeAll("\n");
    try writeRegisters(w);
    try writePsci(w);
    try writeAddressMap(w);
    try writeInterruptControllers(w);
    try writeDevices(w);
    try writeDeviceTrees(w);
    try writeNineP(w);
    try writeEnums(w);
    try writeFile(w);
}

fn section(w: *Writer, title: []const u8, text: []const u8) !void {
    try w.print("\n\n== {s} ==\n\n{s}\n", .{ title, text });
}

/// A machine without a guest, one of one or two cores.
const Machine = struct {
    ram: []align(std.heap.page_size_min) u8,
    low_ram: [16]u8 align(16) = @splat(0),
    parts: snapshot.TestMachine,

    fn create(cores: u32) !*Machine {
        const self = try allocator.create(Machine);
        errdefer allocator.destroy(self);
        self.* = .{ .ram = try allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), 1 << 16), .parts = undefined };
        errdefer allocator.free(self.ram);
        @memset(self.ram, 0);
        var image = snapshot.TestMachine.imageOf(self.ram);
        image.low_ram = &self.low_ram;
        try self.parts.init(cores, image);
        return self;
    }

    fn destroy(self: *Machine) void {
        self.parts.deinit();
        allocator.free(self.ram);
        allocator.destroy(self);
    }

    fn core(self: *Machine, index: u32) *Cpu {
        return if (self.parts.machine.smp) |shared| shared.cpus[index] else &self.parts.cpu;
    }

    /// Has core `index` execute `insn`, with `x` in x0 to x3; returns x0.
    fn execute(self: *Machine, index: u32, insn: u32, x: [4]u64) !u64 {
        @setEvalBranchQuota(100_000);
        const cpu = self.core(index);
        @memcpy(cpu.regs[0..4], &x);
        try cpu.execute(&self.parts.mem, insn, 0);
        return cpu.regs[0];
    }
};

// -- System registers ----------------------------------------------------------

/// By the bits that name the register in MRS and MSR: op0, op1, CRn, CRm, op2.
const register_names = [_]struct { u16, []const u8 }{
    .{ 0xc000, "MIDR_EL1" },
    .{ 0xc005, "MPIDR_EL1" },
    .{ 0xc020, "ID_AA64PFR0_EL1" },
    .{ 0xc021, "ID_AA64PFR1_EL1" },
    .{ 0xc028, "ID_AA64DFR0_EL1" },
    .{ 0xc030, "ID_AA64ISAR0_EL1" },
    .{ 0xc031, "ID_AA64ISAR1_EL1" },
    .{ 0xc032, "ID_AA64ISAR2_EL1" },
    .{ 0xc038, "ID_AA64MMFR0_EL1" },
    .{ 0xc039, "ID_AA64MMFR1_EL1" },
    .{ 0xc03a, "ID_AA64MMFR2_EL1" },
    .{ 0xc080, "SCTLR_EL1" },
    .{ 0xc082, "CPACR_EL1" },
    .{ 0xc100, "TTBR0_EL1" },
    .{ 0xc101, "TTBR1_EL1" },
    .{ 0xc102, "TCR_EL1" },
    .{ 0xc200, "SPSR_EL1" },
    .{ 0xc201, "ELR_EL1" },
    .{ 0xc208, "SP_EL0" },
    .{ 0xc212, "CurrentEL" },
    .{ 0xc230, "ICC_PMR_EL1" },
    .{ 0xc288, "AFSR0_EL1" },
    .{ 0xc289, "AFSR1_EL1" },
    .{ 0xc290, "ESR_EL1" },
    .{ 0xc300, "FAR_EL1" },
    .{ 0xc3a0, "PAR_EL1" },
    .{ 0xc510, "MAIR_EL1" },
    .{ 0xc518, "AMAIR_EL1" },
    .{ 0xc600, "VBAR_EL1" },
    .{ 0xc659, "ICC_DIR_EL1" },
    .{ 0xc65b, "ICC_RPR_EL1" },
    .{ 0xc65d, "ICC_SGI1R_EL1" },
    .{ 0xc660, "ICC_IAR1_EL1" },
    .{ 0xc661, "ICC_EOIR1_EL1" },
    .{ 0xc662, "ICC_HPPIR1_EL1" },
    .{ 0xc663, "ICC_BPR1_EL1" },
    .{ 0xc664, "ICC_CTLR_EL1" },
    .{ 0xc665, "ICC_SRE_EL1" },
    .{ 0xc667, "ICC_IGRPEN1_EL1" },
    .{ 0xc681, "CONTEXTIDR_EL1" },
    .{ 0xc684, "TPIDR_EL1" },
    .{ 0xc708, "CNTKCTL_EL1" },
    .{ 0xc800, "CCSIDR_EL1" },
    .{ 0xc801, "CLIDR_EL1" },
    .{ 0xd000, "CSSELR_EL1" },
    .{ 0xd801, "CTR_EL0" },
    .{ 0xd807, "DCZID_EL0" },
    .{ 0xda10, "NZCV" },
    .{ 0xda11, "DAIF" },
    .{ 0xda15, "DIT" },
    .{ 0xda20, "FPCR" },
    .{ 0xda21, "FPSR" },
    .{ 0xde82, "TPIDR_EL0" },
    .{ 0xde83, "TPIDRRO_EL0" },
    .{ 0xdf00, "CNTFRQ_EL0" },
    .{ 0xdf01, "CNTPCT_EL0" },
    .{ 0xdf02, "CNTVCT_EL0" },
    .{ 0xdf10, "CNTP_TVAL_EL0" },
    .{ 0xdf11, "CNTP_CTL_EL0" },
    .{ 0xdf12, "CNTP_CVAL_EL0" },
    .{ 0xdf18, "CNTV_TVAL_EL0" },
    .{ 0xdf19, "CNTV_CTL_EL0" },
    .{ 0xdf1a, "CNTV_CVAL_EL0" },
};

/// The registers with op0 = 2 and 3, all that MRS and MSR can name.
const first_register = 0x8000;
const register_count = 0x8000;

const Register = struct {
    fresh: u64,
    /// Read back after all ones were written to it.
    ones: u64,
    /// With what the kernel can allow EL0 allowed, and with none of it.
    el0: [2]El0,

    const El0 = struct { read: Access, write: Access, value: u64 };
    const Access = enum(u8) { yes = 'y', trap = 't', undefined = '-' };

    fn probe(machine: *Machine, core: u32, key: u16) !Register {
        const mrs = 0xd520_0000 | @as(u32, key) << 5;
        const msr = 0xd500_0000 | @as(u32, key) << 5;
        const cpu = machine.core(core);
        const fresh = try machine.execute(core, mrs, @splat(0));
        _ = try machine.execute(core, msr, @splat(std.math.maxInt(u64)));
        const ones = try machine.execute(core, mrs, @splat(0));
        _ = try machine.execute(core, msr, @splat(fresh));
        var result: Register = .{ .fresh = fresh, .ones = ones, .el0 = undefined };
        const sctlr, const cpacr, const cntkctl = .{ cpu.sctlr_el1, cpu.cpacr_el1, cpu.cntkctl_el1 };
        defer cpu.sctlr_el1, cpu.cpacr_el1, cpu.cntkctl_el1 = .{ sctlr, cpacr, cntkctl };
        for (&result.el0, [_]u64{ std.math.maxInt(u64), 0 }) |*el0, controls| {
            cpu.sctlr_el1, cpu.cpacr_el1, cpu.cntkctl_el1 = @as([3]u64, @splat(controls));
            const at_el1 = try machine.execute(core, mrs, @splat(0));
            cpu.current_el = 0;
            defer cpu.current_el = 1;
            const read = machine.execute(core, mrs, @splat(0));
            el0.* = .{ .read = try accessOf(read), .write = undefined, .value = read catch at_el1 };
            el0.write = try accessOf(machine.execute(core, msr, @splat(at_el1)));
            // A value of EL0's own is worth a line.
            if (el0.value == at_el1) el0.value = fresh;
        }
        return result;
    }

    fn accessOf(result: anyerror!u64) !Access {
        _ = result catch |err| return switch (err) {
            error.SystemAccessTrap, error.FpAccessTrap => .trap,
            error.UnsupportedInstruction => .undefined,
            else => err,
        };
        return .yes;
    }

    fn write(self: Register, w: *Writer) !void {
        try w.print(" {x:>16} ", .{self.fresh});
        if (self.ones == self.fresh) try w.print("{s:>16} ", .{"-"}) else try w.print("{x:>16} ", .{self.ones});
        for (self.el0) |el0| try w.print(" {c}{c}", .{ @backingInt(el0.read), @backingInt(el0.write) });
        for (self.el0, [_][]const u8{ "allowed", "not allowed" }) |el0, controls| {
            if (el0.value != self.fresh) try w.print("  EL0 reads {x} when {s}", .{ el0.value, controls });
        }
    }

    fn isPlain(self: Register) bool {
        return std.meta.eql(self, .{ .fresh = 0, .ones = 0, .el0 = @splat(.{ .read = .undefined, .write = .undefined, .value = 0 }) });
    }
};

fn registerName(key: u16) ?[]const u8 {
    return for (register_names) |entry| {
        if (entry[0] == key) break entry[1];
    } else null;
}

fn writeRegisterName(w: *Writer, key: u16) !void {
    var buffer: [24]u8 = undefined;
    const encoding = try std.fmt.bufPrint(&buffer, "S{d}_{d}_C{d}_C{d}_{d}", .{ key >> 14, key >> 11 & 7, key >> 7 & 15, key >> 3 & 15, key & 7 });
    try w.print("{s:<16} {s:<15}", .{ registerName(key) orelse "", encoding });
}

fn writeRegisters(w: *Writer) !void {
    try section(w, "System registers of a machine with one core",
        \\"ones" is what the register reads after all ones were written to it ("-": as before).
        \\"EL0" is what a program may do, read (first letter) and write (second one): y yes, t it
        \\traps to the kernel, - it is undefined. First with everything that SCTLR_EL1, CPACR_EL1
        \\and CNTKCTL_EL1 can allow, then with nothing of it.
        \\
        \\register         encoding                   fresh             ones  EL0
    );
    const single = try Machine.create(1);
    defer single.destroy();
    var alone: [register_count]Register = undefined;
    for (&alone, first_register..) |*register, key| {
        register.* = try .probe(single, 0, @intCast(key));
        if (register.isPlain() and registerName(@intCast(key)) == null) continue;
        try writeRegisterName(w, @intCast(key));
        try register.write(w);
        try w.writeAll("\n");
    }
    try w.writeAll("Every other register reads 0, ignores writes, and is undefined at EL0.\n");

    try section(w, "System registers that are different with two cores",
        \\register         encoding                   fresh             ones  EL0
    );
    const dual = try Machine.create(2);
    defer dual.destroy();
    for (0..2) |core| {
        try w.print("core {d}\n", .{core});
        for (alone, first_register..) |other, key| {
            const register: Register = try .probe(dual, @intCast(core), @intCast(key));
            if (std.meta.eql(register, other)) continue;
            try writeRegisterName(w, @intCast(key));
            try register.write(w);
            try w.writeAll("\n");
        }
    }
}

// -- Firmware calls ------------------------------------------------------------

const psci_names = [_]struct { u32, []const u8 }{
    .{ 0x8000_0000, "SMCCC_VERSION" },
    .{ 0x8400_0000, "PSCI_VERSION" },
    .{ 0x8400_0001, "CPU_SUSPEND" },
    .{ 0x8400_0002, "CPU_OFF" },
    .{ 0x8400_0003, "CPU_ON" },
    .{ 0x8400_0004, "AFFINITY_INFO" },
    .{ 0x8400_0005, "MIGRATE" },
    .{ 0x8400_0006, "MIGRATE_INFO_TYPE" },
    .{ 0x8400_0008, "SYSTEM_OFF" },
    .{ 0x8400_0009, "SYSTEM_RESET" },
    .{ 0x8400_000a, "PSCI_FEATURES" },
    .{ 0x8400_000e, "SYSTEM_SUSPEND" },
    .{ 0xc400_0001, "CPU_SUSPEND (64)" },
    .{ 0xc400_0003, "CPU_ON (64)" },
    .{ 0xc400_0004, "AFFINITY_INFO (64)" },
    .{ 0xc400_0005, "MIGRATE (64)" },
    .{ 0xc400_000e, "SYSTEM_SUSPEND (64)" },
};

const psci_features = 0x8400_000a;

const Answer = struct {
    x0: u64,
    does: enum { nothing, @"machine off", @"core off" },

    fn of(machine: *Machine, function: u32, x1: u64) !Answer {
        var answers: [2]Answer = undefined;
        for (&answers, [_]u32{ 0xd400_0002, 0xd400_0003 }) |*answer, insn| { // hvc #0, smc #0
            const cpu = machine.core(0);
            const x0 = try machine.execute(0, insn, .{ function, x1, 0, 0 });
            answer.* = .{ .x0 = x0, .does = if (cpu.power_down) .@"machine off" else if (cpu.smp_parked) .@"core off" else .nothing };
            cpu.power_down = false;
            cpu.smp_parked = false;
            if (machine.parts.machine.smp) |shared| shared.stop.store(false, .seq_cst);
        }
        try std.testing.expectEqual(answers[0], answers[1]);
        return answers[0];
    }

    fn write(self: Answer, w: *Writer) !void {
        var buffer: [40]u8 = undefined;
        const text = if (self.does != .nothing) @tagName(self.does) else try std.fmt.bufPrint(&buffer, "{d}", .{@as(i64, @bitCast(self.x0))});
        try w.print("  {s:>11}", .{text});
    }
};

fn writePsci(w: *Writer) !void {
    try section(w, "Firmware calls, hvc #0 and smc #0",
        \\x0 after a call with x1, x2 and x3 = 0, and what PSCI_FEATURES says of the function, in
        \\decimal. PSCI_VERSION is the major version * 65536 + the minor one.
        \\
        \\                                   the call                  PSCI_FEATURES
        \\                                   one core    two cores     one core    two cores
    );
    const single = try Machine.create(1);
    defer single.destroy();
    const dual = try Machine.create(2);
    defer dual.destroy();
    const machines = [_]*Machine{ single, dual, single, dual };
    var unknown: [4]Answer = undefined;
    for (&unknown, machines, 0..) |*answer, machine, index| {
        answer.* = if (index < 2) try .of(machine, 0xc400_ffff, 0) else try .of(machine, psci_features, 0xc400_ffff);
    }
    for ([_]u32{ 0x8000_0000, 0x8400_0000, 0xc400_0000 }) |first| for (first..first + 0x100) |id| {
        const function: u32 = @intCast(id);
        var answers: [4]Answer = undefined;
        for (&answers, machines, 0..) |*answer, machine, index| {
            answer.* = if (index < 2) try .of(machine, function, 0) else try .of(machine, psci_features, function);
        }
        const name = for (psci_names) |entry| {
            if (entry[0] == function) break entry[1];
        } else "";
        if (name.len == 0 and std.meta.eql(answers, unknown)) continue;
        try w.print("{x} {s:<20}", .{ function, name });
        for (answers) |answer| try answer.write(w);
        try w.writeAll("\n");
    };
    try w.print("{s:<29}", .{"any other"});
    for (unknown) |answer| try answer.write(w);
    try w.writeAll("\n");
}

// -- Devices -------------------------------------------------------------------

/// Every device that a config can ask for.
const every_device: boot.RuntimeDevices = .{
    .console_count = config.max_console_devices,
    .port_count = config.max_ports,
    .drive_count = config.max_drive_devices,
    .eth_count = config.max_eth_devices,
    .cpu_count = 2,
};

fn busWithEveryDevice() !devices.DeviceBus {
    var bus: devices.DeviceBus = try .initWithConsoles(
        allocator,
        .{ .count = every_device.console_count, .ports = every_device.port_count },
        &@as([config.max_drive_devices]u64, @splat(1 << 30)),
        &@as([config.max_eth_devices]devices.NetDeviceSpec, @splat(.{ .mac = .{ 2, 0, 0, 0, 0, 1 } })),
    );
    // The first drive is read-only, as an image is; the others can be written.
    for (1..config.max_drive_devices) |index| bus.enableBlockDiscard(index);
    return bus;
}

fn writeAddressMap(w: *Writer) !void {
    try section(w, "Addresses that answer",
        \\With every device; by pages of 4 KiB. The rest below the RAM is an external abort.
        \\
    );
    try w.print("{x:0>8}-{x:0>8}  low RAM\n", .{ 0, boot.low_ram_size - 1 });
    const areas = [_]struct { u64, []const u8 }{
        .{ boot.gic_dist_base_addr, "GIC distributor" },
        .{ boot.gic_cpu_base_addr, "GIC CPU interface" },
        .{ boot.gic_redist_base_addr, "GIC redistributors" },
        .{ boot.virtio_base_addr, "virtio devices, a page each" },
        .{ boot.default_htif_base_addr, "HTIF" },
        .{ boot.clint_base_addr, "CLINT" },
        .{ boot.plic_base_addr, "PLIC" },
    };
    const page = 4096;
    for ([_]u32{ 1, 2 }) |cores| {
        var bus = try busWithEveryDevice();
        defer bus.deinit(allocator);
        var gic: gicv3.Gic3 = .init(io, cores);
        if (cores > 1) bus.gic3 = &gic;
        try w.print("{s}\n", .{if (cores == 1) "one core" else "two cores"});
        var start: ?u64 = null;
        var addr: u64 = 0;
        while (addr <= boot.ram_base_addr) : (addr += page) {
            const answers = addr < boot.ram_base_addr and bus.read(addr, .u32) != null;
            const name = for (areas) |area| {
                if (area[0] == addr) break true;
            } else false;
            if (start) |first| if (!answers or name) {
                try w.print("{x:0>8}-{x:0>8}  {s}\n", .{ first, addr - 1, for (areas) |area| {
                    if (area[0] == first) break area[1];
                } else "?" });
                start = null;
            };
            if (answers and start == null) start = addr;
        }
    }
    try w.print("{x:0>8}-          RAM\n", .{boot.ram_base_addr});
}

/// The registers of `bus` from `base` that do not read 0, equal neighbours on one line.
fn writeFrame(w: *Writer, bus: *devices.DeviceBus, name: []const u8, base: u64, size: u64) !void {
    var offset: u64 = 0;
    while (offset < size) {
        const value = bus.read(base + offset, .u32).?;
        var end = offset + 4;
        while (end < size and bus.read(base + end, .u32).? == value) end += 4;
        if (value != 0) {
            try w.print("{s}+{x:0>4}", .{ name, offset });
            if (end - offset > 4) try w.print("-{x:0>4}", .{end - 4}) else try w.writeAll("     ");
            try w.print("  {x:>8}\n", .{value});
        }
        offset = end;
    }
}

fn writeInterruptControllers(w: *Writer) !void {
    try section(w, "Registers of the interrupt controllers, fresh", "Those that do not read 0.\n");
    var bus = try busWithEveryDevice();
    defer bus.deinit(allocator);
    try w.writeAll("one core: GICv2\n");
    try writeFrame(w, &bus, "GICD", boot.gic_dist_base_addr, 0x1_0000);
    try writeFrame(w, &bus, "GICC", boot.gic_cpu_base_addr, 0x1_0000);
    try w.writeAll("two cores: GICv3\n");
    var gic: gicv3.Gic3 = .init(io, 2);
    bus.gic3 = &gic;
    try writeFrame(w, &bus, "GICD ", boot.gic_dist_base_addr, gicv3.dist_size);
    for ([_][]const u8{ "GICR0", "GICR1" }, 0..) |name, core| {
        try writeFrame(w, &bus, name, boot.gic_redist_base_addr + core * gicv3.redist_stride, gicv3.redist_stride);
    }
}

fn writeDevices(w: *Writer) !void {
    try section(w, "Virtio devices",
        \\As the driver reads them after it has reset them. The drives have 1 GiB; the first one is
        \\read-only. "INTID" is the interrupt, "queues" their number * the largest size, "config" the
        \\bytes of the config space up to the last one that is not 0.
        \\
        \\address   INTID  device  vendor  version  features   queues  kind, config
    );
    var bus = try busWithEveryDevice();
    defer bus.deinit(allocator);
    for (bus.virtio, 0..) |*dev, index| {
        const base = boot.virtio_base_addr + index * boot.virtio_size;
        try std.testing.expectEqual(@as(?u64, 0x7472_6976), bus.read(base, .u32));
        _ = bus.write(base + 0x70, 0, .u32); // Status: reset
        bus.raiseVirtioUsedBufferInterrupt(dev);
        var intid: usize = 0;
        for (bus.gic.pending, 0..) |word, n| {
            if (word != 0) intid = n * 32 + @ctz(word);
        }
        _ = bus.write(base + 0x64, 1, .u32); // InterruptACK
        var features: [2]u64 = undefined;
        for (&features, 0..) |*half, sel| {
            _ = bus.write(base + 0x14, sel, .u32);
            half.* = bus.read(base + 0x10, .u32).?;
        }
        var queues: u64 = 0;
        const size = bus.read(base + 0x34, .u32).?;
        while (bus.read(base + 0x34, .u32).? == size and size != 0) {
            queues += 1;
            _ = bus.write(base + 0x30, queues, .u32);
        }
        // The queues are of one size, and no other one follows.
        try std.testing.expectEqual(@as(?u64, 0), bus.read(base + 0x34, .u32));
        try w.print("{x:0>8}  {d:>5}  {d:>6}  {x:>6}  {d:>7}  {x:>9}  {d:>3}*{d:<4}{t}", .{
            base,                            intid,  bus.read(base + 8, .u32).?, bus.read(base + 12, .u32).?, bus.read(base + 4, .u32).?,
            features[1] << 32 | features[0], queues, size,                       dev.kind,
        });
        var space: [devices.VirtioDevice.config_space_size]u8 = undefined;
        var used: usize = 0;
        for (&space, 0..) |*byte, offset| {
            byte.* = @intCast(bus.read(base + 0x100 + offset, .u8).?);
            if (byte.* != 0) used = offset + 1;
        }
        for (space[0..used], 0..) |byte, offset| try w.print("{s}{x:0>2}", .{ if (offset % 4 == 0) " " else "", byte });
        try w.writeAll("\n");
    }
}

// -- Device tree -----------------------------------------------------------------

fn writeDeviceTrees(w: *Writer) !void {
    const mib = 1 << 20;
    const Case = struct { title: []const u8, ram: u64, kernel: u64, initrd: u64, devices: boot.RuntimeDevices };
    for ([_]Case{
        .{ .title = "one core, 128 MiB", .ram = 128 * mib, .kernel = 16 * mib, .initrd = 0, .devices = .{} },
        .{ .title = "two cores, 1 GiB, with an initrd", .ram = 1024 * mib, .kernel = 16 * mib + 1, .initrd = 4 * mib + 1, .devices = .{ .cpu_count = 2, .drive_count = 1, .eth_count = 1 } },
        .{ .title = "every device, two cores, 8 GiB", .ram = 8192 * mib, .kernel = 16 * mib, .initrd = 0, .devices = every_device },
    }) |case| {
        const layout: boot.Layout = try .compute(case.ram, 0, case.kernel, case.initrd, case.devices);
        const blob = try fdt.build(allocator, .{
            .ram_size = layout.ram_size,
            .kernel_addr = layout.kernel_addr,
            .kernel_size = layout.kernel_size,
            .cmdline = "the config's",
            .initrd_addr = layout.initrd_addr,
            .initrd_size = layout.initrd_size,
            .virtio_count = layout.virtio_count,
            .cpu_count = case.devices.cpu_count,
        });
        defer allocator.free(blob);
        var title: [80]u8 = undefined;
        var text: [80]u8 = undefined;
        try section(
            w,
            try std.fmt.bufPrint(&title, "Device tree: {s}", .{case.title}),
            try std.fmt.bufPrint(&text, "The tree is at {x}.\n", .{layout.fdt_addr}),
        );
        var tree: Tree = .{ .blob = blob };
        try tree.write(w);
    }
}

/// Writes a flattened device tree in the form that dtc reads.
const Tree = struct {
    blob: []const u8,
    at: usize = 0,

    fn number(self: Tree, offset: usize) u32 {
        return std.mem.readInt(u32, self.blob[offset..][0..4], .big);
    }

    fn next(self: *Tree) u32 {
        defer self.at += 4;
        return self.number(self.at);
    }

    fn write(self: *Tree, w: *Writer) !void {
        self.at = self.number(8);
        try std.testing.expectEqual(@as(u32, 1), self.next());
        try self.writeNode(w, 0);
        try std.testing.expectEqual(@as(u32, 9), self.next());
        try w.writeByte('\n');
    }

    /// After FDT_BEGIN_NODE, to the FDT_END_NODE of this node.
    fn writeNode(self: *Tree, w: *Writer, depth: usize) !void {
        const name = std.mem.sliceTo(self.blob[self.at..], 0);
        self.at = std.mem.alignForward(usize, self.at + name.len + 1, 4);
        // The many virtio nodes take a line each.
        const on_one_line = std.mem.startsWith(u8, name, "virtio@");
        try w.splatByteAll(' ', depth * 4);
        try w.print("{s} {{", .{if (depth == 0) "/" else name});
        while (true) {
            const token = self.next();
            if (on_one_line) {
                try w.writeByte(' ');
            } else {
                try w.writeByte('\n');
                if (token != 1) try w.splatByteAll(' ', (if (token == 2) depth else depth + 1) * 4);
            }
            switch (token) {
                1 => try self.writeNode(w, depth + 1),
                2 => return w.writeAll("};"),
                3 => {
                    const len = self.next();
                    const property = std.mem.sliceTo(self.blob[self.number(12) + self.next() ..], 0);
                    const value = self.blob[self.at..][0..len];
                    self.at = std.mem.alignForward(usize, self.at + len, 4);
                    try w.writeAll(property);
                    try writeValue(w, value);
                    try w.writeByte(';');
                },
                else => return error.InvalidDeviceTree,
            }
        }
    }

    fn writeValue(w: *Writer, value: []const u8) !void {
        if (value.len == 0) return;
        const is_text = value[value.len - 1] == 0 and value[0] != 0 and for (value) |byte| {
            if (byte != 0 and !std.ascii.isPrint(byte)) break false;
        } else true;
        if (is_text) {
            var strings = std.mem.splitScalar(u8, value[0 .. value.len - 1], 0);
            try w.print(" = \"{s}\"", .{strings.first()});
            while (strings.next()) |string| try w.print(", \"{s}\"", .{string});
            return;
        }
        try w.writeAll(" = <");
        for (std.mem.bytesAsSlice([4]u8, value), 0..) |cell, index| {
            try w.print("{s}0x{x}", .{ if (index == 0) "" else " ", std.mem.readInt(u32, &cell, .big) });
        }
        try w.writeAll(">");
    }
};

// -- 9p --------------------------------------------------------------------------

fn writeNineP(w: *Writer) !void {
    try section(w, "9p", "The answer to Tversion with this msize.\n");
    for ([_]u32{ 0, 4096, 8192, 8193, 65536, 1 << 20, std.math.maxInt(u32) }) |msize| {
        var backend: ninep.Backend = .initEmpty();
        defer backend.deinit(allocator, io);
        var request: [6]u8 = @splat(0);
        std.mem.writeInt(u32, request[0..4], msize, .little);
        var reader: ninep.P9Reader = .{ .data = &request };
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(allocator);
        try ninep.handleRequest(allocator, io, &backend, &reader, &reply, 100, null);
        try w.print("{d:>10} -> {d} {s}\n", .{ msize, std.mem.readInt(u32, reply.items[0..4], .little), reply.items[6..] });
    }
}

// -- What is saved ---------------------------------------------------------------

/// The enums in `T`, without those that are already in `found`.
fn enumsIn(comptime T: type, comptime found: []const type) []const type {
    comptime var all = found;
    switch (@typeInfo(T)) {
        .@"enum" => for (found) |known| {
            if (known == T) break;
        } else {
            all = all ++ .{T};
        },
        .@"struct" => |info| for (info.field_types) |field_type| {
            all = enumsIn(field_type, all);
        },
        .array => |info| all = enumsIn(info.child, all),
        .optional => |info| all = enumsIn(info.child, all),
        else => {},
    }
    return all;
}

fn writeEnums(w: *Writer) !void {
    try section(w, "Names that a saved machine has as numbers", "The id of a file (layoutHash) does not notice when these change.\n");
    @setEvalBranchQuota(100_000);
    // SavedCore has it as a plain number.
    const enums = comptime blk: {
        var enums: []const type = &.{smp.PowerState};
        for (snapshot.saved_types) |T| enums = enumsIn(T, enums);
        break :blk enums;
    };
    inline for (enums) |T| {
        const info = @typeInfo(T).@"enum";
        try w.print("{s} ({s})\n", .{ @typeName(T), @typeName(info.tag_type) });
        inline for (info.field_names, info.field_values) |name, value| try w.print("    {d} {s}\n", .{ value, name });
    }
}

/// The state of a machine as a snapshot has it, without the Cpus, whose size is
/// different from build to build.
fn savedState(machine: *Machine) ![]u8 {
    var all: Writer.Allocating = .init(allocator);
    defer all.deinit();
    try snapshot.writeState(io, &all.writer, machine.parts.machine);
    const cpus = 2 * @sizeOf(Cpu);
    return std.mem.concat(allocator, u8, &.{ all.written()[0..4], all.written()[4 + cpus ..] });
}

/// Finds where a field is in the state: changes it and looks which bytes are others then.
const Finder = struct {
    w: *Writer,
    machine: *Machine,
    state: []const u8,
    /// Where the next field should begin.
    at: usize = 0,

    fn line(self: *Finder, at: usize, len: usize) !void {
        try self.w.print("{d:>6} {d:>5}  ", .{ at, len });
        self.at = @max(self.at, at + len);
    }

    /// Something that does not change alone: a number with its value.
    fn number(self: *Finder, comptime T: type, name: []const u8) !void {
        const at = self.at;
        const len = @divExact(@typeInfo(T).int.bits, 8);
        const value = std.mem.readInt(T, self.state[at..][0..len], .little);
        try self.line(at, len);
        try self.w.print("{s} = {d}\n", .{ name, value });
    }

    fn gap(self: *Finder, end: usize) !void {
        if (end <= self.at) return;
        try self.line(self.at, end - self.at);
        try self.w.writeAll("(none of the fields here)\n");
    }

    fn field(self: *Finder, name: []const u8, pointer: anytype) !void {
        const T = @typeInfo(@TypeOf(pointer)).pointer.child;
        const old = pointer.*;
        defer pointer.* = old;
        switch (@typeInfo(T)) {
            .bool => pointer.* = !old,
            .@"enum" => pointer.* = std.enums.fromInt(T, @backingInt(old) + 1) orelse std.enums.fromInt(T, 0).?,
            else => return self.bytes(name, std.mem.asBytes(pointer)),
        }
        // Another member is another low byte only.
        try self.find(name, if (T == bool) 0 else @sizeOf(T));
    }

    fn bytes(self: *Finder, name: []const u8, all: []u8) !void {
        for (all) |*byte| byte.* = ~byte.*;
        defer for (all) |*byte| {
            byte.* = ~byte.*;
        };
        try self.find(name, 0);
    }

    fn find(self: *Finder, name: []const u8, least_size: usize) !void {
        const state = try savedState(self.machine);
        defer allocator.free(state);
        try std.testing.expectEqual(self.state.len, state.len);
        const first = std.mem.indexOfDiff(u8, self.state, state) orelse return self.w.print("              {s}: not saved\n", .{name});
        var last = state.len - 1;
        while (state[last] == self.state[last]) last -= 1;
        try self.gap(first);
        try self.line(first, @max(last + 1 - first, least_size));
        try self.w.writeAll(name);
        if (least_size == 0 and first == last) {
            const changed = state[first] ^ self.state[first];
            if (@popCount(changed) == 1) try self.w.print(", bit {d}", .{@ctz(changed)});
        }
        try self.w.writeAll("\n");
    }
};

fn writeFile(w: *Writer) !void {
    try section(w, "The file of a saved machine",
        \\Its first page (integers are little-endian):
        \\
        \\offset  size
    );
    const header = @typeInfo(snapshot.Header).@"struct";
    inline for (header.field_names, header.field_types) |name, T| {
        try w.print("{d:>6} {d:>5}  {s}\n", .{ @offsetOf(snapshot.Header, name), @sizeOf(T), name });
    }
    try w.print("magic is \"{s}\", or \"{s}\" in the web build. The state is at {d}, the RAM at a multiple of {d}.\n", .{
        &snapshot.magic, &snapshot.sparse_magic, snapshot.header_size, snapshot.ram_alignment,
    });

    try section(w, "The state of a saved machine",
        \\Of two cores, the second one off, with a share that has one file open. Counted without the
        \\Cpus, whose size is different from build to build: the boot core's is at 4, the other's
        \\follows it. The id of a file says how the Cpus and the structs are laid out; the order here
        \\is up to the code.
        \\
        \\offset  size
    );
    const machine = try Machine.create(2);
    defer machine.destroy();
    const shared = machine.parts.machine.smp.?;
    const runtime = &machine.parts.runtime;
    const bus = &machine.parts.bus;

    // A share of a folder that does not exist, with a file from elsewhere.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const time: std.Io.Timestamp = .fromNanoseconds(1_600_000_000 * std.time.ns_per_s);
    var root = "/no/such/folder".*;
    const share = &runtime.ninep_backends[2];
    share.deinit(allocator, io);
    share.* = .init(&root, null, &.{});
    {
        const file = try tmp.dir.createFile(io, "open", .{});
        errdefer file.close(io);
        try file.setLength(io, 5);
        try file.setTimestamps(io, .{ .access_timestamp = .{ .new = time }, .modify_timestamp = .{ .new = time } });
        const path = try allocator.dupe(u8, "/no/such/folder/open");
        errdefer allocator.free(path);
        try share.fids.append(allocator, .{ .fid = 1, .uid = 0, .path = path, .host_file = file });
    }

    const state = try savedState(machine);
    defer allocator.free(state);
    var f: Finder = .{ .w = w, .machine = machine, .state = state };
    try f.number(u32, "cores");
    try f.field("cores[1].power", &shared.per_cpu[1].power.raw);
    try f.field("cores[1].entry", &shared.per_cpu[1].entry);
    try f.field("cores[1].context", &shared.per_cpu[1].context);
    inline for (.{ "ctlr", "spi_enabled", "spi_latch", "spi_level", "spi_active", "spi_edge", "spi_group", "spi_prio", "spi_route" }) |name| {
        try f.field("gic3." ++ name, &@field(shared.gic, name));
    }
    try f.field("gic3.cpus[0]", &shared.gic.cpus[0]);
    try f.field("gic3.cpus[1]", &shared.gic.cpus[1]);
    try f.field("image.layout", &machine.parts.machine.image.layout);
    try f.field("devices.htif", &bus.htif);
    try f.field("devices.plic", &bus.plic);
    try f.field("devices.gic", &bus.gic);
    try f.number(u32, "devices.virtio.len");
    try f.bytes("devices.virtio", std.mem.sliceAsBytes(bus.virtio));
    try f.field("devices.pending_notifies", &bus.pending_notifies);
    try f.field("devices.pending_notify_head", &bus.pending_notify_head);
    try f.field("devices.pending_notify_len", &bus.pending_notify_len);
    try f.number(u64, "low_ram.len");
    try f.bytes("low_ram", machine.parts.machine.image.low_ram);
    inline for (.{ "init_start", "init_done", "init_str_pos", "init_done_pos", "pending_equals" }) |name| {
        try f.field("runtime.console." ++ name, &@field(runtime.console, name));
    }
    inline for (.{ "acceptance_seen_boot", "acceptance_seen_arch", "acceptance_seen_alpine" }) |name| {
        try f.field("runtime." ++ name, &@field(runtime, name));
    }
    for (runtime.ninep_backends[0..2]) |*backend| {
        try f.number(u32, "9p share: root_path.len");
        if (backend.root_path.len != 0) {
            try std.testing.expectEqualStrings(backend.root_path, state[f.at..][0..backend.root_path.len]);
            try f.line(f.at, backend.root_path.len);
            try w.print("9p share: root_path = {s}\n", .{backend.root_path});
        }
        try f.field("9p share: msize", &backend.msize);
        try f.number(u32, "9p share: fids.len");
    }
    try f.number(u32, "9p share: root_path.len");
    try f.bytes("9p share: root_path", &root);
    try f.field("9p share: msize", &share.msize);
    try f.number(u32, "9p share: fids.len");
    try f.number(u64, "9p share: inode of root_path");
    const fid = &share.fids.items[0];
    inline for (.{ "fid", "uid", "opened", "is_dir", "readable", "writable", "append" }) |name| {
        try f.field("9p fid: " ++ name, &@field(fid, name));
    }
    {
        fid.gone = 1;
        defer fid.gone = 0;
        try f.find("9p fid: gone", 0);
    }
    try f.field("9p fid: inode", &fid.inode);
    try f.number(u64, "9p fid: size of the open file");
    try f.number(i96, "9p fid: its time of the last change, in ns");
    try f.number(u32, "9p fid: path.len");
    try f.bytes("9p fid: path", fid.path);
    try f.field("runtime.ports", &runtime.ports);
    try f.gap(state.len);
}

test "what a guest sees is what guest-view.txt says" {
    if (comptime !smp.enabled) return error.SkipZigTest;
    var view: Writer.Allocating = .init(allocator);
    defer view.deinit();
    try writeView(&view.writer);
    const now = view.written();
    const was = @embedFile("guest-view.txt");
    if (std.mem.eql(u8, now, was)) return;

    const path = ".zig-cache/guest-view.txt";
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = now });
    var old = std.mem.splitScalar(u8, was, '\n');
    var new = std.mem.splitScalar(u8, now, '\n');
    var line: usize = 1;
    const a, const b = while (true) : (line += 1) {
        const a = old.next();
        const b = new.next();
        if (a == null or b == null or !std.mem.eql(u8, a.?, b.?)) break .{ a orelse "", b orelse "" };
    };
    std.debug.print(
        \\
        \\What a guest sees, or what is saved, has changed: src/tinyarm/guest-view.txt, line {d}.
        \\  was: {s}
        \\  now: {s}
        \\All of it: diff src/tinyarm/guest-view.txt {s}
        \\If you did not want this, look for the cause. If you did, raise machine_format in
        \\src/tinyarm/snapshot.zig (docs/DEVELOPMENT.md, "Saved Machines"), run the tests again, and:
        \\  cp {s} src/tinyarm/guest-view.txt
        \\
    , .{ line, a, b, path, path });
    return error.GuestViewChanged;
}
