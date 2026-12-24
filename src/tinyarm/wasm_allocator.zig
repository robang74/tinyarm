//! Thread-safe segregated-freelist allocator for multi-threaded WebAssembly
//! (`wasm32-wasi` with shared linear memory + atomics).
//!
//! Zig's `std.heap.BrkAllocator` / `std.heap.WasmAllocator` reject
//! `!builtin.single_threaded`. This allocator implements the same power-of-two
//! slab + big-page freelist over `@wasmMemoryGrow(0, ...)` protected by an
//! atomic spinlock, so concurrent allocations from SMP Web Workers are safe.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const math = std.math;

const page_size: usize = 64 * 1024;
const huge_threshold: usize = 256 * 1024;
const max_usize = math.maxInt(usize);
const bigpage_count = max_usize / page_size;
const min_class = math.log2(math.ceilPowerOfTwoAssert(usize, 1 + @sizeOf(usize)));
const size_class_count = math.log2(page_size) - min_class;
const big_size_class_count = math.log2(bigpage_count) + 1;

const HugeFree = struct {
    addr: usize = 0,
    pages: usize = 0,
};

const State = struct {
    lock: std.atomic.Mutex = .unlocked,
    next_addrs: [size_class_count]usize = @splat(0),
    frees: [size_class_count]usize = @splat(0),
    big_frees: [big_size_class_count]usize = @splat(0),
    huge_frees: [32]HugeFree = @splat(.{}),
};

inline fn isHuge(len: usize, alignment: Alignment) bool {
    return len >= huge_threshold and alignment.toByteUnits() <= page_size;
}

inline fn exactPages(len: usize) ?usize {
    const aligned = math.add(usize, len, page_size - 1) catch return null;
    return aligned / page_size;
}

var state: State = .{};

pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &vtable,
};

const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

inline fn lockState() void {
    if (comptime builtin.single_threaded) return;
    while (!state.lock.tryLock()) std.atomic.spinLoopHint();
}

inline fn unlockState() void {
    if (comptime builtin.single_threaded) return;
    state.lock.unlock();
}

fn slotSizeAndClass(len: usize, alignment: Alignment) ?struct { slot_size: usize, class: usize } {
    const actual_len = @max(len +| @sizeOf(usize), alignment.toByteUnits());
    const slot_size = math.ceilPowerOfTwo(usize, actual_len) catch return null;
    const class = math.log2(slot_size) - min_class;
    return .{ .slot_size = slot_size, .class = class };
}

fn growPages(pages: usize) ?usize {
    if (pages == 0) return null;
    const page_index = @wasmMemoryGrow(0, pages);
    if (page_index < 0) return null;
    const idx: usize = @intCast(page_index);
    return math.mul(usize, idx, page_size) catch null;
}

fn allocPagesLocked(pages: usize) ?usize {
    return takeHugeFree(pages) orelse growPages(pages);
}

/// `len` zeroed bytes, freed through `allocator`. Pages straight from
/// memory.grow are zero and cost the host nothing until they are touched, so
/// only recycled ones are cleared.
pub fn allocZeroed(len: usize) Allocator.Error![]u8 {
    std.debug.assert(isHuge(len, .@"1"));
    const pages = exactPages(len) orelse return error.OutOfMemory;
    lockState();
    defer unlockState();
    if (takeHugeFree(pages)) |addr| {
        const buf = @as([*]u8, @ptrFromInt(addr))[0..len];
        @memset(buf, 0);
        return buf;
    }
    const addr = growPages(pages) orelse return error.OutOfMemory;
    return @as([*]u8, @ptrFromInt(addr))[0..len];
}

fn takeHugeFree(pages: usize) ?usize {
    if (pages == 0) return null;
    var best_idx: ?usize = null;
    var best_pages: usize = max_usize;
    for (state.huge_frees, 0..) |slot, i| {
        if (slot.addr != 0 and slot.pages >= pages and slot.pages < best_pages) {
            best_idx = i;
            best_pages = slot.pages;
            if (slot.pages == pages) break;
        }
    }
    const idx = best_idx orelse return null;
    const slot = &state.huge_frees[idx];
    const addr = slot.addr;
    if (slot.pages == pages) {
        slot.* = .{};
    } else {
        slot.addr = addr + pages * page_size;
        slot.pages -= pages;
    }
    return addr;
}

fn releaseHugeFree(in_addr: usize, in_pages: usize) void {
    if (in_pages == 0) return;
    var addr = in_addr;
    var pages = in_pages;
    // Coalesce with any adjacent free ranges in `huge_frees`.
    var merged = true;
    while (merged) {
        merged = false;
        const end_addr = addr + pages * page_size;
        for (&state.huge_frees) |*slot| {
            if (slot.addr == 0) continue;
            const slot_end = slot.addr + slot.pages * page_size;
            if (slot_end == addr) {
                addr = slot.addr;
                pages += slot.pages;
                slot.* = .{};
                merged = true;
            } else if (end_addr == slot.addr) {
                pages += slot.pages;
                slot.* = .{};
                merged = true;
            }
        }
    }
    var min_idx: usize = 0;
    var min_pages: usize = max_usize;
    for (&state.huge_frees, 0..) |*slot, i| {
        if (slot.addr == 0) {
            slot.* = .{ .addr = addr, .pages = pages };
            return;
        }
        if (slot.pages < min_pages) {
            min_pages = slot.pages;
            min_idx = i;
        }
    }
    if (pages > min_pages) {
        state.huge_frees[min_idx] = .{ .addr = addr, .pages = pages };
    }
}

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    if (len == 0) return @ptrFromInt(alignment.toByteUnits());
    if (isHuge(len, alignment)) {
        const pages = exactPages(len) orelse return null;
        lockState();
        defer unlockState();
        const addr = allocPagesLocked(pages) orelse return null;
        return @ptrFromInt(addr);
    }
    const info = slotSizeAndClass(len, alignment) orelse return null;
    lockState();
    defer unlockState();

    if (info.class < size_class_count) {
        const addr = blk: {
            const top = state.frees[info.class];
            if (top != 0) {
                const node: *usize = @ptrFromInt(top);
                state.frees[info.class] = node.*;
                break :blk top;
            }
            const next = state.next_addrs[info.class];
            if ((next % page_size) == 0) {
                const base = allocPagesLocked(1) orelse return null;
                state.next_addrs[info.class] = base +% info.slot_size;
                break :blk base;
            }
            state.next_addrs[info.class] = next +% info.slot_size;
            break :blk next;
        };
        return @ptrFromInt(addr);
    }

    const big_class = info.class - size_class_count;
    const top = state.big_frees[big_class];
    if (top != 0) {
        const node: *usize = @ptrFromInt(top);
        state.big_frees[big_class] = node.*;
        return @ptrFromInt(top);
    }
    const pow2_pages = @as(usize, 1) << @intCast(big_class);
    const addr = allocPagesLocked(pow2_pages) orelse return null;
    return @ptrFromInt(addr);
}

fn resize(_: *anyopaque, buf: []u8, alignment: Alignment, new_len: usize, _: usize) bool {
    if (buf.len == 0) return new_len == 0;
    if (isHuge(buf.len, alignment)) {
        if (!isHuge(new_len, alignment)) return false;
        const old_pages = exactPages(buf.len) orelse return false;
        const new_pages = exactPages(new_len) orelse return false;
        return old_pages == new_pages;
    }
    if (isHuge(new_len, alignment)) return false;
    const old_info = slotSizeAndClass(buf.len, alignment) orelse return false;
    if (new_len == 0) return true;
    const new_info = slotSizeAndClass(new_len, alignment) orelse return false;
    return new_info.slot_size <= old_info.slot_size and
        (old_info.class < size_class_count or new_info.class == old_info.class);
}

fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    return if (resize(ctx, buf, alignment, new_len, ret_addr)) buf.ptr else null;
}

fn free(_: *anyopaque, buf: []u8, alignment: Alignment, _: usize) void {
    if (buf.len == 0) return;
    if (isHuge(buf.len, alignment)) {
        const pages = exactPages(buf.len) orelse return;
        const addr = @intFromPtr(buf.ptr);
        lockState();
        defer unlockState();
        releaseHugeFree(addr, pages);
        return;
    }
    const info = slotSizeAndClass(buf.len, alignment) orelse return;
    const addr = @intFromPtr(buf.ptr);
    const node: *usize = @ptrFromInt(addr);
    lockState();
    defer unlockState();

    if (info.class < size_class_count) {
        node.* = state.frees[info.class];
        state.frees[info.class] = addr;
    } else {
        const big_class = info.class - size_class_count;
        node.* = state.big_frees[big_class];
        state.big_frees[big_class] = addr;
    }
}
