//! A guest of acceptance/virt-bare-metal.sh with a virtio device that the host serves
//! (docs/VIRT.md): it takes the transport through what a driver does and what a wrong
//! one does, has thousands of requests answered, in turns with an interrupt that
//! moves between two cores, and resets the device while the host has a request. The
//! host at the other end is virt-host.c or virt-host.mjs. How long the host's
//! interrupts take to get to a core that sleeps or works, the host measures (`ask`).
const std = @import("std");

const gicd = 0x0800_0000;
const gicr = 0x080a_0000;
const uart0 = 0x0900_0000;
const slot = 5;
const device = 0x0a00_0000 + slot * 0x200;
const intid = 32 + 16 + slot;
const wake_sgi = 1;

/// Shared with the host, besides the queues.
const Control = extern struct {
    /// What the guest wants measured, and what the host has done of it.
    asked: u32,
    done: u32,
    /// The device's interrupts, counted first thing in the handler.
    taken: u32,
};
const control: *volatile Control = @ptrFromInt(0x4a00_0000);
const rings = 0x4b00_0000;
const buffers = 0x4c00_0000;
const code = 0x4d00_0000;

const queue_size = 8;
const echo_queue = 0;
const late_queue = 1;

comptime {
    asm (
        \\.section .text.boot, "ax"
        \\.global _start
        \\_start:
        \\  mov x0, #0
        \\// x0: the core, as PSCI CPU_ON passes it.
        \\.global _core
        \\_core:
        \\  ldr x1, =0x40200000
        \\  add x1, x1, x0, lsl #16
        \\  mov sp, x1
        \\  adr x1, vectors
        \\  msr vbar_el1, x1
        \\  isb
        \\  bl coreMain
        \\1: b 1b
        \\
        \\.balign 2048
        \\vectors:
        \\.rept 5
        \\  b lost
        \\  .balign 128
        \\.endr
        \\  b interrupt
        \\  .balign 128
        \\.rept 10
        \\  b lost
        \\  .balign 128
        \\.endr
        \\lost:
        \\  mrs x0, esr_el1
        \\  mrs x1, elr_el1
        \\  bl guestFault
        \\interrupt:
        \\  sub sp, sp, #192
        \\  stp x0, x1, [sp]
        \\  stp x2, x3, [sp, #16]
        \\  stp x4, x5, [sp, #32]
        \\  stp x6, x7, [sp, #48]
        \\  stp x8, x9, [sp, #64]
        \\  stp x10, x11, [sp, #80]
        \\  stp x12, x13, [sp, #96]
        \\  stp x14, x15, [sp, #112]
        \\  stp x16, x17, [sp, #128]
        \\  stp x18, x30, [sp, #144]
        \\  mrs x0, elr_el1
        \\  mrs x1, spsr_el1
        \\  stp x0, x1, [sp, #160]
        \\  bl takeInterrupt
        \\  ldp x0, x1, [sp, #160]
        \\  msr elr_el1, x0
        \\  msr spsr_el1, x1
        \\  ldp x0, x1, [sp]
        \\  ldp x2, x3, [sp, #16]
        \\  ldp x4, x5, [sp, #32]
        \\  ldp x6, x7, [sp, #48]
        \\  ldp x8, x9, [sp, #64]
        \\  ldp x10, x11, [sp, #80]
        \\  ldp x12, x13, [sp, #96]
        \\  ldp x14, x15, [sp, #112]
        \\  ldp x16, x17, [sp, #128]
        \\  ldp x18, x30, [sp, #144]
        \\  add sp, sp, #192
        \\  eret
    );
}
extern fn _core() callconv(.naked) void;

fn reg(comptime T: type, addr: usize) *volatile T {
    return @ptrFromInt(addr);
}

fn mmio(offset: usize) *volatile u32 {
    return reg(u32, device + offset);
}

fn barrier() void {
    asm volatile ("dmb sy" ::: .{ .memory = true });
}

fn write(text: []const u8) void {
    for (text) |byte| {
        while (reg(u32, uart0 + 0x018).* & (1 << 5) != 0) {} // FR.TXFF
        reg(u32, uart0).* = byte;
    }
}

fn print(comptime format: []const u8, args: anytype) void {
    var line: [160]u8 = undefined;
    write(std.fmt.bufPrint(&line, format ++ "\n", args) catch "line too long\n");
}

fn psci(function: u64, a: u64, b: u64, c: u64) u64 {
    return asm volatile ("hvc #0"
        : [ret] "={x0}" (-> u64),
        : [function] "{x0}" (function),
          [a] "{x1}" (a),
          [b] "{x2}" (b),
          [c] "{x3}" (c),
        : .{ .memory = true, .x4 = true, .x5 = true, .x6 = true, .x7 = true });
}

fn powerOff() noreturn {
    _ = psci(0x8400_0008, 0, 0, 0);
    while (true) {}
}

export fn guestFault(esr: u64, elr: u64) noreturn {
    print("fault esr=0x{x} elr=0x{x}", .{ esr, elr });
    powerOff();
}

// -- Interrupts -----------------------------------------------------------------

/// What the device's interrupts said since somebody looked, and on which cores.
var causes: u32 = 0;
var on_core: [2]u32 = @splat(0);
var without_cause: u32 = 0;

export fn takeInterrupt() void {
    const id = asm volatile ("mrs %[id], icc_iar1_el1"
        : [id] "=r" (-> u64),
    );
    if (id == intid) {
        control.taken +%= 1;
        const cause = mmio(0x060).*;
        if (cause == 0) without_cause += 1;
        mmio(0x064).* = cause;
        barrier();
        const core = currentCore();
        on_core[core] += 1;
        _ = @atomicRmw(u32, &causes, .Or, cause, .seq_cst);
        // Who waits is core 0.
        if (core != 0) sendWake(0);
    }
    if (id < 1020) asm volatile ("msr icc_eoir1_el1, %[id]"
        :
        : [id] "r" (id),
    );
}

fn currentCore() usize {
    return asm volatile ("mrs %[id], mpidr_el1"
        : [id] "=r" (-> u64),
    ) & 0xf;
}

fn sendWake(core: u6) void {
    asm volatile ("dsb sy\nmsr icc_sgi1r_el1, %[x]\nisb"
        :
        : [x] "r" (@as(u64, wake_sgi) << 24 | @as(u64, 1) << core),
    );
}

fn mask() void {
    asm volatile ("msr daifset, #2" ::: .{ .memory = true });
}

fn unmask() void {
    asm volatile ("msr daifclr, #2\nisb" ::: .{ .memory = true });
}

/// With interrupts masked: returns after one was taken.
fn sleep() void {
    asm volatile ("dsb sy\nwfi" ::: .{ .memory = true });
    unmask();
    mask();
}

fn openInterrupts(core: usize) void {
    if (core == 0) {
        reg(u32, gicd).* = 1 << 4 | 1 << 1; // ARE, group 1
        reg(u32, gicd + 0x080 + intid / 32 * 4).* |= 1 << (intid % 32); // IGROUPR
        reg(u8, gicd + 0x400 + intid).* = 0x80;
        reg(u32, gicd + 0x100 + intid / 32 * 4).* = 1 << (intid % 32); // ISENABLER
        route(0);
    }
    const mine = gicr + core * 0x2_0000;
    reg(u32, mine + 0x014).* = 0; // GICR_WAKER
    reg(u32, mine + 0x10080).* |= 1 << wake_sgi; // GICR_IGROUPR0
    reg(u32, mine + 0x10100).* = 1 << wake_sgi; // GICR_ISENABLER0
    asm volatile (
        \\msr icc_sre_el1, %[one]
        \\isb
        \\msr icc_pmr_el1, %[all]
        \\msr icc_igrpen1_el1, %[one]
        \\isb
        :
        : [one] "r" (@as(u64, 1)),
          [all] "r" (@as(u64, 0xff)),
    );
}

/// Sends the device's interrupt to `core`.
fn route(core: u32) void {
    reg(u32, gicd + 0x6000 + intid * 8).* = core;
}

/// The line has to be low: an edge that it had before is not one for the GIC.
fn setEdge(edge: bool) void {
    const shift = intid % 16 * 2 + 1;
    const word = reg(u32, gicd + 0xc00 + intid / 16 * 4);
    word.* = if (edge) word.* | 1 << shift else word.* & ~@as(u32, 1 << shift);
}

// -- The device ------------------------------------------------------------------

fn openDevice(features: u32) bool {
    mmio(0x070).* = 0;
    mmio(0x070).* = 1 | 2; // ACKNOWLEDGE, DRIVER
    mmio(0x024).* = 0;
    mmio(0x020).* = features;
    mmio(0x024).* = 1;
    mmio(0x020).* = 1; // VERSION_1
    mmio(0x070).* = 1 | 2 | 8; // FEATURES_OK
    if (mmio(0x070).* & 8 == 0) return false;
    for (0..2) |index| {
        const ring = rings + index * 0x1000;
        for (0..0x1000 / 8) |i| reg(u64, ring + i * 8).* = 0;
        mmio(0x030).* = @intCast(index);
        mmio(0x038).* = queue_size;
        for ([_]usize{ 0x080, 0x090, 0x0a0 }, [_]usize{ 0, 0x100, 0x200 }) |register, offset| {
            mmio(register).* = @intCast(ring + offset);
            mmio(register + 4).* = 0;
        }
        mmio(0x044).* = 1;
    }
    requests = @splat(0);
    mmio(0x070).* = 1 | 2 | 8 | 4; // DRIVER_OK
    return true;
}

var requests: [2]u16 = @splat(0);

/// Hands the host `len` bytes at `buffers` to answer behind them.
fn send(index: usize, len: u32) void {
    const ring = rings + index * 0x1000;
    const head: u16 = requests[index] % (queue_size / 2) * 2;
    for ([_]u64{ buffers, buffers + 0x1000 }, [_]u16{ 1, 2 }, 0..) |addr, flags, i| {
        reg(u64, ring + (head + i) * 16).* = addr;
        reg(u32, ring + (head + i) * 16 + 8).* = len;
        reg(u16, ring + (head + i) * 16 + 12).* = flags; // NEXT, WRITE
        reg(u16, ring + (head + i) * 16 + 14).* = head + 1;
    }
    reg(u16, ring + 0x104 + 2 * @as(usize, requests[index] % queue_size)).* = head;
    barrier();
    requests[index] +%= 1;
    reg(u16, ring + 0x102).* = requests[index];
    barrier();
    mmio(0x050).* = @intCast(index);
}

fn answered(index: usize) bool {
    barrier();
    return reg(u16, rings + index * 0x1000 + 0x202).* == requests[index];
}

fn ticks() u64 {
    return asm volatile ("isb\nmrs %[t], cntvct_el0"
        : [t] "=r" (-> u64),
    );
}

fn microseconds(from: u64) u64 {
    const rate = asm volatile ("mrs %[t], cntfrq_el0"
        : [t] "=r" (-> u64),
    );
    return (ticks() - from) * 1_000_000 / rate;
}

var seed: u64 = 0x9e37_79b9_7f4a_7c15;
fn below(limit: u64) u64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return (seed >> 11) % limit;
}

const Kind = enum(u32) { level, edge, moving };

/// Writes `question` to the config space, and returns when the host has answered: after
/// the interrupts for all that it did before.
fn askConfig(question: u32) void {
    mmio(0x108).* = question;
    while (@atomicLoad(u32, &causes, .seq_cst) & 2 == 0) sleep();
    @atomicStore(u32, &causes, 0, .seq_cst);
}

/// `count` requests, one at a time, asleep until each is answered.
fn echo(comptime kind: Kind, count: u32) void {
    var wrong: u32 = 0;
    var times: [2000]u32 = @splat(0);
    var slowest: u64 = 0;
    setEdge(kind == .edge);
    on_core = @splat(0);
    for (0..count) |_| {
        const len: u32 = @intCast(4 + below(16) * 4);
        const word: u32 = @truncate(seed);
        for (0..len / 4) |i| reg(u32, buffers + i * 4).* = word +% @as(u32, @intCast(i));
        const began = ticks();
        send(echo_queue, len);
        // The interrupt goes to the other core while the host is at it.
        if (kind == .moving and below(3) == 0) route(@intCast(below(2)));
        while (!answered(echo_queue)) sleep();
        const took = microseconds(began);
        slowest = @max(slowest, took);
        times[@intCast(@min(took, times.len - 1))] += 1;
        for (0..len / 4) |i| {
            if (reg(u32, buffers + 0x1000 + i * 4).* != ~(word +% @as(u32, @intCast(i)))) wrong += 1;
        }
        const used = rings + echo_queue * 0x1000 + 0x204 + 8 * @as(usize, (requests[echo_queue] -% 1) % queue_size);
        if (reg(u32, used + 4).* != len) wrong += 1;
    }
    // Every interrupt had a cause, and there were no more of them than answers.
    const interrupts = on_core[0] + on_core[1];
    print("echo={s} answers={d} wrong={d} interrupts={s} cores={s}", .{
        @tagName(kind),                                                           count, wrong, if (interrupts <= count + 1) "few" else "many",
        if (on_core[1] == 0) "one" else if (on_core[0] == 0) "other" else "both",
    });
    var middle: u32 = 0;
    var sum: u32 = 0;
    for (times, 0..) |n, took| {
        if (sum * 2 < count) middle = @intCast(took);
        sum += n;
    }
    print("echo={s} there and back: middle {d} us, slowest {d} us", .{ @tagName(kind), middle, slowest });
    askConfig(1);
    setEdge(false);
    route(0);
}

// -- What a core does while the host interrupts it ---------------------------------

const Work = enum { asleep, loop, calls, new_code, masked };
const Measure = struct { core: u32, work: Work, other: Work = .asleep };
const measures = [_]Measure{
    .{ .core = 0, .work = .asleep },
    .{ .core = 0, .work = .loop },
    .{ .core = 0, .work = .calls },
    .{ .core = 0, .work = .new_code },
    .{ .core = 0, .work = .masked },
    .{ .core = 1, .work = .asleep },
    .{ .core = 1, .work = .asleep, .other = .calls },
    .{ .core = 1, .work = .calls },
    .{ .core = 1, .work = .loop, .other = .loop },
};

fn finished(number: u32) bool {
    return control.done >= number;
}

fn work(kind: Work, number: u32) void {
    switch (kind) {
        .asleep => {
            mask();
            while (!finished(number)) sleep();
        },
        .loop => while (!finished(number)) {
            _ = asm volatile (
                \\1:
                \\  subs %[n], %[n], #1
                \\  b.ne 1b
                : [n] "=r" (-> u64),
                : [count] "0" (@as(u64, 1 << 22)),
                : .{ .nzcv = true });
        },
        .calls => {
            var state: [64]u64 = undefined;
            for (&state, 0..) |*word, i| word.* = i;
            while (!finished(number)) {
                for (0..20_000) |i| @call(.never_inline, steps[@intCast(state[i % 64] % steps.len)], .{&state});
            }
        },
        .new_code => {
            var round: u32 = 0;
            const count = 20_000;
            while (!finished(number)) : (round +%= 1) {
                // add x0, x0, #n: other instructions each time.
                for (0..count) |i| reg(u32, code + i * 4).* = 0x9100_0000 | (@as(u32, @truncate(i)) +% round) % 4096 << 10;
                reg(u32, code + count * 4).* = 0xd65f_03c0; // ret
                asm volatile ("dsb sy\nic ialluis\ndsb sy\nisb");
                const run: *const fn (u64) callconv(.c) u64 = @ptrFromInt(code);
                std.mem.doNotOptimizeAway(run(0));
            }
        },
        .masked => while (!finished(number)) {
            mask();
            for (0..200) |i| std.mem.doNotOptimizeAway(i);
            unmask();
            for (0..50) |i| std.mem.doNotOptimizeAway(i);
        },
    }
    mask();
}

const steps = [_]*const fn (*[64]u64) void{ mix, addUp, turn };

fn mix(state: *[64]u64) void {
    for (state, 0..) |*word, i| word.* = (word.* ^ word.* << 7) +% i;
}

fn addUp(state: *[64]u64) void {
    for (state[1..], state[0..63]) |*word, before| word.* +%= before;
}

fn turn(state: *[64]u64) void {
    for (0..32) |i| std.mem.swap(u64, &state[i], &state[63 - i]);
}

fn ask(number: u32) void {
    const measure = measures[number - 1];
    route(measure.core);
    control.asked = number;
    barrier();
    sendWake(1);
    mmio(0x050).* = echo_queue; // The host looks.
    unmask();
    work(if (measure.core == 0) measure.work else measure.other, number);
}

fn otherCore() noreturn {
    @atomicStore(u32, &other_is_on, 1, .release);
    var number: u32 = 0;
    while (true) {
        while (control.asked == number) sleep();
        number = control.asked;
        const measure = measures[number - 1];
        unmask();
        work(if (measure.core == 1) measure.work else measure.other, number);
    }
}

var other_is_on: u32 = 0;

export fn coreMain(core: usize) void {
    openInterrupts(core);
    if (core != 0) otherCore();

    mmio(0x030).* = 0;
    const size = mmio(0x034).*;
    mmio(0x030).* = 2;
    print("device={d} version={d} shm={s} size={d} third={d}", .{
        mmio(0x008).*, mmio(0x004).*, if (mmio(0x0b0).* == ~@as(u32, 0) and mmio(0x0b4).* == ~@as(u32, 0)) "none" else "some", size, mmio(0x034).*,
    });
    print("unknown feature={s}", .{if (openDevice(1 << 9)) "taken" else "refused"});
    if (!openDevice(1 << 3)) print("known feature refused", .{});

    // The driver asks through the config space, and the host answers there.
    const generation = mmio(0x0fc).*;
    const before = mmio(0x100).*;
    askConfig(14);
    print("config={d}->{d} generation={s} asked={d}", .{ before, mmio(0x100).*, if (mmio(0x0fc).* == generation +% 1) "next" else "wrong", mmio(0x108).* });

    echo(.level, 20_000);
    echo(.edge, 2_000);
    if (psci(0xc400_0003, 1, @intFromPtr(&_core), 1) != 0) print("core 1 does not start", .{});
    while (@atomicLoad(u32, &other_is_on, .acquire) == 0) {}
    echo(.moving, 20_000);
    if (without_cause != 0) print("interrupts without a cause: {d}", .{without_cause});

    for (1..measures.len + 1) |number| ask(@intCast(number));
    route(0);

    // The host has a request and goes on writing to its buffer until it has seen the
    // reset, which it takes its time for. Afterwards the memory is somebody else's.
    send(late_queue, 64);
    while (reg(u32, buffers + 0x1000).* != 0xeeee_eeee) barrier();
    const began = ticks();
    mmio(0x070).* = 0;
    const took = microseconds(began);
    const status = mmio(0x070).*;
    for (0..16) |i| reg(u32, buffers + 0x1000 + i * 4).* = 0;
    const later = ticks();
    var written: u32 = 0;
    while (microseconds(later) < 30_000) {
        for (0..16) |i| written |= reg(u32, buffers + 0x1000 + i * 4).*;
        barrier();
    }
    print("reset: {s}, status={d}, written afterwards={x}", .{ if (took >= 5_000) "waited" else "did not wait", status, written });
    if (!openDevice(1 << 3)) print("known feature refused", .{});
    echo(.level, 100);
    mmio(0x070).* = 0;
    powerOff();
}

pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, _: ?usize) noreturn {
        write(message);
        powerOff();
    }
}.call);
