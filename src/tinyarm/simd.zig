const std = @import("std");

pub fn xorMask4(bytes: []u8, mask_key: [4]u8, start_offset: usize) void {
    const suggested = std.simd.suggestVectorLength(u8) orelse 0;
    const vector_len = suggested - (suggested % mask_key.len);

    if (vector_len >= mask_key.len) {
        const Vector = @Vector(vector_len, u8);
        const mask: Vector = maskVector(vector_len, mask_key, start_offset);
        var index: usize = 0;
        while (index + vector_len <= bytes.len) : (index += vector_len) {
            const chunk = bytes[index..][0..vector_len];
            const values: Vector = chunk.*;
            const masked: [vector_len]u8 = values ^ mask;
            chunk.* = masked;
        }
        scalarXorMask4(bytes[index..], mask_key, start_offset + index);
        return;
    }

    scalarXorMask4(bytes, mask_key, start_offset);
}

pub fn hexEncodeLower(dest: []u8, src: []const u8) void {
    std.debug.assert(dest.len / 2 >= src.len);

    if (std.simd.suggestVectorLength(u8)) |vector_len| {
        const Vector = @Vector(vector_len, u8);
        const shift: Vector = @splat(4);
        const low_mask: Vector = @splat(0x0f);
        var index: usize = 0;
        while (index + vector_len <= src.len) : (index += vector_len) {
            const input_chunk = src[index..][0..vector_len];
            const bytes: Vector = input_chunk.*;
            const high_ascii = hexNibbles(vector_len, bytes >> shift);
            const low_ascii = hexNibbles(vector_len, bytes & low_mask);
            const encoded: [vector_len * 2]u8 = std.simd.interlace(.{ high_ascii, low_ascii });
            dest[index * 2 ..][0 .. vector_len * 2].* = encoded;
        }
        scalarHexEncodeLower(dest[index * 2 ..], src[index..]);
        return;
    }

    scalarHexEncodeLower(dest, src);
}

pub fn findByte(bytes: []const u8, needle: u8) ?usize {
    if (std.simd.suggestVectorLength(u8)) |vector_len| {
        const Vector = @Vector(vector_len, u8);
        const target: Vector = @splat(needle);
        var index: usize = 0;
        while (index + vector_len <= bytes.len) : (index += vector_len) {
            const chunk = bytes[index..][0..vector_len];
            const values: Vector = chunk.*;
            if (@reduce(.Or, values == target)) {
                var lane: usize = 0;
                while (lane < vector_len) : (lane += 1) {
                    if (chunk[lane] == needle) return index + lane;
                }
            }
        }
        return scalarFindByte(bytes[index..], needle, index);
    }

    return scalarFindByte(bytes, needle, 0);
}

fn scalarXorMask4(bytes: []u8, mask_key: [4]u8, start_offset: usize) void {
    for (bytes, 0..) |*byte, index| {
        byte.* ^= mask_key[(start_offset + index) & 3];
    }
}

fn maskVector(comptime vector_len: comptime_int, mask_key: [4]u8, start_offset: usize) @Vector(vector_len, u8) {
    var mask_bytes: [vector_len]u8 = undefined;
    for (&mask_bytes, 0..) |*byte, index| {
        byte.* = mask_key[(start_offset + index) & 3];
    }
    return mask_bytes;
}

fn scalarHexEncodeLower(dest: []u8, src: []const u8) void {
    const hex = "0123456789abcdef";
    for (src, 0..) |byte, index| {
        dest[index * 2] = hex[byte >> 4];
        dest[index * 2 + 1] = hex[byte & 0x0f];
    }
}

fn scalarFindByte(bytes: []const u8, needle: u8, base: usize) ?usize {
    for (bytes, 0..) |byte, index| {
        if (byte == needle) return base + index;
    }
    return null;
}

fn hexNibbles(comptime vector_len: comptime_int, nibbles: @Vector(vector_len, u8)) @Vector(vector_len, u8) {
    const Vector = @Vector(vector_len, u8);
    const ten: Vector = @splat(10);
    const digits = nibbles + @as(Vector, @splat('0'));
    const letters = nibbles + @as(Vector, @splat('a' - 10));
    return @select(u8, nibbles < ten, digits, letters);
}

test "xorMask4 matches scalar masking for varied lengths and offsets" {
    const mask_key: [4]u8 = .{ 0x10, 0x23, 0x7f, 0xa5 };
    var vectorized: [257]u8 = undefined;
    var scalar: [257]u8 = undefined;

    for (0..vectorized.len) |len| {
        for (0..8) |offset| {
            for (vectorized[0..len], 0..) |*byte, index| {
                byte.* = @truncate(index * 13 + len);
            }
            @memcpy(scalar[0..len], vectorized[0..len]);

            xorMask4(vectorized[0..len], mask_key, offset);
            scalarXorMask4(scalar[0..len], mask_key, offset);

            try std.testing.expectEqualSlices(u8, scalar[0..len], vectorized[0..len]);
        }
    }
}

test "hexEncodeLower matches std formatting for varied lengths" {
    var input: [257]u8 = undefined;
    var encoded: [input.len * 2]u8 = undefined;
    var expected: [input.len * 2]u8 = undefined;

    for (&input, 0..) |*byte, index| {
        byte.* = @truncate(index * 29 + 7);
    }

    for (0..input.len) |len| {
        hexEncodeLower(encoded[0 .. len * 2], input[0..len]);
        scalarHexEncodeLower(expected[0 .. len * 2], input[0..len]);
        try std.testing.expectEqualSlices(u8, expected[0 .. len * 2], encoded[0 .. len * 2]);
    }
}

test "findByte matches scalar search for varied lengths and positions" {
    var input: [257]u8 = undefined;
    for (&input, 0..) |*byte, index| {
        byte.* = @truncate((index * 17 + 3) & 0x7f);
    }

    for (0..input.len) |len| {
        try std.testing.expectEqual(scalarFindByte(input[0..len], 0xff, 0), findByte(input[0..len], 0xff));
        if (len == 0) continue;
        for (0..len) |needle_index| {
            var copy = input;
            copy[needle_index] = 0xfe;
            try std.testing.expectEqual(
                scalarFindByte(copy[0..len], 0xfe, 0),
                findByte(copy[0..len], 0xfe),
            );
        }
    }
}
