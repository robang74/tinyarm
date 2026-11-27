//! A64 encodings that are unallocated or UNDEFINED in ARMv8.0 but that
//! tinyarm's decoders would otherwise accept, because they match an
//! instruction's opcode bits loosely (a reserved field value, a later
//! feature's encoding inside an ARMv8.0 group).
//!
//! The CPU rejects these before decoding: the decoded-block classifier
//! leaves them generic and the generic path raises an Undefined Instruction
//! exception for them. The rules follow the A64 encoding index and the
//! decode pseudocode of Arm's machine-readable specification, restricted to
//! the groups where tinyarm needs them; tools/isa-diff checks the result
//! against hardware and the specification.
const std = @import("std");

inline fn bits(insn: u32, comptime hi: u5, comptime lo: u5) u32 {
    return (insn >> lo) & ((@as(u32, 1) << (hi - lo + 1)) - 1);
}

inline fn bit(insn: u32, comptime n: u5) u1 {
    return @intCast((insn >> n) & 1);
}

/// Whether ARMv8.0 has no instruction for `insn` (or its decode is
/// UNDEFINED), within the groups this checks.
pub fn isUnallocated(insn: u32) bool {
    return switch (bits(insn, 28, 25)) {
        0b1000, 0b1001 => dataProcessingImmediate(insn),
        0b1010, 0b1011 => branchSystem(insn),
        0b0100, 0b0110, 0b1100, 0b1110 => loadStore(insn),
        0b0101, 0b1101 => dataProcessingRegister(insn),
        0b0111, 0b1111 => simdFp(insn),
        else => false,
    };
}

fn dataProcessingImmediate(insn: u32) bool {
    const sf = bit(insn, 31);
    switch (bits(insn, 25, 23)) {
        // Add/subtract (immediate, with tags) and min/max (immediate).
        0b011 => return true,
        // Logical (immediate): N must be 0 for 32 bits.
        0b100 => return sf == 0 and bit(insn, 22) == 1,
        // Move wide: opc 01 is unallocated; 32-bit hw is 0 or 1.
        0b101 => return bits(insn, 30, 29) == 0b01 or (sf == 0 and bit(insn, 22) == 1),
        // Bitfield: opc 11 is unallocated, N == sf, 32-bit immr/imms < 32.
        0b110 => return bits(insn, 30, 29) == 0b11 or bit(insn, 22) != sf or
            (sf == 0 and (bit(insn, 21) == 1 or bit(insn, 15) == 1)),
        // Extract: op21 and o0 are 0, N == sf, 32-bit imms < 32.
        0b111 => return bits(insn, 30, 29) != 0 or bit(insn, 21) == 1 or bit(insn, 22) != sf or
            (sf == 0 and bit(insn, 15) == 1),
        else => return false,
    }
}

fn dataProcessingRegister(insn: u32) bool {
    const sf = bit(insn, 31);
    const s = bit(insn, 29);
    if (bit(insn, 28) == 0) {
        if (bit(insn, 24) == 0) {
            // Logical (shifted register): 32-bit shift amounts below 32.
            return sf == 0 and bit(insn, 15) == 1;
        }
        if (bit(insn, 21) == 0) {
            // Add/subtract (shifted register): no ROR, 32-bit amounts < 32.
            return bits(insn, 23, 22) == 0b11 or (sf == 0 and bit(insn, 15) == 1);
        }
        // Add/subtract (extended register): opt 00, shift 0-4.
        return bits(insn, 23, 22) != 0 or bits(insn, 12, 10) > 4;
    }
    const op2 = bits(insn, 24, 21);
    if (op2 & 0b1000 != 0) {
        // Data-processing (3 source): op54 00; the widening and high
        // multiplies are 64-bit only.
        if (bits(insn, 30, 29) != 0) return true;
        const op31 = bits(insn, 23, 21);
        const o0 = bit(insn, 15);
        return switch (op31) {
            0b000 => false,
            0b001, 0b101 => sf == 0,
            0b010, 0b110 => sf == 0 or o0 == 1,
            else => true,
        };
    }
    switch (op2) {
        // Add/subtract with carry, plus FEAT_FlagM (RMIF, SETF8, SETF16).
        0b0000 => return bits(insn, 15, 10) != 0 and
            (insn & 0xffe0_7c10) != 0xba00_0400 and
            (insn & 0xffff_bc1f) != 0x3a00_080d,
        // Conditional compare: S = 1, o2 = 0, o3 = 0.
        0b0010 => return s == 0 or bit(insn, 10) == 1 or bit(insn, 4) == 1,
        // Conditional select: S = 0, op2 < 2.
        0b0100 => return s == 1 or bit(insn, 11) == 1,
        0b0110 => {
            if (s == 1) return true;
            const opcode = bits(insn, 15, 10);
            if (bit(insn, 30) == 0) {
                // Data-processing (2 source): UDIV, SDIV, LSLV, LSRV,
                // ASRV, RORV, and CRC32/CRC32C (FEAT_CRC32, implemented and
                // advertised): the doubleword forms only with sf = 1.
                return switch (opcode) {
                    0b000010, 0b000011, 0b001000, 0b001001, 0b001010, 0b001011 => false,
                    0b010000, 0b010001, 0b010010, 0b010100, 0b010101, 0b010110 => sf == 1,
                    0b010011, 0b010111 => sf == 0,
                    else => true,
                };
            }
            // Data-processing (1 source): RBIT, REV16, REV32/REV, REV, CLZ,
            // CLS; REV (opcode 000011) is 64-bit only.
            if (bits(insn, 20, 16) != 0) return true;
            return switch (opcode) {
                0b000000, 0b000001, 0b000010, 0b000100, 0b000101 => false,
                0b000011 => sf == 0,
                else => true,
            };
        },
        else => return true,
    }
}

fn branchSystem(insn: u32) bool {
    const top = bits(insn, 31, 24);
    if (top == 0b1101_0101) {
        // System instructions: bits 23:22 are 00.
        if (bits(insn, 23, 22) != 0) return true;
        const l = bit(insn, 21);
        const op0 = bits(insn, 20, 19);
        if (l == 0 and op0 == 0) {
            const op1 = bits(insn, 18, 16);
            const crn = bits(insn, 15, 12);
            const crm = bits(insn, 11, 8);
            const op2 = bits(insn, 7, 5);
            const rt = bits(insn, 4, 0);
            return switch (crn) {
                // Hints: every encoding is allocated (unknown ones are NOPs).
                0b0010 => rt != 31 or op1 != 0b011,
                // Barriers: CLREX, DSB, DMB, ISB, SB (FEAT_SB, CRm = 0).
                0b0011 => rt != 31 or op1 != 0b011 or !(op2 == 0b010 or op2 == 0b100 or op2 == 0b101 or op2 == 0b110 or (op2 == 0b111 and crm == 0)),
                // MSR (immediate): SPSel, DAIFSet, DAIFClr, DIT (FEAT_DIT),
                // CFINV (FEAT_FlagM, CRm = 0), XAFLAG/AXFLAG (FEAT_FlagM2, CRm = 0).
                0b0100 => rt != 31 or !((op1 == 0b000 and ((crm == 0 and (op2 == 0b000 or op2 == 0b001 or op2 == 0b010)) or op2 == 0b101)) or
                    (op1 == 0b011 and (op2 == 0b010 or op2 == 0b110 or op2 == 0b111))),
                else => true,
            };
        }
        // SYSL with op0 0 is unallocated.
        return l == 1 and op0 == 0;
    }
    if (top == 0b1101_0100) {
        // Exception generation: SVC, HVC, SMC, BRK, HLT, DCPS1-3.
        if (bits(insn, 4, 2) != 0) return true;
        const ll = bits(insn, 1, 0);
        return switch (bits(insn, 23, 21)) {
            0b000 => ll == 0,
            0b001, 0b010 => ll != 0,
            0b101 => ll == 0,
            else => true,
        };
    }
    return false;
}

fn loadStore(insn: u32) bool {
    const op0 = bits(insn, 31, 28);
    const v = bit(insn, 26);
    const class = bits(insn, 29, 27);
    _ = op0;
    if (bits(insn, 29, 24) == 0b001000) {
        // CAS (o2 = o1 = 1) and CASP (o2 = 0, o1 = 1, size 0x): Rt2 is 11111.
        const casp = bit(insn, 23) == 0 and bits(insn, 31, 30) < 2;
        if (bit(insn, 21) == 1 and (bit(insn, 23) == 1 or casp)) return bits(insn, 14, 10) != 0b11111;
        return false;
    }
    if (class == 0b101) {
        // Load/store pair (all addressing forms): opc 11 is unallocated;
        // without V, opc 01 is only LDPSW (no STGP, no non-temporal LDPSW).
        const opc = bits(insn, 31, 30);
        if (opc == 0b11) return true;
        if (v == 0 and opc == 0b01) return bit(insn, 22) == 0 or bits(insn, 24, 23) == 0;
        return false;
    }
    if (class != 0b111) return false;
    // Load/store register: unscaled, post-index, unprivileged, pre-index
    // (bit 24 = 0, bit 21 = 0), register offset (bit 21 = 1, bits 11:10 =
    // 10) and unsigned offset (bit 24 = 1).
    const size = bits(insn, 31, 30);
    const opc = bits(insn, 23, 22);
    const unsigned_offset = bit(insn, 24) == 1;
    if (!unsigned_offset and bit(insn, 21) == 1) {
        if (bits(insn, 11, 10) != 0b10) return false; // atomics and others, decoded elsewhere
        // Register offset: option is UXTW, LSL (UXTX), SXTW or SXTX.
        if (bit(insn, 14) == 0) return true;
    }
    const mode = bits(insn, 11, 10);
    const prefetch_ok = unsigned_offset or bit(insn, 21) == 1 or mode == 0b00;
    if (v == 0) {
        if (size == 0b11) return opc == 0b11 or (opc == 0b10 and !prefetch_ok);
        if (size == 0b10) return opc == 0b11;
        return false;
    }
    // SIMD&FP: 128-bit only with size 00.
    return opc & 0b10 != 0 and size != 0;
}

fn simdFp(insn: u32) bool {
    // Cryptographic three-register SHA: size (bits 23:22) is 00, opcode 111
    // is unallocated. Other sizes are not SHA instructions at all.
    if ((insn & 0xff20_8c00) == 0x5e00_0000) return bits(insn, 23, 22) != 0 or bits(insn, 14, 12) == 0b111;
    // Scalar floating point (bit 30 clear, bits 28:24 = 11110, bit 21 set).
    if ((insn & 0x5f20_0000) == 0x1e20_0000) return scalarFloat(insn);
    if ((insn & 0x5f20_0000) == 0x1e00_0000) return fixedConversion(insn);
    // Advanced SIMD three same: 1D arrangements (size:Q = 110) are reserved
    // for the integer forms, and the pairwise min/max have no 64-bit lanes.
    if ((insn & 0x9f20_0400) == 0x0e20_0400) {
        const size = bits(insn, 23, 22);
        const q = bit(insn, 30);
        const u = bit(insn, 29);
        const opcode = bits(insn, 15, 11);
        switch (opcode) {
            // CMGT/CMHI, CMGE/CMHS, SSHL/USHL, ADD/SUB, CMTST/CMEQ, ADDP.
            0b00110, 0b00111, 0b01000, 0b10000, 0b10001, 0b10111 => return size == 0b11 and q == 0,
            // SMAXP/UMAXP, SMINP/UMINP.
            0b10100, 0b10101 => return size == 0b11,
            else => {
                _ = u;
                return false;
            },
        }
    }
    // Advanced SIMD two-register miscellaneous, compares against zero.
    if ((insn & 0x9f3e_0c00) == 0x0e20_0800) {
        const opcode = bits(insn, 16, 12);
        if (opcode == 0b01000 or opcode == 0b01001 or opcode == 0b01010) return bits(insn, 23, 22) == 0b11 and bit(insn, 30) == 0;
    }
    // Advanced SIMD scalar shift by immediate: SSHR/USHR, SSRA/USRA,
    // SRSHR/URSHR, SRSRA/URSRA, SRI, SHL, SLI need 64-bit lanes.
    if ((insn & 0xdf80_0400) == 0x5f00_0400 and bits(insn, 22, 19) != 0) {
        const opcode = bits(insn, 15, 11);
        return switch (opcode) {
            0b00000, 0b00010, 0b00100, 0b00110, 0b01000, 0b01010 => bit(insn, 22) == 0,
            else => false,
        };
    }
    return false;
}

fn scalarFloat(insn: u32) bool {
    const ptype = bits(insn, 23, 22);
    // M and S are 0; ptype 10 is unallocated.
    if (bit(insn, 31) == 1 or bit(insn, 29) == 1) return conversionGeneral(insn);
    if (ptype == 0b10) return true;
    const op3 = bits(insn, 15, 10);
    if (op3 == 0) return conversionGeneral(insn);
    if (op3 & 0b11 != 0) {
        // Conditional compare (01), data-processing 2 source (10),
        // conditional select (11): no half precision in ARMv8.0.
        if (ptype == 0b11) return true;
        if (op3 & 0b11 == 0b10) return bits(insn, 15, 12) > 0b1000;
        return false;
    }
    if (op3 & 0b111 == 0b100) {
        // Immediate: imm5 is 0.
        return ptype == 0b11 or bits(insn, 9, 5) != 0;
    }
    if (op3 & 0b1111 == 0b1000) {
        // Compare: op 00, opcode2 low bits 000.
        return ptype == 0b11 or bits(insn, 15, 14) != 0 or bits(insn, 2, 0) != 0;
    }
    if (op3 & 0b11111 == 0b10000) {
        // Data-processing (1 source): FMOV, FABS, FNEG, FSQRT, FCVT,
        // FRINT{N,P,M,Z,A,X,I}, FRINT{32,64}{Z,X} (FEAT_FRINTTS);
        // half precision only as an FCVT source.
        const opcode = bits(insn, 20, 15);
        if (opcode >= 0b000100 and opcode <= 0b000111) {
            const opc = opcode & 0b11;
            return opc == 0b10 or opc == ptype;
        }
        if (ptype == 0b11) return true;
        return switch (opcode) {
            0b000000, 0b000001, 0b000010, 0b000011 => false,
            0b001000, 0b001001, 0b001010, 0b001011, 0b001100, 0b001110, 0b001111 => false,
            0b010000, 0b010001, 0b010010, 0b010011 => false,
            else => true,
        };
    }
    return true;
}

/// Conversion between floating point and general registers (op3 = 0).
fn conversionGeneral(insn: u32) bool {
    if (bits(insn, 15, 10) != 0 or bit(insn, 29) == 1) return true;
    const sf = bit(insn, 31);
    const ptype = bits(insn, 23, 22);
    const rmode = bits(insn, 20, 19);
    const opcode = bits(insn, 18, 16);
    if (ptype == 0b11) return true;
    if (sf == 0 and ptype == 0b01 and rmode == 0b11 and opcode == 0b110) return false; // FJCVTZS (FEAT_JSCVT)
    if (opcode < 0b100 or opcode == 0b100 or opcode == 0b101) {
        if (ptype == 0b10) return true;
        if (opcode == 0b010 or opcode == 0b011) return rmode != 0; // SCVTF/UCVTF
        if (opcode == 0b100 or opcode == 0b101) return rmode != 0; // FCVTAS/FCVTAU
        return false; // FCVT{N,P,M,Z}{S,U}
    }
    // FMOV: same size, or the top half of a vector (ptype 10, rmode 01).
    if (ptype == 0b10) return !(sf == 1 and rmode == 0b01);
    if (rmode != 0) return true;
    return (sf == 1) != (ptype == 0b01);
}

/// Conversion between floating point and fixed point (bit 21 = 0).
fn fixedConversion(insn: u32) bool {
    if (bit(insn, 29) == 1) return true;
    const sf = bit(insn, 31);
    const ptype = bits(insn, 23, 22);
    const rmode = bits(insn, 20, 19);
    const opcode = bits(insn, 18, 16);
    if (ptype >= 0b10) return true;
    if (sf == 0 and bit(insn, 15) == 0) return true; // 32-bit scale >= 32
    return switch (opcode) {
        0b010, 0b011 => rmode != 0, // SCVTF/UCVTF
        0b000, 0b001 => rmode != 0b11, // FCVTZS/FCVTZU
        else => true,
    };
}

test "unallocated encodings found by isa-diff" {
    const unallocated = [_]u32{
        0x91822185, 0xd19e5bdf, 0x91c18806, 0x11c203e0, // ADDG, SUBG, SMAX/SMIN immediate
        0x93e5d3d2, 0x338b229c, // EXTR with N != sf, o0
        0xf3c9ac79, 0x73aa65ad, 0x53a27e32, // MOVK/MOVZ opc 01, 32-bit hw >= 2
        0xd3f53aa9, 0xb3fc07d8, 0x33a5549d, // bitfield N != sf
        0x8ba8880f, 0x0ba2822a, // add/sub extended: opt, imm3 > 4
        0x0be2a2f6, 0xcbeb4e89, 0x4bee4be8, // shifted: ROR, 32-bit amount >= 32
        0x3a92f7d5, 0xba815797, // conditional select S, op2
        0x5a423bc9, 0x1a414a6c, // conditional compare S, o2/o3
        0x3acd2742, 0x9ac44020, 0xdac0203e, 0x5ac023c2, // 2-source S, 64-bit CRC32B, ABS
        0xdac123e0, // PACIZA
        0x687ebeb9, 0xf9f9f34d, 0xf8cf3a18, 0xf89a17bd, 0xf88aeb71, // loads/stores
        0x7f3807c9, 0x5f09045e, // scalar USHR/SSHR on 32-bit lanes
        0x2eedaff6, 0x0ee08442, 0x2ee03f20, // UMINP .2d, ADD .1d, CMHS .1d
        0x0ee0985e, // CMEQ #0 .1d
        0xd503be2a, 0xd5c0cc0f, 0xd50244ff, 0xd503307f, 0xd503363f, 0xd5062f7f, // system space
        0x08a1a1c3, 0x88e7a59e, 0x48207820, // CAS/CASAL/CASP with Rt2 != 11111
        0x5e8663c2, 0x5eca0101, 0x5e4c20de, // SHA three-register with size != 00
        0x1e6a4127, 0x1e36c377, 0x1e7e414c, // unallocated FP dp1 opcodes, FJCVTZS with bits 15:10 set
    };
    for (unallocated) |insn| {
        if (!isUnallocated(insn)) {
            std.debug.print("0x{x:0>8} accepted\n", .{insn});
            return error.TestUnexpectedResult;
        }
    }
    const allocated = [_]u32{
        0x91000420, 0xb1000420, 0x92400c20, 0xf2800020, 0x72a00020, 0xd2e00020, // add, adds, and, movk, movk lsl 16, movz lsl 48
        0x93407c20, 0xd3400c20, 0x13017c20, 0x93c10c20, // sxtw, ubfx, asr w, extr x
        0x8b210c20, 0x8b201020, 0x0b010420, 0xca010820, // add ext, add uxtx #4, add shifted, eor shifted
        0x9a811020, 0x1a811020, 0xfa410820, 0x7a410820, // csel x/w, ccmp x imm, ccmp w imm
        0x1ac14020, 0x9ac14c20, 0x9ac10820, 0x9ac12020, 0xdac00020, 0xdac00c20, 0x5ac00820, 0x5ac01020, // crc32b, crc32x, udiv, lsl, rbit, rev, rev w, clz w
        0x9b010c20, 0x9b210c20, 0x9b417c20, 0x9bc17c20, 0x1b010c20, // madd, smaddl, smulh, umulh, madd w
        0xa9400420, 0x29400420, 0x69400420, 0x2c400420, 0xac400420, 0x28400420, // ldp, ldp w, ldpsw, ldp s, ldp q, ldnp w
        0xf9400020, 0xf9800020, 0xf8408420, 0xf8400c20, 0xf8616820, 0xf8a16820, 0xf8800020, // ldr, prfm, post/pre, regoff, prfm regoff, prfum
        0xb9800020, 0x3dc00020, 0xfc400420, 0x3cc00420, // ldrsw, ldr q, ldr d post, ldr q post
        0x7f400420, 0x5f400420, 0x4ee08420, 0x0ea08420, 0x6ee03420, // ushr d, sshr d, add .2d, add .2s, cmhi .2d
        0x0d404020, 0x4d405820, 0x0d408020, 0x0d408420, // ld1 .h lanes, ld1 .s, ld1 .d
        0x08a07c20, 0xc8e0fc20, 0x48207c20, // casb, casal, casp
        0x5e020020, 0x5e026020, 0x5e280820, // sha1c, sha256su1, sha1h
        0xd503201f, 0xd503233f, 0xd5033fdf, 0xd5033bbf, 0xd503305f, 0xd50040bf, 0xd50343df, // hints, isb, dmb, clrex, msr spsel/daifclr
        0xd4000001, 0xd4200000, 0xd4400000, 0xd4a00001, // svc, brk, hlt, dcps1
        0x1e202820, 0x1e602820, 0x1e214020, 0x1ee24020, 0x1e624020, 0x1e204020, 0x1e27c020, // fadd s/d, fneg, fcvt s<-h, fcvt s<-d, fmov, frinti
        0x1e220020, 0x9e660020, 0x9eaf0020, 0x9e380020, 0x1e02fc20, 0x9e590020, // scvtf, fmov x<-d, fmov d[1], fcvtzs, scvtf fixed, fcvtzu fixed
        0x1e202008, 0x1e201000, 0x1e600c20, 0x1e604c20, 0x1e224c20, // fcmp #0, fmov #2.0, fcsel
        0xd500401f, 0xd500403f, 0xd500405f, 0xba01840f, 0x3a00080d, 0x3a00480d, // cfinv, xaflag, axflag, rmif, setf8, setf16
        0xd50330ff, 0xd503415f, 0x1e284020, 0x1e68c020, 0x1e294020, 0x1e69c020, // sb, msr dit #1, frint32/64 scalar
    };
    for (allocated) |insn| {
        if (isUnallocated(insn)) {
            std.debug.print("0x{x:0>8} rejected\n", .{insn});
            return error.TestUnexpectedResult;
        }
    }
}
