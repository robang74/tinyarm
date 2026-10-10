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

pub const regions: [program_count + el1_program_count]Region = blk: {
    @setEvalBranchQuota(1_000_000);
    var out: [program_count + el1_program_count]Region = undefined;
    for (0..program_count) |seed| {
        const program = progen.generate(seed, 0);
        const words = program.words[0..program.len].*;
        out[seed] = .{ .el = 0, .words = &words };
        if (seed < el1_program_count) out[program_count + seed] = .{ .el = 1, .words = &words };
    }
    break :blk out;
};
