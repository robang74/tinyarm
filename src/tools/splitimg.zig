const std = @import("std");
const fsu = @import("fs_utils.zig");

const default_block_kb = 256;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 3 or args.len > 4) {
        try usage(io);
        return error.InvalidArguments;
    }

    const input_path = args[1];
    const output_path = args[2];
    const block_kb = if (args.len == 4)
        try std.fmt.parseInt(usize, args[3], 0)
    else
        default_block_kb;
    if (block_kb == 0) return error.InvalidBlockSize;

    const block_size = try std.math.mul(usize, block_kb, 1024);
    const cwd = std.Io.Dir.cwd();
    var input = try cwd.openFile(io, input_path, .{ .mode = .read_only, .allow_directory = false });
    defer input.close(io);

    var block = try allocator.alloc(u8, block_size);
    defer allocator.free(block);

    var block_count: usize = 0;
    while (true) {
        const len = try std.posix.read(input.handle, block);
        if (len == 0) break;

        if (len < block_size) {
            try std.Io.File.stdout().writeStreamingAll(io, "warning: last block is not full\n");
            @memset(block[len..], 0);
        }

        const block_path = try std.fmt.allocPrint(allocator, "{s}/blk{d:0>9}.bin", .{ output_path, block_count });
        defer allocator.free(block_path);

        var output = try cwd.createFile(io, block_path, .{
            .truncate = true,
            .permissions = .default_file,
        });
        defer output.close(io);
        try output.writeStreamingAll(io, block);

        block_count += 1;
    }

    const metadata_path = try std.fmt.allocPrint(allocator, "{s}/blk.txt", .{output_path});
    defer allocator.free(metadata_path);

    var metadata = try cwd.createFile(io, metadata_path, .{
        .truncate = true,
        .permissions = .default_file,
    });
    defer metadata.close(io);

    var metadata_buffer: [256]u8 = undefined;
    var metadata_writer = metadata.writerStreaming(io, &metadata_buffer);
    try metadata_writer.interface.print(
        \\{{
        \\  block_size: {d},
        \\  n_block: {d},
        \\}}
        \\
    , .{ block_size / 1024, block_count });
    try metadata_writer.end();

    var stdout_buffer: [128]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    try stdout_writer.interface.print("{d} blocks\n", .{block_count});
    try stdout_writer.flush();
}

fn usage(io: std.Io) !void {
    try std.Io.File.stderr().writeStreamingAll(io,
        \\splitimg version zig, TinyARM Zig port
        \\usage: splitimg-zig infile outpath [blocksize]
        \\Create a multi-file disk image for the TinyARM HTTP block device.
        \\
        \\outpath must be a directory
        \\blocksize is the block size in KB
        \\
    );
}

test "metadata file format" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    var allocating = std.Io.Writer.Allocating.fromArrayList(std.testing.allocator, &list);
    try allocating.writer.print(
        \\{{
        \\  block_size: {d},
        \\  n_block: {d},
        \\}}
        \\
    , .{ 256, 2 });
    list = allocating.toArrayList();
    try std.testing.expectEqualStrings(
        \\{
        \\  block_size: 256,
        \\  n_block: 2,
        \\}
        \\
    , list.items);

    try std.testing.expect(fsu.isUrl("https://example.invalid"));
}
