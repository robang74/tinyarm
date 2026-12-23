//! A guest of acceptance/virt-bare-metal.sh: loads and stores of 16 to 64 bytes at
//! addresses that often reach into the next page, where neighbours are not
//! neighbours in memory, and right after a TLBI or a change of the map: all LD1..LD4 and ST1..ST4 of
//! multiple structures, and pairs, alone and in groups for which the JIT looks a
//! page up once. Each is a loop of its own, short and long, run until it has been
//! compiled for what it meets. What it loads, stores, leaves in the base register
//! and faults at must be what `model` makes of it byte by byte.
const std = @import("std");

const uart0 = 0x0900_0000;
const tables = 0x4400_0000;
const pages = 0x4500_0000;
const code = 0x4600_0000;

const page_size = 4096;
const window = 0x8000_0000;
const window_pages = 8; // after which nothing is mapped
const window_len = window_pages * page_size;
const runs = 64;
const rounds = 24;

comptime {
    asm (
        \\.arch armv8-a+fp+simd
        \\.section .text.boot, "ax"
        \\.global _start
        \\_start:
        \\  ldr x1, =0x40200000
        \\  mov sp, x1
        \\  mov x1, #0x300000         // CPACR_EL1.FPEN
        \\  msr cpacr_el1, x1
        \\  adr x1, vectors
        \\  msr vbar_el1, x1
        \\  bl guestMain
        \\1: b 1b
        \\
        \\// x0: where, x1: Run
        \\.global call
        \\call:
        \\  stp x29, x30, [sp, #-16]!
        \\  mov x8, x0
        \\  ldp x2, x4, [x1]
        \\  ldp x5, x6, [x1, #16]
        \\  ldr x7, [x1, #32]
        \\  blr x8
        \\  ldp x29, x30, [sp], #16
        \\  ret
        \\
        \\// The loops; the instructions to test go to their first `nop`s.
        \\// x2: rounds, x4: addresses, x5: what a post-index by register adds,
        \\// x6: 64 bytes of data a round, x7: the base register after it.
        \\.macro pad
        \\  .rept 6
        \\  nop
        \\  .endr
        \\.endm
        \\.macro long
        \\  .rept 28
        \\  add x9, x9, #1
        \\  .endr
        \\.endm
        \\.macro load_loop
        \\  movi v0.16b, #0
        \\  movi v1.16b, #0
        \\  movi v2.16b, #0
        \\  movi v3.16b, #0
        \\1:
        \\  ldr x1, [x4], #8
        \\  pad
        \\  stp q0, q1, [x6], #32
        \\  stp q2, q3, [x6], #32
        \\  str x1, [x7], #8
        \\.endm
        \\.macro store_loop
        \\1:
        \\  ldr x1, [x4], #8
        \\  ldp q0, q1, [x6], #32
        \\  ldp q2, q3, [x6], #32
        \\  pad
        \\  str x1, [x7], #8
        \\.endm
        \\.macro next
        \\  subs x2, x2, #1
        \\  b.ne 1b
        \\  ret
        \\.endm
        \\.global load_short, load_long, store_short, store_long, loops_end
        \\load_short:
        \\  load_loop
        \\  next
        \\load_long:
        \\  load_loop
        \\  long
        \\  next
        \\store_short:
        \\  store_loop
        \\  next
        \\store_long:
        \\  store_loop
        \\  long
        \\  next
        \\loops_end:
        \\
        \\// The pairs and groups. Those of X registers go by v0 and v1.
        \\.global ldr_q, str_q, ldp_q, stp_q, ldp_q2, stp_q2, ldp_x2, stp_x2, bodies_end
        \\ldr_q:
        \\  ldr q0, [x1]
        \\str_q:
        \\  str q0, [x1]
        \\ldp_q:
        \\  ldp q0, q1, [x1]
        \\stp_q:
        \\  stp q0, q1, [x1]
        \\ldp_q2:
        \\  ldp q0, q1, [x1]
        \\  ldp q2, q3, [x1, #32]
        \\stp_q2:
        \\  stp q0, q1, [x1]
        \\  stp q2, q3, [x1, #32]
        \\ldp_x2:
        \\  ldp x10, x11, [x1]
        \\  ldp x12, x13, [x1, #16]
        \\  fmov d0, x10
        \\  mov v0.d[1], x11
        \\  fmov d1, x12
        \\  mov v1.d[1], x13
        \\stp_x2:
        \\  fmov x10, d0
        \\  mov x11, v0.d[1]
        \\  fmov x12, d1
        \\  mov x13, v1.d[1]
        \\  stp x10, x11, [x1]
        \\  stp x12, x13, [x1, #16]
        \\bodies_end:
        \\
        \\.balign 2048
        \\vectors:
        \\.rept 4
        \\  b lost
        \\  .balign 128
        \\.endr
        \\  stp x0, x1, [sp, #-32]!     // a fault: count it, go on after it
        \\  str x2, [sp, #16]
        \\  ldr x2, =fault
        \\  mrs x0, esr_el1
        \\  mrs x1, far_el1
        \\  stp x0, x1, [x2]
        \\  ldr x0, [x2, #16]
        \\  add x0, x0, #1
        \\  str x0, [x2, #16]
        \\  mrs x0, elr_el1
        \\  add x0, x0, #4
        \\  msr elr_el1, x0
        \\  ldr x2, [sp, #16]
        \\  ldp x0, x1, [sp], #32
        \\  eret
        \\  .balign 128
        \\.rept 11
        \\  b lost
        \\  .balign 128
        \\.endr
        \\lost: b lost
    );
}
extern fn call(where: u64, run: *const Run) callconv(.c) void;
extern const load_short: u32;
extern const load_long: u32;
extern const store_short: u32;
extern const store_long: u32;
extern const loops_end: u32;
extern const ldr_q: u32;
extern const str_q: u32;
extern const ldp_q: u32;
extern const stp_q: u32;
extern const ldp_q2: u32;
extern const stp_q2: u32;
extern const ldp_x2: u32;
extern const stp_x2: u32;
extern const bodies_end: u32;
export var fault: extern struct { esr: u64, far: u64, count: u64 } = .{ .esr = 0, .far = 0, .count = 0 };

const Run = extern struct { rounds: u64 = rounds, addresses: *[rounds]u64, step: u64, data: *[rounds]Regs, bases: *[rounds]u64 };
const Regs = [4][2]u64;
const Post = enum { none, bytes, register };

/// What an instruction, or a group of them, does with v0..v3.
const Access = struct {
    load: bool,
    regs: u8,
    reg_bytes: u8 = 16,
    /// Of the elements that go round the registers; 0 when each is filled in turn.
    element: u8 = 0,
    post: Post = .none,
    /// One instruction, which a fault leaves without effect.
    single: bool = true,

    fn bytes(self: Access) u64 {
        return @as(u64, self.regs) * self.reg_bytes;
    }
};

var shadow: [window_len]u8 align(8) = undefined; // what the window must hold
var addresses: [rounds]u64 = undefined;
var bases: [rounds]u64 = undefined;
var data: [rounds]Regs = undefined;
var wrong: u64 = 0;
var crossings: u64 = 0;

/// Which page of memory each of the window's is.
var mapped = [window_pages]u8{ 3, 0, 5, 2, 7, 4, 1, 6 };
fn inMemory(offset: u64) u64 {
    return pages + @as(u64, mapped[offset / page_size]) * page_size + offset % page_size;
}

fn write(text: []const u8) void {
    for (text) |byte| {
        while (@as(*volatile u32, @ptrFromInt(uart0 + 0x018)).* & (1 << 5) != 0) {}
        @as(*volatile u32, @ptrFromInt(uart0)).* = byte;
    }
}

fn writeNumber(name: []const u8, value: u64) void {
    write(name);
    var digits: [16]u8 = undefined;
    var rest = value;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        digits[i] = "0123456789abcdef"[@as(usize, @intCast(rest & 15))];
        rest >>= 4;
        if (rest == 0) break;
    }
    write(digits[i..]);
}

var seed: u64 = 0x9e37_79b9_7f4a_7c15;
fn random() u64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return seed *% 0x2545_f491_4f6c_dd1d;
}
fn below(limit: u64) u64 {
    return (random() >> 11) % limit;
}

fn turnMmuOn() void {
    const level1: [*]volatile u64 = @ptrFromInt(tables);
    const level2: [*]volatile u64 = @ptrFromInt(tables + page_size);
    const level3: [*]volatile u64 = @ptrFromInt(tables + 2 * page_size);
    level1[0] = 0x0000_0405; // 1 GB of devices, 1 GB of RAM, and the window
    level1[1] = 0x4000_0701;
    level1[window >> 30] = tables + page_size | 3;
    level2[0] = tables + 2 * page_size | 3;
    for (0..window_pages) |page| level3[page] = inMemory(page * page_size) | 0x703;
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
        : [mair] "r" (@as(u64, 0x00ff)),
          [tcr] "r" (@as(u64, 0x80_3519)), // 39 bits, 4 KB, no TTBR1
          [table] "r" (@as(u64, tables)),
          [on] "r" (@as(u64, 0x1005)), // M, C, I
        : .{ .x9 = true });
}

/// An offset into the window, most often a few bytes before the end of a page.
fn place(access: Access) u64 {
    const bytes = access.bytes();
    if (access.single and below(40) == 0) return window_len - 1 - below(bytes - 1);
    const offset = switch (below(4)) {
        0 => below(window_len),
        1 => below(window_pages) * page_size + below(64),
        else => (1 + below(window_pages)) * page_size - 1 - below(bytes),
    };
    return if (offset + bytes > window_len) window_len - bytes else offset;
}

fn model(access: Access, regs: *Regs, input: *const Regs, address: u64, base: *u64, step: u64) bool {
    const bytes = access.bytes();
    const offset = address - window;
    base.* = address;
    if (!access.load) regs.* = input.*;
    if (offset + bytes > window_len) return false;
    if (offset / page_size != (offset + bytes - 1) / page_size) crossings += 1;
    const at: *[64]u8 = @ptrCast(regs);
    if (access.load) {
        for (regs[0..access.regs]) |*reg| reg.* = .{ 0, 0 };
    }
    for (0..bytes) |i| {
        const in_regs = if (access.element == 0)
            i / access.reg_bytes * 16 + i % access.reg_bytes
        else
            i / access.element % access.regs * 16 + i / access.element / access.regs * access.element + i % access.element;
        if (access.load) at[in_regs] = shadow[offset + i] else shadow[offset + i] = at[in_regs];
    }
    base.* +%= switch (access.post) {
        .none => 0,
        .bytes => bytes,
        .register => step,
    };
    return true;
}

/// Two pages of the window change places, so that what a TLB had of them is wrong.
fn swapPages() void {
    const one = below(window_pages);
    const other = (one + 1 + below(window_pages - 1)) % window_pages;
    const table: [*]volatile u64 = @ptrFromInt(tables + 2 * page_size);
    table[one] = 0;
    table[other] = 0;
    forgetWindow();
    std.mem.swap(u8, &mapped[one], &mapped[other]);
    for ([_]u64{ one, other }) |page| table[page] = inMemory(page * page_size) | 0x703;
    asm volatile ("dsb ish\nisb");
    const words: [*]u64 = @ptrCast(&shadow);
    for (0..page_size / 8) |i| std.mem.swap(u64, &words[one * page_size / 8 + i], &words[other * page_size / 8 + i]);
}

/// Drops the TLB's entries for the window.
fn forgetWindow() void {
    asm volatile ("dsb ishst");
    for (0..window_pages) |page| asm volatile ("tlbi vaae1, %[x]"
        :
        : [x] "r" ((window >> 12) + page),
    );
    asm volatile ("dsb ish\nisb");
}

const Loop = struct { access: Access, word: u32, long: bool, where: u64 };
var loops: [700]Loop = undefined;
var loop_count: usize = 0;

/// Copies a short and a long loop with `body` in it, each to a page of its own, so
/// that nothing else is compiled with it.
fn addAccess(access: Access, body: []const u32) void {
    const ends = if (access.load) [_]*const u32{ &load_short, &load_long, &store_short } else [_]*const u32{ &store_short, &store_long, &loops_end };
    for (ends[0..2], ends[1..3], [_]bool{ false, true }) |from, to, long| {
        const where: u64 = code + loop_count * page_size;
        const copy: [*]volatile u32 = @ptrFromInt(where);
        var filled: usize = 0;
        for (between(from, to), 0..) |word, i| {
            copy[i] = word;
            if (word == 0xd503_201f and filled < body.len) {
                copy[i] = body[filled];
                filled += 1;
            }
        }
        loops[loop_count] = .{ .access = access, .word = body[0], .long = long, .where = where };
        loop_count += 1;
    }
}

fn testLoop(loop: *const Loop) void {
    const access = loop.access;
    for (0..runs) |index| {
        if (index % 4 == 3) swapPages() else if (index < runs * 3 / 4) forgetWindow();
        const step = random();
        for (&addresses) |*address| address.* = window + place(access);
        if (!access.load) {
            for (&data) |*regs| {
                for (regs) |*reg| reg.* = .{ random(), random() };
            }
        }
        const faults = @as(*volatile u64, &fault.count).*;
        const run: Run = .{ .addresses = &addresses, .step = step, .data = &data, .bases = &bases };
        call(loop.where, &run);

        var good = true;
        var expected_faults: u64 = 0;
        var regs: Regs = @splat(.{ 0, 0 });
        for (0..rounds) |round| {
            var base: u64 = undefined;
            if (!model(access, &regs, &data[round], addresses[round], &base, step)) expected_faults += 1;
            if (@as(*volatile u64, &bases[round]).* != base) good = false;
            for (regs, data[round]) |want, got| {
                if (want[0] != got[0] or want[1] != got[1]) good = false;
            }
        }
        if (@as(*volatile u64, &fault.count).* - faults != expected_faults) good = false;
        if (expected_faults != 0) {
            // A data abort of EL1's own, at the page that is not there.
            const store: u64 = @intFromBool(!access.load);
            if (fault.esr >> 26 != 0x25 or fault.esr >> 6 & 1 != store or fault.far >> 12 != (window + window_len) >> 12) good = false;
            // How much of it a store has written in the page before is open.
            if (!access.load) {
                for (window_len - 64..window_len) |offset| {
                    shadow[offset] = @as(*volatile u8, @ptrFromInt(inMemory(offset))).*;
                }
            }
        }
        if (!access.load and index % 8 == 7) {
            var offset: u64 = 0;
            while (offset < window_len) : (offset += 8) {
                const want: *const u64 = @ptrCast(@alignCast(&shadow[offset]));
                const got: *volatile u64 = @ptrFromInt(inMemory(offset));
                if (got.* == want.*) continue;
                good = false;
                got.* = want.*;
            }
        }
        if (!good) {
            wrong += 1;
            if (wrong <= 8) {
                writeNumber("instruction=", loop.word);
                writeNumber(" run=", index);
                write(if (loop.long) " long" else " short");
                write("\n");
            }
        }
    }
}

fn between(from: *const u32, to: *const u32) []const u32 {
    return @as([*]const u32, @ptrCast(from))[0 .. (@intFromPtr(to) - @intFromPtr(from)) / 4];
}

export fn guestMain() void {
    turnMmuOn();
    for (0..window_len / 8) |i| {
        const word = random();
        @as([*]u64, @ptrCast(&shadow))[i] = word;
        @as(*volatile u64, @ptrFromInt(inMemory(i * 8))).* = word;
    }
    // LD1 of 1 to 4 registers, LD2, LD3, LD4, and the same stores.
    const Structure = struct { opcode: u32, regs: u8, turns: bool };
    for ([_]Structure{
        .{ .opcode = 0b0111, .regs = 1, .turns = false },
        .{ .opcode = 0b1010, .regs = 2, .turns = false },
        .{ .opcode = 0b0110, .regs = 3, .turns = false },
        .{ .opcode = 0b0010, .regs = 4, .turns = false },
        .{ .opcode = 0b1000, .regs = 2, .turns = true },
        .{ .opcode = 0b0100, .regs = 3, .turns = true },
        .{ .opcode = 0b0000, .regs = 4, .turns = true },
    }) |structure| {
        for (0..2) |q| for (0..4) |size| for ([_]Post{ .none, .bytes, .register }) |post| for ([_]bool{ true, false }) |load| {
            if (structure.turns and size == 3 and q == 0) continue;
            const by: u32 = switch (post) {
                .none => 0,
                .bytes => 1 << 23 | 31 << 16,
                .register => 1 << 23 | 5 << 16,
            };
            const word = 0x0c00_0020 | @as(u32, @intCast(q)) << 30 | @as(u32, @intFromBool(load)) << 22 | by |
                structure.opcode << 12 | @as(u32, @intCast(size)) << 10; // {v0...}, [x1]
            addAccess(.{
                .load = load,
                .regs = structure.regs,
                .reg_bytes = if (q == 1) 16 else 8,
                .element = if (structure.turns) @as(u8, 1) << @intCast(size) else 0,
                .post = post,
            }, &.{word});
        };
    }
    addAccess(.{ .load = true, .regs = 1 }, between(&ldr_q, &str_q));
    addAccess(.{ .load = false, .regs = 1 }, between(&str_q, &ldp_q));
    addAccess(.{ .load = true, .regs = 2 }, between(&ldp_q, &stp_q));
    addAccess(.{ .load = false, .regs = 2 }, between(&stp_q, &ldp_q2));
    addAccess(.{ .load = true, .regs = 4, .single = false }, between(&ldp_q2, &stp_q2));
    addAccess(.{ .load = false, .regs = 4, .single = false }, between(&stp_q2, &ldp_x2));
    addAccess(.{ .load = true, .regs = 2, .single = false }, between(&ldp_x2, &stp_x2));
    addAccess(.{ .load = false, .regs = 2, .single = false }, between(&stp_x2, &bodies_end));

    asm volatile ("dsb ish\nic iallu\ndsb ish\nisb");
    for (loops[0..loop_count]) |*loop| testLoop(loop);

    writeNumber("loops=", loop_count);
    write(if (crossings > loop_count * runs * rounds / 4) " crossings=many" else " crossings=few");
    write(if (@as(*volatile u64, &fault.count).* > loop_count) " faults=some" else " faults=few");
    writeNumber(" wrong=", wrong);
    write("\n");
    asm volatile ("hvc #0"
        :
        : [function] "{x0}" (@as(u64, 0x8400_0008)), // PSCI SYSTEM_OFF
    );
}
