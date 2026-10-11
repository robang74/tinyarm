//! aot-regions: turns block execution profiles into an AOT region list.
//!
//!   aot-regions [-coverage 0.95] [-max-blocks 1500] [-min-count 1000] -o regions.zig profile...
//!
//! Profiles come from a tinyarm built with -Daot-profile=true and run with
//! TINYARM_AOT_PROFILE=path. Blocks are merged across profiles by exception
//! level, class and instruction words and ranked by their share of each
//! profile's instructions (count x length / profile total), so every workload
//! has an equal say however long it ran (-absolute ranks by raw counts). The
//! hottest are kept until the coverage share or the block limit is reached. Kept blocks that are
//! contiguous in guest memory (same profile run, same page) are grouped into
//! one region, so tinyarm compiles each hot loop or small CFG into a single
//! native function. Build tinyarm with -Daot-blocks=regions.zig.
const std = @import("std");

const page_size = 4096;
const max_region_blocks = 64;

const Block = struct {
    count: u64,
    /// Ranking weight: sum over profiles of this block's instruction share.
    weight: f64 = 0,
    el: u2,
    user: bool,
    words: []const u32,
    /// Where the block was first seen: profile index and guest pc.
    profile: u32,
    pc: u64,

    fn end(self: Block) u64 {
        return self.pc + self.words.len * 4;
    }
};

const Key = struct {
    el: u2,
    user: bool,
    words: []const u32,
};

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u64 {
        var h = std.hash.Wyhash.init(@as(u64, key.el) << 1 | @intFromBool(key.user));
        h.update(std.mem.sliceAsBytes(key.words));
        return h.final();
    }
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.el == b.el and a.user == b.user and std.mem.eql(u32, a.words, b.words);
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var coverage: f64 = 0.95;
    var max_blocks: usize = 1500;
    var min_count: u64 = 1000;
    var output: ?[]const u8 = null;
    var absolute = false;
    var inputs: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o") and i + 1 < args.len) {
            i += 1;
            output = args[i];
        } else if (std.mem.eql(u8, arg, "-coverage") and i + 1 < args.len) {
            i += 1;
            coverage = try std.fmt.parseFloat(f64, args[i]);
        } else if (std.mem.eql(u8, arg, "-max-blocks") and i + 1 < args.len) {
            i += 1;
            max_blocks = try std.fmt.parseUnsigned(usize, args[i], 10);
        } else if (std.mem.eql(u8, arg, "-absolute")) {
            absolute = true;
        } else if (std.mem.eql(u8, arg, "-min-count") and i + 1 < args.len) {
            i += 1;
            min_count = try std.fmt.parseUnsigned(u64, args[i], 10);
        } else {
            try inputs.append(arena, arg);
        }
    }
    const output_path = output orelse return usage();
    if (inputs.items.len == 0) return usage();

    var merged: std.HashMapUnmanaged(Key, Block, KeyContext, 80) = .empty;
    var total_weight: f64 = 0;
    for (inputs.items, 0..) |path, profile_index| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        // Instructions in this profile, to normalize its blocks' weights.
        var profile_total: u64 = 0;
        var scan = std.mem.tokenizeScalar(u8, text, '\n');
        while (scan.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const count = try std.fmt.parseUnsigned(u64, fields.next() orelse continue, 10);
            _ = fields.next();
            _ = fields.next();
            profile_total += count * try std.fmt.parseUnsigned(u64, fields.next() orelse continue, 10);
        }
        const scale: f64 = if (absolute or profile_total == 0) 1 else 1 / @as(f64, @floatFromInt(profile_total));
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const count = try std.fmt.parseUnsigned(u64, fields.next() orelse continue, 10);
            const el = try std.fmt.parseUnsigned(u2, fields.next() orelse continue, 10);
            const class = fields.next() orelse continue;
            const len = try std.fmt.parseUnsigned(usize, fields.next() orelse continue, 10);
            const pc = try std.fmt.parseUnsigned(u64, fields.next() orelse continue, 16);
            const words = try arena.alloc(u32, len);
            for (words) |*word| word.* = try std.fmt.parseUnsigned(u32, fields.next() orelse return error.TruncatedLine, 16);
            const user = class[0] == 'u';
            const gop = try merged.getOrPut(arena, .{ .el = el, .user = user, .words = words });
            if (!gop.found_existing) gop.value_ptr.* = .{ .count = 0, .el = el, .user = user, .words = words, .profile = @intCast(profile_index), .pc = pc };
            gop.value_ptr.count += count;
            const weight = @as(f64, @floatFromInt(count * len)) * scale;
            gop.value_ptr.weight += weight;
            total_weight += weight;
        }
    }

    var blocks: std.ArrayList(Block) = .empty;
    var it = merged.valueIterator();
    while (it.next()) |block| try blocks.append(arena, block.*);
    std.mem.sort(Block, blocks.items, {}, struct {
        fn heavier(_: void, a: Block, b: Block) bool {
            return a.weight > b.weight;
        }
    }.heavier);

    // Keep the hottest blocks.
    var covered: f64 = 0;
    var kept: usize = 0;
    for (blocks.items) |block| {
        if (kept >= max_blocks or covered >= coverage * total_weight) break;
        if (block.count < min_count) continue;
        covered += block.weight;
        kept += 1;
    }
    // Kept blocks, in rank order (blocks under -min-count were skipped).
    var kept_blocks: std.ArrayList(Block) = .empty;
    for (blocks.items) |block| {
        if (kept_blocks.items.len >= kept) break;
        if (block.count >= min_count) try kept_blocks.append(arena, block);
    }
    const selected = kept_blocks.items;

    // Group contiguous blocks (same run, EL and page) into regions.
    std.mem.sort(Block, selected, {}, struct {
        fn before(_: void, a: Block, b: Block) bool {
            if (a.profile != b.profile) return a.profile < b.profile;
            if (a.el != b.el) return a.el < b.el;
            return a.pc < b.pc;
        }
    }.before);
    var regions: std.ArrayList([]const Block) = .empty;
    var start: usize = 0;
    while (start < selected.len) {
        var stop = start + 1;
        while (stop < selected.len and stop - start < max_region_blocks) : (stop += 1) {
            const prev = selected[stop - 1];
            const next = selected[stop];
            const same_page = next.pc / page_size == selected[start].pc / page_size and (next.end() - 1) / page_size == next.pc / page_size;
            if (next.profile != prev.profile or next.el != prev.el or next.pc != prev.end() or !same_page) break;
        }
        try regions.append(arena, selected[start..stop]);
        start = stop;
    }

    var file = try std.Io.Dir.cwd().createFile(io, output_path, .{ .truncate = true });
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    const w = &writer.interface;
    try w.print(
        \\//! Generated by tinyarm aot-regions from {d} profile(s); do not edit.
        \\//! Build tinyarm with -Daot-blocks=<this file>.
        \\
        \\pub const Region = struct {{
        \\    el: u2,
        \\    words: []const u32,
        \\    /// Offsets (in instructions) of the profiled blocks in the region.
        \\    entries: []const u16 = &.{{0}},
        \\}};
        \\
        \\pub const regions = [_]Region{{
        \\
    , .{inputs.items.len});
    var multi_block: usize = 0;
    for (regions.items) |region| {
        var count: u64 = 0;
        for (region) |block| count += block.count;
        try w.print("    .{{ .el = {d}, .words = &.{{", .{region[0].el});
        var n: usize = 0;
        for (region) |block| for (block.words) |word| {
            try w.print("{s}0x{x:0>8}", .{ if (n == 0) " " else ", ", word });
            n += 1;
        };
        try w.writeAll(" }, .entries = &.{");
        var offset: usize = 0;
        for (region, 0..) |block, j| {
            try w.print("{s}{d}", .{ if (j == 0) " " else ", ", offset });
            offset += block.words.len;
        }
        try w.print(" }} }}, // blocks={d} count={d}\n", .{ region.len, count });
        if (region.len > 1) multi_block += 1;
    }
    try w.writeAll("};\n");
    try w.flush();

    // Per-profile coverage: share of each profile's instructions in kept blocks.
    var kept_set: std.HashMapUnmanaged(Key, void, KeyContext, 80) = .empty;
    for (selected) |block| try kept_set.put(arena, .{ .el = block.el, .user = block.user, .words = block.words }, {});
    for (inputs.items) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
        var all: u64 = 0;
        var hit: u64 = 0;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const count = try std.fmt.parseUnsigned(u64, fields.next() orelse continue, 10);
            const el = try std.fmt.parseUnsigned(u2, fields.next() orelse continue, 10);
            const class = fields.next() orelse continue;
            const len = try std.fmt.parseUnsigned(usize, fields.next() orelse continue, 10);
            _ = fields.next();
            const words = try arena.alloc(u32, len);
            for (words) |*word| word.* = try std.fmt.parseUnsigned(u32, fields.next() orelse return error.TruncatedLine, 16);
            all += count * len;
            if (kept_set.contains(.{ .el = el, .user = class[0] == 'u', .words = words })) hit += count * len;
        }
        std.debug.print("aot-regions:   {s}: {d:.1}% of {d}M instructions\n", .{ std.fs.path.basename(path), @as(f64, @floatFromInt(hit)) * 100 / @as(f64, @floatFromInt(@max(all, 1))), all / 1_000_000 });
    }

    const share = if (total_weight == 0) 0 else covered * 100 / total_weight;
    std.debug.print("aot-regions: {d} of {d} blocks cover {d:.1}% of profiled instructions ({s}); {d} regions ({d} multi-block)\n", .{ kept, blocks.items.len, share, if (absolute) "absolute" else "each profile weighted equally", regions.items.len, multi_block });
}

fn usage() error{InvalidArguments} {
    std.debug.print("usage: aot-regions [-coverage 0.95] [-max-blocks 1500] [-min-count 1000] -o regions.zig profile...\n", .{});
    return error.InvalidArguments;
}
