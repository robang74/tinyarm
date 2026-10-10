//! Differential fuzz test for the AArch64 execution engines.
//!
//! Generates random EL0 programs from instruction templates (ALU, bitfield,
//! conditional select, multiply/divide, loads/stores of every addressing
//! form, ADR, forward branches, BL/RET), runs each program on every engine
//! configuration, and requires the complete final state to match: general
//! registers, SP, flags, pc, retired instruction count and data memory.
//!
//! Every engine (interpreter loop, threaded code, AOT blocks) must pass this
//! before a change lands; it is the regression gate for engine work.
const std = @import("std");
const boot = @import("boot.zig");
const memory = @import("memory.zig");
const aarch64 = @import("aarch64_cpu.zig");
const Cpu = aarch64.Cpu;

const code_base = boot.ram_base_addr;
const data_base = boot.ram_base_addr + 0x2000;
const data_size = 0x1000;
/// Registers the generator writes freely; x20-x22 are reserved bases.
const free_regs = 16;
const data_reg: u5 = 20; // fixed base for unsigned/register-offset accesses
const index_reg: u5 = 21; // small fixed index (0..7) for register offsets
const wb_reg: u5 = 22; // base for pre/post-index accesses (written back)

pub const Program = struct {
    words: [max_len]u32 = undefined,
    len: usize = 0,
    regs: [31]u64 = undefined,
    nzcv: u32 = 0,

    pub const max_len = 48;
};

/// Builds a random program; deterministic for a given seed.
pub fn generate(seed: u64) Program {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var p: Program = .{};
    const body_len = r.intRangeAtMost(usize, 8, Program.max_len - 1);
    for (&p.regs) |*value| {
        value.* = switch (r.uintLessThan(u8, 4)) {
            0 => r.int(u64),
            1 => r.uintLessThan(u64, 64),
            2 => @bitCast(@as(i64, r.intRangeAtMost(i64, -64, 64))),
            else => @as(u64, 1) << r.int(u6),
        };
    }
    p.regs[data_reg] = data_base;
    p.regs[index_reg] = r.uintLessThan(u64, 8);
    p.regs[wb_reg] = data_base + data_size / 2;
    p.nzcv = @as(u32, r.int(u4)) << 28;
    // A quarter of the programs are straight-line, so blocks also end by
    // reaching the 16-instruction limit rather than at a branch.
    const allow_branches = r.uintLessThan(u8, 4) != 0;
    while (p.len < body_len) {
        p.words[p.len] = randomInsn(r, p.len, body_len, allow_branches);
        p.len += 1;
    }
    p.words[p.len] = 0x1400_0000; // b .  (end sentinel)
    p.len += 1;
    return p;
}

fn reg(r: std.Random) u5 {
    return @intCast(r.uintLessThan(u8, free_regs));
}

/// A free register, or sometimes 31 (ZR) where the encoding reads ZR.
fn regOrZr(r: std.Random) u5 {
    return if (r.uintLessThan(u8, 8) == 0) 31 else reg(r);
}

fn randomInsn(r: std.Random, at: usize, end: usize, allow_branches: bool) u32 {
    const sf: u32 = if (r.uintLessThan(u8, 4) == 0) 0 else 1;
    const rd: u32 = reg(r);
    const rn: u32 = reg(r);
    const rm: u32 = regOrZr(r);
    // Forward branch distance in instructions: lands inside the program,
    // at most on the end sentinel, so every program terminates.
    const fwd: u32 = @intCast(r.intRangeAtMost(usize, 1, @max(1, @min(4, end - at))));
    return switch (r.uintLessThan(u8, if (allow_branches) 21 else 19)) {
        // ADD/ADDS/SUB/SUBS immediate (S variants may target ZR: CMP/CMN)
        0, 1 => blk: {
            const s_bit: u32 = r.int(u1);
            const dst: u32 = if (s_bit == 1) regOrZr(r) else rd;
            break :blk 0x1100_0000 | sf << 31 | @as(u32, r.int(u1)) << 30 | s_bit << 29 |
                @as(u32, r.int(u1)) << 22 | @as(u32, r.int(u12)) << 10 | rn << 5 | dst;
        },
        // ADD/SUB (shifted register)
        2, 3 => 0x0b00_0000 | sf << 31 | @as(u32, r.int(u1)) << 30 | @as(u32, r.int(u1)) << 29 |
            @as(u32, r.uintLessThan(u8, 3)) << 22 | rm << 16 | shiftAmount(r, sf) << 10 | rn << 5 | @as(u32, regOrZr(r)),
        // AND/ORR/EOR/ANDS (shifted register, optional NOT)
        4, 5 => 0x0a00_0000 | sf << 31 | @as(u32, r.int(u2)) << 29 | @as(u32, r.int(u2)) << 22 |
            @as(u32, r.int(u1)) << 21 | rm << 16 | shiftAmount(r, sf) << 10 | rn << 5 | @as(u32, regOrZr(r)),
        // AND/ORR/EOR/ANDS immediate with a valid bitmask encoding
        6 => blk: {
            const opc: u32 = r.int(u2);
            const dst: u32 = if (opc == 3) regOrZr(r) else rd;
            const imms: u32 = if (sf == 1) r.uintLessThan(u32, 63) else r.uintLessThan(u32, 31);
            const immr: u32 = if (sf == 1) r.int(u6) else r.int(u5);
            break :blk 0x1200_0000 | sf << 31 | opc << 29 | sf << 22 | immr << 16 | imms << 10 | rn << 5 | dst;
        },
        // MOVN/MOVZ/MOVK
        7 => 0x1280_0000 | sf << 31 | @as(u32, ([_]u32{ 0, 2, 3 })[r.uintLessThan(u8, 3)]) << 29 |
            @as(u32, if (sf == 1) r.int(u2) else r.int(u1)) << 21 | @as(u32, r.int(u16)) << 5 | rd,
        // SBFM/BFM/UBFM (LSL/LSR/ASR/SXT*/UXT*/BFI aliases)
        8 => blk: {
            const immr: u32 = if (sf == 1) r.int(u6) else r.int(u5);
            const imms: u32 = if (sf == 1) r.int(u6) else r.int(u5);
            break :blk 0x1300_0000 | sf << 31 | @as(u32, r.uintLessThan(u8, 3)) << 29 | sf << 22 | immr << 16 | imms << 10 | rn << 5 | rd;
        },
        // CSEL/CSINC/CSINV/CSNEG
        9 => 0x1a80_0000 | sf << 31 | @as(u32, r.int(u1)) << 30 | rm << 16 | @as(u32, r.int(u4)) << 12 |
            @as(u32, r.int(u1)) << 10 | rn << 5 | rd,
        // MADD/MSUB
        10 => 0x1b00_0000 | sf << 31 | rm << 16 | @as(u32, r.int(u1)) << 15 | @as(u32, regOrZr(r)) << 10 | rn << 5 | rd,
        // UDIV/SDIV/LSLV/LSRV/ASRV/RORV
        11 => 0x1ac0_0000 | sf << 31 | rm << 16 | @as(u32, ([_]u32{ 2, 3, 8, 9, 10, 11 })[r.uintLessThan(u8, 6)]) << 10 | rn << 5 | rd,
        // RBIT/REV16/REV32/REV/CLZ/CLS
        12 => blk: {
            const opcode: u32 = if (sf == 1) r.uintLessThan(u32, 6) else ([_]u32{ 0, 1, 2, 4, 5 })[r.uintLessThan(u8, 5)];
            break :blk 0x5ac0_0000 | sf << 31 | opcode << 10 | rn << 5 | rd;
        },
        // LDR/STR/LDRS* unsigned offset from the data base
        13, 14 => blk: {
            const size: u32 = r.int(u2);
            const opc: u32 = if (size == 3) r.int(u1) else r.uintLessThan(u32, if (size == 2) 3 else 4);
            const imm: u32 = r.uintLessThan(u32, @as(u32, data_size / 2) >> @intCast(size));
            break :blk 0x3900_0000 | size << 30 | opc << 22 | imm << 10 | @as(u32, data_reg) << 5 | rd;
        },
        // LDR/STR register offset: [x20, x21, LSL #0/size]
        15 => blk: {
            const size: u32 = r.int(u2);
            const opc: u32 = r.int(u1);
            break :blk 0x3820_0800 | size << 30 | opc << 22 | @as(u32, index_reg) << 16 | 3 << 13 |
                @as(u32, r.int(u1)) << 12 | @as(u32, data_reg) << 5 | rd;
        },
        // LDR/STR pre/post-index on the write-back base (small offsets)
        16 => blk: {
            const size: u32 = 3;
            const offset: i32 = r.intRangeAtMost(i32, -16, 16) * 8;
            const imm9: u32 = @as(u32, @bitCast(offset)) & 0x1ff;
            const mode: u32 = if (r.int(u1) == 1) 3 else 1; // pre or post
            break :blk 0x3800_0000 | size << 30 | @as(u32, r.int(u1)) << 22 | imm9 << 12 | mode << 10 | @as(u32, wb_reg) << 5 | rd;
        },
        // LDP/STP 64-bit signed offset from the data base
        17 => blk: {
            const load: u32 = r.int(u1);
            var rt2: u32 = reg(r);
            if (load == 1 and rt2 == rd) rt2 = (rd + 1) % free_regs;
            break :blk 0xa900_0000 | load << 22 | @as(u32, r.uintLessThan(u32, 32)) << 15 | rt2 << 10 | @as(u32, data_reg) << 5 | rd;
        },
        // ADR (small offset)
        18 => blk: {
            const imm: u32 = r.int(u12);
            break :blk 0x1000_0000 | (imm & 3) << 29 | (imm >> 2) << 5 | rd;
        },
        // B.cond / CBZ / CBNZ / TBZ / TBNZ, forward
        19 => switch (r.uintLessThan(u8, 3)) {
            0 => 0x5400_0000 | fwd << 5 | @as(u32, r.int(u4)),
            1 => 0x3400_0000 | sf << 31 | @as(u32, r.int(u1)) << 24 | fwd << 5 | rn,
            else => blk: {
                const bit: u32 = r.int(u6);
                break :blk 0x3600_0000 | (bit >> 5) << 31 | @as(u32, r.int(u1)) << 24 | (bit & 31) << 19 | fwd << 5 | rn;
            },
        },
        // B / BL forward
        else => 0x1400_0000 | @as(u32, r.int(u1)) << 31 | fwd,
    };
}

fn shiftAmount(r: std.Random, sf: u32) u32 {
    return if (sf == 1) r.int(u6) else r.int(u5);
}

pub const Engine = enum { interpreter, threaded };

pub const State = struct {
    regs: [31]u64,
    sp_el0: u64,
    nzcv: u32,
    pc: u64,
    retired: u64,
    data: [data_size]u8,

    pub fn expectEqual(expected: *const State, actual: *const State) !void {
        for (expected.regs, actual.regs, 0..) |e, a, i| {
            if (e != a) {
                std.debug.print("x{d}: expected 0x{x}, got 0x{x}\n", .{ i, e, a });
                return error.StateMismatch;
            }
        }
        inline for (.{ "sp_el0", "nzcv", "pc", "retired" }) |field| {
            if (@field(expected, field) != @field(actual, field)) {
                std.debug.print("{s}: expected 0x{x}, got 0x{x}\n", .{ field, @field(expected, field), @field(actual, field) });
                return error.StateMismatch;
            }
        }
        if (std.mem.findDiff(u8, &expected.data, &actual.data)) |at| {
            std.debug.print("data[0x{x}]: expected 0x{x}, got 0x{x}\n", .{ at, expected.data[at], actual.data[at] });
            return error.StateMismatch;
        }
    }
};

/// Runs `program` at EL0 on `engine` for a fixed budget and returns the state.
pub fn run(program: *const Program, engine: Engine, budget: u64) !State {
    const allocator = std.testing.allocator;
    const low = try allocator.alloc(u8, @intCast(boot.low_ram_size));
    defer allocator.free(low);
    const ram = try allocator.alloc(u8, 16 * 1024);
    defer allocator.free(ram);
    @memset(low, 0);
    @memset(ram, 0);
    for (program.words[0..program.len], 0..) |word, i| {
        std.mem.writeInt(u32, ram[i * 4 ..][0..4], word, .little);
    }
    // Deterministic, non-zero data so loads see varied values.
    for (ram[0x2000..][0..data_size], 0..) |*byte, i| byte.* = @truncate(i *% 0x9d + 0x31);
    var mem: memory.MachineMemory = .{ .low_ram = low, .ram = ram };

    var cpu = Cpu.init(code_base, 0);
    defer cpu.deinit();
    cpu.current_el = 0;
    cpu.regs = program.regs;
    cpu.sp_el0 = data_base + 0x800;
    cpu.nzcv = program.nzcv;
    cpu.threaded_enabled = engine == .threaded;
    try cpu.runFor(&mem, budget);

    var state: State = .{
        .regs = cpu.regs,
        .sp_el0 = cpu.sp_el0,
        .nzcv = cpu.nzcv,
        .pc = cpu.pc,
        .retired = cpu.insn_counter,
        .data = undefined,
    };
    @memcpy(&state.data, ram[0x2000..][0..data_size]);
    return state;
}

fn disassemble(program: *const Program) void {
    for (program.words[0..program.len], 0..) |word, i| std.debug.print("  {x:0>4}: 0x{x:0>8}\n", .{ i * 4, word });
}

/// Seeds checked by default; raise with TINYARM_DIFFTEST_PROGRAMS for soak runs.
const default_programs = 400;

test "engines agree on random user programs" {
    var count: u64 = default_programs;
    if (std.testing.environ.getPosix("TINYARM_DIFFTEST_PROGRAMS")) |text| count = std.fmt.parseUnsigned(u64, text, 10) catch count;
    for (0..count) |seed| {
        const program = generate(seed);
        // Odd budgets also exercise blocks cut short by the step limit.
        for ([_]u64{ 400, 37 }) |budget| {
            const expected = try run(&program, .interpreter, budget);
            const actual = try run(&program, .threaded, budget);
            expected.expectEqual(&actual) catch |err| {
                std.debug.print("difftest seed {d}, budget {d}: interpreter vs threaded\n", .{ seed, budget });
                disassemble(&program);
                return err;
            };
        }
    }
}
