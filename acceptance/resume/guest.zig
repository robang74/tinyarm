//! The guest of acceptance/resume.sh: no OS, on the machine with a device tree (the other
//! one cannot be saved). On every core, all the time, it does what a resume can get wrong:
//! changes code and calls it, its own and one that core 0 changes for all; moves pages
//! under TLBI, likewise; counts with atomics; keeps values in every register; takes
//! interrupts of timers, other cores and devices; rewrites pages of RAM and sectors of a
//! disk after a look at what they hold. Whatever is not as it was left is reported in a
//! line that starts with WRONG.
//!
//! Between guest and host, on the console:
//!   ==========        the guest is there; the engine answers "=\n"
//!   hello             it reads lines
//!   > plan +-0~       one letter for each core but the first: + works, - was turned off,
//!                     0 was never on, ~ is turned on and off all the time
//!   READY             it is as the plan says; the host may save it at any moment
//!   tick MS           the guest's clock, four times a second
//!   > after           (after the resume) compare the machine with what it was, turn on
//!                     what is off, go on for five seconds, turn the last core off and on
//!                     once more, stop all, compare the sums
//!   DONE              nothing more follows but the power-off
const std = @import("std");

const max_cores = 4;
const run_seconds = 5;

// Physical addresses. All is mapped at the same place of both halves (entry.S), and the
// guest runs in the upper one. The windows are pages at 2 GB: a pair for all cores and one
// for each, of which one is used in the lower half and one in the upper.
const upper: usize = 0xffff_ff80_0000_0000;
const l3 = 0x4300_2000;
const windows = 0x8000_0000;
const frames = 0x4400_0000; // three for each pair
const rings = 0x4410_0000;
const buffers = 0x4411_0000;
const own_code = 0x4420_0000; // 16 pages for each core
const common_code = 0x4430_0000;
const own_pages = 0x4500_0000;
const pages_per_core = 256;
const sectors_per_core = 64;
const asid = 7;

const console_base = 0x0a00_0000;
const disk_base = 0x0a00_1000;
const virtio_devices = 5; // console, disk, three shares
const first_device_interrupt = 32 + 16;
const virtual_timer = 27;
const physical_timer = 30;
const other_core = 1;

extern fn coreEntry() callconv(.naked) void;
extern fn changeAndCall(page: usize, rounds: u64, first: u64, calls: u64) u64;
extern fn callAndCount(function: usize, value: u64, calls: u64) u64;
extern fn countAtomically(counters: *[4][8]u64, times: u64) void;
extern fn fillRegisters(number: u64) void;
extern fn changedRegisters(number: u64) u64;
extern fn fillPage(page: usize, first: u64, step: u64) void;
extern fn wrongWords(page: usize, first: u64, step: u64) u64;

fn reg(comptime T: type, addr: usize) *volatile T {
    return @ptrFromInt(upper + addr);
}

fn physical(pointer: anytype) u64 {
    return @intFromPtr(pointer) - upper;
}

inline fn mrs(comptime name: []const u8) u64 {
    return asm volatile ("mrs %[value], " ++ name
        : [value] "=r" (-> u64),
    );
}

inline fn msr(comptime name: []const u8, value: u64) void {
    asm volatile ("msr " ++ name ++ ", %[value]"
        :
        : [value] "r" (value),
        : .{ .memory = true });
}

inline fn does(comptime instructions: []const u8) void {
    asm volatile (instructions ::: .{ .memory = true });
}

fn now() u64 {
    does("isb");
    return mrs("cntvct_el0");
}

fn psci(function: u64, a: u64, b: u64, c: u64) i64 {
    return asm volatile ("hvc #0"
        : [ret] "={x0}" (-> i64),
        : [function] "{x0}" (function),
          [a] "{x1}" (a),
          [b] "{x2}" (b),
          [c] "{x3}" (c),
        : .{ .memory = true, .x4 = true, .x5 = true, .x6 = true, .x7 = true });
}
const psci_cpu_off = 0x8400_0002;
const psci_cpu_on = 0xc400_0003;
const psci_affinity_info = 0xc400_0004;
const psci_system_off = 0x8400_0008;

// -- What went wrong ---------------------------------------------------------

const Kind = enum {
    own_code,
    other_code,
    own_mapping,
    other_mapping,
    atomics,
    registers,
    clock_back,
    clock_jump,
    core_interrupt,
    device_interrupt,
    timer,
    ram,
    disk,

    fn text(kind: Kind) []const u8 {
        return switch (kind) {
            .own_code => "calls ran old code after this core's own IC IVAU",
            .other_code => "calls ran old code after another core changed it",
            .own_mapping => "an old mapping was used after this core's own TLBI",
            .other_mapping => "an old mapping was used after another core's TLBI",
            .atomics => "an atomic count is not the sum of what the cores added",
            .registers => "FP registers lost their values",
            .clock_back => "the counter stepped back",
            .clock_jump => "the counter jumped",
            .core_interrupt => "an interrupt of another core did not come",
            .device_interrupt => "an interrupt of the disk did not come",
            .timer => "a timer's interrupt came too early or too late",
            .ram => "words of a page of RAM are not what was written",
            .disk => "a sector is not what was written",
        };
    }
};

const Wrong = extern struct { count: u64 = 0, said: u64 = 0, core: u64 = 0, is: u64 = 0, was: u64 = 0 };
const kinds = std.enums.values(Kind);
/// One for each kind, and one for each system register.
var wrongs: [kinds.len + all_registers.len]Wrong = @splat(.{});
var anything_wrong = false;

/// From any core. The boot core prints it, the first of each kind.
fn wrong(kind: Kind, core: usize, is: u64, was: u64) void {
    note(&wrongs[@backingInt(kind)], core, is, was);
}

fn note(entry: *Wrong, core: usize, is: u64, was: u64) void {
    if (@atomicRmw(u64, &entry.count, .Add, 1, .acq_rel) != 0) return;
    entry.core = core;
    entry.is = is;
    entry.was = was;
    @atomicStore(u64, &entry.said, 1, .release);
}

fn sayWrongs() void {
    for (&wrongs, 0..) |*entry, i| {
        if (@atomicLoad(u64, &entry.said, .acquire) != 1) continue;
        entry.said = 2;
        anything_wrong = true;
        const text = if (i < kinds.len) kinds[i].text() else all_registers[i - kinds.len];
        print("WRONG {s} (core {d}: {x}, not {x})\n", .{ text, entry.core, entry.is, entry.was });
    }
}

fn say(comptime format: []const u8, arguments: anytype) void {
    anything_wrong = true;
    print("WRONG " ++ format ++ "\n", arguments);
}

// -- virtio ------------------------------------------------------------------

const Queue = struct {
    const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
    const size = 4;

    base: usize,
    index: u16,
    ring: usize,
    used: u16 = 0,
    offered: u16 = 0,

    fn desc(self: Queue, number: usize) *volatile Desc {
        return reg(Desc, self.ring + number * 16);
    }

    fn offer(self: *Queue, head: u16) void {
        reg(u16, self.ring + 0x104 + 2 * @as(usize, self.offered % size)).* = head;
        self.offered +%= 1;
        does("dmb ish");
        reg(u16, self.ring + 0x102).* = self.offered;
        does("dsb sy");
        reg(u32, self.base + 0x050).* = self.index;
    }

    fn answered(self: *const Queue) bool {
        const there = reg(u16, self.ring + 0x202).*;
        does("dmb ish");
        return there != self.used;
    }

    fn request(self: *Queue, parts: []const Desc) void {
        for (parts, 0..) |part, number| {
            var linked = part;
            linked.flags |= @intFromBool(number + 1 < parts.len);
            linked.next = @intCast(number + 1);
            self.desc(number).* = linked;
        }
        self.offer(0);
    }
};

const device_writes = 2;

fn openDevice(base: usize, queues: []Queue) void {
    reg(u32, base + 0x070).* = 0;
    reg(u32, base + 0x070).* = 1 | 2; // ACKNOWLEDGE, DRIVER
    reg(u32, base + 0x024).* = 1;
    reg(u32, base + 0x020).* = 1; // VERSION_1
    reg(u32, base + 0x070).* = 1 | 2 | 8; // FEATURES_OK
    for (queues) |queue| {
        reg(u32, base + 0x030).* = queue.index;
        reg(u32, base + 0x038).* = Queue.size;
        for ([_]usize{ 0x080, 0x090, 0x0a0 }, [_]usize{ 0, 0x100, 0x200 }) |register, offset| {
            reg(u32, base + register).* = @intCast(queue.ring + offset);
            reg(u32, base + register + 4).* = 0;
        }
        reg(u32, base + 0x044).* = 1;
    }
    reg(u32, base + 0x070).* = 1 | 2 | 8 | 4; // DRIVER_OK
}

var input: Queue = .{ .base = console_base, .index = 0, .ring = rings };
var output: Queue = .{ .base = console_base, .index = 1, .ring = rings + 0x1000 };
var disk: Queue = .{ .base = disk_base, .index = 0, .ring = rings + 0x2000 };
var device_interrupts: [virtio_devices]u64 = @splat(0);

/// Only the boot core prints.
fn write(text: []const u8) void {
    output.request(&.{.{ .addr = physical(text.ptr), .len = @intCast(text.len), .flags = 0, .next = 0 }});
    while (!output.answered()) {}
    output.used +%= 1;
}

var line_buffer: [256]u8 = undefined;

fn print(comptime format: []const u8, arguments: anytype) void {
    write(std.fmt.bufPrint(&line_buffer, format, arguments) catch unreachable);
}

const input_size = 64;
var typed: [128]u8 = undefined;
var typed_len: usize = 0;

fn offerInput() void {
    for (0..Queue.size) |number| {
        input.desc(number).* = .{ .addr = buffers + 0x1000 + number * input_size, .len = input_size, .flags = device_writes, .next = 0 };
        input.offer(@intCast(number));
    }
}

/// The next line from the host, once it is whole.
fn readLine(line: *[128]u8) ?[]const u8 {
    while (input.answered()) {
        const element = input.ring + 0x204 + 8 * @as(usize, input.used % Queue.size);
        const head = reg(u32, element).*;
        const len = reg(u32, element + 4).*;
        input.used +%= 1;
        for (0..len) |i| {
            typed[typed_len] = reg(u8, buffers + 0x1000 + head * input_size + i).*;
            typed_len = @min(typed_len + 1, typed.len - 1);
        }
        input.offer(@intCast(head));
    }
    const end = std.mem.indexOfScalar(u8, typed[0..typed_len], '\n') orelse return null;
    @memcpy(line[0..end], typed[0..end]);
    std.mem.copyForwards(u8, typed[0 .. typed_len - end - 1], typed[end + 1 .. typed_len]);
    typed_len -= end + 1;
    return line[0..end];
}

// -- Cores -------------------------------------------------------------------

const Core = extern struct {
    /// Works, and takes part in what core 0 changes for all.
    works: u32 align(128) = 0,
    /// Asked by core 0 to turn itself off, or to stop for good.
    leave: u32 = 0,
    stop: u32 = 0,
    /// Asked to compare all of its pages and sectors before it changes more of them.
    compare: u32 = 0,
    stopped: u32 = 0,
    /// How often it was turned on, by whomever, and how often by core 0.
    starts: u32 = 0,
    asked_starts: u32 = 0,
    rounds: u64 = 0,
    seen: u64 = 0,
    calls_sent: u64 = 0,
    calls_got: u64 = 0,
    ticks: u64 = 0,
    /// The virtual timer has fired since the core was turned on.
    ticked: bool = false,
    nap_is_over: u32 = 0,
    adds: u64 = 0,
    moves: u64 = 1,
    code: u64 = 0,
    writes: u64 = 0,
    clock: u64 = 0,
    random: u64 = 0,
    registers: [all_registers.len]u64 = @splat(0),
};
var cores: [max_cores]Core = @splat(.{});
var core_count: usize = 1;
var hz: u64 = 0;

var lead_lock: u32 align(128) = 0;
var disk_lock: u32 align(128) = 0;
var generation: u64 align(128) = 1;
var newest_clock: u64 align(128) = 0;
var counters: [4][8]u64 align(128) = @splat(@splat(0));
var page_versions: [max_cores][pages_per_core]u32 = @splat(@splat(0));
var sector_numbers: [max_cores][sectors_per_core]u32 = @splat(@splat(0));

fn lock(word: *u32) void {
    while (@cmpxchgWeak(u32, word, 0, 1, .acquire, .monotonic) != null) {}
}

fn unlock(word: *u32) void {
    @atomicStore(u32, word, 0, .release);
}

const identity = [_][]const u8{
    "midr_el1",         "mpidr_el1",        "ctr_el0",          "dczid_el0",
    "cntfrq_el0",       "id_aa64pfr0_el1",  "id_aa64pfr1_el1",  "id_aa64dfr0_el1",
    "id_aa64isar0_el1", "id_aa64isar1_el1", "id_aa64isar2_el1", "id_aa64mmfr0_el1",
    "id_aa64mmfr1_el1", "id_aa64mmfr2_el1",
};
const registers = identity ++ [_][]const u8{
    "sctlr_el1", "ttbr0_el1",   "ttbr1_el1",      "tcr_el1", "mair_el1",    "vbar_el1",  "cpacr_el1",
    "tpidr_el0", "tpidrro_el0", "contextidr_el1", "sp_el0",  "cntkctl_el1", "currentel",
};
const gic_registers = [_][]const u8{ "icc_pmr_el1", "icc_sre_el1", "icc_igrpen1_el1" };
const all_registers = registers ++ gic_registers;

fn readRegisters(values: *[all_registers.len]u64) void {
    inline for (registers, 0..) |name, i| values[i] = mrs(name);
    inline for (gic_registers, registers.len..) |name, i| values[i] = if (core_count > 1) mrs(name) else 0;
}

/// What a kernel asks the machine once and keeps: devices, interrupt controller, PSCI.
fn readMachine(values: *[64]u64) []u64 {
    var n: usize = 0;
    for (0..virtio_devices) |device| {
        const base = console_base + device * 0x1000;
        for ([_]usize{ 0x000, 0x004, 0x008, 0x00c }) |offset| {
            values[n] = reg(u32, base + offset).*;
            n += 1;
        }
        for (0..2) |half| {
            reg(u32, base + 0x014).* = @intCast(half);
            values[n] = reg(u32, base + 0x010).*;
            n += 1;
        }
    }
    for ([_]usize{ 0x004, 0x008 }) |offset| {
        values[n] = reg(u32, 0x0800_0000 + offset).*;
        n += 1;
    }
    for ([_]u64{ 0x8400_0000, 0x8400_0006 }) |function| {
        values[n] = @bitCast(psci(function, 0, 0, 0));
        n += 1;
    }
    for ([_]u64{ psci_cpu_off, psci_cpu_on, psci_affinity_info, psci_system_off, 0x8400_0009, 0xc400_0001 }) |function| {
        values[n] = @bitCast(psci(0x8400_000a, function, 0, 0));
        n += 1;
    }
    return values[0..n];
}

fn startInterrupts(core: usize) void {
    if (core_count == 1) { // GICv2
        reg(u32, 0x0800_0100).* = 1 << virtual_timer | 1 << physical_timer;
        reg(u32, 0x0800_0104).* = 3 << (first_device_interrupt - 32);
        reg(u32, 0x0800_0000).* = 1;
        reg(u32, 0x0801_0004).* = 0xf0;
        reg(u32, 0x0801_0000).* = 1;
    } else { // GICv3
        if (core == 0) {
            reg(u32, 0x0800_0000).* = 1 << 4 | 1 << 1; // affinity routing, group 1
            reg(u32, 0x0800_0084).* = 0xffff_ffff;
            reg(u32, 0x0800_0104).* = 3 << (first_device_interrupt - 32); // to core 0
        }
        const redistributor = 0x080a_0000 + core * 0x2_0000;
        reg(u32, redistributor + 0x14).* = 0; // awake
        while (reg(u32, redistributor + 0x14).* & 4 != 0) {}
        reg(u32, redistributor + 0x1_0080).* = 0xffff_ffff;
        reg(u32, redistributor + 0x1_0100).* = 1 << other_core | 1 << virtual_timer | 1 << physical_timer;
        msr("icc_sre_el1", 7);
        does("isb");
        msr("icc_pmr_el1", 0xf0);
        msr("icc_igrpen1_el1", 1);
    }
    does("isb");
    cores[core].ticked = false;
    msr("cntv_cval_el0", now() + hz / ticks_per_second);
    msr("cntv_ctl_el0", 1);
    does("isb\nmsr daifclr, #2");
}
const ticks_per_second = 100;

export fn interrupt() void {
    const core = mrs("tpidr_el1");
    const self = &cores[core];
    const id = if (core_count == 1) reg(u32, 0x0801_000c).* else mrs("icc_iar1_el1");
    switch (id) {
        virtual_timer => {
            const due = mrs("cntv_cval_el0");
            const at = now();
            if (at >= due) {
                self.ticks += 1;
                self.ticked = true;
                msr("cntv_cval_el0", due + hz / ticks_per_second);
                does("isb");
            } else if (self.ticked) {
                wrong(.timer, core, at, due);
            }
            // Else the core was turned off while the timer's line was high, and the engine leaves it
            // high (v1.7.14 too), until the timer fires. Linux ignores such interrupts as well.
        },
        physical_timer => {
            msr("cntp_ctl_el0", 0);
            does("isb");
            @atomicStore(u32, &self.nap_is_over, 1, .release);
        },
        other_core => @atomicStore(u64, &self.calls_got, @atomicLoad(u64, &self.calls_sent, .acquire), .release),
        first_device_interrupt...first_device_interrupt + virtio_devices - 1 => {
            const device: usize = @intCast(id - first_device_interrupt);
            const base = console_base + device * 0x1000;
            reg(u32, base + 0x064).* = reg(u32, base + 0x060).*;
            _ = @atomicRmw(u64, &device_interrupts[device], .Add, 1, .acq_rel);
        },
        else => return, // spurious
    }
    if (core_count == 1) reg(u32, 0x0801_0010).* = @truncate(id) else msr("icc_eoir1_el1", id);
}

export fn exception(esr: u64, elr: u64, far: u64) noreturn {
    say("an exception on core {d}: esr {x} at {x}, address {x}", .{ mrs("tpidr_el1"), esr, elr, far });
    powerOff();
}

fn powerOff() noreturn {
    _ = psci(psci_system_off, 0, 0, 0);
    while (true) does("wfi");
}

pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, _: ?usize) noreturn {
        say("the guest itself failed: {s}", .{message});
        powerOff();
    }
}.call);

// -- Work --------------------------------------------------------------------

fn random(self: *Core) u64 {
    self.random = self.random *% 0x5851_f42d_4c95_7f2d +% 0x1405_7b7e_f767_814f;
    return self.random >> 33;
}

fn stampOf(frame: usize) u64 {
    return 0xf4a3_0000 + frame;
}

/// The page of a window: apart from the others that a TLB may keep in the same place.
fn windowPage(pair: usize, half: u64) usize {
    return (windows >> 12) + 0x40 + 8 * half + pair;
}

/// Change number n of a pair makes one of its windows lead to another frame, by
/// break-before-make, with one of the TLBIs.
fn move(pair: usize, n: u64) void {
    const page = windowPage(pair, n % 2);
    const entry = reg(u64, l3 + page % 512 * 8);
    const address = page + if (n % 2 == 0) 0 else upper >> 12 & 0xfff_ffff_ffff;
    entry.* = 0;
    does("dsb ishst");
    switch (n / 2 % 5) {
        0 => msrTlbi("vaae1is", address),
        1 => msrTlbi("vae1is", address | asid << 48),
        2 => msrTlbi("vale1is", address | asid << 48),
        3 => msrTlbi("aside1is", asid << 48),
        else => does("tlbi vmalle1is"),
    }
    does("dsb ish\nisb");
    entry.* = (frames + (3 * pair + n / 2 % 3) * 4096) | 0xf03; // not global, accessed, inner shareable
    does("dsb ishst\nisb");
}

inline fn msrTlbi(comptime name: []const u8, value: u64) void {
    asm volatile ("tlbi " ++ name ++ ", %[value]"
        :
        : [value] "r" (value),
        : .{ .memory = true });
}

/// Both windows lead where they should after change number n.
fn checkWindows(core: usize, pair: usize, n: u64, kind: Kind) void {
    for (0..2) |half| {
        const last = if (n % 2 == half) n else n - 1;
        const expected = stampOf(3 * pair + last / 2 % 3);
        const window = windowPage(pair, half) * 4096 + if (half == 0) 0 else upper;
        for (0..4) |i| {
            const stamp = @as(*volatile u64, @ptrFromInt(window + i * 1024 + 8 * core)).*;
            if (stamp != expected) return wrong(kind, core, stamp, expected);
        }
    }
}

/// Core 0 changes the code and the mapping that all use, once all have seen the last change.
/// Nobody uses them from then until the new generation is there, so nothing here is a race.
fn lead() void {
    lock(&lead_lock);
    defer unlock(&lead_lock);
    const last = generation;
    for (cores[0..core_count]) |*core| {
        if (core.works != 0 and @atomicLoad(u64, &core.seen, .acquire) != last) return;
    }
    const next = last + 1;
    reg(u32, common_code).* = 0xd280_0000 | @as(u32, @truncate(next & 0xffff)) << 5; // mov x0, #next
    asm volatile (
        \\dc cvau, %[page]
        \\dsb ish
        \\ic ivau, %[page]
        \\dsb ish
        \\isb
        :
        : [page] "r" (@as(usize, upper + common_code)),
        : .{ .memory = true });
    move(0, next);
    @atomicStore(u64, &generation, next, .release);
    for (cores[1..core_count], 1..) |*core, index| {
        if (core.works == 0) continue;
        if (@atomicLoad(u64, &core.calls_got, .acquire) != core.calls_sent) continue;
        called[index] = now();
        @atomicStore(u64, &core.calls_sent, core.calls_sent + 1, .release);
        does("dsb ishst");
        msr("icc_sgi1r_el1", @as(u64, other_core) << 24 | @as(u64, 1) << @intCast(index));
        does("isb");
    }
}

fn follow(core: usize) void {
    const self = &cores[core];
    const newest = @atomicLoad(u64, &generation, .acquire);
    if (newest == self.seen) return;
    does("isb");
    const old = callAndCount(upper + common_code, newest & 0xffff, 100);
    if (old != 0) wrong(.other_code, core, old, 0);
    checkWindows(core, 0, newest, .other_mapping);
    @atomicStore(u64, &self.seen, newest, .release);
}

fn checkClock(core: usize) void {
    const self = &cores[core];
    const newest = @atomicLoad(u64, &newest_clock, .acquire);
    const at = now();
    if (at < newest) wrong(.clock_back, core, at, newest);
    if (at -% self.clock > 10 * hz) wrong(.clock_jump, core, at, self.clock);
    self.clock = at;
    _ = @atomicRmw(u64, &newest_clock, .Max, at, .acq_rel);
}

fn checkRegisters(core: usize) void {
    var values: [all_registers.len]u64 = undefined;
    readRegisters(&values);
    for (values, cores[core].registers, wrongs[kinds.len..]) |is, was, *entry| {
        if (is != was) note(entry, core, is, was);
    }
}

fn pageContents(core: usize, index: usize, version: u32) struct { u64, u64 } {
    if (version % 4 == 0) return .{ 0, 0 }; // A page of zeros is a hole in the file.
    const step = @as(u64, version) << 32 | 0x1_0001;
    return .{ step *% (core * pages_per_core + index + 1), step };
}

fn checkPage(core: usize, index: usize) void {
    const contents = pageContents(core, index, page_versions[core][index]);
    const page = own_pages + (core * pages_per_core + index) * 4096;
    const words = wrongWords(upper + page, contents[0], contents[1]);
    if (words != 0) wrong(.ram, core, reg(u64, page).*, contents[0]);
}

fn rewritePage(core: usize) void {
    const index: usize = @intCast(random(&cores[core]) % pages_per_core);
    checkPage(core, index);
    const contents = pageContents(core, index, page_versions[core][index] + 1);
    fillPage(upper + own_pages + (core * pages_per_core + index) * 4096, contents[0], contents[1]);
    page_versions[core][index] += 1;
}

/// One request to the disk, whose interrupt goes to core 0.
fn diskRequest(core: usize, kind: u32, sector: u64) *[64]u64 {
    const header = buffers;
    const status = buffers + 0x10;
    const data: *[64]u64 = @ptrFromInt(upper + buffers + 0x200);
    reg(u32, header).* = kind;
    reg(u32, header + 4).* = 0;
    reg(u64, header + 8).* = sector;
    reg(u8, status).* = 0xff;
    const before = @atomicLoad(u64, &device_interrupts[1], .acquire);
    const head: Queue.Desc = .{ .addr = header, .len = 16, .flags = 0, .next = 0 };
    const tail: Queue.Desc = .{ .addr = status, .len = 1, .flags = device_writes, .next = 0 };
    if (kind == disk_flush) {
        disk.request(&.{ head, tail });
    } else {
        disk.request(&.{ head, .{ .addr = physical(data), .len = 512, .flags = if (kind == disk_read) device_writes else 0, .next = 0 }, tail });
    }
    const from = now();
    while (!disk.answered() or @atomicLoad(u64, &device_interrupts[1], .acquire) == before) {
        if (now() - from < 3 * hz) continue;
        wrong(.device_interrupt, core, @intFromBool(disk.answered()), before);
        break;
    }
    disk.used +%= 1;
    if (reg(u8, status).* != 0) wrong(.disk, core, reg(u8, status).*, 0);
    return data;
}
const disk_read = 0;
const disk_write = 1;
const disk_flush = 4;

fn sectorWord(core: usize, place: usize, number: u32, i: usize) u64 {
    return if (number == 0) 0 else (@as(u64, number) << 32 | core << 16 | place << 8 | i);
}

fn checkSector(core: usize, place: usize) void {
    lock(&disk_lock);
    defer unlock(&disk_lock);
    const data = diskRequest(core, disk_read, core * sectors_per_core + place);
    for (data, 0..) |word, i| {
        const expected = sectorWord(core, place, sector_numbers[core][place], i);
        if (word != expected) return wrong(.disk, core, word, expected);
    }
}

fn writeSector(core: usize) void {
    const self = &cores[core];
    const place: usize = @intCast(self.writes % sectors_per_core);
    self.writes += 1;
    {
        lock(&disk_lock);
        defer unlock(&disk_lock);
        const data: *[64]u64 = @ptrFromInt(upper + buffers + 0x200);
        for (data, 0..) |*word, i| word.* = sectorWord(core, place, sector_numbers[core][place] + 1, i);
        _ = diskRequest(core, disk_write, core * sectors_per_core + place);
        sector_numbers[core][place] += 1;
        if (self.writes % 16 == 0) _ = diskRequest(core, disk_flush, 0);
    }
    checkSector(core, @intCast(random(self) % sectors_per_core));
}

fn compareAll(core: usize) void {
    for (0..pages_per_core) |index| checkPage(core, index);
    for (0..sectors_per_core) |place| checkSector(core, place);
}

/// Sleeps until the other timer's interrupt, half a millisecond away.
fn nap(core: usize) void {
    const self = &cores[core];
    self.nap_is_over = 0;
    const from = now();
    msr("cntp_cval_el0", from + hz / 2000);
    msr("cntp_ctl_el0", 1);
    does("isb");
    while (true) {
        does("msr daifset, #2");
        const over = @atomicLoad(u32, &self.nap_is_over, .acquire) != 0;
        if (!over) does("dsb sy\nwfi"); // A masked interrupt wakes it too.
        does("msr daifclr, #2\nisb");
        if (over) break;
    }
    const slept = now() - from;
    if (slept < hz / 2000 or slept > 5 * hz) wrong(.timer, core, slept, hz / 2000);
}

fn work(core: usize) void {
    const self = &cores[core];
    // What a core changes itself, it may do well after: every four rounds it changes nothing
    // for four, and only follows the others.
    const changes = (self.rounds / 4 + core) % 2 == 0;
    if (changes) {
        self.code +%= 1;
        const old = changeAndCall(upper + own_code + core * 0x1_0000 + self.code % 16 * 4096, 5, self.code *% 5 +% core * 1000, 300);
        if (old != 0) wrong(.own_code, core, old, 0);
    }
    countAtomically(&counters, 50);
    self.adds += 50;
    // The FP registers hold their values from here to the next round.
    const lost = changedRegisters(self.rounds * max_cores + core);
    if (lost != 0) wrong(.registers, core, lost, 0);
    fillRegisters((self.rounds + 1) * max_cores + core);
    checkClock(core);
    checkWindows(core, 1 + core, self.moves, .own_mapping);
    if (changes) {
        self.moves += 1;
        move(1 + core, self.moves);
        checkWindows(core, 1 + core, self.moves, .own_mapping);
    }
    follow(core);
    if (@atomicRmw(u32, &self.compare, .Xchg, 0, .acq_rel) != 0) compareAll(core);
    rewritePage(core);
    checkRegisters(core);
    if (self.rounds % 8 == core) writeSector(core);
    if (self.rounds % 4 == 0) nap(core);
    _ = @atomicRmw(u64, &self.rounds, .Add, 1, .release);
}

/// The core takes part from here on: what it knows of the last change is nothing.
fn join(core: usize) void {
    const self = &cores[core];
    lock(&lead_lock);
    defer unlock(&lead_lock);
    self.seen = 0;
    self.clock = now();
    fillRegisters(self.rounds * max_cores + core);
    @atomicStore(u32, &self.works, 1, .release);
}

fn startCore(core: usize) void {
    const self = &cores[core];
    self.starts += 1;
    msr("tpidr_el0", 0x1111_0000 + core);
    msr("tpidrro_el0", 0x2222_0000 + core);
    msr("contextidr_el1", 0x3333_0000 + core);
    msr("sp_el0", 0x4444_0000 + core * 16);
    msr("cntkctl_el1", 3);
    startInterrupts(core);
    readRegisters(&self.registers);
    if (self.random == 0) self.random = core + 1;
    join(core);
}

export fn coreMain(core: usize) void {
    if (core == 0) bootCore();
    const self = &cores[core];
    startCore(core);
    while (@atomicLoad(u32, &self.leave, .acquire) == 0) {
        if (@atomicLoad(u32, &self.stop, .acquire) != 0) {
            @atomicStore(u32, &self.stopped, 1, .release);
            while (true) does("wfi");
        }
        work(core);
    }
    const from = now();
    while (@atomicLoad(u64, &self.calls_got, .acquire) != @atomicLoad(u64, &self.calls_sent, .acquire) and now() - from < 3 * hz) {}
    lock(&lead_lock);
    @atomicStore(u32, &self.works, 0, .release);
    unlock(&lead_lock);
    does("msr daifset, #2");
    msr("cntv_ctl_el0", 0);
    _ = psci(psci_cpu_off, 0, 0, 0);
}

// -- The boot core -----------------------------------------------------------

var next_tick: u64 = 0;
var plan: [max_cores]u8 = @splat('+');
var turning = false;
var watch_since: [max_cores]u64 = @splat(0);
var watch_rounds: [max_cores]u64 = @splat(0);
/// When core 0 sent the interrupt that a core has not had yet. The time counts from here: on
/// a busy computer core 0 itself may stand still for seconds before it sends one.
var called: [max_cores]u64 = @splat(0);

/// One round of what core 0 does besides its own work. Everything it waits for, it
/// waits for in here.
fn round() void {
    work(0);
    lead();
    follow(0);
    sayWrongs();
    const at = now();
    if (at >= next_tick) {
        print("tick {d}\n", .{at * 1000 / hz});
        next_tick = at + hz / 4;
    }
    for (cores[1..core_count], 1..) |*core, index| {
        if (turning and plan[index] == '~') {
            const off = affinityInfo(index) == 1;
            if (off and core.leave != 0) {
                turnOn(index);
            } else if (!off and core.works != 0 and core.leave == 0) {
                @atomicStore(u32, &core.leave, 1, .release);
            }
        }
        const rounds = @atomicLoad(u64, &core.rounds, .acquire);
        if (core.works == 0 or rounds != watch_rounds[index]) {
            watch_rounds[index] = rounds;
            watch_since[index] = at;
        } else if (at - watch_since[index] > 6 * hz) {
            say("core {d} stands still", .{index});
            powerOff();
        }
        if (@atomicLoad(u64, &core.calls_got, .acquire) != core.calls_sent and at - called[index] > 3 * hz) {
            wrong(.core_interrupt, index, core.calls_got, core.calls_sent);
            called[index] = at;
        }
    }
}

fn workFor(milliseconds: u64) void {
    const until = now() + hz * milliseconds / 1000;
    while (now() < until) round();
}

fn affinityInfo(core: usize) i64 {
    return psci(psci_affinity_info, core, 0, 0);
}

fn turnOn(core: usize) void {
    cores[core].asked_starts += 1;
    @atomicStore(u32, &cores[core].leave, 0, .release);
    const answer = psci(psci_cpu_on, core, physical(&coreEntry), core);
    if (answer != 0) say("core {d} cannot be turned on: PSCI says {d}", .{ core, answer });
}

/// Goes on until the core works and has done some rounds.
fn waitOn(core: usize) void {
    const from = now();
    const rounds = cores[core].rounds;
    while (cores[core].works == 0 or @atomicLoad(u64, &cores[core].rounds, .acquire) < rounds + 3) {
        round();
        if (now() - from < 10 * hz) continue;
        say("core {d} was turned on and does not work", .{core});
        powerOff();
    }
}

fn turnOff(core: usize) void {
    @atomicStore(u32, &cores[core].leave, 1, .release);
    const from = now();
    while (affinityInfo(core) != 1) {
        round();
        if (now() - from < 10 * hz) continue;
        say("core {d} does not turn itself off", .{core});
        powerOff();
    }
}

fn waitFor(comptime command: []const u8) []const u8 {
    const State = struct {
        var line: [128]u8 = undefined;
    };
    while (true) {
        if (readLine(&State.line)) |line| {
            if (std.mem.startsWith(u8, line, command)) return line[command.len..];
        }
        round();
    }
}

fn bootCore() noreturn {
    hz = mrs("cntfrq_el0");
    while (core_count < max_cores and affinityInfo(core_count) == 1) core_count += 1;
    for (0..3 + 3 * max_cores) |frame| fillPage(upper + frames + frame * 4096, stampOf(frame), 0);
    for (0..1 + max_cores) |pair| {
        for (0..2) |half| reg(u64, l3 + windowPage(pair, half) % 512 * 8).* = (frames + 3 * pair * 4096) | 0xf03;
    }
    for (0..max_cores * 16) |page| reg(u32, own_code + page * 4096 + 4).* = 0xd65f_03c0; // ret
    reg(u32, common_code).* = 0xd280_0000 | 1 << 5;
    reg(u32, common_code + 4).* = 0xd65f_03c0;
    does("dsb ish\nic iallu\ndsb ish\nisb");
    var queues = [_]Queue{ input, output };
    startCore(0);
    openDevice(console_base, &queues);
    openDevice(disk_base, (&disk)[0..1]);
    offerInput();
    newest_clock = now();

    write("==========");
    while (true) {
        var line: [128]u8 = undefined;
        if (std.mem.eql(u8, readLine(&line) orelse continue, "=")) break;
    }
    write("hello\n");
    const letters = waitFor("plan ");
    for (letters, 1..) |letter, core| {
        if (core >= core_count) break;
        plan[core] = letter;
        if (letter == '0') continue;
        turnOn(core);
        waitOn(core);
    }
    for (plan[1..core_count], 1..) |letter, core| if (letter == '-') turnOff(core);
    var facts: [64]u64 = undefined;
    const machine = readMachine(&facts);
    workFor(100);
    turning = true;
    print("READY {d} cores\n", .{core_count});

    _ = waitFor("after");
    turning = false;
    for (cores[0..core_count]) |*core| @atomicStore(u32, &core.compare, 1, .release);
    print("after\n", .{});
    var new_facts: [64]u64 = undefined;
    for (readMachine(&new_facts), machine, 0..) |is, was, i| {
        if (is != was) say("the machine's devices or firmware are others: fact {d} is {x} and was {x}", .{ i, is, was });
    }
    for (plan[1..core_count], 1..) |letter, core| {
        const power = affinityInfo(core);
        switch (letter) {
            '+' => if (power != 0) say("core {d} was on, and PSCI says {d}", .{ core, power }),
            '-', '0' => {
                if (power != 1 or cores[core].starts != cores[core].asked_starts) {
                    say("core {d} was off and came on by itself (PSCI says {d}; {d} starts, asked for {d})", .{ core, power, cores[core].starts, cores[core].asked_starts });
                }
                turnOn(core);
            },
            else => {
                if (cores[core].leave != 0) {
                    turnOff(core);
                    turnOn(core);
                }
            },
        }
        waitOn(core);
    }

    // The next round of each core compares all its pages, which takes seconds on a slow
    // computer. The others are through with it (`waitOn`); core 0 is only after this.
    round();
    const before = cores;
    const from = now();
    workFor(run_seconds * 1000);
    const took = now() - from;
    for (cores[0..core_count], before[0..core_count], 0..) |*core, *old, index| {
        const due = took * ticks_per_second / hz;
        const came = core.ticks - old.ticks;
        if (came + due / 10 < due or came > due + due / 10) say("core {d}: {d} timer interrupts in {d} ms, not {d}", .{ index, came, took * 1000 / hz, due });
        if (core.rounds == old.rounds or core.writes == old.writes or core.moves == old.moves) say("core {d} did nothing", .{index});
        if (index != 0 and core.calls_got == old.calls_got) say("core {d} got no interrupts of core 0", .{index});
    }
    if (core_count > 1) {
        turnOff(core_count - 1);
        turnOn(core_count - 1);
        waitOn(core_count - 1);
    }

    var adds = cores[0].adds;
    for (cores[1..core_count]) |*core| {
        @atomicStore(u32, &core.stop, 1, .release);
        const asked = now();
        while (@atomicLoad(u32, &core.stopped, .acquire) == 0) {
            if (now() - asked < 6 * hz) continue;
            say("a core does not come to an end", .{});
            powerOff();
        }
        adds += core.adds;
    }
    for ([_]u64{ counters[0][0], counters[1][0], counters[2][0], counters[3][0], 0 -% counters[3][1] }) |sum| {
        if (sum != adds) wrong(.atomics, 0, sum, adds);
    }
    for (0..core_count) |core| compareAll(core);
    sayWrongs();
    print("worked:", .{});
    for (cores[0..core_count]) |*core| print(" {d}", .{core.rounds});
    print(" rounds, {d} changes for all, {d} added\n", .{ generation, adds });
    print("{s}\n", .{if (anything_wrong) "DONE, with what is WRONG above" else "DONE"});
    powerOff();
}
