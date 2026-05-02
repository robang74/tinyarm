const std = @import("std");
const simd = @import("tinyarm-simd");

const min_total_bytes: usize = 96 * 1024 * 1024;
const max_iterations: usize = 1_000_000;
const needle: u8 = 0xfe;
const mask_key: [4]u8 = .{ 0x10, 0x23, 0x7f, 0xa5 };
const sizes = [_]usize{ 16, 64, 256, 1500, 4096, 65536 };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;
    const max_size = sizes[sizes.len - 1];

    const input = try allocator.alloc(u8, max_size);
    defer allocator.free(input);
    const work = try allocator.alloc(u8, max_size);
    defer allocator.free(work);
    const find_input = try allocator.alloc(u8, max_size);
    defer allocator.free(find_input);
    const hex_output = try allocator.alloc(u8, max_size * 2);
    defer allocator.free(hex_output);

    fillInput(input);

    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try out.interface.print(
        "SIMD_HELPER_CONFIG vector_len_u8={d} min_total_bytes={d} max_iterations={d}\n",
        .{ std.simd.suggestVectorLength(u8) orelse 0, min_total_bytes, max_iterations },
    );

    for (sizes) |size| {
        const iterations = iterationsFor(size);
        try benchXor(&out.interface, io, input[0..size], work[0..size], iterations);
        try benchHex(&out.interface, io, input[0..size], hex_output[0 .. size * 2], iterations);
        fillInput(find_input[0..size]);
        find_input[size - 1] = needle;
        try benchFind(&out.interface, io, find_input[0..size], iterations);
    }

    try out.flush();
}

fn benchXor(out: *std.Io.Writer, io: std.Io, input: []const u8, work: []u8, iterations: usize) !void {
    @memcpy(work, input);
    var start = nowNs(io);
    const scalar_checksum = scalarXorBench(work, iterations);
    try report(out, "xorMask4", "scalar", input.len, iterations, input.len * iterations, nowNs(io) - start, scalar_checksum);

    @memcpy(work, input);
    start = nowNs(io);
    const simd_checksum = simdXorBench(work, iterations);
    try report(out, "xorMask4", "simd", input.len, iterations, input.len * iterations, nowNs(io) - start, simd_checksum);
}

fn benchHex(out: *std.Io.Writer, io: std.Io, input: []const u8, hex_output: []u8, iterations: usize) !void {
    var start = nowNs(io);
    const scalar_checksum = scalarHexBench(hex_output, input, iterations);
    try report(out, "hexEncodeLower", "scalar", input.len, iterations, input.len * iterations, nowNs(io) - start, scalar_checksum);

    start = nowNs(io);
    const simd_checksum = simdHexBench(hex_output, input, iterations);
    try report(out, "hexEncodeLower", "simd", input.len, iterations, input.len * iterations, nowNs(io) - start, simd_checksum);
}

fn benchFind(out: *std.Io.Writer, io: std.Io, input: []const u8, iterations: usize) !void {
    var start = nowNs(io);
    const scalar_checksum = scalarFindBench(input, iterations);
    try report(out, "findByte", "scalar", input.len, iterations, input.len * iterations, nowNs(io) - start, scalar_checksum);

    start = nowNs(io);
    const simd_checksum = simdFindBench(input, iterations);
    try report(out, "findByte", "simd", input.len, iterations, input.len * iterations, nowNs(io) - start, simd_checksum);
}

fn scalarXorBench(bytes: []u8, iterations: usize) u64 {
    var checksum: u64 = 0;
    for (0..iterations) |iteration| {
        scalarXorMask4(bytes, mask_key, iteration & 3);
        checksum +%= bytes[(iteration * 131) % bytes.len];
    }
    return checksum;
}

fn simdXorBench(bytes: []u8, iterations: usize) u64 {
    var checksum: u64 = 0;
    for (0..iterations) |iteration| {
        simd.xorMask4(bytes, mask_key, iteration & 3);
        checksum +%= bytes[(iteration * 131) % bytes.len];
    }
    return checksum;
}

fn scalarHexBench(dest: []u8, src: []const u8, iterations: usize) u64 {
    var checksum: u64 = 0;
    for (0..iterations) |iteration| {
        scalarHexEncodeLower(dest, src);
        checksum +%= dest[(iteration * 131) % dest.len];
    }
    return checksum;
}

fn simdHexBench(dest: []u8, src: []const u8, iterations: usize) u64 {
    var checksum: u64 = 0;
    for (0..iterations) |iteration| {
        simd.hexEncodeLower(dest, src);
        checksum +%= dest[(iteration * 131) % dest.len];
    }
    return checksum;
}

fn scalarFindBench(bytes: []const u8, iterations: usize) u64 {
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        checksum +%= scalarFindByte(bytes, needle) orelse bytes.len;
    }
    return checksum;
}

fn simdFindBench(bytes: []const u8, iterations: usize) u64 {
    var checksum: u64 = 0;
    for (0..iterations) |_| {
        checksum +%= simd.findByte(bytes, needle) orelse bytes.len;
    }
    return checksum;
}

fn report(
    out: *std.Io.Writer,
    helper: []const u8,
    implementation: []const u8,
    size: usize,
    iterations: usize,
    total_bytes: usize,
    elapsed_ns: i128,
    checksum: u64,
) !void {
    const elapsed: u128 = if (elapsed_ns > 0) @intCast(elapsed_ns) else 1;
    const bytes: u128 = @intCast(total_bytes);
    const iter_count: u128 = @intCast(iterations);
    const gbps_x100 = (bytes * 100 * std.time.ns_per_s) / (elapsed * 1_000_000_000);
    const ns_per_iter_x100 = (elapsed * 100) / iter_count;
    try out.print(
        "SIMD_HELPER_BENCH helper={s} impl={s} size={d} iterations={d} elapsed_ns={d} total_bytes={d} gbps_x100={d} ns_per_iter_x100={d} checksum={d}\n",
        .{ helper, implementation, size, iterations, elapsed_ns, total_bytes, gbps_x100, ns_per_iter_x100, checksum },
    );
}

fn iterationsFor(size: usize) usize {
    const scaled = @max(@as(usize, 32), min_total_bytes / size);
    return @min(scaled, max_iterations);
}

fn fillInput(bytes: []u8) void {
    for (bytes, 0..) |*byte, index| {
        byte.* = @truncate((index * 31 + 7) & 0x7f);
    }
}

fn nowNs(io: std.Io) i128 {
    return @as(i128, std.Io.Timestamp.now(io, .awake).nanoseconds);
}

fn scalarXorMask4(bytes: []u8, mask: [4]u8, start_offset: usize) void {
    for (bytes, 0..) |*byte, index| {
        byte.* ^= mask[(start_offset + index) & 3];
    }
}

fn scalarHexEncodeLower(dest: []u8, src: []const u8) void {
    const hex = "0123456789abcdef";
    for (src, 0..) |byte, index| {
        dest[index * 2] = hex[byte >> 4];
        dest[index * 2 + 1] = hex[byte & 0x0f];
    }
}

fn scalarFindByte(bytes: []const u8, value: u8) ?usize {
    for (bytes, 0..) |byte, index| {
        if (byte == value) return index;
    }
    return null;
}
