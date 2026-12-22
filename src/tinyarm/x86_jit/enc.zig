//! Native x86-64 + AVX/AVX2/FMA/BMI/AES-NI machine code encoder & executable
//! code buffer for TinyARM's AArch64-on-x86_64 JIT (`X86Jit`).
const std = @import("std");
const builtin = @import("builtin");

pub const Reg = struct {
    pub const rax: u4 = 0;
    pub const rcx: u4 = 1;
    pub const rdx: u4 = 2;
    pub const rbx: u4 = 3;
    pub const rsp: u4 = 4;
    pub const rbp: u4 = 5;
    pub const rsi: u4 = 6;
    pub const rdi: u4 = 7;
    pub const r8: u4 = 8;
    pub const r9: u4 = 9;
    pub const r10: u4 = 10;
    pub const r11: u4 = 11;
    pub const r12: u4 = 12;
    pub const r13: u4 = 13;
    pub const r14: u4 = 14;
    pub const r15: u4 = 15;
};

/// x86 condition codes (`0..15`) for `Jcc`, `CMOVcc`, and `SETcc`.
pub const Cond = struct {
    pub const o: u4 = 0x0; // OF == 1
    pub const no: u4 = 0x1; // OF == 0
    pub const b: u4 = 0x2; // CF == 1 (JB / JC / JNAE)
    pub const ae: u4 = 0x3; // CF == 0 (JAE / JNC / JNB)
    pub const e: u4 = 0x4; // ZF == 1 (JE / JZ)
    pub const ne: u4 = 0x5; // ZF == 0 (JNE / JNZ)
    pub const be: u4 = 0x6; // CF == 1 or ZF == 1 (JBE / JNA)
    pub const a: u4 = 0x7; // CF == 0 and ZF == 0 (JA / JNBE)
    pub const s: u4 = 0x8; // SF == 1
    pub const ns: u4 = 0x9; // SF == 0
    pub const p: u4 = 0xa; // PF == 1 (JP / JPE - unordered after UCOMISS/SD!)
    pub const np: u4 = 0xb; // PF == 0 (JNP / JPO)
    pub const l: u4 = 0xc; // SF != OF
    pub const ge: u4 = 0xd; // SF == OF
    pub const le: u4 = 0xe; // ZF == 1 or SF != OF
    pub const g: u4 = 0xf; // ZF == 0 and SF == OF
};

pub const CpuCaps = packed struct(u16) {
    ssse3: bool = false,
    sse4_1: bool = false,
    sse4_2: bool = false,
    popcnt: bool = false,
    movbe: bool = false,
    aes: bool = false,
    pclmul: bool = false,
    avx: bool = false,
    avx2: bool = false,
    fma: bool = false,
    bmi1: bool = false,
    bmi2: bool = false,
    lzcnt: bool = false,
    sha: bool = false,
    _pad: u2 = 0,
};

pub fn detectHostCaps() CpuCaps {
    if (comptime builtin.target.cpu.arch != .x86_64) return .{};
    var caps: CpuCaps = .{};
    const l0 = cpuid(0, 0);
    const max_basic = l0.eax;
    if (max_basic >= 1) {
        const l1 = cpuid(1, 0);
        caps.pclmul = ((l1.ecx >> 1) & 1) != 0;
        caps.ssse3 = ((l1.ecx >> 9) & 1) != 0;
        caps.sse4_1 = ((l1.ecx >> 19) & 1) != 0;
        caps.sse4_2 = ((l1.ecx >> 20) & 1) != 0;
        caps.movbe = ((l1.ecx >> 22) & 1) != 0;
        caps.popcnt = ((l1.ecx >> 23) & 1) != 0;
        caps.aes = ((l1.ecx >> 25) & 1) != 0;
        const osxsave = ((l1.ecx >> 27) & 1) != 0;
        const avx_bit = ((l1.ecx >> 28) & 1) != 0;
        if (osxsave and avx_bit) {
            const xcr0 = xgetbv(0);
            if ((xcr0 & 0x6) == 0x6) {
                caps.avx = true;
                caps.fma = ((l1.ecx >> 12) & 1) != 0;
            }
        }
    }
    if (max_basic >= 7) {
        const l7 = cpuid(7, 0);
        caps.bmi1 = ((l7.ebx >> 3) & 1) != 0;
        caps.bmi2 = ((l7.ebx >> 8) & 1) != 0;
        caps.sha = ((l7.ebx >> 29) & 1) != 0;
        if (caps.avx) {
            caps.avx2 = ((l7.ebx >> 5) & 1) != 0;
        }
    }
    const ext0 = cpuid(0x8000_0000, 0);
    if (ext0.eax >= 0x8000_0001) {
        const ext1 = cpuid(0x8000_0001, 0);
        caps.lzcnt = ((ext1.ecx >> 5) & 1) != 0;
    }
    return caps;
}

const CpuidRes = struct { eax: u32, ebx: u32, ecx: u32, edx: u32 };

fn cpuid(leaf: u32, subleaf: u32) CpuidRes {
    if (comptime builtin.target.cpu.arch != .x86_64) return .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
          [sub] "{ecx}" (subleaf),
    );
    return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
}

fn xgetbv(idx: u32) u64 {
    if (comptime builtin.target.cpu.arch != .x86_64) return 0;
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("xgetbv"
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [ecx] "{ecx}" (idx),
    );
    return (@as(u64, edx) << 32) | eax;
}

pub const darwin_map_jit: u32 = 0x0800;

pub const CodeRegion = struct {
    ptr: [*]align(std.heap.page_size_min) u8,
    len: usize,

    pub fn alloc(size_bytes: usize) !CodeRegion {
        const aligned_len = std.mem.alignForward(usize, size_bytes, 4096);
        const prot_rwx: std.posix.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };
        if (comptime builtin.target.os.tag.isDarwin()) {
            var f: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
            if (@hasField(std.posix.MAP, "JIT")) f.JIT = true;
            const raw_flags: u32 = @as(u32, @bitCast(f)) | darwin_map_jit;
            const mapped = std.c.mmap(null, aligned_len, prot_rwx, @bitCast(raw_flags), -1, 0);
            if (mapped == std.c.MAP_FAILED) return error.JitMmapFailed;
            return .{ .ptr = @ptrCast(@alignCast(mapped)), .len = aligned_len };
        } else if (comptime builtin.target.os.tag == .linux) {
            const flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
            const mapped = try std.posix.mmap(null, aligned_len, prot_rwx, flags, -1, 0);
            return .{ .ptr = @ptrCast(@alignCast(mapped.ptr)), .len = mapped.len };
        } else {
            return error.JitUnsupportedHost;
        }
    }

    pub fn free(self: CodeRegion) void {
        if (comptime builtin.target.os.tag.isDarwin()) {
            _ = std.c.munmap(self.ptr, self.len);
        } else if (comptime builtin.target.os.tag == .linux) {
            std.posix.munmap(self.ptr[0..self.len]);
        }
    }

    pub inline fn beginWrite() void {}

    pub inline fn endWrite(_: [*]const u8, _: usize) void {
        // x86-64 maintains hardware I-cache coherency with stores on the same core.
        asm volatile ("" ::: .{ .memory = true });
    }
};

pub const CodeBuf = struct {
    bytes: [*]u8,
    cap: usize,
    pos: usize = 0,
    overflow: bool = false,

    pub fn init(ptr: [*]u8, byte_cap: usize) CodeBuf {
        return .{
            .bytes = ptr,
            .cap = byte_cap,
            .pos = 0,
            .overflow = false,
        };
    }

    pub inline fn emit8(self: *CodeBuf, b: u8) void {
        if (self.pos < self.cap) {
            self.bytes[self.pos] = b;
            self.pos += 1;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn emit16(self: *CodeBuf, v: u16) void {
        if (self.pos + 2 <= self.cap) {
            std.mem.writeInt(u16, self.bytes[self.pos..][0..2], v, .little);
            self.pos += 2;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn emit32(self: *CodeBuf, v: u32) void {
        if (self.pos + 4 <= self.cap) {
            std.mem.writeInt(u32, self.bytes[self.pos..][0..4], v, .little);
            self.pos += 4;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn emit64(self: *CodeBuf, v: u64) void {
        if (self.pos + 8 <= self.cap) {
            std.mem.writeInt(u64, self.bytes[self.pos..][0..8], v, .little);
            self.pos += 8;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn patchRel32(self: *CodeBuf, imm_pos: usize, target_pos: usize) void {
        if (self.overflow or imm_pos + 4 > self.cap) return;
        const delta: isize = @as(isize, @intCast(target_pos)) - @as(isize, @intCast(imm_pos + 4));
        if (delta < std.math.minInt(i32) or delta > std.math.maxInt(i32)) {
            self.overflow = true;
            return;
        }
        std.mem.writeInt(i32, self.bytes[imm_pos..][0..4], @intCast(delta), .little);
    }

    // ---- Prefix & ModRM / SIB helpers ---------------------------------------

    pub inline fn emitRex(self: *CodeBuf, w: bool, reg: u4, idx: u4, rm: u4) void {
        const bits: u8 = (@as(u8, @intFromBool(w)) << 3) |
            (@as(u8, reg >> 3) << 2) |
            (@as(u8, idx >> 3) << 1) |
            @as(u8, rm >> 3);
        if (bits != 0) self.emit8(0x40 | bits);
    }

    /// Emit REX when `w` is set, any reg >= 8, OR byte operand uses `rsp/rbp/rsi/rdi` (4..7).
    pub inline fn emitRexByte(self: *CodeBuf, w: bool, reg: u4, idx: u4, rm: u4, reg_is_byte: bool, rm_is_byte: bool) void {
        const bits: u8 = (@as(u8, @intFromBool(w)) << 3) |
            (@as(u8, reg >> 3) << 2) |
            (@as(u8, idx >> 3) << 1) |
            @as(u8, rm >> 3);
        if (bits != 0 or (reg_is_byte and reg >= 4) or (rm_is_byte and rm >= 4)) {
            self.emit8(0x40 | bits);
        }
    }

    pub inline fn emitModRmReg(self: *CodeBuf, reg: u4, rm: u4) void {
        self.emit8(0xc0 | (@as(u8, reg & 7) << 3) | @as(u8, rm & 7));
    }

    /// Emit ModRM (+ SIB if `base & 7 == 4`) + disp0/disp8/disp32 for `[base + disp]`.
    pub fn emitModRmMem(self: *CodeBuf, reg_field: u4, base: u4, disp: i32) void {
        const rbits: u8 = @as(u8, reg_field & 7) << 3;
        const bbits: u8 = @intCast(base & 7);
        const need_sib = (bbits == 4); // rsp or r12
        if (disp == 0 and bbits != 5) { // rbp/r13 with disp=0 requires disp8!
            self.emit8(0x00 | rbits | bbits);
            if (need_sib) self.emit8(0x24);
        } else if (disp >= -128 and disp <= 127) {
            self.emit8(0x40 | rbits | bbits);
            if (need_sib) self.emit8(0x24);
            self.emit8(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.emit8(0x80 | rbits | bbits);
            if (need_sib) self.emit8(0x24);
            self.emit32(@bitCast(disp));
        }
    }

    /// Emit ModRM + SIB + disp for `[base + index * (1 << scale_log2) + disp]`.
    /// `index` MUST NOT be `rsp` (4). (`r12` = 12 IS valid!)
    pub fn emitModRmSib(self: *CodeBuf, reg_field: u4, base: u4, index: u4, scale_log2: u2, disp: i32) void {
        std.debug.assert(index != Reg.rsp);
        const rbits: u8 = @as(u8, reg_field & 7) << 3;
        const bbits: u8 = @intCast(base & 7);
        const sib: u8 = (@as(u8, scale_log2) << 6) | (@as(u8, index & 7) << 3) | bbits;
        if (disp == 0 and bbits != 5) {
            self.emit8(0x04 | rbits);
            self.emit8(sib);
        } else if (disp >= -128 and disp <= 127) {
            self.emit8(0x44 | rbits);
            self.emit8(sib);
            self.emit8(@bitCast(@as(i8, @intCast(disp))));
        } else {
            self.emit8(0x84 | rbits);
            self.emit8(sib);
            self.emit32(@bitCast(disp));
        }
    }

    /// Emit 128-bit (`L=0`) 2-byte or 3-byte VEX prefix.
    /// `map`: 1 = `0F`, 2 = `0F 38`, 3 = `0F 3A`
    /// `pp`:  0 = none, 1 = `66`, 2 = `F3`, 3 = `F2`
    pub inline fn emitVex128(self: *CodeBuf, map: u2, pp: u2, w: u1, vvvv: u4, reg: u4, idx: u4, rm: u4) void {
        const r_inv: u8 = (~@as(u8, reg >> 3)) & 1;
        const x_inv: u8 = (~@as(u8, idx >> 3)) & 1;
        const b_inv: u8 = (~@as(u8, rm >> 3)) & 1;
        const v_inv: u8 = (~@as(u8, vvvv)) & 0xf;
        if (map == 1 and w == 0 and x_inv == 1 and b_inv == 1) {
            self.emit8(0xc5);
            self.emit8((r_inv << 7) | (v_inv << 3) | @as(u8, pp)); // L=0
        } else {
            self.emit8(0xc4);
            self.emit8((r_inv << 7) | (x_inv << 6) | (b_inv << 5) | @as(u8, map));
            self.emit8((@as(u8, w) << 7) | (v_inv << 3) | @as(u8, pp)); // L=0
        }
    }

    // ---- Control flow & stack -----------------------------------------------

    pub inline fn nop(self: *CodeBuf) void {
        self.emit8(0x90);
    }

    pub inline fn ret(self: *CodeBuf) void {
        self.emit8(0xc3);
    }

    pub inline fn lfence(self: *CodeBuf) void {
        self.emit8(0x0f);
        self.emit8(0xae);
        self.emit8(0xe8);
    }

    pub inline fn mfence(self: *CodeBuf) void {
        self.emit8(0x0f);
        self.emit8(0xae);
        self.emit8(0xf0);
    }

    pub inline fn push64(self: *CodeBuf, r: u4) void {
        if (r >= 8) self.emit8(0x41);
        self.emit8(0x50 | @as(u8, r & 7));
    }

    pub inline fn pop64(self: *CodeBuf, r: u4) void {
        if (r >= 8) self.emit8(0x41);
        self.emit8(0x58 | @as(u8, r & 7));
    }

    /// Emit `jmp rel32` and return byte offset of the `rel32` immediate for `patchRel32`.
    pub inline fn jmpRel32(self: *CodeBuf) usize {
        self.emit8(0xe9);
        const at = self.pos;
        self.emit32(0);
        return at;
    }

    /// Emit `jcc rel32` and return byte offset of the `rel32` immediate for `patchRel32`.
    pub inline fn jccRel32(self: *CodeBuf, cc: u4) usize {
        self.emit8(0x0f);
        self.emit8(0x80 | @as(u8, cc));
        const at = self.pos;
        self.emit32(0);
        return at;
    }

    /// Emit `call rel32` and return byte offset of the `rel32` immediate for `patchRel32`.
    pub inline fn callRel32(self: *CodeBuf) usize {
        self.emit8(0xe8);
        const at = self.pos;
        self.emit32(0);
        return at;
    }

    pub inline fn jmpReg(self: *CodeBuf, r: u4) void {
        if (r >= 8) self.emit8(0x41);
        self.emit8(0xff);
        self.emitModRmReg(4, r);
    }

    pub inline fn callReg(self: *CodeBuf, r: u4) void {
        if (r >= 8) self.emit8(0x41);
        self.emit8(0xff);
        self.emitModRmReg(2, r);
    }

    pub inline fn callMem(self: *CodeBuf, base: u4, disp: i32) void {
        if (base >= 8) self.emit8(0x41);
        self.emit8(0xff);
        self.emitModRmMem(2, base, disp);
    }

    // ---- Zero-flag-clobber moves, constants, LEA, loads & stores ------------

    pub inline fn movReg64(self: *CodeBuf, dst: u4, src: u4) void {
        if (dst == src) return;
        self.emitRex(true, src, 0, dst);
        self.emit8(0x89);
        self.emitModRmReg(src, dst);
    }

    /// 32-bit move (ALWAYS emits `mov r32, r32` even when `dst == src`, zeroing upper 32 bits!).
    pub inline fn movReg32(self: *CodeBuf, dst: u4, src: u4) void {
        self.emitRex(false, src, 0, dst);
        self.emit8(0x89);
        self.emitModRmReg(src, dst);
    }

    /// Materialize ANY 64-bit constant into `dst` WITHOUT modifying `EFLAGS`!
    pub fn movImm64(self: *CodeBuf, dst: u4, val: u64) void {
        if (val <= 0xffff_ffff) {
            if (dst >= 8) self.emit8(0x41);
            self.emit8(0xb8 | @as(u8, dst & 7));
            self.emit32(@truncate(val));
            return;
        }
        const sval: i64 = @bitCast(val);
        if (sval >= std.math.minInt(i32) and sval <= std.math.maxInt(i32)) {
            self.emitRex(true, 0, 0, dst);
            self.emit8(0xc7);
            self.emitModRmReg(0, dst);
            self.emit32(@bitCast(@as(i32, @intCast(sval))));
            return;
        }
        self.emitRex(true, 0, 0, dst);
        self.emit8(0xb8 | @as(u8, dst & 7));
        self.emit64(val);
    }

    pub inline fn lea64(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(true, dst, 0, base);
        self.emit8(0x8d);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn lea32(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(false, dst, 0, base);
        self.emit8(0x8d);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn leaSib64(self: *CodeBuf, dst: u4, base: u4, index: u4, scale_log2: u2, disp: i32) void {
        self.emitRex(true, dst, index, base);
        self.emit8(0x8d);
        self.emitModRmSib(dst, base, index, scale_log2, disp);
    }

    pub inline fn leaSib32(self: *CodeBuf, dst: u4, base: u4, index: u4, scale_log2: u2, disp: i32) void {
        self.emitRex(false, dst, index, base);
        self.emit8(0x8d);
        self.emitModRmSib(dst, base, index, scale_log2, disp);
    }

    pub inline fn ldr64(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(true, dst, 0, base);
        self.emit8(0x8b);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr64Sib(self: *CodeBuf, dst: u4, base: u4, index: u4, scale_log2: u2, disp: i32) void {
        self.emitRex(true, dst, index, base);
        self.emit8(0x8b);
        self.emitModRmSib(dst, base, index, scale_log2, disp);
    }

    pub inline fn cmpRegMemSib64(self: *CodeBuf, reg: u4, base: u4, index: u4, scale_log2: u2, disp: i32) void {
        self.emitRex(true, reg, index, base);
        self.emit8(0x3b);
        self.emitModRmSib(reg, base, index, scale_log2, disp);
    }

    pub inline fn addRegMemSib64(self: *CodeBuf, reg: u4, base: u4, index: u4, scale_log2: u2, disp: i32) void {
        self.emitRex(true, reg, index, base);
        self.emit8(0x03);
        self.emitModRmSib(reg, base, index, scale_log2, disp);
    }

    pub inline fn ldr32(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(false, dst, 0, base);
        self.emit8(0x8b);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr16u(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(false, dst, 0, base);
        self.emit8(0x0f);
        self.emit8(0xb7);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr8u(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(false, dst, 0, base);
        self.emit8(0x0f);
        self.emit8(0xb6);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr32s64(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(true, dst, 0, base);
        self.emit8(0x63);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr16s64(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(true, dst, 0, base);
        self.emit8(0x0f);
        self.emit8(0xbf);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr8s64(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(true, dst, 0, base);
        self.emit8(0x0f);
        self.emit8(0xbe);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr16s32(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(false, dst, 0, base);
        self.emit8(0x0f);
        self.emit8(0xbf);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn ldr8s32(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.emitRex(false, dst, 0, base);
        self.emit8(0x0f);
        self.emit8(0xbe);
        self.emitModRmMem(dst, base, disp);
    }

    pub inline fn str64(self: *CodeBuf, src: u4, base: u4, disp: i32) void {
        self.emitRex(true, src, 0, base);
        self.emit8(0x89);
        self.emitModRmMem(src, base, disp);
    }

    pub inline fn str32(self: *CodeBuf, src: u4, base: u4, disp: i32) void {
        self.emitRex(false, src, 0, base);
        self.emit8(0x89);
        self.emitModRmMem(src, base, disp);
    }

    pub inline fn str16(self: *CodeBuf, src: u4, base: u4, disp: i32) void {
        self.emit8(0x66);
        self.emitRex(false, src, 0, base);
        self.emit8(0x89);
        self.emitModRmMem(src, base, disp);
    }

    pub inline fn str8(self: *CodeBuf, src: u4, base: u4, disp: i32) void {
        self.emitRexByte(false, src, 0, base, true, false);
        self.emit8(0x88);
        self.emitModRmMem(src, base, disp);
    }

    pub inline fn strImm32(self: *CodeBuf, base: u4, disp: i32, imm: u32) void {
        self.emitRex(false, 0, 0, base);
        self.emit8(0xc7);
        self.emitModRmMem(0, base, disp);
        self.emit32(imm);
    }

    pub inline fn strImm8(self: *CodeBuf, base: u4, disp: i32, imm: u8) void {
        self.emitRex(false, 0, 0, base);
        self.emit8(0xc6);
        self.emitModRmMem(0, base, disp);
        self.emit8(imm);
    }

    // ---- Register sign/zero extensions, CMOVcc & SETcc (zero flag clobber!) -

    pub inline fn movsxd64(self: *CodeBuf, dst: u4, src: u4) void {
        self.emitRex(true, dst, 0, src);
        self.emit8(0x63);
        self.emitModRmReg(dst, src);
    }

    pub inline fn movsx16(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.emitRex(is64, dst, 0, src);
        self.emit8(0x0f);
        self.emit8(0xbf);
        self.emitModRmReg(dst, src);
    }

    pub inline fn movsx8(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.emitRexByte(is64, dst, 0, src, false, true);
        self.emit8(0x0f);
        self.emit8(0xbe);
        self.emitModRmReg(dst, src);
    }

    pub inline fn movzx16(self: *CodeBuf, dst: u4, src: u4) void {
        self.emitRex(false, dst, 0, src);
        self.emit8(0x0f);
        self.emit8(0xb7);
        self.emitModRmReg(dst, src);
    }

    pub inline fn movzx8(self: *CodeBuf, dst: u4, src: u4) void {
        self.emitRexByte(false, dst, 0, src, false, true);
        self.emit8(0x0f);
        self.emit8(0xb6);
        self.emitModRmReg(dst, src);
    }

    pub inline fn cmovcc(self: *CodeBuf, is64: bool, cc: u4, dst: u4, src: u4) void {
        self.emitRex(is64, dst, 0, src);
        self.emit8(0x0f);
        self.emit8(0x40 | @as(u8, cc));
        self.emitModRmReg(dst, src);
    }

    pub inline fn setcc(self: *CodeBuf, cc: u4, dst: u4) void {
        self.emitRexByte(false, 0, 0, dst, false, true);
        self.emit8(0x0f);
        self.emit8(0x90 | @as(u8, cc));
        self.emitModRmReg(0, dst);
    }

    // ---- Integer ALU (modifies EFLAGS, except NOT and BMI2 shifts) ----------

    inline fn aluReg(self: *CodeBuf, is64: bool, opcode: u8, dst: u4, src: u4) void {
        self.emitRex(is64, dst, 0, src);
        self.emit8(opcode);
        self.emitModRmReg(dst, src);
    }

    pub inline fn addReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.aluReg(is64, 0x03, dst, src);
    }
    pub inline fn orReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.aluReg(is64, 0x0b, dst, src);
    }
    pub inline fn adcReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.aluReg(is64, 0x13, dst, src);
    }
    pub inline fn sbbReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.aluReg(is64, 0x1b, dst, src);
    }
    pub inline fn andReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.aluReg(is64, 0x23, dst, src);
    }
    pub inline fn subReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.aluReg(is64, 0x2b, dst, src);
    }
    pub inline fn xorReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.aluReg(is64, 0x33, dst, src);
    }
    pub inline fn cmpReg(self: *CodeBuf, is64: bool, lhs: u4, rhs: u4) void {
        self.aluReg(is64, 0x3b, lhs, rhs);
    }
    pub inline fn testReg(self: *CodeBuf, is64: bool, a: u4, b: u4) void {
        self.emitRex(is64, b, 0, a);
        self.emit8(0x85);
        self.emitModRmReg(b, a);
    }

    inline fn aluImm(self: *CodeBuf, is64: bool, subop: u4, dst: u4, imm: i32) void {
        self.emitRex(is64, 0, 0, dst);
        if (imm >= -128 and imm <= 127) {
            self.emit8(0x83);
            self.emitModRmReg(subop, dst);
            self.emit8(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.emit8(0x81);
            self.emitModRmReg(subop, dst);
            self.emit32(@bitCast(imm));
        }
    }

    pub inline fn addImm(self: *CodeBuf, is64: bool, dst: u4, imm: i32) void {
        self.aluImm(is64, 0, dst, imm);
    }
    pub inline fn orImm(self: *CodeBuf, is64: bool, dst: u4, imm: i32) void {
        self.aluImm(is64, 1, dst, imm);
    }
    pub inline fn andImm(self: *CodeBuf, is64: bool, dst: u4, imm: i32) void {
        self.aluImm(is64, 4, dst, imm);
    }
    pub inline fn subImm(self: *CodeBuf, is64: bool, dst: u4, imm: i32) void {
        self.aluImm(is64, 5, dst, imm);
    }
    pub inline fn xorImm(self: *CodeBuf, is64: bool, dst: u4, imm: i32) void {
        self.aluImm(is64, 6, dst, imm);
    }
    pub inline fn cmpImm(self: *CodeBuf, is64: bool, lhs: u4, imm: i32) void {
        self.aluImm(is64, 7, lhs, imm);
    }

    pub inline fn testImm32(self: *CodeBuf, is64: bool, r: u4, imm: u32) void {
        self.emitRex(is64, 0, 0, r);
        self.emit8(0xf7);
        self.emitModRmReg(0, r);
        self.emit32(imm);
    }

    pub inline fn testMemImm32(self: *CodeBuf, base: u4, disp: i32, imm: u32) void {
        self.emitRex(false, 0, 0, base);
        self.emit8(0xf7);
        self.emitModRmMem(0, base, disp);
        self.emit32(imm);
    }

    pub inline fn cmpMem32Imm(self: *CodeBuf, base: u4, disp: i32, imm: i32) void {
        self.emitRex(false, 0, 0, base);
        if (imm >= -128 and imm <= 127) {
            self.emit8(0x83);
            self.emitModRmMem(7, base, disp);
            self.emit8(@bitCast(@as(i8, @intCast(imm))));
        } else {
            self.emit8(0x81);
            self.emitModRmMem(7, base, disp);
            self.emit32(@bitCast(imm));
        }
    }

    pub inline fn cmpMem8Imm(self: *CodeBuf, base: u4, disp: i32, imm: u8) void {
        self.emitRex(false, 0, 0, base);
        self.emit8(0x80);
        self.emitModRmMem(7, base, disp);
        self.emit8(imm);
    }

    /// `NOT r` (NOTE: x86 `NOT` does NOT modify any `EFLAGS`!).
    pub inline fn notReg(self: *CodeBuf, is64: bool, r: u4) void {
        self.emitRex(is64, 0, 0, r);
        self.emit8(0xf7);
        self.emitModRmReg(2, r);
    }

    pub inline fn negReg(self: *CodeBuf, is64: bool, r: u4) void {
        self.emitRex(is64, 0, 0, r);
        self.emit8(0xf7);
        self.emitModRmReg(3, r);
    }

    pub inline fn bswap(self: *CodeBuf, is64: bool, r: u4) void {
        self.emitRex(is64, 0, 0, r);
        self.emit8(0x0f);
        self.emit8(0xc8 | @as(u8, r & 7));
    }

    // ---- Shifts, Rotates, SHRD, BMI1/BMI2, Bit Counts -----------------------

    inline fn shiftImm(self: *CodeBuf, is64: bool, subop: u4, r: u4, amt: u6) void {
        if (amt == 0) {
            if (!is64) self.movReg32(r, r);
            return;
        }
        self.emitRex(is64, 0, 0, r);
        if (amt == 1) {
            self.emit8(0xd1);
            self.emitModRmReg(subop, r);
        } else {
            self.emit8(0xc1);
            self.emitModRmReg(subop, r);
            self.emit8(amt);
        }
    }

    pub inline fn rorImm(self: *CodeBuf, is64: bool, r: u4, amt: u6) void {
        self.shiftImm(is64, 1, r, amt);
    }
    pub inline fn shlImm(self: *CodeBuf, is64: bool, r: u4, amt: u6) void {
        self.shiftImm(is64, 4, r, amt);
    }
    pub inline fn shrImm(self: *CodeBuf, is64: bool, r: u4, amt: u6) void {
        self.shiftImm(is64, 5, r, amt);
    }
    pub inline fn sarImm(self: *CodeBuf, is64: bool, r: u4, amt: u6) void {
        self.shiftImm(is64, 7, r, amt);
    }

    pub inline fn ror16Imm8(self: *CodeBuf, r: u4) void {
        self.emit8(0x66);
        self.emitRex(false, 0, 0, r);
        self.emit8(0xc1);
        self.emitModRmReg(1, r);
        self.emit8(8);
    }

    inline fn shiftCl(self: *CodeBuf, is64: bool, subop: u4, r: u4) void {
        self.emitRex(is64, 0, 0, r);
        self.emit8(0xd3);
        self.emitModRmReg(subop, r);
    }

    pub inline fn rorCl(self: *CodeBuf, is64: bool, r: u4) void {
        self.shiftCl(is64, 1, r);
    }
    pub inline fn shlCl(self: *CodeBuf, is64: bool, r: u4) void {
        self.shiftCl(is64, 4, r);
    }
    pub inline fn shrCl(self: *CodeBuf, is64: bool, r: u4) void {
        self.shiftCl(is64, 5, r);
    }
    pub inline fn sarCl(self: *CodeBuf, is64: bool, r: u4) void {
        self.shiftCl(is64, 7, r);
    }

    /// `SHRD dst_lo, src_hi, imm8` -> shifts `(src_hi : dst_lo)` right by `imm8` (1-insn ARM64 `EXTR`!).
    pub inline fn shrdImm(self: *CodeBuf, is64: bool, dst_lo: u4, src_hi: u4, amt: u6) void {
        self.emitRex(is64, src_hi, 0, dst_lo);
        self.emit8(0x0f);
        self.emit8(0xac);
        self.emitModRmReg(src_hi, dst_lo);
        self.emit8(amt);
    }

    /// BMI1 `ANDN dst, src_not, src2` -> `dst = (~src_not) & src2`.
    pub inline fn andn(self: *CodeBuf, is64: bool, dst: u4, src_not: u4, src2: u4) void {
        self.emitVex128(2, 0, @intFromBool(is64), src_not, dst, 0, src2);
        self.emit8(0xf2);
        self.emitModRmReg(dst, src2);
    }

    /// BMI2 flagless shifts (`ZERO EFLAGS CLOBBER`!): `pp`: 1=SHLX(66), 2=SARX(F3), 3=SHRX(F2)
    pub inline fn bmi2Shift(self: *CodeBuf, is64: bool, pp: u2, dst: u4, src: u4, cnt: u4) void {
        self.emitVex128(2, pp, @intFromBool(is64), cnt, dst, 0, src);
        self.emit8(0xf7);
        self.emitModRmReg(dst, src);
    }

    /// BMI2 flagless `RORX dst, src, imm8` (`ZERO EFLAGS CLOBBER`!).
    pub inline fn rorx(self: *CodeBuf, is64: bool, dst: u4, src: u4, amt: u6) void {
        self.emitVex128(3, 3, @intFromBool(is64), 0, dst, 0, src);
        self.emit8(0xf0);
        self.emitModRmReg(dst, src);
        self.emit8(amt);
    }

    pub inline fn lzcnt(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.emit8(0xf3);
        self.emitRex(is64, dst, 0, src);
        self.emit8(0x0f);
        self.emit8(0xbd);
        self.emitModRmReg(dst, src);
    }

    pub inline fn popcnt(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.emit8(0xf3);
        self.emitRex(is64, dst, 0, src);
        self.emit8(0x0f);
        self.emit8(0xb8);
        self.emitModRmReg(dst, src);
    }

    // ---- Multiply, Divide, CRC32C & LOCK Atomics ----------------------------

    pub inline fn imulReg(self: *CodeBuf, is64: bool, dst: u4, src: u4) void {
        self.emitRex(is64, dst, 0, src);
        self.emit8(0x0f);
        self.emit8(0xaf);
        self.emitModRmReg(dst, src);
    }

    pub inline fn mulRax(self: *CodeBuf, is64: bool, src: u4) void {
        self.emitRex(is64, 0, 0, src);
        self.emit8(0xf7);
        self.emitModRmReg(4, src);
    }

    pub inline fn imulRax(self: *CodeBuf, is64: bool, src: u4) void {
        self.emitRex(is64, 0, 0, src);
        self.emit8(0xf7);
        self.emitModRmReg(5, src);
    }

    pub inline fn divRax(self: *CodeBuf, is64: bool, src: u4) void {
        self.emitRex(is64, 0, 0, src);
        self.emit8(0xf7);
        self.emitModRmReg(6, src);
    }

    pub inline fn idivRax(self: *CodeBuf, is64: bool, src: u4) void {
        self.emitRex(is64, 0, 0, src);
        self.emit8(0xf7);
        self.emitModRmReg(7, src);
    }

    pub inline fn cdq(self: *CodeBuf) void {
        self.emit8(0x99);
    }

    pub inline fn cqo(self: *CodeBuf) void {
        self.emit8(0x48);
        self.emit8(0x99);
    }

    /// Hardware SSE4.2 Castagnoli CRC32C (`CRC32CB/CH/CW/CX`).
    pub fn crc32c(self: *CodeBuf, size_log2: u2, dst: u4, src: u4) void {
        switch (size_log2) {
            0 => {
                self.emit8(0xf2);
                self.emitRexByte(false, dst, 0, src, false, true);
                self.emit8(0x0f);
                self.emit8(0x38);
                self.emit8(0xf0);
                self.emitModRmReg(dst, src);
            },
            1 => {
                self.emit8(0x66);
                self.emit8(0xf2);
                self.emitRex(false, dst, 0, src);
                self.emit8(0x0f);
                self.emit8(0x38);
                self.emit8(0xf1);
                self.emitModRmReg(dst, src);
            },
            2 => {
                self.emit8(0xf2);
                self.emitRex(false, dst, 0, src);
                self.emit8(0x0f);
                self.emit8(0x38);
                self.emit8(0xf1);
                self.emitModRmReg(dst, src);
            },
            3 => {
                self.emit8(0xf2);
                self.emitRex(true, dst, 0, src);
                self.emit8(0x0f);
                self.emit8(0x38);
                self.emit8(0xf1);
                self.emitModRmReg(dst, src);
            },
        }
    }

    /// `LOCK XADD [base], val_reg` -> atomically adds `val_reg` to `[base]`, returns old `[base]` in `val_reg`!
    pub fn lockXadd(self: *CodeBuf, size_log2: u2, base: u4, val_reg: u4) void {
        if (size_log2 == 1) self.emit8(0x66);
        self.emit8(0xf0);
        if (size_log2 == 0) {
            self.emitRexByte(false, val_reg, 0, base, true, false);
            self.emit8(0x0f);
            self.emit8(0xc0);
        } else {
            self.emitRex(size_log2 == 3, val_reg, 0, base);
            self.emit8(0x0f);
            self.emit8(0xc1);
        }
        self.emitModRmMem(val_reg, base, 0);
    }

    /// `XCHG [base], reg` (implicit hardware LOCK!) -> atomically swaps `[base]` and `reg` (`SWP`!).
    pub fn xchgMem(self: *CodeBuf, size_log2: u2, base: u4, reg: u4) void {
        if (size_log2 == 1) self.emit8(0x66);
        if (size_log2 == 0) {
            self.emitRexByte(false, reg, 0, base, true, false);
            self.emit8(0x86);
        } else {
            self.emitRex(size_log2 == 3, reg, 0, base);
            self.emit8(0x87);
        }
        self.emitModRmMem(reg, base, 0);
    }

    /// `LOCK CMPXCHG [base], new_reg` (expected in `al`/`ax`/`eax`/`rax`, returns old `[base]` in `rax`!).
    pub fn lockCmpxchg(self: *CodeBuf, size_log2: u2, base: u4, new_reg: u4) void {
        if (size_log2 == 1) self.emit8(0x66);
        self.emit8(0xf0);
        if (size_log2 == 0) {
            self.emitRexByte(false, new_reg, 0, base, true, false);
            self.emit8(0x0f);
            self.emit8(0xb0);
        } else {
            self.emitRex(size_log2 == 3, new_reg, 0, base);
            self.emit8(0x0f);
            self.emit8(0xb1);
        }
        self.emitModRmMem(new_reg, base, 0);
    }

    // ---- 128-bit VEX (AVX / AVX2 / FMA / AES-NI / PCLMULQDQ) ----------------

    /// Generic VEX.128 reg-reg instruction: `op xmm_reg, xmm_vvvv, xmm_rm`
    pub inline fn vexOp(self: *CodeBuf, map: u2, pp: u2, w: u1, op: u8, reg: u4, vvvv: u4, rm: u4) void {
        self.emitVex128(map, pp, w, vvvv, reg, 0, rm);
        self.emit8(op);
        self.emitModRmReg(reg, rm);
    }

    pub inline fn vexOpImm(self: *CodeBuf, map: u2, pp: u2, w: u1, op: u8, reg: u4, vvvv: u4, rm: u4, imm8: u8) void {
        self.vexOp(map, pp, w, op, reg, vvvv, rm);
        self.emit8(imm8);
    }

    pub inline fn vexMem(self: *CodeBuf, map: u2, pp: u2, w: u1, op: u8, reg: u4, vvvv: u4, base: u4, disp: i32) void {
        self.emitVex128(map, pp, w, vvvv, reg, 0, base);
        self.emit8(op);
        self.emitModRmMem(reg, base, disp);
    }

    pub inline fn vmovdquLoad(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.vexMem(1, 2, 0, 0x6f, dst, 0, base, disp); // F3 0F 6F
    }

    pub inline fn vmovdquStore(self: *CodeBuf, src: u4, base: u4, disp: i32) void {
        self.vexMem(1, 2, 0, 0x7f, src, 0, base, disp); // F3 0F 7F
    }

    pub inline fn vmovsdLoad(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.vexMem(1, 3, 0, 0x10, dst, 0, base, disp); // F2 0F 10 (zeroes upper 64 bits!)
    }

    pub inline fn vmovsdStore(self: *CodeBuf, src: u4, base: u4, disp: i32) void {
        self.vexMem(1, 3, 0, 0x11, src, 0, base, disp); // F2 0F 11
    }

    pub inline fn vmovssLoad(self: *CodeBuf, dst: u4, base: u4, disp: i32) void {
        self.vexMem(1, 2, 0, 0x10, dst, 0, base, disp); // F3 0F 10 (zeroes upper 96 bits!)
    }

    pub inline fn vmovssStore(self: *CodeBuf, src: u4, base: u4, disp: i32) void {
        self.vexMem(1, 2, 0, 0x11, src, 0, base, disp); // F3 0F 11
    }

    pub inline fn vmovdqa(self: *CodeBuf, dst: u4, src: u4) void {
        if (dst == src) return;
        self.vexOp(1, 1, 0, 0x6f, dst, 0, src); // 66 0F 6F
    }

    pub inline fn vpxorZero(self: *CodeBuf, dst: u4) void {
        self.vexOp(1, 1, 0, 0xef, dst, dst, dst);
    }

    /// Zero bits `64..127` of `xmm` in place (`vmovq xmm, xmm`: `VEX.128.F3.0F.WIG 7E /r`).
    pub inline fn vzeroUpper64(self: *CodeBuf, xmm: u4) void {
        self.vexOp(1, 2, 0, 0x7e, xmm, 0, xmm);
    }

    /// Zero bits `32..127` of `xmm` in place (`vinsertps xmm, xmm, xmm, 0x0E`).
    pub inline fn vzeroUpper96(self: *CodeBuf, xmm: u4) void {
        self.vexOpImm(3, 1, 0, 0x21, xmm, xmm, xmm, 0x0e);
    }

    /// `vmovd xmm, r32` (loads low 32 bits, zeroes bits `32..127`!).
    pub inline fn vmovdToXmm(self: *CodeBuf, xmm: u4, gpr: u4) void {
        self.vexOp(1, 1, 0, 0x6e, xmm, 0, gpr);
    }

    /// `vmovq xmm, r64` (loads low 64 bits, zeroes bits `64..127`!).
    pub inline fn vmovqToXmm(self: *CodeBuf, xmm: u4, gpr: u4) void {
        self.vexOp(1, 1, 1, 0x6e, xmm, 0, gpr);
    }

    /// `vmovd r32, xmm` (extracts low 32 bits, zeroes upper 32 bits of `gpr`!).
    pub inline fn vmovdFromXmm(self: *CodeBuf, gpr: u4, xmm: u4) void {
        self.vexOp(1, 1, 0, 0x7e, xmm, 0, gpr);
    }

    /// `vmovq r64, xmm` (extracts low 64 bits into `gpr`!).
    pub inline fn vmovqFromXmm(self: *CodeBuf, gpr: u4, xmm: u4) void {
        self.vexOp(1, 1, 1, 0x7e, xmm, 0, gpr);
    }

    /// Immediate vector shift: `subop` 2 = `vpsrl*`, 4 = `vpsra*`, 6 = `vpsll*`; `op` 0x71=W, 0x72=D, 0x73=Q (or 3/7=byte shift `vpsrldq`/`vpslldq`).
    pub inline fn vexShiftImm(self: *CodeBuf, op: u8, subop: u4, dst: u4, src: u4, imm8: u8) void {
        self.emitVex128(1, 1, 0, dst, subop, 0, src);
        self.emit8(op);
        self.emitModRmReg(subop, src);
        self.emit8(imm8);
    }
};
