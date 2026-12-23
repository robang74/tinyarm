//! What the JITs' translation tables have in common. A table is an array of
//! entries whose `tag` starts with VA[63:12]; compiled code indexes it by the low
//! bits of the page number. Tables are large, so a flush goes by a list of the
//! entries in use instead of looking at all of them.
const std = @import("std");

pub const invalid_tag: u64 = std.math.maxInt(u64);

pub const Half = enum { none, user, kernel };

/// Whose address a tag holds: VA[55] is its bit 43.
pub inline fn halfOf(tag: u64) Half {
    if (tag == invalid_tag) return .none;
    return if ((tag >> 43) & 1 == 0) .user else .kernel;
}

/// Which entries of one table are in use, up to `capacity` of each half. User
/// (VA[55] == 0) and kernel ones apart: a TTBR0 write drops the user's, and must
/// not pay for the kernel's, which stay. A kernel that touches much memory (seL4
/// clears all of it) fills its list once and for all.
pub fn UsedEntries(comptime capacity: usize) type {
    return extern struct {
        const Self = @This();

        user: List = .{},
        kernel: List = .{},

        const List = extern struct {
            indices: [capacity]u16 = undefined,
            len: u32 = 0,
            overflow: bool = false,

            fn add(self: *List, index: usize) void {
                if (self.len < capacity) {
                    self.indices[self.len] = @intCast(index);
                    self.len += 1;
                } else {
                    self.overflow = true;
                }
            }
        };

        inline fn list(self: *Self, half: Half) *List {
            return if (half == .kernel) &self.kernel else &self.user;
        }

        /// Before entry `index` of `table` gets `tag`.
        pub inline fn note(self: *Self, table: anytype, index: usize, tag: u64) void {
            const half = halfOf(tag);
            if (halfOf(table[index].tag) != half) self.list(half).add(index);
        }

        /// Drops every entry of `table` that belongs to `half`: the ones listed,
        /// or after an overflow all that are found. An index may be listed for an
        /// entry that the other half has taken since.
        pub fn drop(self: *Self, table: anytype, comptime half: Half) void {
            const used = self.list(half);
            if (used.overflow) {
                for (table) |*entry| {
                    if (halfOf(entry.tag) == half) entry.tag = invalid_tag;
                }
            } else {
                for (used.indices[0..used.len]) |index| {
                    const entry = &table[index];
                    if (halfOf(entry.tag) == half) entry.tag = invalid_tag;
                }
            }
            used.len = 0;
            used.overflow = false;
        }

        /// `drop` of the user half that saves the entries in `out`, those that
        /// came first, as far as there is room. Returns how many.
        pub fn takeUser(self: *Self, table: anytype, out: anytype) usize {
            var taken: usize = 0;
            for (self.user.indices[0..self.user.len]) |index| {
                const entry = &table[index];
                if (halfOf(entry.tag) != .user) continue;
                if (taken < out.len) {
                    out[taken] = entry.*;
                    taken += 1;
                }
                entry.tag = invalid_tag;
            }
            if (!self.user.overflow) self.user.len = 0;
            self.drop(table, .user);
            return taken;
        }

        pub fn dropAll(self: *Self, table: anytype) void {
            self.drop(table, .user);
            self.drop(table, .kernel);
        }
    };
}

test "a user flush leaves kernel entries, also when their list has overflowed" {
    const Entry = struct { tag: u64 = invalid_tag };
    var table: [64]Entry = @splat(.{});
    var used: UsedEntries(4) = .{};
    const kernel: u64 = 1 << 43;
    for (0..8) |index| {
        used.note(&table, index, kernel | index);
        table[index].tag = kernel | index;
    }
    try std.testing.expect(used.kernel.overflow);
    for ([_]usize{ 3, 9, 10 }) |index| {
        used.note(&table, index, index);
        table[index].tag = index;
    }
    // An entry the list does not have shows whether the whole table is read.
    table[20].tag = 20;
    used.drop(&table, .user);
    try std.testing.expectEqual(@as(u64, 20), table[20].tag);
    for ([_]usize{ 3, 9, 10 }) |index| try std.testing.expectEqual(invalid_tag, table[index].tag);
    try std.testing.expectEqual(kernel | 7, table[7].tag);

    // A user overflow is answered by one look at the whole table, not by one
    // for each flush from then on.
    for (32..40) |index| {
        used.note(&table, index, index);
        table[index].tag = index;
    }
    used.drop(&table, .user);
    for (32..40) |index| try std.testing.expectEqual(invalid_tag, table[index].tag);
    table[20].tag = 20;
    used.drop(&table, .user);
    try std.testing.expectEqual(@as(u64, 20), table[20].tag);

    used.dropAll(&table);
    for (0..8) |index| try std.testing.expectEqual(invalid_tag, table[index].tag);
}

test "the first user entries are taken, and none stays" {
    const Entry = struct { tag: u64 = invalid_tag };
    var table: [64]Entry = @splat(.{});
    var used: UsedEntries(6) = .{};
    const kernel: u64 = 1 << 43;
    for ([_]u64{ 9, 5, kernel | 12, 7, 30, 31 }) |tag| {
        const index: usize = @intCast(tag & 63);
        used.note(&table, index, tag);
        table[index].tag = tag;
    }
    table[5].tag = invalid_tag; // as after a TLBI
    var out: [2]Entry = undefined;
    try std.testing.expectEqual(2, used.takeUser(&table, &out));
    try std.testing.expectEqual(9, out[0].tag);
    try std.testing.expectEqual(7, out[1].tag);
    for (table, 0..) |entry, index| try std.testing.expectEqual(if (index == 12) kernel | 12 else invalid_tag, entry.tag);
    try std.testing.expectEqual(0, used.takeUser(&table, &out));

    for (20..30) |index| {
        used.note(&table, index, index);
        table[index].tag = index;
    }
    try std.testing.expect(used.user.overflow);
    try std.testing.expectEqual(2, used.takeUser(&table, &out));
    for (20..30) |index| try std.testing.expectEqual(invalid_tag, table[index].tag);
    try std.testing.expect(!used.user.overflow);
}
