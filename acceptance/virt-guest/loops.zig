//! A guest of acceptance/virt-bare-metal.sh: the copy and fill loops for which the
//! JIT of the web build has a shortcut, with all sorts of lengths, alignments,
//! overlaps and page crossings. After each, memory, registers and flags must be
//! what the loop's instructions make of them one by one, which `model` says. Timer
//! interrupts look at the flags inside the byte loops, whose index may pass 0 or
//! the end of the positive numbers on its way.
const uart0 = 0x0900_0000;
const area: [*]u8 = @ptrFromInt(0x4400_0000);
const copy: [*]u8 = @ptrFromInt(0x4500_0000);
const area_len = 5 * 4096;

comptime {
    asm (
        \\.section .text.boot, "ax"
        \\.global _start
        \\_start:
        \\  ldr x1, =0x40200000
        \\  mov sp, x1
        \\  adr x1, vectors
        \\  msr vbar_el1, x1
        \\  bl guestMain
        \\1: b 1b
        \\
        \\.balign 2048
        \\vectors:
        \\.rept 5
        \\  b .
        \\  .balign 128
        \\.endr
        \\  // An interrupt, from EL1
        \\  sub sp, sp, #160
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
        \\  mov x0, sp
        \\  bl interrupted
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
        \\  add sp, sp, #160
        \\  eret
        \\
        \\// x0: Regs. Each loop is in a page of its own, so that it is compiled alone.
        \\.macro test_loop name
        \\.balign 4096
        \\.global \name
        \\\name:
        \\  mov x15, x0
        \\  ldp x0, x1, [x15]
        \\  ldp x2, x8, [x15, #16]
        \\  ldp x9, x10, [x15, #32]
        \\  ldp x11, x12, [x15, #48]
        \\  msr nzcv, xzr
        \\.endm
        \\.macro test_end
        \\  mrs x14, nzcv
        \\  stp x0, x1, [x15]
        \\  stp x2, x8, [x15, #16]
        \\  stp x9, x10, [x15, #32]
        \\  stp x11, x12, [x15, #48]
        \\  str x14, [x15, #64]
        \\  ret
        \\.endm
        \\
        \\test_loop pairs64
        \\1:
        \\  prfm pldl1keep, [x1, #256]
        \\  ldp x9, x10, [x1], #16
        \\  ldp x11, x12, [x1], #16
        \\  stp x9, x10, [x0], #16
        \\  stp x11, x12, [x0], #16
        \\  subs x8, x8, #1
        \\  b.ne 1b
        \\test_end
        \\
        \\test_loop pairs32
        \\1:
        \\  ldp x9, x10, [x1], #16
        \\  ldp x11, x12, [x1], #16
        \\  stp x9, x10, [x0], #16
        \\  stp x11, x12, [x0], #16
        \\  subs w8, w8, #1
        \\  b.ne 1b
        \\test_end
        \\
        \\test_loop copy_bytes
        \\.global copy_bytes_loop
        \\copy_bytes_loop:
        \\1:
        \\  cmp x2, x8
        \\  b.eq 2f
        \\  ldrb w9, [x1, x8]
        \\  strb w9, [x0, x8]
        \\  add x8, x8, #1
        \\  b 1b
        \\2:
        \\test_end
        \\
        \\test_loop fill_bytes
        \\.global fill_bytes_loop
        \\fill_bytes_loop:
        \\1:
        \\  cmp x2, x8
        \\  b.eq 2f
        \\  strb w1, [x0, x8]
        \\  add x8, x8, #1
        \\  b 1b
        \\2:
        \\test_end
    );
}

const Regs = extern struct { x0: u64, x1: u64, x2: u64, x8: u64, data: [4]u64, nzcv: u64 = 0 };
const Loop = enum { pairs64, pairs32, copy_bytes, fill_bytes };
extern fn pairs64(*Regs) callconv(.c) void;
extern fn pairs32(*Regs) callconv(.c) void;
extern fn copy_bytes(*Regs) callconv(.c) void;
extern fn fill_bytes(*Regs) callconv(.c) void;
extern const copy_bytes_loop: [6]u32;
extern const fill_bytes_loop: [5]u32;

/// Where the byte loop that runs began, and what interrupts saw of its flags.
var first_index: u64 = 0;
var flags_seen: u64 = 0;
var flags_wrong: u64 = 0;

fn startInterrupts() void {
    const gicd = 0x0800_0000;
    const gicr = 0x080a_0000;
    const timer = 1 << 27;
    @as(*volatile u32, @ptrFromInt(gicr + 0x014)).* = 0; // GICR_WAKER
    @as(*volatile u32, @ptrFromInt(gicd)).* = 1 << 4 | 1 << 1; // GICD_CTLR: ARE, group 1
    @as(*volatile u32, @ptrFromInt(gicr + 0x10080)).* |= timer; // GICR_IGROUPR0
    @as(*volatile u32, @ptrFromInt(gicr + 0x10100)).* = timer; // GICR_ISENABLER0
    asm volatile (
        \\msr icc_sre_el1, %[one]
        \\isb
        \\msr icc_pmr_el1, %[all]
        \\msr icc_igrpen1_el1, %[one]
        \\isb
        \\msr daifclr, #2
        :
        : [one] "r" (@as(u64, 1)),
          [all] "r" (@as(u64, 0xff)),
    );
}

fn interruptAfter(ticks: u64) void {
    asm volatile (
        \\msr cntv_tval_el0, %[ticks]
        \\msr cntv_ctl_el0, %[on]
        \\isb
        :
        : [ticks] "r" (ticks),
          [on] "r" (@as(u64, 1)),
    );
}

fn noInterrupts() void {
    asm volatile (
        \\msr cntv_ctl_el0, xzr
        \\isb
    );
}

fn flagsOfCmp(a: u64, b: u64) u64 {
    return asm (
        \\cmp %[a], %[b]
        \\mrs %[flags], nzcv
        : [flags] "=r" (-> u64),
        : [a] "r" (a),
          [b] "r" (b),
        : .{ .nzcv = true });
}

export fn interrupted(x: *const [20]u64) void {
    const id = asm volatile ("mrs %[id], icc_iar1_el1"
        : [id] "=r" (-> u64),
    );
    noInterrupts();
    asm volatile (
        \\msr icc_eoir1_el1, %[id]
        \\isb
        :
        : [id] "r" (id),
    );
    const pc = asm volatile ("mrs %[pc], elr_el1"
        : [pc] "=r" (-> u64),
    );
    const flags = asm volatile ("mrs %[flags], spsr_el1"
        : [flags] "=r" (-> u64),
    ) & 0xf000_0000;
    inline for (.{ &copy_bytes_loop, &fill_bytes_loop }) |loop| {
        const at = (pc -% @intFromPtr(loop)) / 4;
        if (at < loop.len) {
            const end = x[2];
            const index = x[8];
            // The CMP comes first, and the ADD last but one.
            const added = at == 0 or at == loop.len - 1;
            if (!added or index != first_index) {
                const expected = flagsOfCmp(end, if (added) index -% 1 else index);
                if (flags != expected) flags_wrong += 1;
                if (expected != 0x2000_0000) flags_seen += 1;
            }
            interruptAfter(below(300));
        }
    }
}

/// The same by plain volatile accesses to `copy`, which no shortcut takes for one.
fn model(loop: Loop, regs: *Regs) void {
    const at = struct {
        fn f(addr: u64) *volatile u8 {
            return @ptrFromInt(addr - @intFromPtr(area) + @intFromPtr(copy));
        }
    }.f;
    switch (loop) {
        .pairs64, .pairs32 => {
            if (loop == .pairs32) regs.x8 &= 0xffff_ffff;
            while (true) {
                for (&regs.data, 0..) |*word, i| {
                    word.* = 0;
                    for (0..8) |byte| word.* |= @as(u64, at(regs.x1 + i * 8 + byte).*) << @intCast(byte * 8);
                }
                for (regs.data, 0..) |word, i| {
                    for (0..8) |byte| at(regs.x0 + i * 8 + byte).* = @truncate(word >> @intCast(byte * 8));
                }
                regs.x0 += 32;
                regs.x1 += 32;
                regs.x8 -= 1;
                if (regs.x8 == 0) break;
            }
        },
        .copy_bytes => while (regs.x8 != regs.x2) : (regs.x8 +%= 1) {
            regs.data[0] = at(regs.x1 +% regs.x8).*;
            at(regs.x0 +% regs.x8).* = @truncate(regs.data[0]);
        },
        .fill_bytes => while (regs.x8 != regs.x2) : (regs.x8 +%= 1) {
            at(regs.x0 +% regs.x8).* = @truncate(regs.x1);
        },
    }
    regs.nzcv = 0x6000_0000; // the last SUBS or CMP left zero
}

fn write(text: []const u8) void {
    for (text) |byte| {
        while (@as(*volatile u32, @ptrFromInt(uart0 + 0x018)).* & (1 << 5) != 0) {}
        @as(*volatile u32, @ptrFromInt(uart0)).* = byte;
    }
}

fn writeNumber(value: u64) void {
    if (value >= 10) writeNumber(value / 10);
    write(&.{'0' + @as(u8, @intCast(value % 10))});
}

var seed: u64 = 0x9e37_79b9_7f4a_7c15;
fn below(limit: u64) u64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return (seed >> 11) % limit;
}

/// Often at the edge of a page, in a multiple of `unit`, and at times odd.
fn place(unit: u64, room: u64) u64 {
    var offset = switch (below(4)) {
        0 => below(room / unit) * unit,
        1 => 4096 * (1 + below(2)) - unit * below(5),
        2 => 4096 * below(2),
        else => below(room),
    };
    if (offset > room) offset = room;
    return offset;
}

export fn guestMain() void {
    const names = [_][]const u8{ "pairs64=", "pairs32=", "copy=", "fill=" };
    const loops = [_]*const fn (*Regs) callconv(.c) void{ &pairs64, &pairs32, &copy_bytes, &fill_bytes };
    startInterrupts();
    for (0..area_len / 8) |i| {
        const word = below(1 << 53);
        @as([*]volatile u64, @ptrCast(@alignCast(area)))[i] = word;
        @as([*]volatile u64, @ptrCast(@alignCast(copy)))[i] = word;
    }
    for (names, loops, [_]Loop{ .pairs64, .pairs32, .copy_bytes, .fill_bytes }) |name, run, loop| {
        const pairs = loop == .pairs64 or loop == .pairs32;
        var bad: u64 = 0;
        for (0..1500) |_| {
            const most = if (below(4) == 0) @as(u64, 8000) else 300;
            const len = if (pairs) (1 + below(most / 32)) * 32 else below(most);
            const to = place(8, area_len - len);
            // At times close enough to overlap.
            const near = to + 64 -| below(129);
            const from = if (below(3) == 0) @min(near, area_len - len) else place(8, area_len - len);
            var regs: Regs = .{
                .x0 = @intFromPtr(area) + to,
                .x1 = @intFromPtr(area) + from,
                .x2 = len,
                .x8 = len / 32,
                .data = .{ below(1 << 40), 2, 3, 4 },
            };
            if (loop == .pairs32) regs.x8 |= below(2) << 40; // which the W register does not have
            if (!pairs) {
                regs.x8 = below(20);
                if (regs.x8 > len) regs.x8 = len;
            }
            if (loop == .fill_bytes) regs.x1 = below(1 << 16);
            if (!pairs) {
                // The same bytes, but from an index that ends at 0, passes it, or
                // passes the end of the positive numbers.
                const less = switch (below(4)) {
                    0 => len,
                    1 => below(len + 1),
                    2 => (1 << 63) + below(len + 1),
                    else => 0,
                };
                regs.x2 -%= less;
                regs.x8 -%= less;
                regs.x0 +%= less;
                if (loop == .copy_bytes) regs.x1 +%= less;
            }
            var expected = regs;
            model(loop, &expected);
            first_index = regs.x8;
            if (!pairs) interruptAfter(below(300));
            run(&regs);
            noInterrupts();
            var same = true;
            const got_words: [*]const volatile u64 = @ptrCast(@alignCast(area));
            const want_words: [*]const volatile u64 = @ptrCast(@alignCast(copy));
            for (0..area_len / 8) |i| {
                if (got_words[i] != want_words[i]) same = false;
            }
            const got: *const volatile [9]u64 = @ptrCast(&regs);
            const want: *const volatile [9]u64 = @ptrCast(&expected);
            for (0..9) |i| {
                if (got[i] != want[i]) same = false;
            }
            if (!same) {
                bad += 1;
                for (0..area_len / 8) |i| @as([*]volatile u64, @ptrCast(@alignCast(area)))[i] = want_words[i];
            }
        }
        write(name);
        writeNumber(bad);
        write(" ");
    }
    // Enough interrupts with other flags than those of a plain copy or fill
    for (0..20_000) |i| {
        if (flags_seen >= 200) break;
        const less = if (i & 1 == 0) @as(u64, area_len) else (1 << 63) + area_len / 2;
        var regs: Regs = .{ .x0 = @intFromPtr(area) +% less, .x1 = 0, .x2 = area_len -% less, .x8 = 0 -% less, .data = undefined };
        first_index = regs.x8;
        interruptAfter(below(300));
        fill_bytes(&regs);
        noInterrupts();
    }
    write(if (flags_seen >= 200) "interrupts=many flags=" else "interrupts=few flags=");
    writeNumber(flags_wrong);
    write("\n");
    asm volatile ("hvc #0"
        :
        : [function] "{x0}" (@as(u64, 0x8400_0008)), // PSCI SYSTEM_OFF
    );
}
