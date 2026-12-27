//! A guest of acceptance/virt-bare-metal.sh: what a core has to wait for that asks
//! something of the others, while these three
//! - write to the pages of their own code, each write a change of code for all cores.
//!   This one's IC IALLUIS, a change of all code, has to come through ("changes");
//! - are lost, one in fetches from where no memory is, one in the data aborts of its
//!   own vector, and one in that of an SP that is not aligned: they take one exception
//!   after another.
//! They answer a TLBI about as soon as when they wait ("answers"). Else a core first
//! ends its turn, which takes long in the web build.
//! Then it turns the machine off, which the others have to see too.
const uart0 = 0x0900_0000;
const writers = 0x4300_0000; // a page for each core
const rounds = 10; // of TLBIs, that are timed as one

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
        \\  bl guestMain
        \\2: wfi
        \\  b 2b
        \\
        \\// x0: a word in the page of this code, x1: another that ends it. Each core has
        \\// a copy of its own.
        \\.global writeOwnPage
        \\writeOwnPage:
        \\  str x1, [x0]
        \\  ldr x2, [x1]
        \\  cbz x2, writeOwnPage
        \\  ret
        \\
        \\.global noVectors, loadInVector, spInVector
        \\noVectors:
        \\  mov x1, #0x60000000       // no memory
        \\  msr vbar_el1, x1
        \\  isb
        \\  svc #0
        \\loadInVector:
        \\  ldr x1, =loadVectors
        \\  msr vbar_el1, x1
        \\  isb
        \\  mov x1, #0x60000000
        \\  ldr x0, [x1]
        \\spInVector:
        \\  ldr x1, =spVectors
        \\  msr vbar_el1, x1
        \\  mrs x1, sctlr_el1
        \\  orr x1, x1, #8            // SA
        \\  msr sctlr_el1, x1
        \\  isb
        \\  mov x1, sp
        \\  sub x1, x1, #4
        \\  mov sp, x1
        \\  ldr x0, [sp]
        \\.balign 2048
        \\loadVectors:
        \\  .space 0x200
        \\  ldr x0, [x1]
        \\  b .
        \\.balign 2048
        \\spVectors:
        \\  .space 0x200
        \\  ldr x0, [sp]
        \\  b .
        \\.balign 4096
    );
}
extern fn _core() callconv(.naked) void;
extern const writeOwnPage: [4]u32;
extern fn noVectors() noreturn;
extern fn loadInVector() noreturn;
extern fn spInVector() noreturn;

var ready: u32 = 0;
var written: u64 = 0;
var get_lost: u32 = 0;

fn write(text: []const u8) void {
    for (text) |byte| {
        while (@as(*volatile u32, @ptrFromInt(uart0 + 0x018)).* & (1 << 5) != 0) {}
        @as(*volatile u32, @ptrFromInt(uart0)).* = byte;
    }
}

fn writeNumber(name: []const u8, value: u64) void {
    write(name);
    var digits: [20]u8 = undefined;
    var rest = value;
    var i: usize = digits.len;
    while (true) {
        i -= 1;
        digits[i] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) break;
    }
    write(digits[i..]);
}

fn psci(function: u64, core: u64, entry: u64, context: u64) void {
    asm volatile ("hvc #0"
        :
        : [function] "{x0}" (function),
          [core] "{x1}" (core),
          [entry] "{x2}" (entry),
          [context] "{x3}" (context),
        : .{ .x0 = true, .memory = true });
}

fn microseconds() u64 {
    const ticks = asm volatile ("isb\nmrs %[ticks], cntvct_el0"
        : [ticks] "=r" (-> u64),
    );
    const frequency = asm volatile ("mrs %[frequency], cntfrq_el0"
        : [frequency] "=r" (-> u64),
    );
    return ticks * 1_000_000 / frequency;
}

fn waitFor(comptime T: type, word: *T, value: T) void {
    while (@atomicLoad(T, word, .acquire) != value) {}
}

/// How long the others take to answer, when the host lets all of them run.
fn answerTime() u64 {
    var shortest: u64 = ~@as(u64, 0);
    for (0..20) |_| {
        const from = microseconds();
        for (0..rounds) |_| asm volatile ("tlbi vmalle1is\ndsb ish\nisb");
        shortest = @min(shortest, microseconds() - from);
    }
    return shortest;
}

export fn guestMain(core: u64) void {
    if (core != 0) {
        const page: usize = writers + core * 4096;
        const code: *volatile [4]u32 = @ptrFromInt(page);
        for (writeOwnPage, 0..) |insn, i| code[i] = insn;
        asm volatile ("ic ialluis\ndsb ish\nisb");
        _ = @atomicRmw(u32, &ready, .Add, 1, .acq_rel);
        const run: *const fn (at: usize, end: *u64) callconv(.c) void = @ptrFromInt(page);
        run(page + 2048, &written);
        _ = @atomicRmw(u32, &ready, .Sub, 1, .acq_rel);
        waitFor(u32, &get_lost, 1);
        _ = @atomicRmw(u32, &ready, .Add, 1, .acq_rel);
        switch (core) {
            1 => noVectors(),
            2 => loadInVector(),
            else => spInVector(),
        }
    }
    for (1..4) |other| psci(0xc400_0003, other, @intFromPtr(&_core), other); // CPU_ON
    waitFor(u32, &ready, 3);
    for (0..20) |_| asm volatile ("ic ialluis\ndsb ish\nisb");
    write("changes=done");
    const writing = answerTime();
    @atomicStore(u64, &written, 1, .release);
    waitFor(u32, &ready, 0);
    const waiting = answerTime();
    @atomicStore(u32, &get_lost, 1, .release);
    waitFor(u32, &ready, 3);
    const from = microseconds();
    while (microseconds() - from < 20_000) {} // until they are
    const lost = answerTime();
    if (@max(writing, lost) < @max(waiting * 5, rounds * 1000)) {
        write(" answers=soon\n");
    } else {
        writeNumber(" answers=late waiting=", waiting / rounds);
        writeNumber(" writing=", writing / rounds);
        writeNumber(" lost=", lost / rounds);
        write(" us\n");
    }
    psci(0x8400_0008, 0, 0, 0); // SYSTEM_OFF
}
