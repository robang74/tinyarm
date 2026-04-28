const std = @import("std");

pub const head_filename = "head";
pub const root_filename = "files";
pub const lock_filename = "lock";
pub const file_id_size = 16;
pub const fs_block_size = 1 << 12;

pub fn blockAlign(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

pub fn fileIdToFilename(buffer: *[file_id_size]u8, file_id: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{x:0>16}", .{file_id}) catch unreachable;
}

pub fn isUrl(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "http:") or
        std.mem.startsWith(u8, path, "https:") or
        std.mem.startsWith(u8, path, "file:");
}

pub fn writeQuoted(writer: *std.Io.Writer, bytes: []const u8) !void {
    if (bytes.len != 0) {
        for (bytes) |c| {
            if (c <= ' ' or c > '~') break;
        } else {
            try writer.writeAll(bytes);
            return;
        }
    }

    try writer.writeByte('"');
    for (bytes) |c| {
        if (c < ' ' or c == 127) {
            try writer.print("\\x{x:0>2}", .{c});
        } else if (c == '\\' or c == '"') {
            try writer.writeByte('\\');
            try writer.writeByte(c);
        } else {
            try writer.writeByte(c);
        }
    }
    try writer.writeByte('"');
}

pub fn writeTinyemuTime(writer: *std.Io.Writer, sec: i64, nsec: u32) !void {
    try writer.print("{d}", .{sec});
    if (nsec == 0) return;

    var frac: [9]u8 = undefined;
    _ = std.fmt.bufPrint(&frac, "{d:0>9}", .{nsec}) catch unreachable;
    var end = frac.len;
    while (end > 0 and frac[end - 1] == '0') end -= 1;
    try writer.writeByte('.');
    try writer.writeAll(frac[0..end]);
}

test blockAlign {
    try std.testing.expectEqual(@as(u64, 0), blockAlign(0, fs_block_size));
    try std.testing.expectEqual(@as(u64, 4096), blockAlign(1, fs_block_size));
    try std.testing.expectEqual(@as(u64, 4096), blockAlign(4096, fs_block_size));
    try std.testing.expectEqual(@as(u64, 8192), blockAlign(4097, fs_block_size));
}

test fileIdToFilename {
    var buf: [file_id_size]u8 = undefined;
    try std.testing.expectEqualStrings("0000000000000001", fileIdToFilename(&buf, 1));
    try std.testing.expectEqualStrings("123456789abcdef0", fileIdToFilename(&buf, 0x123456789abcdef0));
}

test isUrl {
    try std.testing.expect(isUrl("https://example.com/vm.json"));
    try std.testing.expect(isUrl("http://example.com/vm.json"));
    try std.testing.expect(isUrl("file:/tmp/vm.json"));
    try std.testing.expect(!isUrl("/tmp/vm.json"));
}

test writeQuoted {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);

    var allocating = std.Io.Writer.Allocating.fromArrayList(std.testing.allocator, &list);
    try writeQuoted(&allocating.writer, "plain");
    list = allocating.toArrayList();
    try std.testing.expectEqualStrings("plain", list.items);

    list.clearRetainingCapacity();
    allocating = std.Io.Writer.Allocating.fromArrayList(std.testing.allocator, &list);
    try writeQuoted(&allocating.writer, "two words\n");
    list = allocating.toArrayList();
    try std.testing.expectEqualStrings("\"two words\\x0a\"", list.items);
}
