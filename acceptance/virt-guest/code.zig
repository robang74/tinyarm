//! A guest of acceptance/virt-bare-metal.sh: code that changes after it has run,
//! maintained as the architecture asks for (IC IVAU of its lines, DSB, ISB). It
//! prints how many calls ran older code when
//! - disk: a disk read other code into the page, as into a kernel's file cache. The
//!   maintenance, the barriers and the calls are functions of their own, which a JIT
//!   compiles one by one;
//! - loop: the same, with all three in one function, and calls that a JIT makes the
//!   called code part of its own by: a BL to a page close by;
//! - mapping: the code was written at one address and runs at another, in one loop;
//! - other: another core wrote it, and this one, busy with maintenance of its own,
//!   saw that the other was done. That needs two cores.
//! It runs on the `virt` machine with one core and with two, and on the one that has
//! a device tree with one: only that one knows of no other cores, and leaves out
//! what is for them. It has no UART but a virtio console.
const std = @import("std");
const virtio = @import("virtio.zig");

const l1 = 0x4300_0000;
const l3 = 0x4300_1000;
const rings = 0x4400_0000;
const file = 0x4710_0000;
/// Another address of the page of `changed`, with another place in each table and TLB.
const alias = 0x8010_0000;
const own_pages = 0x4730_0000;
/// What the other core has done, and 64 bytes on what this one has seen of it.
const rounds_done = 0x4740_0000;
const other_rounds = 1000;

comptime {
    asm (
        \\.section .text.boot, "ax"
        \\.global _start
        \\_start:
        \\  mov x19, x0               // the device tree, or 0
        \\  mov x0, #0
        \\// x0: the core, as PSCI CPU_ON passes it.
        \\.global _core
        \\_core:
        \\  ldr x1, =0x40200000
        \\  add x1, x1, x0, lsl #16
        \\  mov sp, x1
        \\  cbnz x0, 1f
        \\  mov x0, x19
        \\  bl guestMain
        \\1: bl coreMain
        \\2: wfi
        \\  b 2b
        \\
        \\// x0: a page.
        \\.global maintain, synchronize
        \\maintain:
        \\  add x1, x0, #4096
        \\1: ic ivau, x0
        \\  add x0, x0, #64
        \\  cmp x0, x1
        \\  b.lo 1b
        \\  ret
        \\synchronize:
        \\  dsb ish
        \\  isb
        \\  ret
        \\
        \\// x0: what `changed` returns now, x1: calls of it. Returns how many returned
        \\// something else.
        \\.global maintainAndCall
        \\maintainAndCall:
        \\  stp x29, x30, [sp, #-48]!
        \\  stp x19, x20, [sp, #16]
        \\  stp x21, x22, [sp, #32]
        \\  mov x20, x0
        \\  mov x21, x1
        \\  mov x22, #0
        \\  ldr x0, =changed
        \\  add x1, x0, #4096
        \\1: ic ivau, x0
        \\  add x0, x0, #64
        \\  cmp x0, x1
        \\  b.lo 1b
        \\  dsb ish
        \\  isb
        \\2: bl changed
        \\  cmp x0, x20
        \\  cinc x22, x22, ne
        \\  subs x21, x21, #1
        \\  b.ne 2b
        \\  mov x0, x22
        \\  ldp x21, x22, [sp, #32]
        \\  ldp x19, x20, [sp, #16]
        \\  ldp x29, x30, [sp], #48
        \\  ret
        \\
        \\// x0: the other address of `changed`, x1: rounds. In each it gets another number
        \\// to return. Returns how many calls returned something else.
        \\.global writeAndCall
        \\writeAndCall:
        \\  stp x29, x30, [sp, #-64]!
        \\  stp x19, x20, [sp, #16]
        \\  stp x21, x22, [sp, #32]
        \\  str x23, [sp, #48]
        \\  mov x20, x0
        \\  mov x21, x1
        \\  mov x22, #0
        \\1: mov w3, #0xd2800000       // mov x0, #round
        \\  bfi w3, w21, #5, #16
        \\  str w3, [x20]
        \\  dc cvau, x20
        \\  dsb ish
        \\  mov x0, x20
        \\  add x1, x0, #4096
        \\2: ic ivau, x0
        \\  add x0, x0, #64
        \\  cmp x0, x1
        \\  b.lo 2b
        \\  dsb ish
        \\  isb
        \\  mov x23, #200
        \\3: bl changed
        \\  cmp x0, x21
        \\  cinc x22, x22, ne
        \\  subs x23, x23, #1
        \\  b.ne 3b
        \\  subs x21, x21, #1
        \\  b.ne 1b
        \\  mov x0, x22
        \\  ldr x23, [sp, #48]
        \\  ldp x21, x22, [sp, #32]
        \\  ldp x19, x20, [sp, #16]
        \\  ldp x29, x30, [sp], #64
        \\  ret
        \\
        \\// x0: eight pages that are nobody's code, x1: rounds_done, x2: rounds. The other
        \\// core changes `changed`. Returns how many calls ran older code.
        \\.global follow
        \\follow:
        \\  stp x29, x30, [sp, #-64]!
        \\  stp x19, x20, [sp, #16]
        \\  stp x21, x22, [sp, #32]
        \\  stp x23, x24, [sp, #48]
        \\  ldr x19, =changed
        \\  mov x20, x0
        \\  mov x21, x1
        \\  mov x22, x2
        \\  mov x23, #0
        \\  mov x24, #0
        \\1: mov x0, x20
        \\  add x1, x20, #8, lsl #12
        \\2: ic ivau, x0
        \\  add x0, x0, #64
        \\  cmp x0, x1
        \\  b.lo 2b
        \\  dsb ish
        \\  isb
        \\  ldar x0, [x21]
        \\  cmp x0, x23
        \\  b.eq 1b
        \\  mov x23, x0
        \\  isb
        \\  bl changed
        \\  cmp x0, x23
        \\  cinc x24, x24, ne
        \\  blr x19                   // The way of a pointer is another one in a JIT.
        \\  cmp x0, x23
        \\  cinc x24, x24, ne
        \\  add x0, x21, #64
        \\  stlr x23, [x0]
        \\  cmp x23, x22
        \\  b.lo 1b
        \\  mov x0, x24
        \\  ldp x23, x24, [sp, #48]
        \\  ldp x21, x22, [sp, #32]
        \\  ldp x19, x20, [sp, #16]
        \\  ldp x29, x30, [sp], #64
        \\  ret
        \\
        \\// The other core's part. x0: rounds_done, x1: rounds.
        \\.global lead
        \\lead:
        \\  mov x2, x1
        \\  mov x1, x0
        \\  ldr x0, =changed
        \\  add x5, x1, #64
        \\  mov x3, #0
        \\1: add x3, x3, #1
        \\  mov w4, #0xd2800000       // mov x0, #round
        \\  bfi w4, w3, #5, #16
        \\  str w4, [x0]
        \\  dc cvau, x0
        \\  dsb ish
        \\  ic ivau, x0
        \\  dsb ish
        \\  isb
        \\  stlr x3, [x1]
        \\2: ldar x4, [x5]
        \\  cmp x4, x3
        \\  b.ne 2b
        \\  and x4, x3, #63           // The next is at another place of the loop there.
        \\3: subs x4, x4, #1
        \\  b.pl 3b
        \\  cmp x3, x2
        \\  b.lo 1b
        \\  ret
        \\.ltorg
        \\
        \\.balign 4096
        \\.global changed
        \\changed:
        \\  mov x0, #0
        \\  ret
        \\.balign 4096
    );
}
extern fn _core() callconv(.naked) void;
extern fn maintain(page: usize) void;
extern fn synchronize() void;
extern fn maintainAndCall(value: u64, calls: u64) u64;
extern fn writeAndCall(other_address: usize, rounds: u64) u64;
extern fn follow(own: usize, done: usize, rounds: u64) u64;
extern fn lead(done: usize, rounds: u64) void;
extern var changed: [512]u8 align(4096);

fn reg(comptime T: type, addr: usize) *volatile T {
    return @ptrFromInt(addr);
}

var console: ?virtio.Queue = null;

fn write(text: []const u8) void {
    if (console) |*queue| {
        _ = queue.request(&.{.{ .addr = @intFromPtr(text.ptr), .len = @intCast(text.len), .flags = 0, .next = 0 }});
        return;
    }
    for (text) |byte| {
        while (reg(u32, 0x0900_0018).* & (1 << 5) != 0) {} // FR.TXFF
        reg(u32, 0x0900_0000).* = byte;
    }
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

fn startMmu() void {
    asm volatile (
        \\dsb sy
        \\msr mair_el1, %[mair]
        \\msr tcr_el1, %[tcr]
        \\msr ttbr0_el1, %[table]
        \\isb
        \\tlbi vmalle1
        \\dsb sy
        \\isb
        \\mrs x9, sctlr_el1
        \\orr x9, x9, %[on]
        \\msr sctlr_el1, x9
        \\isb
        :
        : [mair] "r" (@as(u64, 0x00ff)), // attribute 0: normal, write-back; 1: device
          [tcr] "r" (@as(u64, 25 | 1 << 8 | 1 << 10 | 3 << 12 | 1 << 23 | 2 << 32)), // 39 bits, 4 KB
          [table] "r" (@as(u64, l1)),
          [on] "r" (@as(u64, 0x1005)), // M, C, I
        : .{ .memory = true, .x9 = true });
}

/// Has the disk read `count` programs into the page, one after the other.
fn programs(drive: *virtio.Queue, count: u32, comptime one_function: bool) u64 {
    const calls = 500;
    const sector: *align(4096) [512]u8 = @ptrFromInt(file);
    var function: *const fn () callconv(.c) u64 = @ptrCast(&changed);
    std.mem.doNotOptimizeAway(&function); // else the compiler makes it a BL
    var wrong: u64 = 0;
    for (0..count) |number| {
        reg(u32, file).* = 0xd280_0000 | @as(u32, @intCast(number)) << 5; // mov x0, #number
        reg(u32, file + 4).* = 0xd65f_03c0; // ret
        _ = virtio.disk(drive, 1, 1, sector);
        _ = virtio.disk(drive, 0, 1, &changed);
        if (one_function) {
            wrong += maintainAndCall(number, calls);
        } else {
            maintain(@intFromPtr(&changed));
            synchronize();
            for (0..calls) |_| wrong += @intFromBool(function() != number);
        }
    }
    return wrong;
}

export fn coreMain() void {
    startMmu();
    lead(rounds_done, other_rounds);
}

export fn guestMain(device_tree: usize) void {
    var drive: virtio.Queue = undefined;
    if (device_tree != 0) {
        console = .open(0x0a00_0000, 1, rings);
        drive = .open(0x0a00_1000, 0, rings + 0x1000);
    } else {
        drive = .open(0x0a00_0000 + 31 * 0x200, 0, rings + 0x1000);
    }
    reg(u64, l1).* = 0x405; // 1 GB of devices
    reg(u64, l1 + 8).* = 0x4000_0701; // 1 GB of RAM
    reg(u64, l1 + 16).* = l3 | 3;
    reg(u64, l3).* = l3 | 3; // The level between is the same table.
    reg(u64, l3 + (alias >> 12) % 512 * 8).* = @intFromPtr(&changed) | 0x703;
    startMmu();

    var line: [128]u8 = undefined;
    var text: std.Io.Writer = .fixed(&line);
    text.print("disk={d} loop={d} mapping={d}", .{ programs(&drive, 200, false), programs(&drive, 200, true), writeAndCall(alias, 300) }) catch unreachable;
    if (psci(0xc400_0003, 1, @intFromPtr(&_core), 1) == 0) { // CPU_ON
        text.print(" other={d}", .{follow(own_pages, rounds_done, other_rounds)}) catch unreachable;
    }
    text.writeByte('\n') catch unreachable;
    write(text.buffered());
    _ = psci(0x8400_0008, 0, 0, 0); // SYSTEM_OFF
}

pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, _: ?usize) noreturn {
        write(message);
        _ = psci(0x8400_0008, 0, 0, 0);
        unreachable;
    }
}.call);
