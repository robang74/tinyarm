//! Native AArch64 machine code encoder & W^X executable code buffer for
//! TinyARM's ARM64-on-ARM64 JIT (macOS Apple Silicon, Linux ARM64 / Ampere /
//! Graviton, and optional opt-in iOS `-Djit=true`).
//!
//! IMPORTANT: On iOS with default `-Djit=false`, this module is never referenced
//! so zero `MAP_JIT` / `pthread_jit_write_protect_np` symbols are linked.
const std = @import("std");
const builtin = @import("builtin");

pub const darwin_map_jit: u32 = 0x0800;

const darwin_jit = if (builtin.target.os.tag.isDarwin()) struct {
    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
    extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
} else struct {};

pub const CodeRegion = struct {
    ptr: [*]align(std.heap.page_size_min) u8,
    len: usize,

    pub fn alloc(size_bytes: usize) !CodeRegion {
        const aligned_len = std.mem.alignForward(usize, size_bytes, 16384);
        const prot_rwx: std.posix.PROT = .{ .READ = true, .WRITE = true, .EXEC = true };
        if (comptime builtin.target.os.tag.isDarwin()) {
            const flags: std.posix.MAP = blk: {
                var f: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
                if (@hasField(std.posix.MAP, "JIT")) {
                    f.JIT = true;
                }
                break :blk f;
            };
            const raw_flags: u32 = @as(u32, @bitCast(flags)) | darwin_map_jit;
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

    pub inline fn beginWrite() void {
        if (comptime builtin.target.os.tag.isDarwin()) {
            darwin_jit.pthread_jit_write_protect_np(0);
        }
    }

    pub inline fn endWrite(start: [*]const u8, len: usize) void {
        if (comptime builtin.target.os.tag.isDarwin()) {
            darwin_jit.pthread_jit_write_protect_np(1);
            darwin_jit.sys_icache_invalidate(@constCast(start), len);
        } else if (comptime builtin.target.cpu.arch == .aarch64) {
            flushIcacheLinux(start, len);
        }
    }
};

fn flushIcacheLinux(start: [*]const u8, len: usize) void {
    if (len == 0) return;
    const ctr = asm volatile ("mrs %[ret], ctr_el0"
        : [ret] "=r" (-> u64),
    );
    const dic = ((ctr >> 29) & 1) != 0;
    const idc = ((ctr >> 28) & 1) != 0;
    const end = @intFromPtr(start) + len;
    if (!idc) {
        const dline: usize = @as(usize, 4) << @intCast((ctr >> 16) & 0xf);
        var p = @intFromPtr(start) & ~(dline - 1);
        while (p < end) : (p += dline) {
            asm volatile ("dc cvau, %[addr]"
                :
                : [addr] "r" (p),
                : .{ .memory = true });
        }
    }
    // Whatever CTR_EL0 says: instruction fetch sees the new code only once the writes are complete.
    asm volatile ("dsb ish" ::: .{ .memory = true });
    if (!dic) {
        const iline: usize = @as(usize, 4) << @intCast(ctr & 0xf);
        var p = @intFromPtr(start) & ~(iline - 1);
        while (p < end) : (p += iline) {
            asm volatile ("ic ivau, %[addr]"
                :
                : [addr] "r" (p),
                : .{ .memory = true });
        }
        asm volatile ("dsb ish" ::: .{ .memory = true });
    }
    asm volatile ("isb" ::: .{ .memory = true });
}

pub const CodeBuf = struct {
    words: [*]u32,
    cap: usize,
    pos: usize = 0,
    overflow: bool = false,

    pub fn init(ptr: [*]u8, byte_cap: usize) CodeBuf {
        return .{
            .words = @ptrCast(@alignCast(ptr)),
            .cap = byte_cap / 4,
            .pos = 0,
            .overflow = false,
        };
    }

    pub inline fn curPc(self: *const CodeBuf) usize {
        return @intFromPtr(&self.words[self.pos]);
    }

    pub inline fn emit(self: *CodeBuf, word: u32) void {
        if (self.pos < self.cap) {
            self.words[self.pos] = word;
            self.pos += 1;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn nop(self: *CodeBuf) void {
        self.emit(0xd503_201f);
    }
    pub inline fn ret(self: *CodeBuf) void {
        self.emit(0xd65f_03c0);
    }
    pub inline fn br(self: *CodeBuf, rn: u5) void {
        self.emit(0xd61f_0000 | (@as(u32, rn) << 5));
    }
    pub inline fn blr(self: *CodeBuf, rn: u5) void {
        self.emit(0xd63f_0000 | (@as(u32, rn) << 5));
    }
    pub inline fn dmbIsh(self: *CodeBuf) void {
        self.emit(0xd503_3bbf);
    }
    pub inline fn dsbIsh(self: *CodeBuf) void {
        self.emit(0xd503_3b9f);
    }
    pub inline fn isb(self: *CodeBuf) void {
        self.emit(0xd503_3fdf);
    }
    pub inline fn mrsCntvct(self: *CodeBuf, rd: u5) void {
        self.emit(0xd53b_e040 | @as(u32, rd));
    }
    pub inline fn umulh64(self: *CodeBuf, rd: u5, rn: u5, rm: u5) void {
        self.emit(0x9bc0_7c00 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }
    pub inline fn madd64(self: *CodeBuf, rd: u5, rn: u5, rm: u5, ra: u5) void {
        self.emit(0x9b00_0000 | (@as(u32, rm) << 16) | (@as(u32, ra) << 10) | (@as(u32, rn) << 5) | rd);
    }
    pub inline fn bicAsr63(self: *CodeBuf, rd: u5, rn: u5) void {
        self.emit(0x8aa0_fc00 | (@as(u32, rn) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn addImm64Shifted12(self: *CodeBuf, rd: u5, rn: u5, hi12: u12) void {
        self.emit(0x9140_0000 | (@as(u32, hi12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn subImm64Shifted12(self: *CodeBuf, rd: u5, rn: u5, hi12: u12) void {
        self.emit(0xd140_0000 | (@as(u32, hi12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn bicReg64(self: *CodeBuf, rd: u5, rn: u5, rm: u5) void {
        self.emit(0x8a20_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn andReg64(self: *CodeBuf, rd: u5, rn: u5, rm: u5) void {
        self.emit(0x8a00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn ldar32(self: *CodeBuf, rt: u5, rn: u5) void {
        self.emit(0x88df_fc00 | (@as(u32, rn) << 5) | rt);
    }

    pub inline fn movz(self: *CodeBuf, rd: u5, imm16: u16, hw: u2) void {
        self.emit(0xd280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub inline fn movk(self: *CodeBuf, rd: u5, imm16: u16, hw: u2) void {
        self.emit(0xf280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    pub inline fn movn(self: *CodeBuf, rd: u5, imm16: u16, hw: u2) void {
        self.emit(0x9280_0000 | (@as(u32, hw) << 21) | (@as(u32, imm16) << 5) | rd);
    }

    /// Emit minimal sequence (1..4 instructions) to load any 64-bit constant into `rd`.
    pub fn movImm64(self: *CodeBuf, rd: u5, val: u64) void {
        if (val == 0) {
            self.movz(rd, 0, 0);
            return;
        }
        const inv = ~val;
        // Count non-zero 16-bit chunks in val vs ~val to pick MOVZ vs MOVN
        var nz_val: u3 = 0;
        var nz_inv: u3 = 0;
        inline for (0..4) |i| {
            if (((val >> @intCast(i * 16)) & 0xffff) != 0) nz_val += 1;
            if (((inv >> @intCast(i * 16)) & 0xffff) != 0) nz_inv += 1;
        }
        if (nz_inv < nz_val) {
            var first = true;
            inline for (0..4) |i| {
                const chunk: u16 = @truncate(inv >> @intCast(i * 16));
                if (chunk != 0 or (i == 3 and first)) {
                    if (first) {
                        self.movn(rd, chunk, @intCast(i));
                        first = false;
                    } else {
                        self.movk(rd, @truncate(val >> @intCast(i * 16)), @intCast(i));
                    }
                }
            }
        } else {
            var first = true;
            inline for (0..4) |i| {
                const chunk: u16 = @truncate(val >> @intCast(i * 16));
                if (chunk != 0) {
                    if (first) {
                        self.movz(rd, chunk, @intCast(i));
                        first = false;
                    } else {
                        self.movk(rd, chunk, @intCast(i));
                    }
                }
            }
        }
    }

    pub inline fn movReg64(self: *CodeBuf, rd: u5, rm: u5) void {
        if (rd == rm) return;
        self.emit(0xaa00_03e0 | (@as(u32, rm) << 16) | rd); // ORR Xd, XZR, Xm
    }

    pub inline fn movReg32(self: *CodeBuf, rd: u5, rm: u5) void {
        self.emit(0x2a00_03e0 | (@as(u32, rm) << 16) | rd); // ORR Wd, WZR, Wm (zeros upper 32!)
    }

    pub inline fn addImm64(self: *CodeBuf, rd: u5, rn: u5, imm12: u12) void {
        self.emit(0x9100_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn subImm64(self: *CodeBuf, rd: u5, rn: u5, imm12: u12) void {
        self.emit(0xd100_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn subsImm64(self: *CodeBuf, rd: u5, rn: u5, imm12: u12) void {
        self.emit(0xf100_0000 | (@as(u32, imm12) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn addReg64(self: *CodeBuf, rd: u5, rn: u5, rm: u5, lsl_amt: u6) void {
        self.emit(0x8b00_0000 | (@as(u32, rm) << 16) | (@as(u32, lsl_amt) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `ADD Xd, Xn, Xm, LSR #amount`
    pub inline fn addRegLsr64(self: *CodeBuf, rd: u5, rn: u5, rm: u5, amount: u6) void {
        self.emit(0x8b40_0000 | (@as(u32, rm) << 16) | (@as(u32, amount) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn subReg64(self: *CodeBuf, rd: u5, rn: u5, rm: u5) void {
        self.emit(0xcb00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn eorReg64(self: *CodeBuf, rd: u5, rn: u5, rm: u5) void {
        self.emit(0xca00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn orrReg64(self: *CodeBuf, rd: u5, rn: u5, rm: u5) void {
        self.emit(0xaa00_0000 | (@as(u32, rm) << 16) | (@as(u32, rn) << 5) | rd);
    }

    /// `ORR Xd, Xn, Xm, LSR #amount`
    pub inline fn orrRegLsr64(self: *CodeBuf, rd: u5, rn: u5, rm: u5, amount: u6) void {
        self.emit(0xaa40_0000 | (@as(u32, rm) << 16) | (@as(u32, amount) << 10) | (@as(u32, rn) << 5) | rd);
    }

    pub inline fn lsrImm64(self: *CodeBuf, rd: u5, rn: u5, shift: u6) void {
        self.emit(0xd340_fc00 | (@as(u32, shift) << 16) | (@as(u32, rn) << 5) | rd); // UBFM Xd, Xn, #shift, #63
    }

    pub inline fn lslImm64(self: *CodeBuf, rd: u5, rn: u5, shift: u6) void {
        const immr: u6 = @truncate((64 - @as(u7, shift)) & 63);
        const imms: u6 = @truncate(63 - @as(u7, shift));
        self.emit(0xd340_0000 | (@as(u32, immr) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `AND Xd, Xn, #((1 << width) - 1)` (contiguous low-bit mask, 1..63 bits)
    pub inline fn andLowBits64(self: *CodeBuf, rd: u5, rn: u5, width: u6) void {
        // AND immediate: N=1, immr=0, imms=width-1
        const imms: u6 = width - 1;
        self.emit(0x9240_0000 | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    /// `UBFX Xd, Xn, #lsb, #width` (zero-flag-clobber extract for SoftTLB index!)
    pub inline fn ubfx64(self: *CodeBuf, rd: u5, rn: u5, lsb: u6, width: u6) void {
        const imms: u6 = lsb + width - 1;
        self.emit(0xd340_0000 | (@as(u32, lsb) << 16) | (@as(u32, imms) << 10) | (@as(u32, rn) << 5) | rd);
    }

    // ---- Loads / Stores (unsigned scaled offset; auto-splits >= limit via ADD LSL #12!) ----

    pub fn ldr64(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 7) == 0 and byte_off < 16 * 1024 * 1024);
        if (byte_off < 32768) {
            self.emit(0xf940_0000 | ((byte_off >> 3) << 10) | (@as(u32, rn) << 5) | rt);
        } else {
            const tmp: u5 = if (rt != rn) rt else if (rn != 17) 17 else 16;
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0xf940_0000 | ((lo >> 3) << 10) | (@as(u32, tmp) << 5) | rt);
        }
    }

    pub fn str64(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 7) == 0 and byte_off < 16 * 1024 * 1024);
        if (byte_off < 32768) {
            self.emit(0xf900_0000 | ((byte_off >> 3) << 10) | (@as(u32, rn) << 5) | rt);
        } else {
            const tmp: u5 = if (rt != 17 and rn != 17) 17 else 16;
            std.debug.assert(tmp != rt and tmp != rn);
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0xf900_0000 | ((lo >> 3) << 10) | (@as(u32, tmp) << 5) | rt);
        }
    }

    pub fn ldr32(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 3) == 0 and byte_off < 16 * 1024 * 1024);
        if (byte_off < 16384) {
            self.emit(0xb940_0000 | ((byte_off >> 2) << 10) | (@as(u32, rn) << 5) | rt);
        } else {
            const tmp: u5 = if (rt != rn) rt else if (rn != 17) 17 else 16;
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0xb940_0000 | ((lo >> 2) << 10) | (@as(u32, tmp) << 5) | rt);
        }
    }

    pub fn str32(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 3) == 0 and byte_off < 16 * 1024 * 1024);
        if (byte_off < 16384) {
            self.emit(0xb900_0000 | ((byte_off >> 2) << 10) | (@as(u32, rn) << 5) | rt);
        } else {
            const tmp: u5 = if (rt != 17 and rn != 17) 17 else 16;
            std.debug.assert(tmp != rt and tmp != rn);
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0xb900_0000 | ((lo >> 2) << 10) | (@as(u32, tmp) << 5) | rt);
        }
    }

    pub inline fn ldr16(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 1) == 0 and byte_off < 8192);
        self.emit(0x7940_0000 | ((byte_off >> 1) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub inline fn str16(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 1) == 0 and byte_off < 8192);
        self.emit(0x7900_0000 | ((byte_off >> 1) << 10) | (@as(u32, rn) << 5) | rt);
    }

    pub fn ldr8(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert(byte_off < 16 * 1024 * 1024);
        if (byte_off < 4096) {
            self.emit(0x3940_0000 | (byte_off << 10) | (@as(u32, rn) << 5) | rt);
        } else {
            const tmp: u5 = if (rt != rn) rt else if (rn != 17) 17 else 16;
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0x3940_0000 | (lo << 10) | (@as(u32, tmp) << 5) | rt);
        }
    }

    pub fn str8(self: *CodeBuf, rt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert(byte_off < 16 * 1024 * 1024);
        if (byte_off < 4096) {
            self.emit(0x3900_0000 | (byte_off << 10) | (@as(u32, rn) << 5) | rt);
        } else {
            const tmp: u5 = if (rt != 17 and rn != 17) 17 else 16;
            std.debug.assert(tmp != rt and tmp != rn);
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0x3900_0000 | (lo << 10) | (@as(u32, tmp) << 5) | rt);
        }
    }

    pub fn ldrQ(self: *CodeBuf, vt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 15) == 0 and byte_off < 16 * 1024 * 1024);
        if (byte_off < 65536) {
            self.emit(0x3dc0_0000 | ((byte_off >> 4) << 10) | (@as(u32, rn) << 5) | vt);
        } else {
            const tmp: u5 = if (rn != 17) 17 else 16;
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0x3dc0_0000 | ((lo >> 4) << 10) | (@as(u32, tmp) << 5) | vt);
        }
    }

    pub fn strQ(self: *CodeBuf, vt: u5, rn: u5, byte_off: u32) void {
        std.debug.assert((byte_off & 15) == 0 and byte_off < 16 * 1024 * 1024);
        if (byte_off < 65536) {
            self.emit(0x3d80_0000 | ((byte_off >> 4) << 10) | (@as(u32, rn) << 5) | vt);
        } else {
            const tmp: u5 = if (rn != 17) 17 else 16;
            self.addImm64Shifted12(tmp, rn, @intCast(byte_off >> 12));
            const lo = byte_off & 0xfff;
            self.emit(0x3d80_0000 | ((lo >> 4) << 10) | (@as(u32, tmp) << 5) | vt);
        }
    }

    pub inline fn ldp64(self: *CodeBuf, rt1: u5, rt2: u5, rn: u5, byte_off: i32) void {
        const imm7: u32 = @as(u32, @bitCast(byte_off >> 3)) & 0x7f;
        self.emit(0xa940_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
    }

    pub inline fn stp64(self: *CodeBuf, rt1: u5, rt2: u5, rn: u5, byte_off: i32) void {
        const imm7: u32 = @as(u32, @bitCast(byte_off >> 3)) & 0x7f;
        self.emit(0xa900_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
    }

    pub inline fn stp64Pre(self: *CodeBuf, rt1: u5, rt2: u5, rn: u5, byte_off: i32) void {
        const imm7: u32 = @as(u32, @bitCast(byte_off >> 3)) & 0x7f;
        self.emit(0xa980_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
    }

    pub inline fn ldp64Post(self: *CodeBuf, rt1: u5, rt2: u5, rn: u5, byte_off: i32) void {
        const imm7: u32 = @as(u32, @bitCast(byte_off >> 3)) & 0x7f;
        self.emit(0xa8c0_0000 | (imm7 << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | rt1);
    }

    // ---- NZCV system register transfer --------------------------------------

    pub inline fn mrsNzcv(self: *CodeBuf, rd: u5) void {
        self.emit(0xd53b_4200 | @as(u32, rd));
    }

    pub inline fn msrNzcv(self: *CodeBuf, rt: u5) void {
        self.emit(0xd51b_4200 | @as(u32, rt));
    }

    // ---- Branches & patching ------------------------------------------------

    pub inline fn bRel(self: *CodeBuf, rel_words: i32) void {
        const imm26: u32 = @as(u32, @bitCast(rel_words)) & 0x03ff_ffff;
        self.emit(0x1400_0000 | imm26);
    }

    pub inline fn blRel(self: *CodeBuf, rel_words: i32) void {
        const imm26: u32 = @as(u32, @bitCast(rel_words)) & 0x03ff_ffff;
        self.emit(0x9400_0000 | imm26);
    }

    pub inline fn bCondRel(self: *CodeBuf, cond: u4, rel_words: i32) void {
        const imm19: u32 = @as(u32, @bitCast(rel_words)) & 0x7_ffff;
        self.emit(0x5400_0000 | (imm19 << 5) | cond);
    }

    pub inline fn cbz64(self: *CodeBuf, rt: u5, rel_words: i32) void {
        const imm19: u32 = @as(u32, @bitCast(rel_words)) & 0x7_ffff;
        self.emit(0xb400_0000 | (imm19 << 5) | rt);
    }

    pub inline fn cbnz64(self: *CodeBuf, rt: u5, rel_words: i32) void {
        const imm19: u32 = @as(u32, @bitCast(rel_words)) & 0x7_ffff;
        self.emit(0xb500_0000 | (imm19 << 5) | rt);
    }

    pub inline fn cbz32(self: *CodeBuf, rt: u5, rel_words: i32) void {
        const imm19: u32 = @as(u32, @bitCast(rel_words)) & 0x7_ffff;
        self.emit(0x3400_0000 | (imm19 << 5) | rt);
    }

    pub inline fn cbnz32(self: *CodeBuf, rt: u5, rel_words: i32) void {
        const imm19: u32 = @as(u32, @bitCast(rel_words)) & 0x7_ffff;
        self.emit(0x3500_0000 | (imm19 << 5) | rt);
    }

    pub inline fn tbz(self: *CodeBuf, rt: u5, bit: u6, rel_words: i32) void {
        const b5: u32 = @as(u32, bit >> 5) << 31;
        const b40: u32 = @as(u32, bit & 31) << 19;
        const imm14: u32 = @as(u32, @bitCast(rel_words)) & 0x3fff;
        self.emit(0x3600_0000 | b5 | b40 | (imm14 << 5) | rt);
    }

    pub inline fn tbnz(self: *CodeBuf, rt: u5, bit: u6, rel_words: i32) void {
        const b5: u32 = @as(u32, bit >> 5) << 31;
        const b40: u32 = @as(u32, bit & 31) << 19;
        const imm14: u32 = @as(u32, @bitCast(rel_words)) & 0x3fff;
        self.emit(0x3700_0000 | b5 | b40 | (imm14 << 5) | rt);
    }

    pub fn patchB(self: *CodeBuf, at: usize, target: usize) void {
        if (at >= self.cap) return;
        const delta: i32 = @intCast(@as(isize, @intCast(target)) - @as(isize, @intCast(at)));
        self.words[at] = (self.words[at] & 0xfc00_0000) | (@as(u32, @bitCast(delta)) & 0x03ff_ffff);
    }

    pub fn patchImm19(self: *CodeBuf, at: usize, target: usize) void {
        if (at >= self.cap) return;
        const delta: i32 = @intCast(@as(isize, @intCast(target)) - @as(isize, @intCast(at)));
        self.words[at] = (self.words[at] & 0xff00_001f) | ((@as(u32, @bitCast(delta)) & 0x7_ffff) << 5);
    }

    pub fn patchImm14(self: *CodeBuf, at: usize, target: usize) void {
        if (at >= self.cap) return;
        const delta: i32 = @intCast(@as(isize, @intCast(target)) - @as(isize, @intCast(at)));
        self.words[at] = (self.words[at] & 0xfff8_001f) | ((@as(u32, @bitCast(delta)) & 0x3fff) << 5);
    }
};
