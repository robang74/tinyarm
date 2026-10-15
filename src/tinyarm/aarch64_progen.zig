//! Random AArch64 user-mode program generator for differential testing.
//!
//! Programs come from ~27 instruction templates (ALU, bitfield, conditional
//! select, multiply/divide, loads/stores of every addressing form, ADR,
//! FP/SIMD arithmetic and moves, forward branches, BL) with random registers
//! and immediates. Loads and
//! stores use reserved base registers pointing into a data buffer, and
//! branches only go forward, so every program is valid and terminates on its
//! final `b .`. Deterministic per seed, and usable at compile time (the test
//! build compiles some programs as AOT blocks).
const std = @import("std");

pub const data_size = 0x1000;
/// Registers the generator writes freely; x20-x22 are reserved bases.
pub const free_regs = 16;
pub const data_reg: u5 = 20; // fixed base for unsigned/register-offset accesses
pub const index_reg: u5 = 21; // small fixed index (0..7) for register offsets
pub const wb_reg: u5 = 22; // base for pre/post-index accesses (written back)

pub const Program = struct {
    words: [max_len]u32 = undefined,
    len: usize = 0,
    regs: [31]u64 = undefined,
    nzcv: u32 = 0,

    pub const max_len = 48;
};

/// Builds a random program; deterministic for a given seed.
pub fn generate(seed: u64, data_base: u64) Program {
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
    // Templates 19 and 20 branch; 21.. are FP/SIMD (run by the full decoder
    // in the middle of blocks).
    const simd_templates = 13;
    const pick = r.uintLessThan(u8, if (allow_branches) 21 + simd_templates else 19 + simd_templates);
    const template = if (!allow_branches and pick >= 19) pick + 2 else pick;
    const vd: u32 = r.uintLessThan(u8, 8);
    const vn: u32 = r.uintLessThan(u8, 8);
    const vm: u32 = r.uintLessThan(u8, 8);
    return switch (template) {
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
        20 => 0x1400_0000 | @as(u32, r.int(u1)) << 31 | fwd,
        // DUP Vd.2D, Xn / UMOV Xd, Vn.D[i]: values in and out of the vector file
        21 => 0x4e08_0c00 | rn << 5 | vd,
        22 => 0x4e00_3c00 | (@as(u32, r.int(u1)) << 4 | 0b01000) << 16 | vn << 5 | rd,
        // ADD / USHL / CMHI Vd.2D (vector ALU with no dedicated fast form)
        23 => (([_]u32{ 0x4ee0_8400, 0x6ee0_4400, 0x6ee0_3400 })[r.uintLessThan(u8, 3)]) | vm << 16 | vn << 5 | vd,
        // FMOV Dd, Xn / SCVTF Dd, Xn
        24 => (if (r.int(u1) == 0) @as(u32, 0x9e67_0000) else 0x9e62_0000) | rn << 5 | vd,
        // FADD / FMUL Dd, Dn, Dm
        25 => (if (r.int(u1) == 0) @as(u32, 0x1e60_2800) else 0x1e60_0800) | vm << 16 | vn << 5 | vd,
        // FCVTZS Xd, Dn / FMOV Xd, Dn / FJCVTZS Wd, Dn
        26 => (([_]u32{ 0x9e78_0000, 0x9e66_0000, 0x1e7e_0000 })[r.uintLessThan(u8, 3)]) | vn << 5 | rd,
        // CRC32{B,H,W,X} / CRC32C{B,H,W,X} (X only with 64-bit registers)
        27 => blk: {
            const size: u32 = r.uintLessThan(u8, 4);
            const wide: u32 = @intFromBool(size == 3);
            break :blk 0x1ac0_4000 | wide << 31 | rm << 16 | @as(u32, r.int(u1)) << 12 | size << 10 | rn << 5 | rd;
        },
        // LSE atomics on the data base: LD<op>/SWP of any size, then CAS
        28 => blk: {
            const swp = r.uintLessThan(u8, 9) == 8;
            const opc: u32 = if (swp) 0 else r.int(u3);
            break :blk 0x3820_0000 | @as(u32, r.int(u2)) << 30 | @as(u32, r.int(u2)) << 22 | rm << 16 |
                @as(u32, @intFromBool(swp)) << 15 | opc << 12 | @as(u32, data_reg) << 5 | rd;
        },
        // CAS (any size) or CASP (even register pairs)
        29 => if (r.int(u1) == 0)
            0x08a0_7c00 | @as(u32, r.int(u2)) << 30 | @as(u32, r.int(u1)) << 22 | rm << 16 | @as(u32, r.int(u1)) << 15 | @as(u32, data_reg) << 5 | rd
        else
            0x0820_7c00 | @as(u32, r.int(u1)) << 30 | @as(u32, r.int(u1)) << 22 | (rn & ~@as(u32, 1)) << 16 | @as(u32, r.int(u1)) << 15 | @as(u32, data_reg) << 5 | (rd & ~@as(u32, 1)),
        // Crypto: AESE/AESD/AESMC/AESIMC, SHA1/SHA256 three- and
        // two-register forms, SHA512/SHA3, PMULL{2} 1Q
        30 => switch (r.uintLessThan(u8, 8)) {
            0 => 0x4e28_4800 | @as(u32, r.int(u2)) << 12 | vn << 5 | vd,
            1 => 0x5e00_0000 | @as(u32, r.uintLessThan(u8, 7)) << 12 | vm << 16 | vn << 5 | vd,
            2 => 0x5e28_0800 | @as(u32, r.uintLessThan(u8, 3)) << 12 | vn << 5 | vd,
            // SHA512H/H2/SU1, RAX1; SHA512SU0; EOR3/BCAX (Va = vm); XAR
            3 => 0xce60_8000 | @as(u32, r.int(u2)) << 10 | vm << 16 | vn << 5 | vd,
            4 => 0xcec0_8000 | vn << 5 | vd,
            5 => 0xce00_0000 | @as(u32, r.int(u1)) << 21 | vm << 16 | vn << 10 | vn << 5 | vd,
            6 => 0xce80_0000 | vm << 16 | @as(u32, r.int(u6)) << 10 | vn << 5 | vd,
            else => 0x0ee0_e000 | @as(u32, r.int(u1)) << 30 | vm << 16 | vn << 5 | vd,
        },
        // FP/SIMD loads and stores on the data base (D and Q, scaled,
        // unscaled and pair), FP/SIMD data processing without a kind of its
        // own (FNEG, FCVT, FCMP, MOVI, ADDP, UMAXP, ADDV), and EL0 MRS
        // (TPIDR_EL0, NZCV, FPCR)
        31 => switch (r.uintLessThan(u8, 14)) {
            0 => 0xfd40_0000 | r.uintLessThan(u32, data_size / 2 / 8) << 10 | @as(u32, data_reg) << 5 | vd,
            1 => 0xfd00_0000 | r.uintLessThan(u32, data_size / 2 / 8) << 10 | @as(u32, data_reg) << 5 | vd,
            2 => 0x3dc0_0000 | r.uintLessThan(u32, data_size / 2 / 16) << 10 | @as(u32, data_reg) << 5 | vd,
            3 => 0x3d80_0000 | r.uintLessThan(u32, data_size / 2 / 16) << 10 | @as(u32, data_reg) << 5 | vd,
            4 => (if (r.int(u1) == 0) @as(u32, 0xfc40_0000) else 0xfc00_0000) | r.uintLessThan(u32, 200) << 12 | @as(u32, data_reg) << 5 | vd,
            5 => blk: {
                const load: u32 = r.int(u1);
                var vt2: u32 = r.uintLessThan(u8, 8);
                if (load == 1 and vt2 == vd) vt2 = (vd + 1) % 8;
                break :blk 0x6d00_0000 | load << 22 | r.uintLessThan(u32, 32) << 15 | vt2 << 10 | @as(u32, data_reg) << 5 | vd;
            },
            6 => 0x1e61_4000 | vn << 5 | vd,
            7 => 0x1e22_c000 | vn << 5 | vd,
            8 => 0x1e60_2000 | vm << 16 | vn << 5,
            9 => 0x6f00_e400 | vd,
            10 => (([_]u32{ 0x4e20_bc00, 0x6e20_a400 })[r.uintLessThan(u8, 2)]) | vm << 16 | vn << 5 | vd,
            11 => 0x0e31_b800 | vn << 5 | vd,
            else => (([_]u32{ 0xd53b_d040, 0xd53b_4200, 0xd53b_4400 })[r.uintLessThan(u8, 3)]) | rd,
        },
        // ADD/SUB(S) extended register (64-bit, any extend, LSL 0-4; Rn may
        // be SP), register-offset loads/stores with UXTW/SXTW/SXTX, and
        // LDP/STP pre/post-index on the write-back base
        32 => switch (r.uintLessThan(u8, 3)) {
            0 => 0x8b20_0000 | @as(u32, r.int(u1)) << 30 | @as(u32, r.int(u1)) << 29 | rm << 16 |
                @as(u32, r.int(u3)) << 13 | @as(u32, r.uintLessThan(u8, 5)) << 10 |
                (if (r.uintLessThan(u8, 4) == 0) @as(u32, 31) else rn) << 5 | rd,
            1 => blk: {
                const size: u32 = r.int(u2);
                const option: u32 = ([_]u32{ 2, 6, 7 })[r.uintLessThan(u8, 3)];
                break :blk 0x3820_0800 | size << 30 | @as(u32, r.int(u1)) << 22 | @as(u32, index_reg) << 16 |
                    option << 13 | @as(u32, r.int(u1)) << 12 | @as(u32, data_reg) << 5 | rd;
            },
            else => blk: {
                const load: u32 = r.int(u1);
                var rt2: u32 = reg(r);
                if (load == 1 and rt2 == rd) rt2 = (rd + 1) % free_regs;
                const offset: i32 = r.intRangeAtMost(i32, -4, 4);
                const imm7: u32 = @as(u32, @bitCast(offset)) & 0x7f;
                const mode: u32 = if (r.int(u1) == 1) 3 else 1; // pre or post
                break :blk 0xa880_0000 | (mode >> 1) << 24 | load << 22 | imm7 << 15 | rt2 << 10 | @as(u32, wb_reg) << 5 | rd;
            },
        },
        // CLZ / RBIT / REV (scalar data processing, 1 source)
        // (REV is opc 10 for 32-bit, 11 for 64-bit registers.)
        else => (([_]u32{ 0x5ac0_1000, 0x5ac0_0000, 0x5ac0_0800 | sf << 10 })[r.uintLessThan(u8, 3)]) | sf << 31 | rn << 5 | rd,
    };
}

fn shiftAmount(r: std.Random, sf: u32) u32 {
    return if (sf == 1) r.int(u6) else r.int(u5);
}
