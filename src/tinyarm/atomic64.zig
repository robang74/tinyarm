//! 64-bit atomic operations that work on both 64-bit native targets and
//! multi-threaded `wasm32` (`+atomics`, where Zig's `@atomic*` builtins are
//! limited to `@bitSizeOf(usize)` = 32 bits even though WebAssembly provides
//! native lock-free `i64.atomic.*` instructions).
const std = @import("std");
const builtin = @import("builtin");

const use_wasm_i64_asm = builtin.target.cpu.arch == .wasm32 and !builtin.single_threaded;
const single_threaded_wasm = builtin.target.cpu.arch == .wasm32 and builtin.single_threaded;

pub const Value = extern struct {
    raw: u64 align(8),

    pub fn init(v: u64) Value {
        return .{ .raw = v };
    }

    pub inline fn load(self: *const Value, comptime order: std.builtin.AtomicOrder) u64 {
        return loadU64(&self.raw, order);
    }

    pub inline fn store(self: *Value, v: u64, comptime order: std.builtin.AtomicOrder) void {
        storeU64(&self.raw, v, order);
    }

    pub inline fn fetchAdd(self: *Value, operand: u64, comptime order: std.builtin.AtomicOrder) u64 {
        return rmwU64(&self.raw, .Add, operand, order);
    }

    pub inline fn fetchMax(self: *Value, operand: u64, comptime order: std.builtin.AtomicOrder) u64 {
        return rmwU64(&self.raw, .Max, operand, order);
    }

    pub inline fn swap(self: *Value, operand: u64, comptime order: std.builtin.AtomicOrder) u64 {
        return rmwU64(&self.raw, .Xchg, operand, order);
    }

    pub inline fn cmpxchgStrong(
        self: *Value,
        expected: u64,
        new_value: u64,
        comptime ok_order: std.builtin.AtomicOrder,
        comptime fail_order: std.builtin.AtomicOrder,
    ) ?u64 {
        return cmpxchgU64(&self.raw, expected, new_value, ok_order, fail_order);
    }
};

pub inline fn loadU64(ptr: *const u64, comptime order: std.builtin.AtomicOrder) u64 {
    if (comptime single_threaded_wasm) return ptr.*;
    if (comptime use_wasm_i64_asm) {
        return asm volatile (
            \\ local.get %[ptr]
            \\ i64.atomic.load 0
            \\ local.set %[ret]
            : [ret] "=r" (-> u64),
            : [ptr] "r" (ptr),
            : .{ .memory = true }
        );
    }
    return @atomicLoad(u64, ptr, order);
}

pub inline fn storeU64(ptr: *u64, val: u64, comptime order: std.builtin.AtomicOrder) void {
    if (comptime single_threaded_wasm) {
        ptr.* = val;
        return;
    }
    if (comptime use_wasm_i64_asm) {
        asm volatile (
            \\ local.get %[ptr]
            \\ local.get %[val]
            \\ i64.atomic.store 0
            :
            : [ptr] "r" (ptr),
              [val] "r" (val),
            : .{ .memory = true }
        );
        return;
    }
    @atomicStore(u64, ptr, val, order);
}

pub inline fn cmpxchgU64(
    ptr: *u64,
    expected: u64,
    new_value: u64,
    comptime ok_order: std.builtin.AtomicOrder,
    comptime fail_order: std.builtin.AtomicOrder,
) ?u64 {
    if (comptime single_threaded_wasm) {
        const cur = ptr.*;
        if (cur == expected) {
            ptr.* = new_value;
            return null;
        }
        return cur;
    }
    if (comptime use_wasm_i64_asm) {
        const prev = asm volatile (
            \\ local.get %[ptr]
            \\ local.get %[exp]
            \\ local.get %[val]
            \\ i64.atomic.rmw.cmpxchg 0
            \\ local.set %[ret]
            : [ret] "=r" (-> u64),
            : [ptr] "r" (ptr),
              [exp] "r" (expected),
              [val] "r" (new_value),
            : .{ .memory = true }
        );
        return if (prev == expected) null else prev;
    }
    return @cmpxchgStrong(u64, ptr, expected, new_value, ok_order, fail_order);
}

pub inline fn rmwU64(ptr: *u64, comptime op: std.builtin.AtomicRmwOp, operand: u64, comptime order: std.builtin.AtomicOrder) u64 {
    if (comptime single_threaded_wasm) {
        const old = ptr.*;
        ptr.* = switch (op) {
            .Xchg => operand,
            .Add => old +% operand,
            .Sub => old -% operand,
            .And => old & operand,
            .Nand => ~(old & operand),
            .Or => old | operand,
            .Xor => old ^ operand,
            .Max => @max(old, operand),
            .Min => @min(old, operand),
        };
        return old;
    }
    if (comptime use_wasm_i64_asm) {
        return switch (op) {
            .Xchg => asm volatile (
                \\ local.get %[ptr]
                \\ local.get %[val]
                \\ i64.atomic.rmw.xchg 0
                \\ local.set %[ret]
                : [ret] "=r" (-> u64),
                : [ptr] "r" (ptr),
                  [val] "r" (operand),
                : .{ .memory = true }
            ),
            .Add => asm volatile (
                \\ local.get %[ptr]
                \\ local.get %[val]
                \\ i64.atomic.rmw.add 0
                \\ local.set %[ret]
                : [ret] "=r" (-> u64),
                : [ptr] "r" (ptr),
                  [val] "r" (operand),
                : .{ .memory = true }
            ),
            .Sub => asm volatile (
                \\ local.get %[ptr]
                \\ local.get %[val]
                \\ i64.atomic.rmw.sub 0
                \\ local.set %[ret]
                : [ret] "=r" (-> u64),
                : [ptr] "r" (ptr),
                  [val] "r" (operand),
                : .{ .memory = true }
            ),
            .And => asm volatile (
                \\ local.get %[ptr]
                \\ local.get %[val]
                \\ i64.atomic.rmw.and 0
                \\ local.set %[ret]
                : [ret] "=r" (-> u64),
                : [ptr] "r" (ptr),
                  [val] "r" (operand),
                : .{ .memory = true }
            ),
            .Or => asm volatile (
                \\ local.get %[ptr]
                \\ local.get %[val]
                \\ i64.atomic.rmw.or 0
                \\ local.set %[ret]
                : [ret] "=r" (-> u64),
                : [ptr] "r" (ptr),
                  [val] "r" (operand),
                : .{ .memory = true }
            ),
            .Xor => asm volatile (
                \\ local.get %[ptr]
                \\ local.get %[val]
                \\ i64.atomic.rmw.xor 0
                \\ local.set %[ret]
                : [ret] "=r" (-> u64),
                : [ptr] "r" (ptr),
                  [val] "r" (operand),
                : .{ .memory = true }
            ),
            .Nand, .Max, .Min => blk: {
                var cur = loadU64(ptr, .monotonic);
                while (true) {
                    const next = switch (op) {
                        .Nand => ~(cur & operand),
                        .Max => @max(cur, operand),
                        .Min => @min(cur, operand),
                        else => unreachable,
                    };
                    if (cmpxchgU64(ptr, cur, next, .seq_cst, .monotonic)) |prev| {
                        cur = prev;
                    } else break :blk cur;
                }
            },
        };
    }
    return @atomicRmw(u64, ptr, op, operand, order);
}

pub inline fn rmwI64(ptr: *i64, comptime op: std.builtin.AtomicRmwOp, operand: i64, comptime order: std.builtin.AtomicOrder) i64 {
    if (comptime !use_wasm_i64_asm and !single_threaded_wasm) {
        return @atomicRmw(i64, ptr, op, operand, order);
    }
    const uptr: *u64 = @ptrCast(ptr);
    var cur: i64 = @bitCast(loadU64(uptr, .monotonic));
    while (true) {
        const next: i64 = switch (op) {
            .Max => @max(cur, operand),
            .Min => @min(cur, operand),
            else => @compileError("use rmwU64 for non-signed ops"),
        };
        if (cmpxchgU64(uptr, @bitCast(cur), @bitCast(next), .seq_cst, .monotonic)) |prev| {
            cur = @bitCast(prev);
        } else return cur;
    }
}
