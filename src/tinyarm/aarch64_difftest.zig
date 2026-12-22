//! Differential fuzz test for the AArch64 execution engines.
//!
//! Runs random EL0 programs (aarch64_progen) on every engine configuration
//! and requires the complete final state to match: general registers, SP,
//! flags, pc, retired instruction count and data memory.
//!
//! The reference is the single-step interpreter, which executes raw
//! instruction words without the decoder's pre-decoded fast forms. Every
//! engine (decoded-block interpreter loop, threaded code, AOT blocks) must
//! match it before a change lands; it is the regression gate for engine work.
const std = @import("std");
const boot = @import("boot.zig");
const memory = @import("memory.zig");
const aarch64 = @import("aarch64_cpu.zig");
const fast_engine = @import("aarch64_fast.zig");
const arm64_jit = @import("arm64_jit/runtime.zig");
const x86_jit = @import("x86_jit/runtime.zig");
const progen = @import("aarch64_progen");
const aot_blocks = @import("aot_blocks");
const Cpu = aarch64.Cpu;
const Program = progen.Program;

const code_base = boot.ram_base_addr;
const data_base = boot.ram_base_addr + 0x2000;
const data_size = progen.data_size;

pub const Engine = enum { reference, interpreter, threaded, aot, fast_arm64, jit_arm64, jit_x86 };

pub const State = struct {
    regs: [31]u64,
    sp_el0: u64,
    sp: u64,
    nzcv: u32,
    vregs: [32]u128,
    fpsr: u64,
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
        for (expected.vregs, actual.vregs, 0..) |e, a, i| {
            if (e != a) {
                std.debug.print("v{d}: expected 0x{x}, got 0x{x}\n", .{ i, e, a });
                return error.StateMismatch;
            }
        }
        inline for (.{ "sp_el0", "sp", "nzcv", "fpsr", "pc", "retired" }) |field| {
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

/// Runs `program` at exception level `el` on `engine` for a fixed budget and
/// returns the state. At EL0 blocks are user-scalar; at EL1 they are general.
pub fn run(program: *const Program, engine: Engine, budget: u64, el: u2) !State {
    const allocator = std.testing.allocator;
    const low = try allocator.alignedAlloc(u8, .@"16", @intCast(boot.low_ram_size));
    defer allocator.free(low);
    const ram = try allocator.alignedAlloc(u8, .@"16", 16 * 1024);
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
    cpu.current_el = el;
    cpu.regs = program.regs;
    cpu.sp_el0 = data_base + 0x800;
    cpu.sp = data_base + 0x900;
    cpu.nzcv = program.nzcv;
    cpu.cpacr_el1 = 3 << 20; // FP/SIMD enabled at EL0 and EL1
    cpu.threaded_enabled = engine != .interpreter;
    cpu.aot_enabled = engine == .aot;
    cpu.fast_enabled = engine == .fast_arm64;
    cpu.jit_enabled = engine == .jit_arm64 or engine == .jit_x86;
    if (comptime arm64_jit.enabled) {
        if (engine == .jit_arm64) {
            const aj = try arm64_jit.Arm64Jit.create(std.heap.page_allocator);
            aj.hot_threshold = 1;
            cpu.arm64_jit = aj;
        }
    }
    if (comptime x86_jit.enabled) {
        if (engine == .jit_x86) {
            const xj = try x86_jit.X86Jit.create(std.heap.page_allocator);
            xj.hot_threshold = 1;
            cpu.x86_jit = xj;
        }
    }
    if (engine == .reference) {
        for (0..budget) |_| try cpu.step(&mem);
    } else {
        try cpu.runFor(&mem, budget);
    }
    if (engine == .aot and cpu.aot_blocks_installed == 0) return error.AotNotUsed;
    if (comptime arm64_jit.enabled) {
        if (engine == .jit_arm64 and budget > 128) {
            if (cpu.arm64_jit.?.stats.jit_insns == 0) return error.JitNotUsed;
        }
    }
    if (comptime x86_jit.enabled) {
        if (engine == .jit_x86 and budget > 128 and cpu.x86_jit.?.isAvailable()) {
            if (cpu.x86_jit.?.stats.jit_insns == 0) return error.JitNotUsed;
        }
    }

    var state: State = .{
        .regs = cpu.regs,
        .sp_el0 = cpu.sp_el0,
        .sp = cpu.sp,
        .nzcv = cpu.nzcv,
        .vregs = cpu.vregs,
        .fpsr = cpu.fpsr,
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
        const program = progen.generate(seed, data_base);
        // Odd budgets also exercise blocks cut short by the step limit.
        for ([_]u64{ 400, 37 }) |budget| for ([_]u2{ 0, 1 }) |el| {
            const expected = run(&program, .reference, budget, el) catch |err| {
                std.debug.print("difftest seed {d}, budget {d}, EL{d}: reference failed with {t}\n", .{ seed, budget, el, err });
                disassemble(&program);
                return err;
            };
            // The test build compiles the first programs as AOT blocks.
            const aot_count: u64 = if (el == 0) aot_blocks.program_count else aot_blocks.el1_program_count;
            var engines_buf: [6]Engine = undefined;
            var n_eng: usize = 0;
            engines_buf[n_eng] = .interpreter;
            n_eng += 1;
            engines_buf[n_eng] = .threaded;
            n_eng += 1;
            if (seed < aot_count) {
                engines_buf[n_eng] = .aot;
                n_eng += 1;
            }
            if (fast_engine.enabled) {
                engines_buf[n_eng] = .fast_arm64;
                n_eng += 1;
            }
            if (arm64_jit.enabled) {
                engines_buf[n_eng] = .jit_arm64;
                n_eng += 1;
            }
            if (x86_jit.enabled) {
                engines_buf[n_eng] = .jit_x86;
                n_eng += 1;
            }
            const engines = engines_buf[0..n_eng];
            for (engines) |engine| {
                const actual = run(&program, engine, budget, el) catch |err| {
                    std.debug.print("difftest seed {d}, budget {d}, EL{d}: {t} failed with {t}\n", .{ seed, budget, el, engine, err });
                    disassemble(&program);
                    return err;
                };
                expected.expectEqual(&actual) catch |err| {
                    std.debug.print("difftest seed {d}, budget {d}, EL{d}: reference vs {t}\n", .{ seed, budget, el, engine });
                    disassemble(&program);
                    return err;
                };
            }
        };
    }
}
