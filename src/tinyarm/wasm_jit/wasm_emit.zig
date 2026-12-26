//! Low-level WebAssembly 32-bit binary encoder for TinyARM's browser JIT.
//!
//! Emits complete standalone Wasm modules that import only:
//!   - `e.m`: shared linear `WebAssembly.Memory` (memory 0)
//!   - `e.t`: `__indirect_function_table` (table 0, funcref)
//! and export a single entry function `f(cpu: i32, mem: i32, jit: i32, budget: i32) -> i32`.
//!
//! Every helper callback (`step_one`, `load_slow`, `store_slow`, `ld128_slow`,
//! `st128_slow`, `dc_zva_slow`) lives in table 0 at its Zig `@intFromPtr` index,
//! so compiled regions call helpers via `call_indirect` and chain to other
//! compiled regions via `return_call_indirect` with zero extra imports.
const std = @import("std");

pub const ValType = enum(u8) {
    i32 = 0x7f,
    i64 = 0x7e,
    f32 = 0x7d,
    f64 = 0x7c,
    v128 = 0x7b,
};

pub const BlockType = enum(u8) {
    void = 0x40,
    i32 = 0x7f,
    i64 = 0x7e,
    f32 = 0x7d,
    f64 = 0x7c,
    v128 = 0x7b,
};

/// Function type indices declared in every emitted JIT module's Type section.
pub const TypeIdx = struct {
    /// (cpu: i32, mem: i32, jit: i32, budget: i32) -> i32
    pub const region: u32 = 0;
    /// (cpu: i32, mem: i32, pc: i64, insn: i32) -> i32  (stepOne / sys / exotic)
    pub const step_one: u32 = 1;
    /// (cpu: i32, mem: i32, jit: i32, addr: i64, meta: i32) -> i64  (load slow)
    pub const load_slow: u32 = 2;
    /// (cpu: i32, mem: i32, jit: i32, addr: i64, val: i64, meta: i32) -> i32  (store slow)
    pub const store_slow: u32 = 3;
    /// (cpu: i32, mem: i32, jit: i32, addr: i64, ptr: i32, meta: i32) -> i32  (load/store 128 slow)
    pub const mem128_slow: u32 = 4;
    /// (cpu: i32, mem: i32, jit: i32, addr: i64) -> i32  (dc zva slow)
    pub const dc_zva: u32 = 5;
    /// (cpu: i32, mem: i32, jit: i32, addr: i64, is_write: i32) -> i32  (fill SoftTLB)
    pub const fill_tlb: u32 = 6;
    /// (cpu: i32, insn: i32) -> ()  (AES / SHA1 / SHA256 / FRECPE fast helper)
    pub const crypto: u32 = 7;
    /// (cpu: i32) -> i64  (read CNTVCT_EL0 / CNTPCT_EL0 without spilling)
    pub const read_u64: u32 = 8;
};

pub const Buf = struct {
    data: []u8,
    len: usize = 0,
    overflow: bool = false,
    nest: u32 = 0,
    /// Where the marked branches are: the offset of each in `data`, and in the top bit
    /// whether it is likely taken. Empty: no marks. In rising order.
    hints: []u32 = &.{},
    hint_count: usize = 0,

    pub fn init(storage: []u8) Buf {
        return .{ .data = storage, .len = 0, .overflow = false, .nest = 0 };
    }

    pub fn slice(self: *const Buf) []const u8 {
        return self.data[0..self.len];
    }

    pub inline fn byte(self: *Buf, b: u8) void {
        if (self.len < self.data.len) {
            self.data[self.len] = b;
            self.len += 1;
        } else {
            self.overflow = true;
        }
    }

    pub inline fn bytes(self: *Buf, src: []const u8) void {
        if (self.len + src.len <= self.data.len) {
            @memcpy(self.data[self.len .. self.len + src.len], src);
            self.len += src.len;
        } else {
            self.overflow = true;
        }
    }

    pub fn u32Leb(self: *Buf, val: u32) void {
        var v = val;
        while (true) {
            var b: u8 = @truncate(v & 0x7f);
            v >>= 7;
            if (v != 0) b |= 0x80;
            self.byte(b);
            if (v == 0) break;
        }
    }

    pub fn i32Leb(self: *Buf, val: i32) void {
        var v = val;
        while (true) {
            const b: u8 = @truncate(@as(u32, @bitCast(v)) & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            self.byte(if (done) b else b | 0x80);
            if (done) break;
        }
    }

    pub fn i64Leb(self: *Buf, val: i64) void {
        var v = val;
        while (true) {
            const b: u8 = @truncate(@as(u64, @bitCast(v)) & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            self.byte(if (done) b else b | 0x80);
            if (done) break;
        }
    }

    pub inline fn f32Lit(self: *Buf, v: f32) void {
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, @bitCast(v), .little);
        self.bytes(&tmp);
    }

    pub inline fn f64Lit(self: *Buf, v: f64) void {
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, @bitCast(v), .little);
        self.bytes(&tmp);
    }

    pub fn str(self: *Buf, s: []const u8) void {
        self.u32Leb(@intCast(s.len));
        self.bytes(s);
    }

    /// Emits a section with a 4-byte fixed LEB128 length placeholder patched by `endSection`.
    pub fn beginSection(self: *Buf, id: u8) usize {
        self.byte(id);
        const pos = self.len;
        self.bytes(&.{ 0x80, 0x80, 0x80, 0x80, 0x00 });
        return pos;
    }

    pub fn endSection(self: *Buf, len_pos: usize) void {
        if (self.overflow) return;
        const size: u32 = @intCast(self.len - (len_pos + 5));
        self.patchU32Leb5(len_pos, size);
    }

    pub fn patchU32Leb5(self: *Buf, pos: usize, val: u32) void {
        if (pos + 5 > self.data.len) {
            self.overflow = true;
            return;
        }
        var v = val;
        inline for (0..4) |i| {
            self.data[pos + i] = @as(u8, @truncate(v & 0x7f)) | 0x80;
            v >>= 7;
        }
        self.data[pos + 4] = @truncate(v & 0x7f);
    }

    // ---- Control flow -------------------------------------------------------

    pub inline fn unreachable_(self: *Buf) void { self.byte(0x00); }
    pub inline fn nop(self: *Buf) void { self.byte(0x01); }
    pub inline fn block(self: *Buf, bt: BlockType) void { self.byte(0x02); self.byte(@intFromEnum(bt)); self.nest += 1; }
    pub inline fn loop(self: *Buf, bt: BlockType) void { self.byte(0x03); self.byte(@intFromEnum(bt)); self.nest += 1; }
    pub inline fn if_(self: *Buf, bt: BlockType) void { self.byte(0x04); self.byte(@intFromEnum(bt)); self.nest += 1; }
    pub inline fn else_(self: *Buf) void { self.byte(0x05); }
    /// `if` and `br_if` whose condition is nearly always true (`Hot`) or false (`Cold`). An engine
    /// that reads `metadata.code.branch_hint` moves the rare side out of the way.
    pub fn ifHot(self: *Buf, bt: BlockType) void { self.hint(true); self.if_(bt); }
    pub fn ifCold(self: *Buf, bt: BlockType) void { self.hint(false); self.if_(bt); }
    pub fn brIfHot(self: *Buf, depth: u32) void { self.hint(true); self.brIf(depth); }
    pub fn brIfCold(self: *Buf, depth: u32) void { self.hint(false); self.brIf(depth); }
    fn hint(self: *Buf, likely: bool) void {
        if (self.hint_count >= self.hints.len) return;
        self.hints[self.hint_count] = @as(u32, @intCast(self.len)) | (@as(u32, @intFromBool(likely)) << 31);
        self.hint_count += 1;
    }
    pub inline fn end(self: *Buf) void {
        self.byte(0x0b);
        if (self.nest > 0) self.nest -= 1;
    }
    pub inline fn br(self: *Buf, depth: u32) void { self.byte(0x0c); self.u32Leb(depth); }
    pub inline fn brIf(self: *Buf, depth: u32) void { self.byte(0x0d); self.u32Leb(depth); }
    pub fn brTable(self: *Buf, targets: []const u32, default_target: u32) void {
        self.byte(0x0e);
        self.u32Leb(@intCast(targets.len));
        for (targets) |t| self.u32Leb(t);
        self.u32Leb(default_target);
    }
    pub inline fn return_(self: *Buf) void { self.byte(0x0f); }
    pub inline fn call(self: *Buf, func_idx: u32) void {
        self.byte(0x10);
        self.u32Leb(func_idx);
    }
    pub inline fn callIndirect(self: *Buf, type_idx: u32) void {
        self.byte(0x11);
        self.u32Leb(type_idx);
        self.byte(0x00); // table 0
    }
    pub inline fn returnCall(self: *Buf, func_idx: u32) void {
        self.byte(0x12);
        self.u32Leb(func_idx);
    }
    pub inline fn returnCallIndirect(self: *Buf, type_idx: u32) void {
        self.byte(0x13);
        self.u32Leb(type_idx);
        self.byte(0x00); // table 0
    }
    pub inline fn drop(self: *Buf) void { self.byte(0x1a); }
    pub inline fn select(self: *Buf) void { self.byte(0x1b); }

    // ---- Locals -------------------------------------------------------------

    pub inline fn localGet(self: *Buf, idx: u32) void { self.byte(0x20); self.u32Leb(idx); }
    pub inline fn localSet(self: *Buf, idx: u32) void { self.byte(0x21); self.u32Leb(idx); }
    pub inline fn localTee(self: *Buf, idx: u32) void { self.byte(0x22); self.u32Leb(idx); }

    // ---- Memory loads / stores ----------------------------------------------

    inline fn memArg(self: *Buf, align_log2: u32, offset: u32) void {
        @setEvalBranchQuota(100_000);
        self.u32Leb(align_log2);
        self.u32Leb(offset);
    }

    pub inline fn i32Load(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x28); self.memArg(align_log2, offset); }
    pub inline fn i64Load(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x29); self.memArg(align_log2, offset); }
    pub inline fn f32Load(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x2a); self.memArg(align_log2, offset); }
    pub inline fn f64Load(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x2b); self.memArg(align_log2, offset); }
    pub inline fn i32Load8S(self: *Buf, offset: u32) void { self.byte(0x2c); self.memArg(0, offset); }
    pub inline fn i32Load8U(self: *Buf, offset: u32) void { self.byte(0x2d); self.memArg(0, offset); }
    pub inline fn i32Load16S(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x2e); self.memArg(align_log2, offset); }
    pub inline fn i32Load16U(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x2f); self.memArg(align_log2, offset); }
    pub inline fn i64Load8S(self: *Buf, offset: u32) void { self.byte(0x30); self.memArg(0, offset); }
    pub inline fn i64Load8U(self: *Buf, offset: u32) void { self.byte(0x31); self.memArg(0, offset); }
    pub inline fn i64Load16S(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x32); self.memArg(align_log2, offset); }
    pub inline fn i64Load16U(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x33); self.memArg(align_log2, offset); }
    pub inline fn i64Load32S(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x34); self.memArg(align_log2, offset); }
    pub inline fn i64Load32U(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x35); self.memArg(align_log2, offset); }

    pub inline fn i32Store(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x36); self.memArg(align_log2, offset); }
    pub inline fn i64Store(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x37); self.memArg(align_log2, offset); }
    pub inline fn f32Store(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x38); self.memArg(align_log2, offset); }
    pub inline fn f64Store(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x39); self.memArg(align_log2, offset); }
    pub inline fn i32Store8(self: *Buf, offset: u32) void { self.byte(0x3a); self.memArg(0, offset); }
    pub inline fn i32Store16(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x3b); self.memArg(align_log2, offset); }
    pub inline fn i64Store8(self: *Buf, offset: u32) void { self.byte(0x3c); self.memArg(0, offset); }
    pub inline fn i64Store16(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x3d); self.memArg(align_log2, offset); }
    pub inline fn i64Store32(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0x3e); self.memArg(align_log2, offset); }

    pub inline fn memoryFill(self: *Buf) void {
        self.byte(0xfc);
        self.u32Leb(11);
        self.byte(0x00);
    }

    // ---- Constants ----------------------------------------------------------

    pub inline fn i32Const(self: *Buf, v: i32) void { self.byte(0x41); self.i32Leb(v); }
    pub inline fn u32Const(self: *Buf, v: u32) void { self.byte(0x41); self.i32Leb(@bitCast(v)); }
    pub inline fn i64Const(self: *Buf, v: i64) void { self.byte(0x42); self.i64Leb(v); }
    pub inline fn u64Const(self: *Buf, v: u64) void { self.byte(0x42); self.i64Leb(@bitCast(v)); }
    pub inline fn f32Const(self: *Buf, v: f32) void { self.byte(0x43); self.f32Lit(v); }
    pub inline fn f64Const(self: *Buf, v: f64) void { self.byte(0x44); self.f64Lit(v); }

    // ---- i32 comparisons & ALU ----------------------------------------------

    pub inline fn i32Eqz(self: *Buf) void { self.byte(0x45); }
    pub inline fn i32Eq(self: *Buf) void { self.byte(0x46); }
    pub inline fn i32Ne(self: *Buf) void { self.byte(0x47); }
    pub inline fn i32LtS(self: *Buf) void { self.byte(0x48); }
    pub inline fn i32LtU(self: *Buf) void { self.byte(0x49); }
    pub inline fn i32GtS(self: *Buf) void { self.byte(0x4a); }
    pub inline fn i32GtU(self: *Buf) void { self.byte(0x4b); }
    pub inline fn i32LeS(self: *Buf) void { self.byte(0x4c); }
    pub inline fn i32LeU(self: *Buf) void { self.byte(0x4d); }
    pub inline fn i32GeS(self: *Buf) void { self.byte(0x4e); }
    pub inline fn i32GeU(self: *Buf) void { self.byte(0x4f); }

    pub inline fn i32Clz(self: *Buf) void { self.byte(0x67); }
    pub inline fn i32Ctz(self: *Buf) void { self.byte(0x68); }
    pub inline fn i32Popcnt(self: *Buf) void { self.byte(0x69); }
    pub inline fn i32Add(self: *Buf) void { self.byte(0x6a); }
    pub inline fn i32Sub(self: *Buf) void { self.byte(0x6b); }
    pub inline fn i32Mul(self: *Buf) void { self.byte(0x6c); }
    pub inline fn i32DivS(self: *Buf) void { self.byte(0x6d); }
    pub inline fn i32DivU(self: *Buf) void { self.byte(0x6e); }
    pub inline fn i32And(self: *Buf) void { self.byte(0x71); }
    pub inline fn i32Or(self: *Buf) void { self.byte(0x72); }
    pub inline fn i32Xor(self: *Buf) void { self.byte(0x73); }
    pub inline fn i32Shl(self: *Buf) void { self.byte(0x74); }
    pub inline fn i32ShrS(self: *Buf) void { self.byte(0x75); }
    pub inline fn i32ShrU(self: *Buf) void { self.byte(0x76); }
    pub inline fn i32Rotl(self: *Buf) void { self.byte(0x77); }
    pub inline fn i32Rotr(self: *Buf) void { self.byte(0x78); }

    // ---- i64 comparisons & ALU ----------------------------------------------

    pub inline fn i64Eqz(self: *Buf) void { self.byte(0x50); }
    pub inline fn i64Eq(self: *Buf) void { self.byte(0x51); }
    pub inline fn i64Ne(self: *Buf) void { self.byte(0x52); }
    pub inline fn i64LtS(self: *Buf) void { self.byte(0x53); }
    pub inline fn i64LtU(self: *Buf) void { self.byte(0x54); }
    pub inline fn i64GtS(self: *Buf) void { self.byte(0x55); }
    pub inline fn i64GtU(self: *Buf) void { self.byte(0x56); }
    pub inline fn i64LeS(self: *Buf) void { self.byte(0x57); }
    pub inline fn i64LeU(self: *Buf) void { self.byte(0x58); }
    pub inline fn i64GeS(self: *Buf) void { self.byte(0x59); }
    pub inline fn i64GeU(self: *Buf) void { self.byte(0x5a); }

    pub inline fn i64Clz(self: *Buf) void { self.byte(0x79); }
    pub inline fn i64Ctz(self: *Buf) void { self.byte(0x7a); }
    pub inline fn i64Popcnt(self: *Buf) void { self.byte(0x7b); }
    pub inline fn i64Add(self: *Buf) void { self.byte(0x7c); }
    pub inline fn i64Sub(self: *Buf) void { self.byte(0x7d); }
    pub inline fn i64Mul(self: *Buf) void { self.byte(0x7e); }
    pub inline fn i64DivS(self: *Buf) void { self.byte(0x7f); }
    pub inline fn i64DivU(self: *Buf) void { self.byte(0x80); }
    pub inline fn i64And(self: *Buf) void { self.byte(0x83); }
    pub inline fn i64Or(self: *Buf) void { self.byte(0x84); }
    pub inline fn i64Xor(self: *Buf) void { self.byte(0x85); }
    pub inline fn i64Shl(self: *Buf) void { self.byte(0x86); }
    pub inline fn i64ShrS(self: *Buf) void { self.byte(0x87); }
    pub inline fn i64ShrU(self: *Buf) void { self.byte(0x88); }
    pub inline fn i64Rotl(self: *Buf) void { self.byte(0x89); }
    pub inline fn i64Rotr(self: *Buf) void { self.byte(0x8a); }

    // ---- f32 / f64 ----------------------------------------------------------

    pub const FloatCmp = enum(u8) { eq, ne, lt, gt, le, ge };
    pub inline fn fcmp(self: *Buf, op: FloatCmp, is_f64: bool) void { self.byte(@as(u8, if (is_f64) 0x61 else 0x5b) + @intFromEnum(op)); }
    pub inline fn f32Eq(self: *Buf) void { self.byte(0x5b); }
    pub inline fn f32Ne(self: *Buf) void { self.byte(0x5c); }
    pub inline fn f32Lt(self: *Buf) void { self.byte(0x5d); }
    pub inline fn f32Gt(self: *Buf) void { self.byte(0x5e); }
    pub inline fn f32Le(self: *Buf) void { self.byte(0x5f); }
    pub inline fn f32Ge(self: *Buf) void { self.byte(0x60); }
    pub inline fn f64Eq(self: *Buf) void { self.byte(0x61); }
    pub inline fn f64Ne(self: *Buf) void { self.byte(0x62); }
    pub inline fn f64Lt(self: *Buf) void { self.byte(0x63); }
    pub inline fn f64Gt(self: *Buf) void { self.byte(0x64); }
    pub inline fn f64Le(self: *Buf) void { self.byte(0x65); }
    pub inline fn f64Ge(self: *Buf) void { self.byte(0x66); }

    pub inline fn f32Abs(self: *Buf) void { self.byte(0x8b); }
    pub inline fn f32Neg(self: *Buf) void { self.byte(0x8c); }
    pub inline fn f32Ceil(self: *Buf) void { self.byte(0x8d); }
    pub inline fn f32Floor(self: *Buf) void { self.byte(0x8e); }
    pub inline fn f32Trunc(self: *Buf) void { self.byte(0x8f); }
    pub inline fn f32Nearest(self: *Buf) void { self.byte(0x90); }
    pub inline fn f32Sqrt(self: *Buf) void { self.byte(0x91); }
    pub inline fn f32Add(self: *Buf) void { self.byte(0x92); }
    pub inline fn f32Sub(self: *Buf) void { self.byte(0x93); }
    pub inline fn f32Mul(self: *Buf) void { self.byte(0x94); }
    pub inline fn f32Div(self: *Buf) void { self.byte(0x95); }
    pub inline fn f32Copysign(self: *Buf) void { self.byte(0x98); }

    pub inline fn f64Abs(self: *Buf) void { self.byte(0x99); }
    pub inline fn f64Neg(self: *Buf) void { self.byte(0x9a); }
    pub inline fn f64Ceil(self: *Buf) void { self.byte(0x9b); }
    pub inline fn f64Floor(self: *Buf) void { self.byte(0x9c); }
    pub inline fn f64Trunc(self: *Buf) void { self.byte(0x9d); }
    pub inline fn f64Nearest(self: *Buf) void { self.byte(0x9e); }
    pub inline fn f64Sqrt(self: *Buf) void { self.byte(0x9f); }
    pub inline fn f64Add(self: *Buf) void { self.byte(0xa0); }
    pub inline fn f64Sub(self: *Buf) void { self.byte(0xa1); }
    pub inline fn f64Mul(self: *Buf) void { self.byte(0xa2); }
    pub inline fn f64Div(self: *Buf) void { self.byte(0xa3); }
    pub inline fn f64Copysign(self: *Buf) void { self.byte(0xa6); }

    // ---- Conversions & reinterprets -----------------------------------------

    pub inline fn i32WrapI64(self: *Buf) void { self.byte(0xa7); }
    pub inline fn i64TruncF64S(self: *Buf) void { self.byte(0xb0); }
    pub inline fn i64ExtendI32S(self: *Buf) void { self.byte(0xac); }
    pub inline fn i64ExtendI32U(self: *Buf) void { self.byte(0xad); }
    pub inline fn f32ConvertI32S(self: *Buf) void { self.byte(0xb2); }
    pub inline fn f32ConvertI32U(self: *Buf) void { self.byte(0xb3); }
    pub inline fn f32ConvertI64S(self: *Buf) void { self.byte(0xb4); }
    pub inline fn f32ConvertI64U(self: *Buf) void { self.byte(0xb5); }
    pub inline fn f32DemoteF64(self: *Buf) void { self.byte(0xb6); }
    pub inline fn f64ConvertI32S(self: *Buf) void { self.byte(0xb7); }
    pub inline fn f64ConvertI32U(self: *Buf) void { self.byte(0xb8); }
    pub inline fn f64ConvertI64S(self: *Buf) void { self.byte(0xb9); }
    pub inline fn f64ConvertI64U(self: *Buf) void { self.byte(0xba); }
    pub inline fn f64PromoteF32(self: *Buf) void { self.byte(0xbb); }
    pub inline fn i32ReinterpretF32(self: *Buf) void { self.byte(0xbc); }
    pub inline fn i64ReinterpretF64(self: *Buf) void { self.byte(0xbd); }
    pub inline fn f32ReinterpretI32(self: *Buf) void { self.byte(0xbe); }
    pub inline fn f64ReinterpretI64(self: *Buf) void { self.byte(0xbf); }

    pub inline fn i32Extend8S(self: *Buf) void { self.byte(0xc0); }
    pub inline fn memoryCopy(self: *Buf) void {
        self.byte(0xfc);
        self.byte(0x0a);
        self.byte(0x00);
        self.byte(0x00);
    }
    pub inline fn i32Extend16S(self: *Buf) void { self.byte(0xc1); }
    pub inline fn i64Extend8S(self: *Buf) void { self.byte(0xc2); }
    pub inline fn i64Extend16S(self: *Buf) void { self.byte(0xc3); }
    pub inline fn i64Extend32S(self: *Buf) void { self.byte(0xc4); }

    // Nontrapping saturating float-to-int (0xfc 0..7)
    pub inline fn i32TruncSatF32S(self: *Buf) void { self.byte(0xfc); self.u32Leb(0); }
    pub inline fn i32TruncSatF32U(self: *Buf) void { self.byte(0xfc); self.u32Leb(1); }
    pub inline fn i32TruncSatF64S(self: *Buf) void { self.byte(0xfc); self.u32Leb(2); }
    pub inline fn i32TruncSatF64U(self: *Buf) void { self.byte(0xfc); self.u32Leb(3); }
    pub inline fn i64TruncSatF32S(self: *Buf) void { self.byte(0xfc); self.u32Leb(4); }
    pub inline fn i64TruncSatF32U(self: *Buf) void { self.byte(0xfc); self.u32Leb(5); }
    pub inline fn i64TruncSatF64S(self: *Buf) void { self.byte(0xfc); self.u32Leb(6); }
    pub inline fn i64TruncSatF64U(self: *Buf) void { self.byte(0xfc); self.u32Leb(7); }

    // Wide arithmetic (0xfc 0x15/0x16 -> i64.mul_wide_s/u -> (lo: i64, hi: i64))
    pub inline fn i64MulWideS(self: *Buf) void { self.byte(0xfc); self.u32Leb(0x15); }
    pub inline fn i64MulWideU(self: *Buf) void { self.byte(0xfc); self.u32Leb(0x16); }

    // ---- Atomics (0xfe) -----------------------------------------------------

    pub inline fn atomicFence(self: *Buf) void { self.byte(0xfe); self.byte(0x03); self.byte(0x00); }
    pub inline fn i32AtomicLoad(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x10); self.memArg(align_log2, offset); }
    pub inline fn i64AtomicLoad(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x11); self.memArg(align_log2, offset); }
    pub inline fn i32AtomicLoad8U(self: *Buf, offset: u32) void { self.byte(0xfe); self.byte(0x12); self.memArg(0, offset); }
    pub inline fn i32AtomicLoad16U(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x13); self.memArg(align_log2, offset); }
    pub inline fn i64AtomicLoad8U(self: *Buf, offset: u32) void { self.byte(0xfe); self.byte(0x14); self.memArg(0, offset); }
    pub inline fn i64AtomicLoad16U(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x15); self.memArg(align_log2, offset); }
    pub inline fn i64AtomicLoad32U(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x16); self.memArg(align_log2, offset); }

    pub inline fn i32AtomicStore(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x17); self.memArg(align_log2, offset); }
    pub inline fn i64AtomicStore(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x18); self.memArg(align_log2, offset); }
    pub inline fn i32AtomicStore8(self: *Buf, offset: u32) void { self.byte(0xfe); self.byte(0x19); self.memArg(0, offset); }
    pub inline fn i32AtomicStore16(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x1a); self.memArg(align_log2, offset); }
    pub inline fn i64AtomicStore8(self: *Buf, offset: u32) void { self.byte(0xfe); self.byte(0x1b); self.memArg(0, offset); }
    pub inline fn i64AtomicStore16(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x1c); self.memArg(align_log2, offset); }
    pub inline fn i64AtomicStore32(self: *Buf, align_log2: u32, offset: u32) void { self.byte(0xfe); self.byte(0x1d); self.memArg(align_log2, offset); }

    /// Atomic RMW opcode helper: subop e.g. 0x1e=i32.add, 0x1f=i64.add, 0x2c=i32.and, 0x2d=i64.and,
    /// 0x33=i32.or, 0x34=i64.or, 0x3a=i32.xor, 0x3b=i64.xor, 0x41=i32.xchg, 0x42=i64.xchg,
    /// 0x48=i32.cmpxchg, 0x49=i64.cmpxchg.
    pub inline fn atomicRmw(self: *Buf, subop: u8, align_log2: u32, offset: u32) void {
        self.byte(0xfe);
        self.byte(subop);
        self.memArg(align_log2, offset);
    }

    // ---- SIMD128 (0xfd) -----------------------------------------------------

    pub inline fn simdOp(self: *Buf, op: u32) void {
        self.byte(0xfd);
        self.u32Leb(op);
    }

    pub inline fn v128Load(self: *Buf, align_log2: u32, offset: u32) void {
        self.simdOp(0);
        self.memArg(align_log2, offset);
    }

    pub inline fn v128LoadSplat(self: *Buf, size_log2: u2, align_log2: u32, offset: u32) void {
        self.simdOp(0x07 + @as(u32, size_log2));
        self.memArg(align_log2, offset);
    }

    pub inline fn v128Load32Zero(self: *Buf, align_log2: u32, offset: u32) void {
        self.simdOp(0x5c);
        self.memArg(align_log2, offset);
    }

    pub inline fn v128Load64Zero(self: *Buf, align_log2: u32, offset: u32) void {
        self.simdOp(0x5d);
        self.memArg(align_log2, offset);
    }

    pub inline fn v128Store(self: *Buf, align_log2: u32, offset: u32) void {
        self.simdOp(11);
        self.memArg(align_log2, offset);
    }

    pub inline fn v128LoadLane(self: *Buf, size_log2: u2, align_log2: u32, offset: u32, lane: u8) void {
        self.simdOp(0x54 + @as(u32, size_log2));
        self.memArg(align_log2, offset);
        self.byte(lane);
    }

    pub inline fn v128StoreLane(self: *Buf, size_log2: u2, align_log2: u32, offset: u32, lane: u8) void {
        self.simdOp(0x58 + @as(u32, size_log2));
        self.memArg(align_log2, offset);
        self.byte(lane);
    }

    pub inline fn v128Const(self: *Buf, lo: u64, hi: u64) void {
        self.simdOp(12);
        var tmp: [16]u8 = undefined;
        std.mem.writeInt(u64, tmp[0..8], lo, .little);
        std.mem.writeInt(u64, tmp[8..16], hi, .little);
        self.bytes(&tmp);
    }

    pub inline fn i8x16Shuffle(self: *Buf, lanes: [16]u8) void {
        self.simdOp(13);
        self.bytes(&lanes);
    }

    pub inline fn i8x16ExtractLaneS(self: *Buf, lane: u8) void { self.simdOp(0x15); self.byte(lane); }
    pub inline fn i8x16ExtractLaneU(self: *Buf, lane: u8) void { self.simdOp(0x16); self.byte(lane); }
    pub inline fn i8x16ReplaceLane(self: *Buf, lane: u8) void { self.simdOp(0x17); self.byte(lane); }
    pub inline fn i16x8ExtractLaneS(self: *Buf, lane: u8) void { self.simdOp(0x18); self.byte(lane); }
    pub inline fn i16x8ExtractLaneU(self: *Buf, lane: u8) void { self.simdOp(0x19); self.byte(lane); }
    pub inline fn i16x8ReplaceLane(self: *Buf, lane: u8) void { self.simdOp(0x1a); self.byte(lane); }
    pub inline fn i64x2ExtractLane(self: *Buf, lane: u8) void { self.simdOp(0x1d); self.byte(lane); }
    pub inline fn i64x2ReplaceLane(self: *Buf, lane: u8) void { self.simdOp(0x1e); self.byte(lane); }
    pub inline fn i32x4ExtractLane(self: *Buf, lane: u8) void { self.simdOp(0x1b); self.byte(lane); }
    pub inline fn i32x4ReplaceLane(self: *Buf, lane: u8) void { self.simdOp(0x1c); self.byte(lane); }
    pub inline fn f32x4ExtractLane(self: *Buf, lane: u8) void { self.simdOp(0x1f); self.byte(lane); }
    pub inline fn f32x4ReplaceLane(self: *Buf, lane: u8) void { self.simdOp(0x20); self.byte(lane); }
    pub inline fn f64x2ExtractLane(self: *Buf, lane: u8) void { self.simdOp(0x21); self.byte(lane); }
    pub inline fn f64x2ReplaceLane(self: *Buf, lane: u8) void { self.simdOp(0x22); self.byte(lane); }

    /// Emits the complete Wasm module header (magic/version, Type, Import,
    /// Function, Export sections) for `n_funcs >= 1` functions (all of type
    /// `TypeIdx.region`, function 0 exported as `"f"`) and opens the Code section.
    pub fn beginMultiModule(
        self: *Buf,
        shared_mem: bool,
        min_mem_pages: u32,
        max_mem_pages: u32,
        min_table_elems: u32,
        n_funcs: u32,
    ) usize {
        // Magic + version 1
        self.bytes(&.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

        // Section 1: Type (9 function types matching TypeIdx)
        const type_pos = self.beginSection(1);
        self.u32Leb(9);
        // type 0: (i32, i32, i32, i32) -> (i32)
        self.bytes(&.{ 0x60, 4, 0x7f, 0x7f, 0x7f, 0x7f, 1, 0x7f });
        // type 1: (i32, i32, i64, i32) -> (i32)
        self.bytes(&.{ 0x60, 4, 0x7f, 0x7f, 0x7e, 0x7f, 1, 0x7f });
        // type 2: (i32, i32, i32, i64, i32) -> (i64)
        self.bytes(&.{ 0x60, 5, 0x7f, 0x7f, 0x7f, 0x7e, 0x7f, 1, 0x7e });
        // type 3: (i32, i32, i32, i64, i64, i32) -> (i32)
        self.bytes(&.{ 0x60, 6, 0x7f, 0x7f, 0x7f, 0x7e, 0x7e, 0x7f, 1, 0x7f });
        // type 4: (i32, i32, i32, i64, i32, i32) -> (i32)
        self.bytes(&.{ 0x60, 6, 0x7f, 0x7f, 0x7f, 0x7e, 0x7f, 0x7f, 1, 0x7f });
        // type 5: (i32, i32, i32, i64) -> (i32)
        self.bytes(&.{ 0x60, 4, 0x7f, 0x7f, 0x7f, 0x7e, 1, 0x7f });
        // type 6: (i32, i32, i32, i64, i32) -> (i32)  (fill_tlb)
        self.bytes(&.{ 0x60, 5, 0x7f, 0x7f, 0x7f, 0x7e, 0x7f, 1, 0x7f });
        // type 7: (i32, i32) -> ()  (crypto / float_est)
        self.bytes(&.{ 0x60, 2, 0x7f, 0x7f, 0 });
        // type 8: (i32) -> (i64)  (read_u64 / cntvct)
        self.bytes(&.{ 0x60, 1, 0x7f, 1, 0x7e });
        self.endSection(type_pos);

        // Section 2: Import (`e.m` memory 0, `e.t` table 0)
        const imp_pos = self.beginSection(2);
        self.u32Leb(2);
        // Import 0: memory
        self.str("e");
        self.str("m");
        self.byte(0x02); // memory
        if (shared_mem) {
            self.byte(0x03); // has max + shared
            self.u32Leb(min_mem_pages);
            self.u32Leb(max_mem_pages);
        } else {
            self.byte(0x00); // min only
            self.u32Leb(min_mem_pages);
        }
        // Import 1: table (funcref, unbounded max)
        self.str("e");
        self.str("t");
        self.byte(0x01); // table
        self.byte(0x70); // funcref
        self.byte(0x00); // min only (no max)
        self.u32Leb(min_table_elems);
        self.endSection(imp_pos);

        // Section 3: Function (`n_funcs` functions of type `TypeIdx.region`)
        const fn_pos = self.beginSection(3);
        self.u32Leb(n_funcs);
        for (0..n_funcs) |_| self.u32Leb(TypeIdx.region);
        self.endSection(fn_pos);

        // Section 7: Export ("f" -> func 0)
        const exp_pos = self.beginSection(7);
        self.u32Leb(1);
        self.str("f");
        self.byte(0x00); // func
        self.u32Leb(0);
        self.endSection(exp_pos);

        // Section 10: Code (`n_funcs` bodies)
        const code_sec_pos = self.beginSection(10);
        self.u32Leb(n_funcs);
        return code_sec_pos;
    }

    /// Open a function body inside the Code section, declaring local groups in
    /// order: i32, i64, f32, f64, v128. Resets `self.nest = 0`.
    pub fn beginFuncBody(
        self: *Buf,
        n_i32_locals: u32,
        n_i64_locals: u32,
        n_f32_locals: u32,
        n_f64_locals: u32,
        n_v128_locals: u32,
    ) usize {
        return self.beginFuncBodyWithExtra(n_i32_locals, n_i64_locals, n_f32_locals, n_f64_locals, n_v128_locals, 0, 0);
    }

    /// Open a function body inside the Code section, declaring local groups in
    /// order: i32, i64, f32, f64, v128, optional trailing extra i32, optional trailing extra i64.
    pub fn beginFuncBodyWithExtra(
        self: *Buf,
        n_i32_locals: u32,
        n_i64_locals: u32,
        n_f32_locals: u32,
        n_f64_locals: u32,
        n_v128_locals: u32,
        n_extra_i32: u32,
        n_extra_i64: u32,
    ) usize {
        self.nest = 0;
        const body_len_pos = self.len;
        self.bytes(&.{ 0x80, 0x80, 0x80, 0x80, 0x00 });

        var groups: u32 = 0;
        if (n_i32_locals > 0) groups += 1;
        if (n_i64_locals > 0) groups += 1;
        if (n_f32_locals > 0) groups += 1;
        if (n_f64_locals > 0) groups += 1;
        if (n_v128_locals > 0) groups += 1;
        if (n_extra_i32 > 0) groups += 1;
        if (n_extra_i64 > 0) groups += 1;
        self.u32Leb(groups);
        if (n_i32_locals > 0) {
            self.u32Leb(n_i32_locals);
            self.byte(@intFromEnum(ValType.i32));
        }
        if (n_i64_locals > 0) {
            self.u32Leb(n_i64_locals);
            self.byte(@intFromEnum(ValType.i64));
        }
        if (n_f32_locals > 0) {
            self.u32Leb(n_f32_locals);
            self.byte(@intFromEnum(ValType.f32));
        }
        if (n_f64_locals > 0) {
            self.u32Leb(n_f64_locals);
            self.byte(@intFromEnum(ValType.f64));
        }
        if (n_v128_locals > 0) {
            self.u32Leb(n_v128_locals);
            self.byte(@intFromEnum(ValType.v128));
        }
        if (n_extra_i32 > 0) {
            self.u32Leb(n_extra_i32);
            self.byte(@intFromEnum(ValType.i32));
        }
        if (n_extra_i64 > 0) {
            self.u32Leb(n_extra_i64);
            self.byte(@intFromEnum(ValType.i64));
        }
        return body_len_pos;
    }

    pub fn endFuncBody(self: *Buf, body_len_pos: usize) void {
        self.byte(0x0b); // end of function body
        if (self.overflow) return;
        const body_size: u32 = @intCast(self.len - (body_len_pos + 5));
        self.patchU32Leb5(body_len_pos, body_size);
    }

    pub fn finishMultiModule(self: *Buf, code_sec_pos: usize) void {
        self.endSection(code_sec_pos);
        if (self.hint_count != 0 and !self.overflow) self.addBranchHints(code_sec_pos);
    }

    /// The section `name`, for profilers: all functions of the module get the same one.
    pub fn nameFunctions(self: *Buf, name: []const u8, n_funcs: u32) void {
        const sec_pos = self.beginSection(0);
        self.str("name");
        const sub_pos = self.beginSection(1);
        self.u32Leb(n_funcs);
        for (0..n_funcs) |func| {
            self.u32Leb(@intCast(func));
            self.str(name);
        }
        self.endSection(sub_pos);
        self.endSection(sec_pos);
    }

    /// Puts the section `metadata.code.branch_hint` in front of the Code section, where it must be.
    fn addBranchHints(self: *Buf, code_sec_pos: usize) void {
        const code_start = code_sec_pos - 1;
        const code_end = self.len;
        const hints = self.hints[0..self.hint_count];
        // The section is written behind the Code section, then the two change places.
        const sec_pos = self.beginSection(0);
        self.str("metadata.code.branch_hint");
        const n_funcs = self.data[code_sec_pos + 5]; // at most `max_clusters`: one byte
        std.debug.assert(n_funcs < 0x80);
        var with_hints: u8 = 0;
        const count_pos = self.len;
        self.byte(0);
        var body_len_pos: usize = code_sec_pos + 6;
        var h: usize = 0;
        for (0..n_funcs) |func| {
            const start = body_len_pos + 5;
            const end_ = start + self.readU32Leb5(body_len_pos);
            const first = h;
            while (h < hints.len and (hints[h] & 0x7fff_ffff) < end_) h += 1;
            if (h != first) {
                with_hints += 1;
                self.u32Leb(@intCast(func));
                self.u32Leb(@intCast(h - first));
                for (hints[first..h]) |mark| {
                    self.u32Leb(@intCast((mark & 0x7fff_ffff) - start));
                    self.bytes(&.{ 1, @truncate(mark >> 31) });
                }
            }
            body_len_pos = end_;
        }
        self.endSection(sec_pos);
        if (self.overflow) {
            // No room for the marks: the module is right without them.
            self.overflow = false;
            self.len = code_end;
            return;
        }
        self.data[count_pos] = with_hints;
        std.mem.rotate(u8, self.data[code_start..self.len], code_end - code_start);
    }

    fn readU32Leb5(self: *const Buf, pos: usize) u32 {
        var v: u32 = 0;
        inline for (0..5) |i| v |= @as(u32, self.data[pos + i] & 0x7f) << (7 * i);
        return v;
    }

    pub const ModuleFrame = struct {
        code_sec_pos: usize,
        body_len_pos: usize,
    };

    pub fn beginModule(
        self: *Buf,
        shared_mem: bool,
        min_mem_pages: u32,
        max_mem_pages: u32,
        min_table_elems: u32,
        n_i32_locals: u32,
        n_i64_locals: u32,
        n_f32_locals: u32,
        n_f64_locals: u32,
        n_v128_locals: u32,
    ) ModuleFrame {
        const code_sec_pos = self.beginMultiModule(shared_mem, min_mem_pages, max_mem_pages, min_table_elems, 1);
        const body_len_pos = self.beginFuncBody(n_i32_locals, n_i64_locals, n_f32_locals, n_f64_locals, n_v128_locals);
        return .{
            .code_sec_pos = code_sec_pos,
            .body_len_pos = body_len_pos,
        };
    }

    pub fn finishModule(self: *Buf, frame: ModuleFrame) void {
        self.endFuncBody(frame.body_len_pos);
        self.finishMultiModule(frame.code_sec_pos);
    }
};
