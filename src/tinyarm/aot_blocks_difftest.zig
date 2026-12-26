//! AOT block list for the test build: the first differential-test programs,
//! generated at compile time, so the AOT engine is checked against the
//! interpreter on exactly those programs (see aarch64_difftest.zig).
const progen = @import("aarch64_progen");

pub const Region = struct {
    el: u2,
    words: []const u32,
};

/// Programs (by seed) compiled ahead of time for EL0 (user-scalar blocks)
/// and, for the first `el1_program_count`, also for EL1 (general blocks).
pub const program_count = 64;
pub const el1_program_count = 32;

/// Code of unit tests in aarch64_cpu.zig that check AOT behaviour (faults
/// inside regions, native self-loops, region verification).
const unit_test_regions = [_]Region{
    // "fault on the second of two loads in a user block is precise"
    .{ .el = 0, .words = &.{ 0xf940_0041, 0xf940_0003, 0x1400_0000 } },
    // "fault inside a user block stops at the faulting instruction"
    .{ .el = 0, .words = &.{ 0x9100_0442, 0xf900_0001, 0x9100_0442, 0x1400_0000 } },
    // "user compare and branch loop runs exactly" (a native self-loop)
    .{ .el = 0, .words = &.{ 0xf100_0484, 0x54ff_ffe1, 0x1400_0000 } },
    // "AOT region is not entered when the code around the block differs"
    .{ .el = 0, .words = &.{ 0xd280_0020, 0x1400_0002, 0xd280_0040, 0xd280_0061, 0x1400_0000 } },
    // "AOT shift of XZR compiles and reads zero"
    .{ .el = 0, .words = &.{ 0x9343_ffe2, 0x1400_0000 } },
    // "AOT code reads the clock that the other engines have"
    .{ .el = 0, .words = &.{ 0xd53b_e040, 0x1400_0000 } },
};

pub const regions: [program_count + el1_program_count + unit_test_regions.len]Region = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [program_count + el1_program_count + unit_test_regions.len]Region = undefined;
    for (unit_test_regions, 0..) |region, i| out[program_count + el1_program_count + i] = region;
    for (0..program_count) |seed| {
        const program = progen.generate(seed, 0);
        const words = program.words[0..program.len].*;
        out[seed] = .{ .el = 0, .words = &words };
        if (seed < el1_program_count) out[program_count + seed] = .{ .el = 1, .words = &words };
    }
    break :blk out;
};
