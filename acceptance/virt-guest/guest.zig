//! The guest of acceptance/virt-bare-metal.sh: no OS, no device tree, entered at
//! EL1 with the MMU off. It uses each part of the `virt` machine once, reports
//! on the first UART and powers off.
const std = @import("std");

const gicd = 0x0800_0000;
const gicr = 0x080a_0000;
const uart0 = 0x0900_0000;
const uart1 = 0x0904_0000;
const rtc = 0x0901_0000;
const virtio = 0x0a00_0000;

/// What the script's config puts in RAM.
const image_addr = 0x4800_0000;
const word_addr = 0x4900_0000;
const display_addr = 0x4a00_0000;
const frame_addr = 0x4a10_0000;
const width = 64;
const height = 32;
const stride = 288;

/// More than the UART reports as room, far more than its FIFO.
const burst = 60_000;

const cores = 4;
var online: [cores]u32 align(64) = @splat(0);

comptime {
    asm (
        \\.section .text.boot, "ax"
        \\.global _start
        \\_start:
        \\  mov x0, #0
        \\// x0: the core, as PSCI CPU_ON passes it.
        \\.global _core
        \\_core:
        \\  ldr x1, =0x40200000
        \\  add x1, x1, x0, lsl #16
        \\  mov sp, x1
        \\  cbnz x0, 1f
        \\  bl guestMain
        \\1: bl coreMain
        \\2: wfi
        \\  b 2b
        \\
        \\// x0: a page that has new code. The barriers for it are a function of their
        \\// own: the JIT compiles the loop long before them.
        \\.global maintain, synchronize
        \\maintain:
        \\  add x1, x0, #4096
        \\1: ic ivau, x0
        \\  add x0, x0, #64
        \\  cmp x0, x1
        \\  b.lo 1b
        \\  ret
        \\synchronize:
        \\  dsb ish
        \\  isb
        \\  ret
    );
}
extern fn maintain(page: usize) void;
extern fn synchronize() void;
extern fn _core() callconv(.naked) void;

fn reg(comptime T: type, addr: usize) *volatile T {
    return @ptrFromInt(addr);
}

fn write(uart: usize, text: []const u8) void {
    for (text) |byte| {
        while (reg(u32, uart + 0x018).* & (1 << 5) != 0) {} // FR.TXFF
        reg(u32, uart).* = byte;
    }
}

fn print(comptime format: []const u8, args: anytype) void {
    var line: [128]u8 = undefined;
    write(uart0, std.fmt.bufPrint(&line, format ++ "\n", args) catch "line too long\n");
}

/// Lets the first UART's input interrupt (SPI 1) end a WFI. PSTATE.I stays set:
/// the core wakes and goes on.
fn wakeOnInput() void {
    const spi = 32 + 1;
    reg(u32, gicr + 0x014).* = 0; // GICR_WAKER
    reg(u32, gicd).* = 1 << 4 | 1 << 1; // ARE, group 1
    reg(u32, gicd + 0x084).* |= 1 << (spi - 32); // IGROUPR1
    reg(u8, gicd + 0x400 + spi).* = 0x80;
    reg(u64, gicd + 0x6000 + spi * 8).* = 0; // IROUTER: core 0
    reg(u32, gicd + 0x104).* = 1 << (spi - 32); // ISENABLER1
    asm volatile (
        \\msr icc_sre_el1, %[one]
        \\isb
        \\msr icc_pmr_el1, %[all]
        \\msr icc_igrpen1_el1, %[one]
        \\isb
        :
        : [one] "r" (@as(u64, 1)),
          [all] "r" (@as(u64, 0xff)),
    );
    reg(u32, uart0 + 0x038).* = 1 << 4 | 1 << 6; // IMSC: receive, receive timeout
}

fn psci(function: u64, a: u64, b: u64, c: u64) u64 {
    return asm volatile ("hvc #0"
        : [ret] "={x0}" (-> u64),
        : [function] "{x0}" (function),
          [a] "{x1}" (a),
          [b] "{x2}" (b),
          [c] "{x3}" (c),
        : .{ .memory = true, .x4 = true, .x5 = true, .x6 = true, .x7 = true });
}

export fn coreMain(core: usize) void {
    reg(u32, @intFromPtr(&online[core])).* = 1;
}

/// A virtqueue of one request at a time, polled.
const Queue = struct {
    const Desc = extern struct { addr: u64, len: u32, flags: u16, next: u16 };
    const memory = 0x4400_0000;

    base: usize,
    ring: usize,
    used: u16 = 0,

    fn open(slot: usize) Queue {
        const base = virtio + slot * 0x200;
        const ring = memory + slot * 0x1000;
        reg(u32, base + 0x070).* = 0;
        reg(u32, base + 0x070).* = 1 | 2; // ACKNOWLEDGE, DRIVER
        reg(u32, base + 0x024).* = 1;
        reg(u32, base + 0x020).* = 1; // VERSION_1
        reg(u32, base + 0x070).* = 1 | 2 | 8; // FEATURES_OK
        reg(u32, base + 0x030).* = 0;
        reg(u32, base + 0x038).* = 4;
        for ([_]usize{ 0x080, 0x090, 0x0a0 }, [_]usize{ 0, 0x100, 0x200 }) |register, offset| {
            reg(u32, base + register).* = @intCast(ring + offset);
            reg(u32, base + register + 4).* = 0;
        }
        reg(u32, base + 0x044).* = 1;
        reg(u32, base + 0x070).* = 1 | 2 | 8 | 4; // DRIVER_OK
        return .{ .base = base, .ring = ring };
    }

    /// Returns the used length.
    fn request(self: *Queue, parts: []const Desc) u32 {
        for (parts, 0..) |part, index| {
            const more: u16 = @intFromBool(index + 1 < parts.len);
            reg(u64, self.ring + index * 16).* = part.addr;
            reg(u32, self.ring + index * 16 + 8).* = part.len;
            reg(u16, self.ring + index * 16 + 12).* = part.flags | more;
            reg(u16, self.ring + index * 16 + 14).* = @intCast(index + 1);
        }
        reg(u16, self.ring + 0x104 + 2 * @as(usize, self.used % 4)).* = 0;
        barrier();
        reg(u16, self.ring + 0x102).* = self.used +% 1;
        barrier();
        reg(u32, self.base + 0x050).* = 0;
        while (reg(u16, self.ring + 0x202).* == self.used) barrier();
        defer self.used +%= 1;
        return reg(u32, self.ring + 0x204 + 8 * @as(usize, self.used % 4) + 4).*;
    }
};

/// Not a DSB, which would do the work of `synchronize` too.
fn barrier() void {
    asm volatile ("dmb sy" ::: .{ .memory = true });
}

const device_writes = 2;

/// One virtio-blk request; returns its status byte.
fn disk(queue: *Queue, kind: u32, sector: u64, data: ?[]u8) u8 {
    const header = 0x4500_0000;
    const status = 0x4500_0010;
    reg(u32, header).* = kind;
    reg(u32, header + 4).* = 0;
    reg(u64, header + 8).* = sector;
    reg(u8, status).* = 0xff;
    const head: Queue.Desc = .{ .addr = header, .len = 16, .flags = 0, .next = 0 };
    const tail: Queue.Desc = .{ .addr = status, .len = 1, .flags = device_writes, .next = 0 };
    if (data) |bytes| {
        const flags: u16 = if (kind == 0) device_writes else 0;
        _ = queue.request(&.{ head, .{ .addr = @intFromPtr(bytes.ptr), .len = @intCast(bytes.len), .flags = flags, .next = 0 }, tail });
    } else _ = queue.request(&.{ head, tail });
    return reg(u8, status).*;
}

/// Runs programs that the disk reads into the same page one after the other, as a
/// kernel does with a page of its file cache: no core writes that page. Returns how
/// many calls ran the code of an older one.
fn programs(drive: *Queue, count: u32) u32 {
    const file: *align(4096) [128]u32 = @ptrFromInt(0x4710_0000);
    const page: *align(4096) [128]u32 = @ptrFromInt(0x4720_0000);
    var wrong: u32 = 0;
    for (0..count) |number| {
        file[0] = 0xd280_0000 | @as(u32, @intCast(number)) << 5; // mov x0, #number
        file[1] = 0xd65f_03c0; // ret
        _ = disk(drive, 1, 1, @ptrCast(file));
        _ = disk(drive, 0, 1, @ptrCast(page));
        maintain(@intFromPtr(page));
        synchronize();
        for (0..500) |_| {
            wrong += @intFromBool(@as(*const fn () callconv(.c) u64, @ptrCast(page))() != number);
        }
    }
    return wrong;
}

export fn guestMain() void {
    const el = asm volatile ("mrs %[el], currentel"
        : [el] "=r" (-> u64),
    ) >> 2;
    print("el={d} word=0x{x} image={s}", .{ el, reg(u32, word_addr).*, @as([*]const u8, @ptrFromInt(image_addr))[0..5] });

    for (1..cores) |core| {
        if (psci(0xc400_0003, core, @intFromPtr(&_core), core) != 0) print("core {d} does not start", .{core});
    }
    for (1..cores) |core| while (reg(u32, @intFromPtr(&online[core])).* == 0) {};
    print("cores={d}", .{cores});

    print("time={d}", .{reg(u32, rtc).*});

    var ids: [32]u8 = undefined;
    for (&ids, 0..) |*id, slot| id.* = '0' + @as(u8, @intCast(reg(u32, virtio + slot * 0x200 + 8).*));
    print("virtio={s}", .{&ids});

    const random: [*]u8 = @ptrFromInt(0x4600_0000);
    var entropy = Queue.open(30);
    const filled = entropy.request(&.{.{ .addr = @intFromPtr(random), .len = 64, .flags = device_writes, .next = 0 }});
    print("random={d} {x}", .{ filled, random[0..16] });

    const sector: [*]u8 = @ptrFromInt(0x4700_0000);
    var drive = Queue.open(31);
    const read = disk(&drive, 0, 0, sector[0..512]);
    print("disk={s}", .{sector[0..4]});
    print("stale={d}", .{programs(&drive, 200)});
    for (sector[0..512], 0..) |*byte, index| byte.* = "guest data "[index % 11];
    const wrote = disk(&drive, 1, 1, sector[0..512]);
    print("status={d}{d}{d}{d}", .{ read, wrote, disk(&drive, 4, 0, null), disk(&drive, 0, 1 << 40, sector[0..512]) });
    var read_only = Queue.open(28);
    print("readonly={d}{d}", .{ disk(&read_only, 1, 0, sector[0..512]), disk(&read_only, 0, 0, sector[0..512]) });

    for (0..height) |y| for (0..width) |x| {
        reg(u32, display_addr + y * stride + x * 4).* = @intCast(x * 4 << 16 | y * 8 << 8 | 0x55);
    };
    reg(u32, frame_addr).* += 1;

    // As guests written for QEMU do, whose UART is never full.
    for (0..burst) |_| reg(u32, uart0).* = '.';
    write(uart0, "\n");

    write(uart1, "!");
    wakeOnInput();
    write(uart0, "? ");
    var answer: [16]u8 = undefined;
    var len: usize = 0;
    while (len < answer.len) {
        while (reg(u32, uart0 + 0x018).* & (1 << 4) != 0) asm volatile ("wfi"); // FR.RXFE
        const byte: u8 = @truncate(reg(u32, uart0).*);
        if (byte == '\r') break;
        answer[len] = byte;
        len += 1;
    }
    print("answer={s}", .{answer[0..len]});
    _ = psci(0x8400_0008, 0, 0, 0); // SYSTEM_OFF
}

pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, _: ?usize) noreturn {
        write(uart0, message);
        _ = psci(0x8400_0008, 0, 0, 0);
        unreachable;
    }
}.call);
