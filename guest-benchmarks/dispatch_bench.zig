//! Interpreter dispatch microbenchmark: tight guest loops with a known number
//! of instructions per iteration, so `insns / time` is the emulator's raw
//! guest-instruction throughput for that instruction mix.
//!
//! Usage: tinyarm-dispatch-bench [iterations]   (default 100000000)
//! Prints one `DISPATCH_BENCH name=... insns=... ns=... mips=...` line per loop.
const std = @import("std");
const linux = std.os.linux;

/// 4 instructions per iteration: ALU ops and a flag-setting loop branch.
fn aluLoop(count: u64) u64 {
    var n = count;
    var acc: u64 = 0;
    asm volatile (
        \\1: add %[acc], %[acc], #1
        \\   eor %[acc], %[acc], %[n]
        \\   subs %[n], %[n], #1
        \\   b.ne 1b
        : [acc] "+r" (acc),
          [n] "+r" (n),
        :
        : .{ .nzcv = true });
    return acc;
}

/// 5 instructions per iteration: load, modify, store to one cache line.
fn memLoop(count: u64, cell: *u64) void {
    var n = count;
    asm volatile (
        \\1: ldr x9, [%[p]]
        \\   add x9, x9, #1
        \\   str x9, [%[p]]
        \\   subs %[n], %[n], #1
        \\   b.ne 1b
        : [n] "+r" (n),
        : [p] "r" (cell),
        : .{ .x9 = true, .nzcv = true, .memory = true });
}

/// 6 instructions per iteration: a compare-and-branch diamond inside the loop.
fn branchLoop(count: u64) u64 {
    var n = count;
    var acc: u64 = 0;
    asm volatile (
        \\1: tst %[n], #1
        \\   b.eq 2f
        \\   add %[acc], %[acc], #3
        \\2: subs %[n], %[n], #1
        \\   b.ne 1b
        \\   nop
        : [acc] "+r" (acc),
          [n] "+r" (n),
        :
        : .{ .nzcv = true });
    return acc;
}

/// 5 instructions per iteration: call and return through the link register.
fn callLoop(count: u64) u64 {
    var n = count;
    var acc: u64 = 0;
    asm volatile (
        \\   b 2f
        \\1: add %[acc], %[acc], #1
        \\   ret
        \\2: bl 1b
        \\   subs %[n], %[n], #1
        \\   b.ne 2b
        : [acc] "+r" (acc),
          [n] "+r" (n),
        :
        : .{ .x30 = true, .nzcv = true });
    return acc;
}

fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn report(name: []const u8, insns: u64, ns: u64) void {
    var buf: [160]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "DISPATCH_BENCH name={s} insns={d} ns={d} mips={d}\n", .{
        name, insns, ns, insns * 1000 / @max(ns, 1),
    }) catch return;
    _ = linux.write(1, line.ptr, line.len);
}

pub fn main(init: std.process.Init.Minimal) void {
    var args = init.args.iterate();
    _ = args.skip();
    const iterations = if (args.next()) |text| std.fmt.parseUnsigned(u64, text, 10) catch 100_000_000 else 100_000_000;

    var t = nowNs();
    std.mem.doNotOptimizeAway(aluLoop(iterations));
    report("alu", iterations * 4, nowNs() - t);

    var cell: u64 = 0;
    t = nowNs();
    memLoop(iterations, &cell);
    report("mem", iterations * 5, nowNs() - t);

    // The branch loop takes the add only on odd counts: 5 or 4 insns, 4.5 average + nop exit.
    t = nowNs();
    std.mem.doNotOptimizeAway(branchLoop(iterations));
    report("branch", iterations * 9 / 2, nowNs() - t);

    t = nowNs();
    std.mem.doNotOptimizeAway(callLoop(iterations));
    report("call", iterations * 5, nowNs() - t);
}
