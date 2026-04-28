const std = @import("std");

pub const RuntimeOptions = struct {
    entrypoint: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
    mounts: []const []const u8 = &.{},
    net: ?[]const u8 = null,
    mac: ?[]const u8 = null,
    external_bundle: ?[]const u8 = null,
    timestamp: i64,
};

pub fn buildInfo(allocator: std.mem.Allocator, options: RuntimeOptions) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (options.entrypoint) |entrypoint| {
        try writeEscapedLine(allocator, &out, "e: ", entrypoint, .escape_newline);
    }
    if (options.args.len > 0) {
        try out.appendSlice(allocator, "c: ");
        for (options.args, 0..) |arg, index| {
            if (index != 0) try out.append(allocator, ' ');
            try writeArg(allocator, &out, arg);
        }
        try out.append(allocator, '\n');
    }
    for (options.env) |env| {
        try writeEscapedLine(allocator, &out, "env: ", env, .escape_newline);
    }
    for (options.mounts) |mount| {
        try writeEscapedLine(allocator, &out, "m: ", mount, .escape_newline);
    }
    if (options.net != null) {
        try writeEscapedLine(allocator, &out, "n: ", options.mac orelse "", .none);
    }
    if (options.external_bundle) |bundle| {
        try writeEscapedLine(allocator, &out, "b: ", bundle, .none);
    }

    var time_buf: [32]u8 = undefined;
    const timestamp = try std.fmt.bufPrint(&time_buf, "{d}", .{options.timestamp});
    try writeEscapedLine(allocator, &out, "t: ", timestamp, .none);

    return out.toOwnedSlice(allocator);
}

const EscapeMode = enum {
    none,
    escape_newline,
};

fn writeEscapedLine(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    prefix: []const u8,
    value: []const u8,
    mode: EscapeMode,
) !void {
    try out.appendSlice(allocator, prefix);
    for (value) |c| {
        if (mode == .escape_newline and c == '\n') {
            try out.appendSlice(allocator, "\\\n");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\n');
}

fn writeArg(allocator: std.mem.Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    for (arg) |c| {
        if (c == ' ' or c == '\n') {
            try out.append(allocator, '\\');
        }
        try out.append(allocator, c);
    }
}

test "runtime info matches patched TinyARM conventions" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-c", "echo ok" };
    const info = try buildInfo(allocator, .{
        .entrypoint = "/bin/sh",
        .args = &args,
        .timestamp = 123,
    });
    defer allocator.free(info);

    try std.testing.expectEqualStrings(
        \\e: /bin/sh
        \\c: -c echo\ ok
        \\t: 123
        \\
    , info);
}

test "runtime info writes network mac line" {
    const allocator = std.testing.allocator;
    const info = try buildInfo(allocator, .{
        .net = "user",
        .mac = "02:00:00:00:00:01",
        .timestamp = 123,
    });
    defer allocator.free(info);

    try std.testing.expectEqualStrings(
        \\n: 02:00:00:00:00:01
        \\t: 123
        \\
    , info);
}

test "runtime info writes mounted host paths" {
    const allocator = std.testing.allocator;
    const mounts = [_][]const u8{"workspace"};
    const info = try buildInfo(allocator, .{
        .mounts = &mounts,
        .timestamp = 123,
    });
    defer allocator.free(info);

    try std.testing.expectEqualStrings(
        \\m: workspace
        \\t: 123
        \\
    , info);
}
