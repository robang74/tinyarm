//! A guest of acceptance/virt-bare-metal.sh: a kernel that goes round more address
//! spaces than the CPU keeps translations of. All have a program at the same
//! addresses, over pages that differ. Between runs the kernel maps, protects and
//! writes pages of any space, code too, and gives out ASIDs again, each time with
//! one of the TLBIs that the architecture asks for. Whatever a run reads, writes,
//! calls or faults at must be what `model` finds in the page tables. With two cores
//! they take turns, so that one's TLBI is for what the other keeps.
const high = 0xffff_ff80_0000_0000; // physical memory, in TTBR1's half
const uart0 = high + 0x0900_0000;
const kernel_l1 = 0x4300_0000;
const tables = 0x4400_0000; // per space: level 1, 2 and 3
const pages = 0x4500_0000;

const page_size = 4096;
const spaces = 20;
const page_count = 48;
/// Most code is in the first pages, and most data in the others: a page with both
/// is never code for long enough to be compiled.
const code_pages = 12;
const steps = 40_000;

/// The program's addresses: its loop, the page it calls, those it adds up, of which
/// the last is mapped globally and the same everywhere, and one of code to write.
const region = 0x0040_0000;
const code_slot = 1;
const data_slot = 2;
const data_pages = 8;
const global_slot = data_slot + data_pages - 1;
const poke_slot = data_slot + data_pages;
const slot_count = poke_slot + 1;

comptime {
    asm (
        \\.section .text.boot, "ax"
        \\.global _start
        \\_start:
        \\  mov x0, #0
        \\// x0: the core, as PSCI CPU_ON passes it.
        \\.global _core
        \\_core:
        \\  ldr x1, =0x43000000       // kernel_l1: 1 GB of devices, 1 GB of RAM
        \\  ldr x2, =0x00000405
        \\  ldr x3, =0x40000701
        \\  stp x2, x3, [x1]
        \\  dsb sy
        \\  ldr x2, =0x00ff           // attribute 0 normal write-back, 1 device
        \\  msr mair_el1, x2
        \\  ldr x2, =0x12b5193519     // 39 bits each, 4 KB, 16-bit ASIDs from TTBR0
        \\  msr tcr_el1, x2
        \\  msr ttbr0_el1, x1
        \\  msr ttbr1_el1, x1
        \\  isb
        \\  tlbi vmalle1
        \\  dsb sy
        \\  isb
        \\  mrs x2, sctlr_el1
        \\  mov x3, #0x1005           // M, C, I
        \\  orr x2, x2, x3
        \\  msr sctlr_el1, x2
        \\  isb
        \\  ldr x1, =1f
        \\  br x1
        \\1:
        \\  adr x1, vectors
        \\  msr vbar_el1, x1
        \\  ldr x1, =0xffffff8040200000
        \\  add x1, x1, x0, lsl #16
        \\  mov sp, x1
        \\  bl guestMain
        \\2: wfi
        \\  b 2b
        \\
        \\// x0: Run, x1: where. Returns after the program's SVC or fault.
        \\.global runUser
        \\runUser:
        \\  stp x29, x30, [sp, #-96]!
        \\  stp x19, x20, [sp, #16]
        \\  stp x21, x22, [sp, #32]
        \\  stp x23, x24, [sp, #48]
        \\  stp x25, x26, [sp, #64]
        \\  stp x27, x28, [sp, #80]
        \\  str x0, [sp, #-16]!
        \\  msr elr_el1, x1
        \\  mov x2, #0x3c0
        \\  msr spsr_el1, x2
        \\  mov x10, x0
        \\  ldp x0, x1, [x10]
        \\  ldp x2, x3, [x10, #16]
        \\  ldp x4, x5, [x10, #32]
        \\  eret
        \\fromUser:
        \\  str x30, [sp, #-16]!
        \\  ldr x30, [sp, #16]
        \\  stp x0, x1, [x30]
        \\  stp x2, x3, [x30, #16]
        \\  stp x4, x5, [x30, #32]
        \\  mrs x0, esr_el1
        \\  mrs x1, far_el1
        \\  stp x0, x1, [x30, #48]
        \\  add sp, sp, #32
        \\  ldp x19, x20, [sp, #16]
        \\  ldp x21, x22, [sp, #32]
        \\  ldp x23, x24, [sp, #48]
        \\  ldp x25, x26, [sp, #64]
        \\  ldp x27, x28, [sp, #80]
        \\  ldp x29, x30, [sp], #96
        \\  ret
        \\
        \\.balign 2048
        \\vectors:
        \\.rept 8
        \\  b lost
        \\  .balign 128
        \\.endr
        \\  b fromUser
        \\  .balign 128
        \\.rept 7
        \\  b lost
        \\  .balign 128
        \\.endr
        \\lost:
        \\  mrs x0, esr_el1
        \\  mrs x1, elr_el1
        \\  mrs x2, far_el1
        \\  bl kernelFault
        \\
        \\// The program. x0: data, x1: code, x2: rounds, x3: the sum, x4: pages.
        \\.balign 4096
        \\.global program
        \\program:
        \\  mov x5, #0
        \\1:
        \\  add x6, x0, x5, lsl #12
        \\  ldr x7, [x6, #8]
        \\  ror x3, x3, #7
        \\  add x3, x3, x7
        \\  str x3, [x6, #8]
        \\  blr x1
        \\  eor x3, x3, x9
        \\  add x5, x5, #1
        \\  cmp x5, x4
        \\  b.ne 1b
        \\  subs x2, x2, #1
        \\  b.ne program
        \\  svc #0
        \\.balign 64
        \\1:
        \\  str w1, [x0, #64]         // another instruction for a page of code
        \\  subs x2, x2, #1
        \\  b.ne 1b
        \\  svc #0
        \\.balign 4096
    );
}
extern fn _core() callconv(.naked) void;
extern fn runUser(run: *Run, pc: u64) callconv(.c) void;
extern const program: u8;
/// Where the program's second part begins.
const poke_entry = 64;
/// In every page: 8 bytes that programs add up, and a function that returns a number.
const word_offset = 8;
const code_offset = 64;

const Run = extern struct { x: [6]u64, esr: u64 = 0, far: u64 = 0 };

const Access = enum(u2) { none, read, write };
const Mapping = struct { page: u8 = 0, access: Access = .none };
const Space = struct { asid: u16, slots: [slot_count]Mapping = @splat(.{}) };

var space: [spaces]Space = undefined;
var words: [page_count]u64 = undefined;
var numbers: [page_count]u16 = undefined;
/// TCR_EL1.A1: the ASID is TTBR1's, and a switch goes through an empty table, as on
/// Linux. Else it is TTBR0's, as on seL4.
var asid_in_ttbr1 = false;
var cores: u32 = 1;
var turn: u32 = 0;
var step: u32 = 0;
var wrong: u64 = 0;
var faults: u64 = 0;

fn at(comptime T: type, pa: u64) *volatile T {
    return @ptrFromInt(high + pa);
}

fn write(text: []const u8) void {
    for (text) |byte| {
        while (@as(*volatile u32, @ptrFromInt(uart0 + 0x018)).* & (1 << 5) != 0) {}
        @as(*volatile u32, @ptrFromInt(uart0)).* = byte;
    }
}

fn writeNumber(name: []const u8, value: u64) void {
    write(name);
    var digits: [16]u8 = undefined;
    var rest = value;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        digits[i] = "0123456789abcdef"[@as(usize, @intCast(rest & 15))];
        rest >>= 4;
        if (rest == 0) break;
    }
    write(digits[i..]);
}

fn powerOff() noreturn {
    asm volatile ("hvc #0"
        :
        : [function] "{x0}" (@as(u64, 0x8400_0008)), // PSCI SYSTEM_OFF
    );
    while (true) {}
}

export fn kernelFault(esr: u64, elr: u64, far: u64) noreturn {
    writeNumber("kernel fault esr=", esr);
    writeNumber(" elr=", elr);
    writeNumber(" far=", far);
    write("\n");
    powerOff();
}

var seed: u64 = 0x9e37_79b9_7f4a_7c15;
fn below(limit: u64) u64 {
    seed ^= seed << 13;
    seed ^= seed >> 7;
    seed ^= seed << 17;
    return (seed >> 11) % limit;
}

fn barrier() void {
    asm volatile ("dsb ish\nisb");
}

/// After a write to the code of `page`.
fn invalidateCode(page: u64) void {
    switch (below(6)) {
        0 => asm volatile ("ic ialluis"),
        1 => if (cores > 1) asm volatile ("ic ialluis") else asm volatile ("ic iallu"),
        else => asm volatile ("dc cvau, %[x]\ndsb ish\nic ivau, %[x]"
            :
            : [x] "r" (high + pages + page * page_size + code_offset),
        ),
    }
    barrier();
}

/// Invalidates what the TLBs have of `slot` in the space of `asid`, or more.
fn invalidatePage(asid: u64, slot: u64) void {
    const page = (region >> 12) + slot;
    const one = asid << 48 | page;
    const any = below(1 << 16) << 48 | page;
    asm volatile ("dsb ishst");
    const local = cores == 1 and below(2) == 0;
    switch (below(16)) {
        0 => if (local) asm volatile ("tlbi vmalle1") else asm volatile ("tlbi vmalle1is"),
        1, 2 => if (slot == global_slot)
            asm volatile ("tlbi vmalle1is")
        else
            invalidateSpace(asid, local),
        3, 4 => if (local) asm volatile ("tlbi vaae1, %[x]"
            :
            : [x] "r" (any),
        ) else asm volatile ("tlbi vaae1is, %[x]"
            :
            : [x] "r" (any),
        ),
        5, 6 => if (local) asm volatile ("tlbi vaale1, %[x]"
            :
            : [x] "r" (any),
        ) else asm volatile ("tlbi vaale1is, %[x]"
            :
            : [x] "r" (any),
        ),
        7...10 => if (local) asm volatile ("tlbi vale1, %[x]"
            :
            : [x] "r" (one),
        ) else asm volatile ("tlbi vale1is, %[x]"
            :
            : [x] "r" (one),
        ),
        else => if (local) asm volatile ("tlbi vae1, %[x]"
            :
            : [x] "r" (one),
        ) else asm volatile ("tlbi vae1is, %[x]"
            :
            : [x] "r" (one),
        ),
    }
    barrier();
}

fn invalidateSpace(asid: u64, local: bool) void {
    if (local) asm volatile ("tlbi aside1, %[x]"
        :
        : [x] "r" (asid << 48),
    ) else asm volatile ("tlbi aside1is, %[x]"
        :
        : [x] "r" (asid << 48),
    );
}

fn entry(index: u64, slot: u64) *volatile u64 {
    return at(u64, tables + (index * 3 + 2) * page_size + ((region >> 12) + slot) % 512 * 8);
}

fn descriptor(slot: u64, mapping: Mapping) u64 {
    if (mapping.access == .none) return 0;
    const read_only: u64 = if (mapping.access == .read) 1 << 7 else 0;
    const not_global: u64 = if (slot == global_slot) 0 else 1 << 11;
    // Inner shareable, AF, for EL0 too, and not for EL1 to execute.
    return pages + @as(u64, mapping.page) * page_size | 0x743 | 1 << 53 | read_only | not_global;
}

/// What `slot` may show next. Now and then code is data, and data code.
fn randomMapping(slot: u64) Mapping {
    const code = (slot == code_slot or slot == poke_slot) != (below(60) == 0);
    return .{
        .page = @intCast(if (code) below(code_pages) else code_pages + below(page_count - code_pages)),
        .access = switch (below(50)) {
            0 => .none,
            1 => .read,
            else => if (slot == code_slot) .read else .write,
        },
    };
}

/// A slot that is not the same in all spaces.
fn randomSlot() u64 {
    return switch (below(6)) {
        0, 1 => code_slot,
        2 => poke_slot,
        else => data_slot + below(data_pages - 1),
    };
}

/// Maps `slot` anew: break, TLBI, make. An entry that was invalid is in no TLB.
fn map(index: u64, slot: u64, mapping: Mapping) void {
    const was = space[index].slots[slot];
    space[index].slots[slot] = mapping;
    const pte = entry(index, slot);
    if (was.access != .none) {
        // Less access to the same page needs no break.
        pte.* = if (was.page == mapping.page) descriptor(slot, mapping) else 0;
        invalidatePage(space[index].asid, slot);
    }
    pte.* = descriptor(slot, mapping);
    barrier();
}

fn mapGlobal(mapping: Mapping) void {
    for (0..spaces) |index| entry(index, global_slot).* = 0;
    // Whatever the ASID it names, a TLBI by address is for global entries too.
    invalidatePage(below(1 << 16), global_slot);
    for (0..spaces) |index| {
        space[index].slots[global_slot] = mapping;
        entry(index, global_slot).* = descriptor(global_slot, mapping);
    }
    barrier();
}

fn unusedAsid() u16 {
    while (true) {
        const asid: u16 = @intCast(1 + below(40) * 0x101);
        for (space) |other| {
            if (other.asid == asid) break;
        } else return asid;
    }
}

fn number(page: u64, value: u16) u32 {
    numbers[page] = value;
    return 0xd280_0009 | @as(u32, value) << 5; // movz x9, #value
}

/// Something that a kernel does to memory and its map, before the next program.
fn change() void {
    const index = if (below(2) == 0) below(5) else below(spaces);
    switch (below(10)) {
        0...3 => {
            const slot = randomSlot();
            map(index, slot, randomMapping(slot));
        },
        4, 5 => {
            const slot = data_slot + below(data_pages - 1);
            var mapping = space[index].slots[slot];
            mapping.access = if (below(6) == 0) @fromBackingInt(@intCast(below(3))) else .write;
            map(index, slot, mapping);
        },
        6 => mapGlobal(randomMapping(global_slot)),
        7 => {
            const page = below(code_pages);
            at(u32, pages + page * page_size + code_offset).* = number(page, @intCast(below(1 << 16)));
            invalidateCode(page);
        },
        8 => {
            const page = below(page_count);
            words[page] = below(1 << 50);
            at(u64, pages + page * page_size + word_offset).* = words[page];
        },
        else => {
            // The space ends, and its ASID is free for others.
            for (1..slot_count) |slot| {
                if (slot != global_slot) entry(index, slot).* = 0;
            }
            asm volatile ("dsb ishst");
            invalidateSpace(space[index].asid, cores == 1 and below(2) == 0);
            barrier();
            space[index].asid = unusedAsid();
            for (1..slot_count) |slot| {
                if (slot == global_slot) continue;
                space[index].slots[slot].access = .none;
                map(index, slot, randomMapping(slot));
            }
        },
    }
}

fn enter(index: u64, core: *Core) void {
    if (core.asid_in_ttbr1 != asid_in_ttbr1) {
        core.asid_in_ttbr1 = asid_in_ttbr1;
        const a1: u64 = 1 << 22;
        const tcr: u64 = asm volatile ("mrs %[x], tcr_el1"
            : [x] "=r" (-> u64),
        );
        asm volatile ("msr ttbr0_el1, %[x]\nisb"
            :
            : [x] "r" (@as(u64, tables + spaces * 3 * page_size)),
        );
        asm volatile ("msr tcr_el1, %[x]\nisb\ntlbi vmalle1\ndsb ish\nisb"
            :
            : [x] "r" (if (asid_in_ttbr1) tcr | a1 else tcr & ~a1),
        );
    }
    const table = tables + index * 3 * page_size;
    const asid = @as(u64, space[index].asid) << 48;
    if (asid_in_ttbr1) {
        asm volatile ("msr ttbr0_el1, %[none]\nisb\nmsr ttbr1_el1, %[kernel]\nisb\nmsr ttbr0_el1, %[table]\nisb"
            :
            : [none] "r" (@as(u64, tables + spaces * 3 * page_size)),
              [kernel] "r" (kernel_l1 | asid),
              [table] "r" (table),
        );
    } else {
        asm volatile ("msr ttbr0_el1, %[table]\nisb"
            :
            : [table] "r" (table | asid),
        );
    }
}

const svc = 0x15;
const instruction_abort = 0x20;
const data_abort = 0x24;

/// What the program must have done, by the page tables and what is in the pages.
fn model(index: u64, run: *Run) void {
    const slots = &space[index].slots;
    run.far = 0;
    while (true) {
        run.x[5] = 0;
        while (run.x[5] != run.x[4]) : (run.x[5] += 1) {
            const data = slots[data_slot + run.x[5]];
            const addr = region + (data_slot + run.x[5]) * page_size + word_offset;
            if (data.access == .none) {
                run.esr = data_abort;
                run.far = addr;
                return;
            }
            const sum = (run.x[3] >> 7 | run.x[3] << 57) +% words[data.page];
            run.x[3] = sum;
            if (data.access == .read) {
                run.esr = data_abort | 1 << 6; // WnR
                run.far = addr;
                return;
            }
            words[data.page] = sum;
            if (slots[code_slot].access == .none) {
                run.esr = instruction_abort;
                run.far = region + code_slot * page_size + code_offset;
                return;
            }
            run.x[3] ^= numbers[slots[code_slot].page];
        }
        run.x[2] -= 1;
        if (run.x[2] == 0) break;
    }
    run.esr = svc;
}

const Core = struct { asid_in_ttbr1: bool = false };

fn takeStep(core: *Core) void {
    if (below(600) == 0) asid_in_ttbr1 = !asid_in_ttbr1;
    if (below(3) == 0) change();
    // Some come back again and again, as the services of a microkernel do.
    const index = if (below(4) != 0) below(5) else below(spaces);
    enter(index, core);
    const code = space[index].slots[poke_slot];
    if (code.access == .write and below(8) == 0) {
        // The program itself writes code, maybe that of another.
        var poke: Run = .{ .x = .{ region + poke_slot * page_size, number(code.page, @intCast(below(1 << 16))), 1 + below(3), 0, 0, 0 } };
        runUser(&poke, region + poke_entry);
        if (poke.esr >> 26 != svc) wrong += 1;
        invalidateCode(code.page);
    }
    var run: Run = .{ .x = .{
        region + data_slot * page_size,
        region + code_slot * page_size + code_offset,
        1 + below(60),
        below(1 << 50),
        data_pages,
        0,
    } };
    var expected = run;
    model(index, &expected);
    runUser(&run, region);
    const class = run.esr >> 26;
    run.esr = if (class == data_abort) class | (run.esr & (1 << 6)) else class;
    if (class == svc) run.far = 0 else faults += 1;
    var same = run.esr == expected.esr and run.far == expected.far;
    for (run.x, expected.x) |got, want| {
        if (got != want) same = false;
    }
    for (0..page_count) |page| {
        const word = at(u64, pages + page * page_size + word_offset);
        if (word.* != words[page]) {
            same = false;
            word.* = words[page];
        }
    }
    if (!same) {
        wrong += 1;
        if (wrong <= 3) {
            writeNumber("step=", step);
            writeNumber(" esr=", run.esr);
            writeNumber("/", expected.esr);
            writeNumber(" far=", run.far);
            writeNumber("/", expected.far);
            writeNumber(" sum=", run.x[3]);
            writeNumber("/", expected.x[3]);
            write("\n");
        }
    }
}

export fn guestMain(id: u64) void {
    var core: Core = .{};
    if (id == 0) {
        for (0..page_count) |page| {
            const base = pages + page * page_size;
            words[page] = below(1 << 50);
            at(u64, base + word_offset).* = words[page];
            at(u32, base + code_offset).* = number(page, @intCast(below(1 << 16)));
            // Every other function writes its link register, and so is none that the
            // JIT makes part of the program's own code.
            const rest = [_]u32{ 0xaa1e_03ea, 0xaa0a_03fe, 0xd65f_03c0 }; // mov x10, x30; mov x30, x10; ret
            for (rest[if (page % 2 == 0) 0 else 2..], 1..) |word, i| at(u32, base + code_offset + i * 4).* = word;
        }
        const code_pa = @intFromPtr(&program) - high;
        const global = randomMapping(global_slot);
        for (&space) |*new| new.asid = 0;
        for (&space, 0..) |*new, index| {
            const table = tables + index * 3 * page_size;
            new.* = .{ .asid = unusedAsid() };
            at(u64, table).* = table + page_size | 3;
            at(u64, table + page_size + (region >> 21) * 8).* = table + 2 * page_size | 3;
            entry(index, 0).* = code_pa | 0x7c3 | 1 << 53; // global, read-only
            for (1..slot_count) |slot| {
                if (slot != global_slot) map(index, slot, randomMapping(slot));
            }
            new.slots[global_slot] = global;
            entry(index, global_slot).* = descriptor(global_slot, global);
        }
        asm volatile ("ic ialluis");
        barrier();
        const started = asm volatile ("hvc #0"
            : [ret] "={x0}" (-> u64),
            : [function] "{x0}" (@as(u64, 0xc400_0003)), // PSCI CPU_ON
              [core] "{x1}" (@as(u64, 1)),
              [entry] "{x2}" (@intFromPtr(&_core) - high),
              [context] "{x3}" (@as(u64, 1)),
        );
        if (started == 0) @atomicStore(u32, &cores, 2, .release);
    } else {
        while (@atomicLoad(u32, &cores, .acquire) != 2) {}
    }
    while (true) {
        while (@atomicLoad(u32, &turn, .acquire) != id) {}
        if (step == steps) break;
        takeStep(&core);
        step += 1;
        @atomicStore(u32, &turn, @intCast(below(cores)), .release);
    }
    if (id != 0) @atomicStore(u32, &turn, 0, .release);
    if (id != 0) return;
    writeNumber("cores=", cores);
    write(if (faults > steps / 200) " faults=some" else " faults=few");
    writeNumber(" wrong=", wrong);
    write("\n");
    powerOff();
}
