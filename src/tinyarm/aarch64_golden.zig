//! Golden AArch64 instruction tests: instruction words run on real hardware
//! (tools/insn-golden) and replayed here, so every covered form, element size
//! and edge-case input must produce exactly the hardware's register state.
//!
//! Each case loads v0-v3, v16-v19, x0-x2, NZCV and FPCR from a shared input
//! pool, executes the words, and compares the destination state; registers
//! the hardware left alone must be left alone. Cases run on both the
//! single-step reference interpreter and the decoded-block engine. The table
//! (aarch64_golden_cases.zig) is generated: regenerate it with
//! tools/insn-golden/gen.sh instead of editing it.
const std = @import("std");
const boot = @import("boot.zig");
const memory = @import("memory.zig");
const aarch64 = @import("aarch64_cpu.zig");
const golden = @import("aarch64_golden_cases.zig");
const Cpu = aarch64.Cpu;

pub const Input = struct {
    /// v0, v1, v2, v3, v16, v17, v18, v19.
    v: [8]u128,
    /// x0, x1, x2.
    x: [3]u64,
    nzcv: u4,
};

/// One instruction (or two, e.g. a branch and the instruction it skips)
/// that writes at most v0, x0 and NZCV. Null outputs are unchanged inputs.
pub const Case = struct {
    insn: u32,
    insn2: ?u32 = null,
    in: u16,
    fpcr: u32 = 0,
    v0: ?u128 = null,
    x0: ?u64 = null,
    nzcv: ?u4 = null,
};

/// Instructions that also write v1-v3, x1 or memory (loads and stores). With
/// `mem`, x1 points at a 64-byte buffer holding (i * 37 + 11) & 0xff and is
/// compared relative to it. Null outputs are unchanged inputs; `data` is the
/// buffer afterwards when it changed.
pub const FullCase = struct {
    words: []const u32,
    in: u16,
    fpcr: u32 = 0,
    mem: bool = false,
    v0: ?u128 = null,
    v1: ?u128 = null,
    v2: ?u128 = null,
    v3: ?u128 = null,
    x0: ?u64 = null,
    x1: ?u64 = null,
    nzcv: ?u4 = null,
    data: ?*const [64]u8 = null,
};

/// An encoding tinyarm must treat as undefined.
pub const Undefined = struct {
    insn: u32,
    what: []const u8,
};

const vreg_numbers = [8]u5{ 0, 1, 2, 3, 16, 17, 18, 19 };
const ram_size = 0x40000;
const data_offset = ram_size - 0x100;
const data_addr = boot.ram_base_addr + data_offset;
/// Each run places its words in the next 8-byte code slot, so the decoded
/// engine never finds a block decoded from an earlier case's code.
const code_slots = data_offset / 8;

const Engine = enum { reference, decoded };

const Fixture = struct {
    low: []align(16) u8,
    ram: []align(16) u8,
    mem: memory.MachineMemory,
    /// Shared decoded-block cache for the decoded engine (Cpu.init would map
    /// a fresh one per run, which dominates the run time).
    decoded_cache: *aarch64.DecodedCacheStorage,
    next_slot: usize = 0,

    fn init() !Fixture {
        const allocator = std.testing.allocator;
        const low = try allocator.alignedAlloc(u8, .@"16", @intCast(boot.low_ram_size));
        errdefer allocator.free(low);
        const ram = try allocator.alignedAlloc(u8, .@"16", ram_size);
        errdefer allocator.free(ram);
        const decoded_cache = try std.heap.page_allocator.create(aarch64.DecodedCacheStorage);
        decoded_cache.* = .{};
        @memset(low, 0);
        @memset(ram, 0);
        return .{ .low = low, .ram = ram, .mem = .{ .low_ram = low, .ram = ram }, .decoded_cache = decoded_cache };
    }

    fn deinit(self: *Fixture) void {
        std.heap.page_allocator.destroy(self.decoded_cache);
        std.testing.allocator.free(self.low);
        std.testing.allocator.free(self.ram);
    }
};

fn initialData(i: usize) u8 {
    return @truncate(i * 37 + 11);
}

/// Runs `words` from `input` and returns the final CPU state.
fn run(fixture: *Fixture, words: []const u32, input: Input, fpcr: u32, mem: bool, engine: Engine) !Cpu {
    const slot = fixture.next_slot % code_slots;
    fixture.next_slot += 1;
    const code_offset = slot * 8;
    std.debug.assert(words.len <= 2);
    for (words, 0..) |word, i| std.mem.writeInt(u32, fixture.ram[code_offset + i * 4 ..][0..4], word, .little);
    for (fixture.ram[data_offset..][0..64], 0..) |*byte, i| byte.* = initialData(i);

    const start = boot.ram_base_addr + code_offset;
    var cpu: Cpu = .{ .pc = start };
    // AOT blocks in the test build belong to the differential-test programs,
    // and `.decoded` tests the decoded-block engine (not FastEngine or the
    // native JIT, which would otherwise be allocated per case and leaked
    // without Cpu.deinit).
    cpu.aot_enabled = false;
    cpu.fast_enabled = false;
    cpu.jit_enabled = false;
    cpu.useDecodedCache(fixture.decoded_cache);
    for (vreg_numbers, input.v) |reg, value| cpu.vregs[reg] = value;
    cpu.regs[0] = input.x[0];
    cpu.regs[1] = input.x[1];
    cpu.regs[2] = input.x[2];
    if (mem) cpu.regs[1] +%= data_addr;
    cpu.nzcv = @as(u32, input.nzcv) << 28;
    cpu.fpcr = fpcr;
    const end = start + words.len * 4;
    var steps: usize = 0;
    while (cpu.pc != end) : (steps += 1) {
        if (steps > words.len) return error.RanPastSequence;
        switch (engine) {
            .reference => try cpu.step(&fixture.mem),
            .decoded => try cpu.runFor(&fixture.mem, 1),
        }
    }
    if (mem) cpu.regs[1] -%= data_addr;
    return cpu;
}

const Failures = struct {
    count: usize = 0,

    fn report(self: *Failures, comptime fmt: []const u8, args: anytype) void {
        self.count += 1;
        if (self.count <= 40) std.debug.print(fmt ++ "\n", args);
    }
};

/// The expected registers of a case: its outputs over its inputs.
const Expected = struct {
    v: [8]u128,
    x: [3]u64,
    nzcv: u4,
};

fn compare(cpu: *const Cpu, expected: Expected, insn: u32, in: u16, engine: Engine, failures: *Failures) void {
    for (vreg_numbers, expected.v) |reg, value| {
        if (cpu.vregs[reg] != value) {
            failures.report("0x{x:0>8} in={d} ({t}): v{d} 0x{x:0>32}, expected 0x{x:0>32}", .{ insn, in, engine, reg, cpu.vregs[reg], value });
        }
    }
    for (expected.x, 0..) |value, reg| {
        if (cpu.regs[reg] != value) {
            failures.report("0x{x:0>8} in={d} ({t}): x{d} 0x{x:0>16}, expected 0x{x:0>16}", .{ insn, in, engine, reg, cpu.regs[reg], value });
        }
    }
    if (cpu.nzcv != @as(u32, expected.nzcv) << 28) {
        failures.report("0x{x:0>8} in={d} ({t}): nzcv 0x{x}, expected 0x{x}", .{ insn, in, engine, cpu.nzcv >> 28, expected.nzcv });
    }
}

fn checkCase(fixture: *Fixture, case: Case, engine: Engine, failures: *Failures) void {
    const input = golden.inputs[case.in];
    const words: []const u32 = if (case.insn2) |second| &.{ case.insn, second } else &.{case.insn};
    var cpu = run(fixture, words, input, case.fpcr, false, engine) catch |err| {
        failures.report("0x{x:0>8} in={d} ({t}): {t}", .{ case.insn, case.in, engine, err });
        return;
    };
    var expected: Expected = .{ .v = input.v, .x = input.x, .nzcv = case.nzcv orelse input.nzcv };
    if (case.v0) |value| expected.v[0] = value;
    if (case.x0) |value| expected.x[0] = value;
    compare(&cpu, expected, case.insn, case.in, engine, failures);
}

fn checkFullCase(fixture: *Fixture, case: FullCase, engine: Engine, failures: *Failures) void {
    const input = golden.inputs[case.in];
    var cpu = run(fixture, case.words, input, case.fpcr, case.mem, engine) catch |err| {
        failures.report("0x{x:0>8} in={d} ({t}): {t}", .{ case.words[0], case.in, engine, err });
        return;
    };
    var expected: Expected = .{ .v = input.v, .x = input.x, .nzcv = case.nzcv orelse input.nzcv };
    inline for (.{ "v0", "v1", "v2", "v3" }, 0..) |name, reg| {
        if (@field(case, name)) |value| expected.v[reg] = value;
    }
    if (case.x0) |value| expected.x[0] = value;
    if (case.x1) |value| expected.x[1] = value;
    compare(&cpu, expected, case.words[0], case.in, engine, failures);
    const data = fixture.ram[data_offset..][0..64];
    var initial: [64]u8 = undefined;
    for (&initial, 0..) |*byte, i| byte.* = initialData(i);
    if (!std.mem.eql(u8, data, case.data orelse &initial)) {
        failures.report("0x{x:0>8} in={d} ({t}): memory differs", .{ case.words[0], case.in, engine });
    }
}

test "golden: instruction forms match AArch64 hardware" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var failures: Failures = .{};
    for ([_]Engine{ .reference, .decoded }) |engine| {
        for (golden.cases) |case| checkCase(&fixture, case, engine, &failures);
        for (golden.full_cases) |case| checkFullCase(&fixture, case, engine, &failures);
    }
    if (failures.count > 0) {
        std.debug.print("{d} golden mismatches\n", .{failures.count});
        return error.GoldenMismatch;
    }
}

test "golden: undefined encodings raise an undefined instruction" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var failures: Failures = .{};
    const input = golden.inputs[0];
    for (golden.undefined_encodings) |entry| {
        for ([_]Engine{ .reference, .decoded }) |engine| {
            _ = run(&fixture, &.{entry.insn}, input, 0, false, engine) catch |err| {
                if (err != error.UnsupportedInstruction) failures.report("0x{x:0>8} {s} ({t}): {t}", .{ entry.insn, entry.what, engine, err });
                continue;
            };
            failures.report("0x{x:0>8} {s} ({t}): executed", .{ entry.insn, entry.what, engine });
        }
    }
    if (failures.count > 0) return error.GoldenMismatch;
}

/// Index bits of the baseline sweep (see tools/insn-golden/gen.py): the
/// Advanced SIMD and floating-point data-processing space (bits 27:25 = 111)
/// with Rd = 0 and Rn = 1.
fn sweepWord(index: u32) u32 {
    var word: u32 = 0x0e00_0020;
    var bit: u5 = 0;
    for (10..32) |position| {
        if (position >= 25 and position <= 27) continue;
        if ((index >> bit) & 1 != 0) word |= @as(u32, 1) << @intCast(position);
        bit += 1;
    }
    return word;
}

test "golden: every baseline FP/SIMD data-processing encoding executes" {
    // Bit i: sweepWord(i) is an ARMv8.0 instruction (binutils, -march=armv8-a).
    const baseline = @embedFile("aarch64_golden_baseline.bin");
    comptime std.debug.assert(baseline.len == (1 << 19) / 8);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const code_addr = boot.ram_base_addr;
    var cpu: Cpu = .{ .pc = code_addr };
    cpu.useDecodedCache(fixture.decoded_cache);
    var failures: Failures = .{};
    var executed: usize = 0;
    // Every encoding of the space runs, so a reserved one cannot crash the
    // emulator either; only baseline ones must not be undefined.
    for (0..1 << 19) |index| {
        const word = sweepWord(@intCast(index));
        std.mem.writeInt(u32, fixture.ram[0..4], word, .little);
        cpu.pc = code_addr;
        const valid = (baseline[index / 8] >> @intCast(index % 8)) & 1 != 0;
        cpu.step(&fixture.mem) catch |err| {
            if (valid) failures.report("0x{x:0>8}: {t}", .{ word, err });
            continue;
        };
        if (valid) executed += 1;
    }
    if (failures.count > 0) {
        std.debug.print("{d} baseline encodings not executed\n", .{failures.count});
        return error.GoldenMismatch;
    }
    try std.testing.expect(executed > 50_000);
}
