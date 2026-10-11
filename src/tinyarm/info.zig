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
    /// Ask init to return to the console handshake after the command instead
    /// of powering off (a warm-up round before a snapshot).
    again: bool = false,
    /// Ask init to run the command in a chroot instead of a runc container.
    direct: bool = false,
};

pub fn buildInfo(allocator: std.mem.Allocator, options: RuntimeOptions) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (options.entrypoint) |entrypoint| {
        try writeEscapedLine(allocator, &out, "e: ", entrypoint, .escape_newline);
    }
    if (options.args.len > 0) {
        const shell_script = options.entrypoint != null and
            std.mem.eql(u8, options.entrypoint.?, "/bin/sh") and
            options.args.len == 2 and
            std.mem.eql(u8, options.args[0], "-c");
        if (shell_script) {
            try writeEscapedLine(allocator, &out, "a: ", options.args[0], .escape_newline);
            // Multi-line scripts travel hex-encoded so for/if/do blocks keep
            // their newlines; one-liners stay readable in the info dump.
            if (std.mem.indexOfScalar(u8, options.args[1], '\n') != null) {
                try writeHexLine(allocator, &out, "x: ", options.args[1]);
            } else {
                try writeEscapedLine(allocator, &out, "s: ", options.args[1], .none);
            }
        } else {
            for (options.args) |arg| {
                try writeEscapedLine(allocator, &out, "a: ", arg, .escape_newline);
            }
            try out.appendSlice(allocator, "c: ");
            for (options.args, 0..) |arg, index| {
                if (index != 0) try out.append(allocator, ' ');
                try writeArg(allocator, &out, arg);
            }
            try out.append(allocator, '\n');
        }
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

    if (options.again) try out.appendSlice(allocator, "r: 1\n");
    if (options.direct) try out.appendSlice(allocator, "d: 1\n");

    var time_buf: [32]u8 = undefined;
    const timestamp = try std.fmt.bufPrint(&time_buf, "{d}", .{options.timestamp});
    try writeEscapedLine(allocator, &out, "t: ", timestamp, .none);

    return out.toOwnedSlice(allocator);
}

const EscapeMode = enum {
    none,
    escape_newline,
    escape_backslash_newline,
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
        switch (mode) {
            .escape_newline => if (c == '\n') {
                try out.appendSlice(allocator, "\\\n");
            } else {
                try out.append(allocator, c);
            },
            .escape_backslash_newline => switch (c) {
                '\\' => try out.appendSlice(allocator, "\\\\"),
                '\n' => try out.appendSlice(allocator, "\\n"),
                else => try out.append(allocator, c),
            },
            .none => try out.append(allocator, c),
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

fn writeHexLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), prefix: []const u8, value: []const u8) !void {
    try out.appendSlice(allocator, prefix);
    const hex = "0123456789abcdef";
    for (value) |byte| {
        try out.append(allocator, hex[byte >> 4]);
        try out.append(allocator, hex[byte & 0x0f]);
    }
    try out.append(allocator, '\n');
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
        \\a: -c
        \\s: echo ok
        \\t: 123
        \\
    , info);
}

test "runtime info writes multiline shell script hex-encoded" {
    const allocator = std.testing.allocator;
    const args = [_][]const u8{ "-c", "set -eu\nprintf \"%s\\n\" ok\n" };
    const info = try buildInfo(allocator, .{
        .entrypoint = "/bin/sh",
        .args = &args,
        .timestamp = 123,
    });
    defer allocator.free(info);

    try std.testing.expectEqualStrings(
        \\e: /bin/sh
        \\a: -c
        \\x: 736574202d65750a7072696e7466202225735c6e22206f6b0a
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
