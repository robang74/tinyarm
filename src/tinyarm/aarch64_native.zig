//! Target-specific instruction selection for AArch64 hosts. These helpers
//! preserve the caller's portable fallback and target operations that would
//! otherwise expand into a lane-at-a-time interpreter.
const std = @import("std");
const builtin = @import("builtin");

pub const Permutation = enum { zip1, zip2, uzip1, uzip2, trn1, trn2 };
pub const Half = enum { low, high };
pub const Signedness = enum { unsigned, signed };

pub const CompareOperation = enum { sub, add };
pub const ArithmeticOperation = enum { sub, add, logical_and };
pub const BranchCondition = enum(u4) { eq = 0, ne = 1, hs = 2, lo = 3, mi = 4, pl = 5, vs = 6, vc = 7, hi = 8, ls = 9, ge = 10, lt = 11, gt = 12, le = 13, always = 14, nv = 15 };
pub const BranchOutcome = struct { taken: bool, nzcv: u32 };
pub const ArithmeticOutcome = struct { value: u64, taken: bool, nzcv: u32 };
pub const SelectOutcome = struct { value: u64, nzcv: u32 };

fn conditionName(comptime condition: BranchCondition) []const u8 {
    return switch (condition) {
        .eq => "eq",
        .ne => "ne",
        .hs => "hs",
        .lo => "lo",
        .mi => "mi",
        .pl => "pl",
        .vs => "vs",
        .vc => "vc",
        .hi => "hi",
        .ls => "ls",
        .ge => "ge",
        .lt => "lt",
        .gt => "gt",
        .le => "le",
        // AL and NV both mean "always" in AArch64.
        .always, .nv => "al",
    };
}

fn captureCondition(comptime condition: BranchCondition) []const u8 {
    // The CSET alias rejects AL and NV. Both architectural conditions are
    // always true here, and MOV preserves the flags read below.
    if (comptime condition == .always or condition == .nv) return "\nmov %[taken], #1";
    return "\ncset %[taken], " ++ conditionName(condition);
}

fn compareTyped(comptime operation: CompareOperation, comptime width: u8, comptime condition: BranchCondition, lhs: u64, rhs: u64) BranchOutcome {
    const Input = if (width == 32) u32 else u64;
    const a: Input = @truncate(lhs);
    const b: Input = @truncate(rhs);
    var flags: u64 = undefined;
    var taken: u32 = undefined;
    if (width == 32) {
        asm volatile ((if (operation == .sub) "cmp" else "cmn") ++ " %[lhs:w], %[rhs:w]" ++ captureCondition(condition) ++ "\nmrs %[flags], nzcv"
            : [flags] "=r" (flags),
              [taken] "=r" (taken),
            : [lhs] "r" (a),
              [rhs] "r" (b),
            : .{ .nzcv = true });
    } else {
        asm volatile ((if (operation == .sub) "cmp" else "cmn") ++ " %[lhs], %[rhs]" ++ captureCondition(condition) ++ "\nmrs %[flags], nzcv"
            : [flags] "=r" (flags),
              [taken] "=r" (taken),
            : [lhs] "r" (a),
              [rhs] "r" (b),
            : .{ .nzcv = true });
    }
    return .{ .taken = taken != 0, .nzcv = @truncate(flags) };
}

/// Consume a flag producer and its conditional branch inside one fused
/// assembly region. The branch decision is made before NZCV is materialized;
/// callers commit that state once, rather than repeating PSTATE work per flag.
pub inline fn compareAndBranch(operation: CompareOperation, comptime width: u8, condition: BranchCondition, lhs: u64, rhs: u64) ?BranchOutcome {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    if (comptime width != 32 and width != 64) return null;
    return switch (condition) {
        inline else => |condition_comptime| if (operation == .sub)
            compareTyped(.sub, width, condition_comptime, lhs, rhs)
        else
            compareTyped(.add, width, condition_comptime, lhs, rhs),
    };
}

fn selectTyped(comptime operation: CompareOperation, comptime compare_width: u8, comptime select_width: u8, comptime condition: BranchCondition, compare_lhs: u64, compare_rhs: u64, input_true: u64, input_false: u64) SelectOutcome {
    const CompareInput = if (compare_width == 32) u32 else u64;
    const SelectInput = if (select_width == 32) u32 else u64;
    const lhs: CompareInput = @truncate(compare_lhs);
    const rhs: CompareInput = @truncate(compare_rhs);
    const on_true: SelectInput = @truncate(input_true);
    const on_false: SelectInput = @truncate(input_false);
    var value: SelectInput = undefined;
    var flags: u64 = undefined;
    const compare_mnemonic = if (operation == .sub) "cmp" else "cmn";
    const compare_text = if (comptime compare_width == 32)
        compare_mnemonic ++ " %[lhs:w], %[rhs:w]"
    else
        compare_mnemonic ++ " %[lhs], %[rhs]";
    const condition_mnemonic = comptime conditionName(condition);
    const select_text = if (comptime condition == .always or condition == .nv)
        (if (comptime select_width == 32) "mov %[value:w], %[tval:w]" else "mov %[value], %[tval]")
    else if (comptime select_width == 32)
        "csel %[value:w], %[tval:w], %[fval:w], " ++ condition_mnemonic
    else
        "csel %[value], %[tval], %[fval], " ++ condition_mnemonic;
    asm volatile (compare_text ++ "\n" ++ select_text ++ "\nmrs %[flags], nzcv"
        : [value] "=&r" (value),
          [flags] "=r" (flags),
        : [lhs] "r" (lhs),
          [rhs] "r" (rhs),
          [tval] "r" (on_true),
          [fval] "r" (on_false),
        : .{ .nzcv = true });
    return .{ .value = value, .nzcv = @truncate(flags) };
}

/// A comparison and select have independent operand widths: for example
/// CMP Wn followed by CSEL Xd compares 32 bits but writes a full 64-bit value.
pub inline fn compareAndSelect(comptime operation: CompareOperation, comptime compare_width: u8, comptime select_width: u8, condition: BranchCondition, compare_lhs: u64, compare_rhs: u64, input_true: u64, input_false: u64) ?SelectOutcome {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    if (comptime compare_width != 32 and compare_width != 64) return null;
    if (comptime select_width != 32 and select_width != 64) return null;
    return switch (condition) {
        inline else => |condition_comptime| selectTyped(operation, compare_width, select_width, condition_comptime, compare_lhs, compare_rhs, input_true, input_false),
    };
}

fn referenceSelect(operation: CompareOperation, compare_width: u8, select_width: u8, condition: BranchCondition, compare_lhs: u64, compare_rhs: u64, input_true: u64, input_false: u64) SelectOutcome {
    const outcome = referenceCompare(operation, compare_width, condition, compare_lhs, compare_rhs);
    const mask: u64 = if (select_width == 32) std.math.maxInt(u32) else std.math.maxInt(u64);
    return .{ .value = (if (outcome.taken) input_true else input_false) & mask, .nzcv = outcome.nzcv };
}

fn arithmeticTyped(comptime operation: ArithmeticOperation, comptime width: u8, comptime condition: BranchCondition, lhs: u64, rhs: u64) ArithmeticOutcome {
    const Input = if (width == 32) u32 else u64;
    const a: Input = @truncate(lhs);
    const b: Input = @truncate(rhs);
    const operation_mnemonic = comptime switch (operation) {
        .sub => "subs",
        .add => "adds",
        .logical_and => "ands",
    };
    var value: Input = undefined;
    var flags: u64 = undefined;
    var taken: u32 = undefined;
    if (width == 32) {
        asm volatile (operation_mnemonic ++ " %[value:w], %[lhs:w], %[rhs:w]" ++ captureCondition(condition) ++ "\nmrs %[flags], nzcv"
            : [value] "=&r" (value),
              [flags] "=r" (flags),
              [taken] "=r" (taken),
            : [lhs] "r" (a),
              [rhs] "r" (b),
            : .{ .nzcv = true });
    } else {
        asm volatile (operation_mnemonic ++ " %[value], %[lhs], %[rhs]" ++ captureCondition(condition) ++ "\nmrs %[flags], nzcv"
            : [value] "=&r" (value),
              [flags] "=r" (flags),
              [taken] "=r" (taken),
            : [lhs] "r" (a),
              [rhs] "r" (b),
            : .{ .nzcv = true });
    }
    return .{ .value = value, .taken = taken != 0, .nzcv = @truncate(flags) };
}

/// An arithmetic/logical flag producer and its conditional branch. The value
/// preserves writes for SUBS/ADDS/ANDS, unlike compareAndBranch. All three
/// operations consume live host flags before committing NZCV to the guest.
pub inline fn arithmeticAndBranch(comptime operation: ArithmeticOperation, comptime width: u8, condition: BranchCondition, lhs: u64, rhs: u64) ?ArithmeticOutcome {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    if (comptime width != 32 and width != 64) return null;
    return switch (condition) {
        inline else => |condition_comptime| arithmeticTyped(operation, width, condition_comptime, lhs, rhs),
    };
}

fn referenceCondition(condition: BranchCondition, flags: u32) bool {
    const n = (flags & (1 << 31)) != 0;
    const z = (flags & (1 << 30)) != 0;
    const c = (flags & (1 << 29)) != 0;
    const v = (flags & (1 << 28)) != 0;
    return switch (condition) {
        .eq => z,
        .ne => !z,
        .hs => c,
        .lo => !c,
        .mi => n,
        .pl => !n,
        .vs => v,
        .vc => !v,
        .hi => c and !z,
        .ls => !c or z,
        .ge => n == v,
        .lt => n != v,
        .gt => !z and n == v,
        .le => z or n != v,
        .always, .nv => true,
    };
}

fn referenceArithmetic(operation: ArithmeticOperation, width: u8, condition: BranchCondition, lhs: u64, rhs: u64) ArithmeticOutcome {
    const mask: u64 = if (width == 32) std.math.maxInt(u32) else std.math.maxInt(u64);
    const a = lhs & mask;
    const b = rhs & mask;
    const value = switch (operation) {
        .sub => (a -% b) & mask,
        .add => (a +% b) & mask,
        .logical_and => a & b,
    };
    const outcome = switch (operation) {
        .sub, .add => referenceCompare(if (operation == .sub) .sub else .add, width, condition, a, b),
        .logical_and => blk: {
            const sign_shift: u6 = @intCast(width - 1);
            const flags = (if ((value & (@as(u64, 1) << sign_shift)) != 0) @as(u32, 1 << 31) else 0) | (if (value == 0) @as(u32, 1 << 30) else 0);
            break :blk BranchOutcome{ .nzcv = flags, .taken = referenceCondition(condition, flags) };
        },
    };
    return .{ .value = value, .taken = outcome.taken, .nzcv = outcome.nzcv };
}

fn referenceCompare(operation: CompareOperation, width: u8, condition: BranchCondition, input_lhs: u64, input_rhs: u64) BranchOutcome {
    const mask: u128 = if (width == 32) std.math.maxInt(u32) else std.math.maxInt(u64);
    const a = @as(u128, input_lhs) & mask;
    const b = @as(u128, input_rhs) & mask;
    const raw = if (operation == .sub) @as(i128, @intCast(a)) - @as(i128, @intCast(b)) else @as(i128, @intCast(a)) + @as(i128, @intCast(b));
    const result: u128 = @as(u128, @bitCast(raw)) & mask;
    const sign_shift: u7 = @intCast(width - 1);
    const sign_a = (a >> sign_shift) != 0;
    const sign_b = (b >> sign_shift) != 0;
    const sign_result = (result >> sign_shift) != 0;
    const n = sign_result;
    const z = result == 0;
    const c = if (operation == .sub) a >= b else a + b > mask;
    const v = if (operation == .sub) (sign_a != sign_b) and (sign_result != sign_a) else (sign_a == sign_b) and (sign_result != sign_a);
    const flags = (if (n) @as(u32, 1 << 31) else 0) | (if (z) @as(u32, 1 << 30) else 0) | (if (c) @as(u32, 1 << 29) else 0) | (if (v) @as(u32, 1 << 28) else 0);
    return .{
        .nzcv = flags,
        .taken = referenceCondition(condition, flags),
    };
}

test "native compare and branch preserves every flag and condition" {
    if (builtin.cpu.arch != .aarch64) return;
    const edges = [_]u64{ 0, 1, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff };
    inline for ([_]u8{ 32, 64 }) |width| {
        inline for ([_]CompareOperation{ .sub, .add }) |operation| {
            inline for (std.enums.values(BranchCondition)) |condition| {
                for (edges) |lhs| {
                    for (edges) |rhs| {
                        try std.testing.expectEqual(referenceCompare(operation, width, condition, lhs, rhs), compareAndBranch(operation, width, condition, lhs, rhs).?);
                    }
                }
            }
        }
    }
}

test "native compare and select preserves its result and NZCV at independent widths" {
    if (builtin.cpu.arch != .aarch64) return;
    const edges = [_]u64{ 0, 1, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff };
    inline for ([_]u8{ 32, 64 }) |compare_width| {
        inline for ([_]u8{ 32, 64 }) |select_width| {
            inline for ([_]CompareOperation{ .sub, .add }) |operation| {
                inline for (std.enums.values(BranchCondition)) |condition| {
                    for (edges) |lhs| {
                        for (edges) |rhs| {
                            try std.testing.expectEqual(referenceSelect(operation, compare_width, select_width, condition, lhs, rhs, lhs +% 7, rhs ^ 0x55aa), compareAndSelect(operation, compare_width, select_width, condition, lhs, rhs, lhs +% 7, rhs ^ 0x55aa).?);
                        }
                    }
                }
            }
        }
    }
}

test "native flag arithmetic preserves its result, NZCV and branch" {
    if (builtin.cpu.arch != .aarch64) return;
    const edges = [_]u64{ 0, 1, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff };
    inline for ([_]u8{ 32, 64 }) |width| {
        inline for ([_]ArithmeticOperation{ .sub, .add, .logical_and }) |operation| {
            inline for (std.enums.values(BranchCondition)) |condition| {
                for (edges) |lhs| {
                    for (edges) |rhs| {
                        try std.testing.expectEqual(referenceArithmetic(operation, width, condition, lhs, rhs), arithmeticAndBranch(operation, width, condition, lhs, rhs).?);
                    }
                }
            }
        }
    }
}

inline fn mnemonic(op: Permutation) []const u8 {
    return switch (op) {
        .zip1 => "zip1",
        .zip2 => "zip2",
        .uzip1 => "uzp1",
        .uzip2 => "uzp2",
        .trn1 => "trn1",
        .trn2 => "trn2",
    };
}

inline fn shape(comptime T: type, comptime full: bool) []const u8 {
    return switch (T) {
        u8 => if (full) "16b" else "8b",
        u16 => if (full) "8h" else "4h",
        u32 => if (full) "4s" else "2s",
        u64 => if (full) "2d" else "1d",
        else => unreachable,
    };
}

fn permutationTyped(comptime T: type, comptime op: Permutation, comptime full: bool, lhs: u128, rhs: u128) if (full) u128 else u64 {
    const V = @Vector(if (full) 16 / @sizeOf(T) else 8 / @sizeOf(T), T);
    const Input = if (full) u128 else u64;
    const a: V = @bitCast(@as(Input, @truncate(lhs)));
    const b: V = @bitCast(@as(Input, @truncate(rhs)));
    return @bitCast(asm volatile (mnemonic(op) ++ " %[out]." ++ shape(T, full) ++ ", %[a]." ++ shape(T, full) ++ ", %[b]." ++ shape(T, full)
        : [out] "=w" (-> V),
        : [a] "w" (a),
          [b] "w" (b),
    ));
}

/// Exact vector register permutes, with the low 64-bit variant zeroing the
/// upper half as the architectural D-register write requires.
pub inline fn permutation(op: Permutation, comptime elem_bits: u7, lhs: u128, rhs: u128, comptime full: bool) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    inline for (@typeInfo(Permutation).@"enum".field_values) |value| {
        const candidate: Permutation = @fromBackingInt(@intCast(value));
        if (op == candidate) {
            return switch (elem_bits) {
                8 => permutationTyped(u8, candidate, full, lhs, rhs),
                16 => permutationTyped(u16, candidate, full, lhs, rhs),
                32 => permutationTyped(u32, candidate, full, lhs, rhs),
                64 => if (full) permutationTyped(u64, candidate, true, lhs, rhs) else null,
                else => null,
            };
        }
    }
    return null;
}

fn tableLookupTyped(comptime count: u3, comptime extend: bool, comptime full: bool, tables: *const [4]u128, indices: u128, previous: u128) if (full) u128 else u64 {
    const Output = @Vector(if (full) 16 else 8, u8);
    // TBL/TBX require sequential table registers. LLVM cannot promise that
    // allocation for an arbitrary list of vector operands, so load our
    // explicitly ordered window into fixed scratch registers in assembly.
    const code = switch (count) {
        1 => "ldr q0, [%[table]]",
        2 => "ldp q0, q1, [%[table]]",
        3 => "ldp q0, q1, [%[table]]\nldr q2, [%[table], #32]",
        4 => "ldp q0, q1, [%[table]]\nldp q2, q3, [%[table], #32]",
        else => unreachable,
    } ++ "\nldr q5, [%[indices]]" ++ (if (extend) "\nldr q4, [%[previous]]" else "") ++ "\n" ++
        (if (extend) "tbx" else "tbl") ++ " v4." ++ shape(u8, full) ++ ", {" ++ switch (count) {
        1 => "v0.16b",
        2 => "v0.16b, v1.16b",
        3 => "v0.16b, v1.16b, v2.16b",
        4 => "v0.16b, v1.16b, v2.16b, v3.16b",
        else => unreachable,
    } ++ "}, v5." ++ shape(u8, full) ++ "\nmov %[out].16b, v4.16b";
    return @bitCast(asm volatile (code
        : [out] "=w" (-> Output),
        : [table] "r" (tables),
          [indices] "r" (&indices),
          [previous] "r" (&previous),
        : .{ .v0 = true, .v1 = true, .v2 = true, .v3 = true, .v4 = true, .v5 = true }));
}

/// Exact TBL/TBX for a sequential memory window holding the ordered table
/// registers. The low-width variant returns a zero-extended D write.
pub inline fn tableLookup(num_regs: u8, comptime extend: bool, comptime full: bool, tables: *const [4]u128, indices: u128, previous: u128) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    return switch (num_regs) {
        1 => tableLookupTyped(1, extend, full, tables, indices, previous),
        2 => tableLookupTyped(2, extend, full, tables, indices, previous),
        3 => tableLookupTyped(3, extend, full, tables, indices, previous),
        4 => tableLookupTyped(4, extend, full, tables, indices, previous),
        else => null,
    };
}

fn narrowTyped(comptime T: type, comptime part: Half, comptime rounding: bool, source: u128, comptime shift: u7, preserved_low: u64) u128 {
    const Source = @Vector(16 / @sizeOf(T), T);
    const U = @Int(.unsigned, @sizeOf(T) * 8 / 2);
    const input: Source = @bitCast(source);
    const Destination = @Vector(128 / (@sizeOf(T) * 8), U);
    const narrowed: u64 = if (shift == 0) @bitCast(asm volatile ("xtn %[out]." ++ shape(U, false) ++ ", %[in]." ++ shape(T, true)
        : [out] "=w" (-> Destination),
        : [in] "w" (input),
    )) else @bitCast(asm volatile ((if (rounding) "rshrn" else "shrn") ++ " %[out]." ++ shape(U, false) ++ ", %[in]." ++ shape(T, true) ++ ", %[shift]"
        : [out] "=w" (-> Destination),
        : [in] "w" (input),
          [shift] "i" (@as(u16, shift)),
    ));
    // The upper form inserts the narrowed D into the existing Q result.
    // Keeping the join explicit avoids a partial-register input/output alias.
    return if (part == .high) (@as(u128, narrowed) << 64) | preserved_low else narrowed;
}

fn narrowTypedShift(comptime T: type, comptime part: Half, comptime rounding: bool, source: u128, shift: u7, low: u64) ?u128 {
    return switch (shift) {
        inline 1...(@sizeOf(T) * 4) => |s| narrowTyped(T, part, rounding, source, s, low),
        else => null,
    };
}

/// RSHRN/RSHRN2 with an instruction-selected immediate shift. Values wider
/// than the source vector are rejected so U extensions cannot silently alias a
/// different element shape on a supported host.
pub inline fn roundShiftRightNarrow(comptime elem_bits: u7, comptime part: Half, source: u128, shift: u7, preserved_low: u64) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    if (shift == 0 or shift > elem_bits / 2) return null;
    return switch (elem_bits) {
        16 => narrowTypedShift(u16, part, true, source, shift, preserved_low),
        32 => narrowTypedShift(u32, part, true, source, shift, preserved_low),
        64 => narrowTypedShift(u64, part, true, source, shift, preserved_low),
        else => null,
    };
}

/// SHRN/SHRN2: shift and then truncate without adding the rounding constant.
pub inline fn shiftRightNarrow(comptime elem_bits: u7, comptime part: Half, source: u128, shift: u7, preserved_low: u64) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    if (shift == 0 or shift > elem_bits / 2) return null;
    return switch (elem_bits) {
        16 => narrowTypedShift(u16, part, false, source, shift, preserved_low),
        32 => narrowTypedShift(u32, part, false, source, shift, preserved_low),
        64 => narrowTypedShift(u64, part, false, source, shift, preserved_low),
        else => null,
    };
}

/// XTN/XTN2. This is deliberately separate from the rounded forms: unlike
/// RSHRN, a narrowing without a shift must discard the bottom bits directly.
pub inline fn truncateNarrow(comptime elem_bits: u7, comptime part: Half, source: u128, preserved_low: u64) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    return switch (elem_bits) {
        16 => narrowTyped(u16, part, false, source, 0, preserved_low),
        32 => narrowTyped(u32, part, false, source, 0, preserved_low),
        64 => narrowTyped(u64, part, false, source, 0, preserved_low),
        else => null,
    };
}

fn wideningTyped(comptime From: type, comptime part: Half, comptime signedness: Signedness, source: u128) u128 {
    const To = @Int(.unsigned, @sizeOf(From) * 16);
    const Source = @Vector(16 / @sizeOf(From), From);
    const Destination = @Vector(8 / @sizeOf(From), To);
    const input: Source = @bitCast(source);
    const instruction = if (signedness == .signed) "sshll" else "ushll";
    if (part == .high) {
        return @bitCast(asm volatile (instruction ++ "2 %[out]." ++ shape(To, true) ++ ", %[in]." ++ shape(From, true) ++ ", #0"
            : [out] "=w" (-> Destination),
            : [in] "w" (input),
        ));
    }
    return @bitCast(asm volatile (instruction ++ " %[out]." ++ shape(To, true) ++ ", %[in]." ++ shape(From, false) ++ ", #0"
        : [out] "=w" (-> Destination),
        : [in] "w" (input),
    ));
}

/// USHLL/SSHLL and their upper-half forms, zeroing/interpreting signs in the
/// hardware rather than widening every lane in Zig.
pub inline fn widen(comptime elem_bits: u7, part: Half, signedness: Signedness, source: u128) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    return switch (elem_bits) {
        8 => if (part == .high) if (signedness == .signed) wideningTyped(u8, .high, .signed, source) else wideningTyped(u8, .high, .unsigned, source) else if (signedness == .signed) wideningTyped(u8, .low, .signed, source) else wideningTyped(u8, .low, .unsigned, source),
        16 => if (part == .high) if (signedness == .signed) wideningTyped(u16, .high, .signed, source) else wideningTyped(u16, .high, .unsigned, source) else if (signedness == .signed) wideningTyped(u16, .low, .signed, source) else wideningTyped(u16, .low, .unsigned, source),
        32 => if (part == .high) if (signedness == .signed) wideningTyped(u32, .high, .signed, source) else wideningTyped(u32, .high, .unsigned, source) else if (signedness == .signed) wideningTyped(u32, .low, .signed, source) else wideningTyped(u32, .low, .unsigned, source),
        else => null,
    };
}

fn shiftLongWidthTyped(comptime From: type, comptime part: Half, source: u128) u128 {
    const elem_bits = @sizeOf(From) * 8;
    const To = @Int(.unsigned, elem_bits * 2);
    const Source = @Vector(16 / @sizeOf(From), From);
    const Destination = @Vector(8 / @sizeOf(From), To);
    const input: Source = @bitCast(source);
    const source_shape = if (part == .high) shape(From, true) else shape(From, false);
    return @bitCast(asm volatile ((if (part == .high) "shll2" else "shll") ++ " %[out]." ++ shape(To, true) ++ ", %[in]." ++ source_shape ++ ", #" ++ std.fmt.comptimePrint("{}", .{elem_bits})
        : [out] "=w" (-> Destination),
        : [in] "w" (input),
    ));
}

/// SHLL/SHLL2 is a shift by one source element's width. This is not USHLL #0:
/// each raw source value is moved into the upper portion of its wider lane.
pub inline fn shiftLongByWidth(comptime elem_bits: u7, part: Half, source: u128) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    return switch (elem_bits) {
        8 => if (part == .high) shiftLongWidthTyped(u8, .high, source) else shiftLongWidthTyped(u8, .low, source),
        16 => if (part == .high) shiftLongWidthTyped(u16, .high, source) else shiftLongWidthTyped(u16, .low, source),
        32 => if (part == .high) shiftLongWidthTyped(u32, .high, source) else shiftLongWidthTyped(u32, .low, source),
        else => null,
    };
}

pub const LongByElement = enum { smull, smlal, smlsl, umull, umlal, umlsl };

fn longByElementTyped(comptime op: LongByElement, comptime T: type, comptime high: bool, comptime index: u3, source: u128, scalar_source: u128, accumulator: u128) u128 {
    const Wide = @Int(.unsigned, @bitSizeOf(T) * 2);
    const Source = @Vector(128 / @bitSizeOf(T), T);
    const Result = @Vector(128 / (@bitSizeOf(T) * 2), Wide);
    const a: Source = @bitCast(source);
    const b: Source = @bitCast(scalar_source);
    const instruction = @tagName(op) ++ (if (high) "2" else "") ++ " %[out]." ++ shape(Wide, true) ++ ", %[a]." ++ shape(T, high) ++ ", %[b]." ++ (if (T == u16) "h" else "s") ++ std.fmt.comptimePrint("[{d}]", .{index});
    if (op == .smull or op == .umull) {
        return @bitCast(asm volatile (instruction
            : [out] "=w" (-> Result),
            : [a] "w" (a),
              [b] "w" (b),
        ));
    }
    var result: Result = @bitCast(accumulator);
    asm volatile (instruction
        : [out] "+w" (result),
        : [a] "w" (a),
          [b] "w" (b),
    );
    return @bitCast(result);
}

fn longByElementHalf(comptime op: LongByElement, top: bool, index: u3, source: u128, scalar_source: u128, accumulator: u128) u128 {
    return switch (index) {
        0 => if (top) longByElementTyped(op, u16, true, 0, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 0, source, scalar_source, accumulator),
        1 => if (top) longByElementTyped(op, u16, true, 1, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 1, source, scalar_source, accumulator),
        2 => if (top) longByElementTyped(op, u16, true, 2, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 2, source, scalar_source, accumulator),
        3 => if (top) longByElementTyped(op, u16, true, 3, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 3, source, scalar_source, accumulator),
        4 => if (top) longByElementTyped(op, u16, true, 4, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 4, source, scalar_source, accumulator),
        5 => if (top) longByElementTyped(op, u16, true, 5, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 5, source, scalar_source, accumulator),
        6 => if (top) longByElementTyped(op, u16, true, 6, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 6, source, scalar_source, accumulator),
        7 => if (top) longByElementTyped(op, u16, true, 7, source, scalar_source, accumulator) else longByElementTyped(op, u16, false, 7, source, scalar_source, accumulator),
    };
}

fn longByElementSingle(comptime op: LongByElement, top: bool, index: u3, source: u128, scalar_source: u128, accumulator: u128) ?u128 {
    return switch (index) {
        0 => if (top) longByElementTyped(op, u32, true, 0, source, scalar_source, accumulator) else longByElementTyped(op, u32, false, 0, source, scalar_source, accumulator),
        1 => if (top) longByElementTyped(op, u32, true, 1, source, scalar_source, accumulator) else longByElementTyped(op, u32, false, 1, source, scalar_source, accumulator),
        2 => if (top) longByElementTyped(op, u32, true, 2, source, scalar_source, accumulator) else longByElementTyped(op, u32, false, 2, source, scalar_source, accumulator),
        3 => if (top) longByElementTyped(op, u32, true, 3, source, scalar_source, accumulator) else longByElementTyped(op, u32, false, 3, source, scalar_source, accumulator),
        else => null,
    };
}

/// Exact signed/unsigned widening multiply and accumulate by one selected
/// source element. `top` selects the high source half, not the destination:
/// these instructions always write the complete wider 128-bit destination.
pub inline fn longByElement(op: LongByElement, elem_bits: u7, top: bool, index: u3, source: u128, scalar_source: u128, accumulator: u128) ?u128 {
    if (comptime builtin.cpu.arch != .aarch64) return null;
    if (elem_bits == 16 or elem_bits == 32) {
        inline for (@typeInfo(LongByElement).@"enum".field_values) |value| {
            const candidate: LongByElement = @fromBackingInt(@intCast(value));
            if (op == candidate) {
                if (elem_bits == 16) return longByElementHalf(candidate, top, index, source, scalar_source, accumulator);
                return longByElementSingle(candidate, top, index, source, scalar_source, accumulator);
            }
        }
    }
    return null;
}

fn referenceLane(source: u128, elem_bits: u7, index: usize) u128 {
    const shift: u7 = @intCast(index * @as(usize, elem_bits));
    return (source >> shift) & ((@as(u128, 1) << elem_bits) - 1);
}

fn referenceLongLane(source: u128, elem_bits: u7, index: usize, signed: bool) i128 {
    const raw = referenceLane(source, elem_bits, index);
    if (!signed) return @intCast(raw);
    const negative = raw & (@as(u128, 1) << @intCast(elem_bits - 1)) != 0;
    return @as(i128, @intCast(raw)) - if (negative) @as(i128, 1) << elem_bits else 0;
}

fn referenceReplaceLane(source: u128, elem_bits: u7, index: usize, value: u128) u128 {
    const mask = (@as(u128, 1) << elem_bits) - 1;
    const raw_shift = index * @as(usize, elem_bits);
    if (raw_shift >= 128) std.debug.panic("invalid reference index: bits={d} index={d} shift={d}", .{ elem_bits, index, raw_shift });
    const shift: u7 = @intCast(raw_shift);
    return (source & ~(mask << shift)) | ((value & mask) << shift);
}

fn referenceLongByElement(op: LongByElement, elem_bits: u7, top: bool, index: u3, source: u128, scalar_source: u128, accumulator: u128) u128 {
    const signed = switch (op) {
        .smull, .smlal, .smlsl => true,
        .umull, .umlal, .umlsl => false,
    };
    const lanes = @as(usize, 128) / (@as(usize, elem_bits) * 2);
    const base = if (top) lanes else 0;
    const rhs = referenceLongLane(scalar_source, elem_bits, index, signed);
    const mask = (@as(u128, 1) << @intCast(elem_bits * 2)) - 1;
    const signed_mask: i128 = @intCast(mask);
    var result: u128 = 0;
    for (0..lanes) |lane| {
        const product = referenceLongLane(source, elem_bits, base + lane, signed) * rhs;
        const acc: i128 = @intCast(referenceLane(accumulator, elem_bits * 2, lane));
        const value: i128 = switch (op) {
            .smlal, .umlal => acc + product,
            .smlsl, .umlsl => acc - product,
            .smull, .umull => product,
        };
        const shift: u7 = @intCast(lane * @as(usize, elem_bits) * 2);
        result |= @as(u128, @intCast(value & signed_mask)) << shift;
    }
    return result;
}

test "native widening by-element arithmetic matches independent references" {
    if (builtin.cpu.arch != .aarch64) return;
    var random = std.Random.DefaultPrng.init(0x85b6d5e2);
    const edges = [_]u128{ 0, 1, 0x7fff, 0x8000, 0xffff, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 0xffff_fffe, 0x4000_0000 };
    const IndexShape = struct { bits: u7, indices: usize };
    inline for ([_]IndexShape{ .{ .bits = 16, .indices = 8 }, .{ .bits = 32, .indices = 4 } }) |config| {
        const bits = config.bits;
        inline for (@typeInfo(LongByElement).@"enum".field_values) |value| {
            const op: LongByElement = @fromBackingInt(@intCast(value));
            inline for ([_]bool{ false, true }) |top| {
                for (0..4) |_| {
                    const source = random.random().int(u128);
                    const accumulator = random.random().int(u128);
                    for (0..config.indices) |index| {
                        for (edges) |edge| {
                            const scalar_source = referenceReplaceLane(random.random().int(u128), bits, index, edge);
                            try std.testing.expectEqual(referenceLongByElement(op, bits, top, @intCast(index), source, scalar_source, accumulator), longByElement(op, bits, top, @intCast(index), source, scalar_source, accumulator).?);
                        }
                    }
                }
            }
        }
    }
}

fn referencePermutation(op: Permutation, elem_bits: u7, unsigned_lhs: u128, unsigned_rhs: u128, full: bool) u128 {
    const lanes: usize = (if (full) @as(usize, 16) else 8) / (@as(usize, elem_bits) / 8);
    const half_lanes = lanes / 2;
    var result: u128 = 0;
    for (0..lanes) |index| {
        const pair: usize = switch (op) {
            .zip1 => index / 2,
            .zip2 => index / 2 + half_lanes,
            .uzip1 => (index % half_lanes) * 2,
            .uzip2 => (index % half_lanes) * 2 + 1,
            .trn1 => (index / 2) * 2,
            .trn2 => (index / 2) * 2 + 1,
        };
        if (pair >= lanes) std.debug.panic("bad reference {s} bits={} index={} pair={} lanes={}", .{ @tagName(op), elem_bits, index, pair, lanes });
        const source = switch (op) {
            .zip1, .zip2, .trn1, .trn2 => if (index % 2 == 0) unsigned_lhs else unsigned_rhs,
            .uzip1, .uzip2 => if (index < half_lanes) unsigned_lhs else unsigned_rhs,
        };
        result |= referenceLane(source, elem_bits, pair) << @as(u7, @intCast(index * @as(usize, elem_bits)));
    }
    return result;
}

fn referenceNarrow(source: u128, elem_bits: u7, shift: u7, part: Half, low: u64, comptime rounding: bool) u128 {
    const source_mask = (@as(u128, 1) << elem_bits) - 1;
    const output_mask = (@as(u128, 1) << (elem_bits / 2)) - 1;
    var result: u128 = if (part == .high) low else 0;
    for (0..@as(u8, 128) / elem_bits) |index| {
        const unsrounded = (source >> @intCast(index * elem_bits)) & source_mask;
        const rounded = if (rounding) unsrounded + (@as(u128, 1) << (shift - 1)) else unsrounded;
        const value = (rounded >> shift) & output_mask;
        result |= value << @intCast(index * (elem_bits / 2) + (if (part == .high) @as(u7, 64) else 0));
    }
    return result;
}

fn referenceWiden(elem_bits: u7, part: Half, signedness: Signedness, source: u128) u128 {
    const source_mask = (@as(u128, 1) << elem_bits) - 1;
    const result_mask = (@as(u128, 1) << (elem_bits * 2)) - 1;
    const lanes = @as(u8, 128) / elem_bits;
    var result: u128 = 0;
    for (0..lanes / 2) |index| {
        const lane = index + (if (part == .high) lanes / 2 else 0);
        const raw = (source >> @intCast(lane * elem_bits)) & source_mask;
        const sign_bit = @as(u128, 1) << (elem_bits - 1);
        const value = if (signedness == .signed and (raw & sign_bit) != 0)
            raw | (result_mask ^ source_mask)
        else
            raw;
        result |= value << @intCast(index * elem_bits * 2);
    }
    return result;
}

test "native permutations match independent lane reference" {
    if (builtin.cpu.arch != .aarch64) return;
    var random = std.Random.DefaultPrng.init(0x774a49c9);
    inline for ([_]u7{ 8, 16, 32, 64 }) |bits| {
        for (0..32) |_| {
            const lhs = random.random().int(u128);
            const rhs = random.random().int(u128);
            inline for (@typeInfo(Permutation).@"enum".field_values) |value| {
                const op: Permutation = @fromBackingInt(@intCast(value));
                try std.testing.expectEqual(referencePermutation(op, bits, lhs, rhs, true), permutation(op, bits, lhs, rhs, true).?);
                if (bits == 64) {
                    try std.testing.expectEqual(@as(?u128, null), permutation(op, bits, lhs, rhs, false));
                } else {
                    try std.testing.expectEqual(referencePermutation(op, bits, lhs, rhs, false), permutation(op, bits, lhs, rhs, false).?);
                }
            }
        }
    }
}

test "native signed and unsigned widen match lane references" {
    if (builtin.cpu.arch != .aarch64) return;
    var random = std.Random.DefaultPrng.init(0x28cd552a);
    inline for ([_]u7{ 8, 16, 32 }) |bits| {
        inline for ([_]Half{ .low, .high }) |part| {
            inline for ([_]Signedness{ .unsigned, .signed }) |signedness| {
                for (0..32) |_| {
                    const source = random.random().int(u128);
                    try std.testing.expectEqual(referenceWiden(bits, part, signedness, source), widen(bits, part, signedness, source).?);
                }
            }
        }
    }
}

fn referenceByWidthShift(source: u128, elem_bits: u7, part: Half) u128 {
    const lanes = @as(u8, 128) / elem_bits;
    var result: u128 = 0;
    for (0..lanes / 2) |index| {
        const input_lane = index + (if (part == .high) lanes / 2 else 0);
        result |= referenceLane(source, elem_bits, input_lane) << (elem_bits + @as(u7, @intCast(index * elem_bits * 2)));
    }
    return result;
}

test "native by-width SHLL matches raw source lane shifts" {
    if (builtin.cpu.arch != .aarch64) return;
    var random = std.Random.DefaultPrng.init(0xaa7bb68d);
    inline for ([_]u7{ 8, 16, 32 }) |bits| {
        inline for ([_]Half{ .low, .high }) |part| {
            for (0..32) |_| {
                const source = random.random().int(u128);
                try std.testing.expectEqual(referenceByWidthShift(source, bits, part), shiftLongByWidth(bits, part, source).?);
            }
        }
    }
}

test "native every-width truncate narrowing matches references" {
    if (builtin.cpu.arch != .aarch64) return;
    var random = std.Random.DefaultPrng.init(0x83c91d1);
    inline for ([_]u7{ 16, 32, 64 }) |bits| {
        inline for ([_]Half{ .low, .high }) |part| {
            for (0..32) |_| {
                const source = random.random().int(u128);
                const low = random.random().int(u64);
                try std.testing.expectEqual(referenceNarrow(source, bits, 0, part, low, false), truncateNarrow(bits, part, source, low).?);
            }
        }
    }
}

test "native every-width non-rounded shift narrowing matches references" {
    if (builtin.cpu.arch != .aarch64) return;
    var random = std.Random.DefaultPrng.init(0x29e1de79);
    inline for ([_]u7{ 16, 32, 64 }) |bits| {
        for (1..bits / 2 + 1) |shift| {
            for (0..8) |_| {
                const source = random.random().int(u128);
                const low = random.random().int(u64);
                inline for ([_]Half{ .low, .high }) |part| {
                    try std.testing.expectEqual(referenceNarrow(source, bits, @intCast(shift), part, low, false), shiftRightNarrow(bits, part, source, @intCast(shift), low).?);
                }
            }
        }
    }
}

test "native every-width round-shift narrowing matches references" {
    if (builtin.cpu.arch != .aarch64) return;
    var random = std.Random.DefaultPrng.init(0xa542ea13);
    inline for ([_]u7{ 16, 32, 64 }) |bits| {
        for (1..bits / 2 + 1) |shift| {
            for (0..16) |_| {
                const source = random.random().int(u128);
                const low = random.random().int(u64);
                inline for ([_]Half{ .low, .high }) |part| {
                    try std.testing.expectEqual(referenceNarrow(source, bits, @intCast(shift), part, low, true), roundShiftRightNarrow(bits, part, source, @intCast(shift), low).?);
                }
            }
        }
    }
}

fn tableReferenceByte(table: [4]u128, index: usize) u8 {
    const shift: u7 = @intCast((index % 16) * 8);
    return @truncate(table[index / 16] >> shift);
}

fn tableLookupReference(count: u8, extend: bool, full: bool, tables: [4]u128, indices: u128, previous: u128) u128 {
    const table_bytes: u8 = @as(u8, count) * 16;
    const active_mask: u128 = if (full) std.math.maxInt(u128) else std.math.maxInt(u64);
    var result: u128 = if (extend) previous & active_mask else 0;
    const lanes: usize = if (full) 16 else 8;
    for (0..lanes) |lane| {
        const shift: u7 = @intCast(lane * 8);
        const table_index: u8 = @truncate(indices >> shift);
        if (table_index >= table_bytes) continue;
        const byte: u8 = tableReferenceByte(tables, table_index);
        const mask = @as(u128, 0xff) << shift;
        result = (result & ~mask) | (@as(u128, byte) << shift);
    }
    return result;
}

test "native vector table lookup matches independent references" {
    if (builtin.cpu.arch != .aarch64) return;
    for (0..4) |count_index| {
        const count: u3 = @intCast(count_index + 1);
        inline for ([_]bool{ false, true }) |full| {
            inline for ([_]bool{ false, true }) |extend| {
                for (0..24) |case| {
                    var tables: [4]u128 = @splat(0);
                    for (0..4) |reg| {
                        for (0..16) |lane| {
                            const byte: u8 = @intCast(reg * 29 + lane * 7 + case);
                            tables[reg] |= @as(u128, byte) << @intCast(lane * 8);
                        }
                    }
                    var indices: u128 = 0;
                    var destination: u128 = 0;
                    const lanes: usize = if (full) 16 else 8;
                    for (0..16) |lane| {
                        destination |= @as(u128, @intCast(lane * 13 + case + 1)) << @intCast(lane * 8);
                    }
                    for (0..lanes) |lane| {
                        const period: usize = @as(usize, count) * 16 + 4;
                        const first: usize = (case * 23 + lane * 33 + @as(usize, count) * 7) % period;
                        const index: usize = if (lane % 5 == 0) @as(usize, count) * 16 + lane else first;
                        indices |= @as(u128, @intCast(index)) << @intCast(lane * 8);
                    }
                    const expected = tableLookupReference(count, extend, full, tables, indices, destination);
                    const actual = tableLookup(count, extend, full, &tables, indices, destination).?;
                    try std.testing.expectEqual(expected, actual);
                }
            }
        }
    }
}
