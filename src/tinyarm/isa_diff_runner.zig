//! tinyarm side of isa-diff (tools/isa-diff): runs each test case's
//! instruction word on the emulator at EL0 and writes the resulting state in
//! the same format as the hardware runner (tools/isa-diff/hwrun.c), so the
//! two result files compare record by record.
//!
//! The guest sees the same virtual layout as the hardware runner's process:
//! a read-only executable code page filled with UDF #0 with the word in the
//! middle, a read-write data region, nothing else mapped at EL0. Exceptions
//! are taken to EL1 (VBAR points at a page of `b .`), and the syndrome is
//! turned into the signal Linux would deliver for it.
//!
//! Case files of version 2 hold instruction streams (see tools/isa-diff); the
//! interpreter and threaded engines run them in whole blocks, as for a guest.
//! Those of version 3 have streams that loop and make system calls, which return.
//!
//! Built with -Daot-blocks, `--engine aot` is the threaded engine with the
//! compiled regions on (tools/isa-diff/aot.py makes regions of streams).
//!
//! usage: isa-diff-runner <cases.bin> <results.bin> [--engine reference|interpreter|threaded|aot|fast|aot_fast] [--threads N]
const std = @import("std");
const builtin = @import("builtin");
const boot = @import("boot.zig");
const memory = @import("memory.zig");
const aarch64 = @import("aarch64_cpu.zig");
const fast_engine = @import("aarch64_fast.zig");
const arm64_jit = @import("arm64_jit/runtime.zig");
const x86_jit = @import("x86_jit/runtime.zig");
const wasm_jit = @import("wasm_jit/runtime.zig");
const wasm_allocator = @import("wasm_allocator.zig");
const Cpu = aarch64.Cpu;

const code_va: u64 = 0x0000_0010_0000_0000;
const insn_va: u64 = code_va + 0x800;
const data_va: u64 = 0x0000_0010_0001_0000;
const data_size: usize = 0x2000;
/// Far from the case's pages (own L1-L3 tables), so EL0 accesses near
/// them fault as unmapped, as on hardware.
const vec_va: u64 = 0x0000_7000_0000_0000;

// Physical layout inside the RAM buffer (offsets from boot.ram_base_addr).
const l0_off: usize = 0x0000;
const l1_off: usize = 0x1000;
const l2_off: usize = 0x2000;
const l3_off: usize = 0x3000;
const vec_l1_off: usize = 0x4000;
const vec_l2_off: usize = 0x5000;
const vec_l3_off: usize = 0x6000;
const code_off: usize = 0x10000;
const data_off: usize = 0x20000;
const vec_off: usize = 0x30000;
const ram_size: usize = 0x40000;

const pte_valid: u64 = 1 << 0;
const pte_table: u64 = 1 << 1;
const pte_page: u64 = 1 << 1;
const pte_ap_el0: u64 = 1 << 6;
const pte_ap_ro: u64 = 1 << 7;
const pte_af: u64 = 1 << 10;
const pte_sh_inner: u64 = 3 << 8;
const pte_pxn: u64 = 1 << 53;
const pte_uxn: u64 = 1 << 54;

/// Instructions a case may retire, the exception entry included (streams are
/// at most 256 words; those of version 2 branch forward only).
const max_steps_forward = 4096;
const max_steps_loops = 40_000;
const max_stream = 256;
/// The 64-bit EL0 vector of version 3: SVC returns, anything else ends the case as
/// elsewhere. mrs x18, esr_el1; lsr x18, x18, #26; sub x18, x18, #0x15; cbnz x18, 1f; eret; 1:
const syscall_handler = [_]u32{ 0xd538_5212, 0xd35a_fe52, 0xd100_5652, 0xb500_0052, 0xd69f_03e0 };

const State = extern struct {
    x: [31]u64,
    sp: u64,
    nzcv: u64,
    fpcr: u64,
    v: [32]u128,
};

const Case = extern struct {
    word: u32,
    state: u16,
    enc: u16,
};

/// Version 2 case files: instruction streams from a word pool.
const Stream = extern struct {
    word: u32,
    state: u16,
    nwords: u16,
    offset: u32,
};

const CaseView = struct {
    words: []align(1) const u32,
    state: u16,
};

const Cases = union(enum) {
    single: []align(1) const Case,
    streams: struct { list: []align(1) const Stream, pool: []align(1) const u32 },

    fn len(self: Cases) usize {
        return switch (self) {
            .single => |list| list.len,
            .streams => |s| s.list.len,
        };
    }

    fn get(self: Cases, i: usize) CaseView {
        return switch (self) {
            .single => |list| .{ .words = @as(*align(1) const [1]u32, @ptrCast(&list[i].word)), .state = list[i].state },
            .streams => |s| .{ .words = s.pool[s.list[i].offset..][0..s.list[i].nwords], .state = s.list[i].state },
        };
    }
};

const Result = extern struct {
    word: u32,
    state: u16,
    sig: u8,
    flags: u8,
    code: i32,
    fpsr: u32,
    pc: u64,
    addr: u64,
    esr: u64,
    x: [31]u64,
    sp: u64,
    nzcv: u64,
    fpcr: u64,
    tpidr: u64,
    v: [32]u128,
    data_hash: u64,
    mem_first: u32,
    mem_last: u32,
};

comptime {
    std.debug.assert(@sizeOf(State) == 784);
    std.debug.assert(@sizeOf(Result) == 848);
}

const Engine = enum { reference, interpreter, threaded, aot, fast, aot_fast, jit };

/// AOT blocks installed over the run (`--engine aot`), to show the regions
/// really ran.
var aot_installed: std.atomic.Value(u64) = .init(0);
var jit_compiled_total: std.atomic.Value(u64) = .init(0);
var jit_insns_total: std.atomic.Value(u64) = .init(0);

fn dataByte(i: u64) u8 {
    return @truncate((i *% 37 +% 11) ^ (i >> 8));
}

fn dataHash(data: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    var i: usize = 0;
    while (i < data.len) : (i += 8) {
        h ^= std.mem.readInt(u64, data[i..][0..8], .little);
        h *%= 0x100000001b3;
        h ^= h >> 29;
    }
    return h;
}

const Worker = struct {
    low: []align(16) u8,
    ram: []align(16) u8,
    mem: memory.MachineMemory,
    decoded_cache: *aarch64.DecodedCacheStorage,
    fast_eng: ?*fast_engine.FastEngine = null,
    jit_eng: if (arm64_jit.enabled) ?*arm64_jit.Arm64Jit else void = if (arm64_jit.enabled) null else {},
    x86_jit_eng: if (x86_jit.enabled) ?*x86_jit.X86Jit else void = if (x86_jit.enabled) null else {},
    wasm_jit_eng: if (wasm_jit.enabled) ?*wasm_jit.WasmJit else void = if (wasm_jit.enabled) null else {},
    template: [data_size]u8,
    /// Runs streams of version 3.
    loops: bool = false,
    serial: u64 = 1,
    engine: Engine,
    /// Words of the previous case still in the code page.
    loaded: usize = 0,
    prev_words: [max_stream]u32 = @splat(0),
    prev_len: usize = 0,
    prev_fpcr: u64 = std.math.maxInt(u64),
    compiles_since_reset: u32 = 0,

    fn init(engine: Engine) !*Worker {
        return initWithAllocator(std.heap.page_allocator, engine);
    }

    fn initWithAllocator(a: std.mem.Allocator, engine: Engine) !*Worker {
        const self = try a.create(Worker);
        const fe: ?*fast_engine.FastEngine = if ((engine == .fast or engine == .aot_fast) and fast_engine.enabled)
            try fast_engine.FastEngine.create(a)
        else
            null;
        const aj = if (comptime arm64_jit.enabled) blk: {
            if (engine == .jit) {
                const created = try arm64_jit.Arm64Jit.create(a);
                created.hot_threshold = 1;
                break :blk created;
            }
            break :blk @as(?*arm64_jit.Arm64Jit, null);
        } else {};
        const xj = if (comptime x86_jit.enabled) blk: {
            if (engine == .jit) {
                const created = try x86_jit.X86Jit.create(a);
                created.hot_threshold = 1;
                break :blk created;
            }
            break :blk @as(?*x86_jit.X86Jit, null);
        } else {};
        const wj = if (comptime wasm_jit.enabled) blk: {
            const is_jit = engine == .jit;
            const created = try wasm_jit.WasmJit.create(a, if (is_jit) 1 else wasm_jit.base_threshold_default, is_jit, 1);
            if (is_jit) created.cur_threshold = wasm_jit.jit_st_trigger;
            break :blk created;
        } else {};
        self.* = .{
            .low = try a.alignedAlloc(u8, .@"16", @intCast(boot.low_ram_size)),
            .ram = try a.alignedAlloc(u8, .@"16", ram_size),
            .mem = undefined,
            .decoded_cache = try a.create(aarch64.DecodedCacheStorage),
            .fast_eng = fe,
            .jit_eng = aj,
            .x86_jit_eng = xj,
            .wasm_jit_eng = wj,
            .template = undefined,
            .engine = engine,
        };
        self.decoded_cache.* = .{};
        @memset(self.low, 0);
        @memset(self.ram, 0);
        self.mem = .{ .low_ram = self.low, .ram = self.ram };
        for (&self.template, 0..) |*b, i| b.* = dataByte(i);
        self.buildPageTables();
        // UDF #0 around the tested word; `wfi` (for fast/aot_fast/jit non-exact exit)
        // or `b .` throughout the vector page.
        @memset(self.ram[code_off..][0..0x1000], 0);
        self.setVectors(false);
        return self;
    }

    /// Before the first case.
    fn setVectors(self: *Worker, loops: bool) void {
        self.loops = loops;
        const vec_word: u32 = if (self.engine == .fast or self.engine == .aot_fast or self.engine == .jit) 0xd503_207f else 0x1400_0000;
        var off: usize = 0;
        while (off < 0x1000) : (off += 4) std.mem.writeInt(u32, self.ram[vec_off + off ..][0..4], vec_word, .little);
        if (loops) for (syscall_handler, 0..) |word, i| std.mem.writeInt(u32, self.ram[vec_off + 0x400 + i * 4 ..][0..4], word, .little);
    }

    fn pa(off: usize) u64 {
        return boot.ram_base_addr + off;
    }

    fn put(self: *Worker, off: usize, value: u64) void {
        std.mem.writeInt(u64, self.ram[off..][0..8], value, .little);
    }

    fn buildPageTables(self: *Worker) void {
        // 4 KiB granule, 48-bit VA: L0[va>>39], L1[va>>30], L2[va>>21], L3[va>>12].
        const l0i: usize = @intCast((code_va >> 39) & 0x1ff);
        const l1i: usize = @intCast((code_va >> 30) & 0x1ff);
        const l2i: usize = @intCast((code_va >> 21) & 0x1ff);
        self.put(l0_off + l0i * 8, pa(l1_off) | pte_valid | pte_table);
        self.put(l1_off + l1i * 8, pa(l2_off) | pte_valid | pte_table);
        self.put(l2_off + l2i * 8, pa(l3_off) | pte_valid | pte_table);
        const attrs = pte_valid | pte_page | pte_af | pte_sh_inner;
        // Code: EL0 read-only, executable at EL0 only.
        self.put(l3_off + l3Index(code_va) * 8, pa(code_off) | attrs | pte_ap_el0 | pte_ap_ro | pte_pxn);
        // Data: EL0 read-write, never executable.
        var page: usize = 0;
        while (page < data_size / 0x1000) : (page += 1) {
            self.put(l3_off + l3Index(data_va + page * 0x1000) * 8, pa(data_off + page * 0x1000) | attrs | pte_ap_el0 | pte_pxn | pte_uxn);
        }
        // Vectors: EL1 only.
        self.put(l0_off + ((vec_va >> 39) & 0x1ff) * 8, pa(vec_l1_off) | pte_valid | pte_table);
        self.put(vec_l1_off + ((vec_va >> 30) & 0x1ff) * 8, pa(vec_l2_off) | pte_valid | pte_table);
        self.put(vec_l2_off + ((vec_va >> 21) & 0x1ff) * 8, pa(vec_l3_off) | pte_valid | pte_table);
        self.put(vec_l3_off + l3Index(vec_va) * 8, pa(vec_off) | attrs | pte_ap_ro | pte_uxn);
    }

    fn l3Index(va: u64) usize {
        return @intCast((va >> 12) & 0x1ff);
    }

    inline fn wasmFpcrModeKey(fpcr: u64) u64 {
        const fpcr_rn: u64 = @intFromBool((fpcr & (3 << 22)) == 0);
        const fpcr_fz: u64 = @intFromBool((fpcr & (1 << 24)) != 0);
        return fpcr_rn | (fpcr_fz << 1);
    }

    /// At EL0, or in a system call that returns there.
    fn running(self: *const Worker, cpu: *const Cpu) bool {
        return cpu.current_el == 0 or (self.loops and (cpu.esr_el1 >> 26) & 0x3f == 0x15);
    }

    fn run(self: *Worker, case: CaseView, state: *const State, out: *Result) void {
        out.* = std.mem.zeroes(Result);
        out.word = case.words[0];
        out.state = case.state;
        out.mem_first = 0xffff_ffff;
        out.mem_last = 0xffff_ffff;
        const fpcr_key = wasmFpcrModeKey(state.fpcr);
        const reuse_wasm_code = (comptime wasm_jit.enabled) and
            self.wasm_jit_eng != null and
            self.prev_len == case.words.len and
            self.prev_fpcr == fpcr_key and
            std.mem.eql(u8, std.mem.sliceAsBytes(self.prev_words[0..self.prev_len]), std.mem.sliceAsBytes(case.words));

        if (!reuse_wasm_code) {
            // The stream, then UDF #0 (also over the previous, longer stream).
            @memset(self.ram[code_off + 0x800 ..][0 .. self.loaded * 4], 0);
            for (case.words, 0..) |word, i| {
                std.mem.writeInt(u32, self.ram[code_off + 0x800 + i * 4 ..][0..4], word, .little);
                self.prev_words[i] = word;
            }
            self.loaded = case.words.len;
            self.prev_len = case.words.len;
            self.prev_fpcr = fpcr_key;
            self.serial += 1;
        }
        @memcpy(self.ram[data_off..][0..data_size], &self.template);

        const s = self.serial;
        var cpu: Cpu = .{ .pc = insn_va };
        cpu.useDecodedCache(self.decoded_cache);
        cpu.cache_epoch = s;
        cpu.user_cache_epoch = s;
        cpu.decoded_epoch = s;
        cpu.block_generation = s;
        cpu.user_block_generation = s;
        cpu.user_epoch_last = s;
        cpu.block_validity = s << 2;
        if (!reuse_wasm_code) {
            self.decoded_cache.code_write_epoch[@intCast(((boot.ram_base_addr + code_off) >> 12) & 0xffff)] = s;
        }
        cpu.aot_enabled = self.engine == .aot or self.engine == .aot_fast;
        cpu.threaded_enabled = self.engine == .threaded or self.engine == .aot or self.engine == .aot_fast;
        cpu.fast_enabled = self.engine == .fast or self.engine == .aot_fast;
        cpu.fast_engine = self.fast_eng;
        cpu.jit_enabled = self.engine == .jit;
        if (comptime arm64_jit.enabled) {
            if (self.jit_eng) |aj| {
                aj.invalidateCode();
                aj.flushTlb();
                cpu.arm64_jit = aj;
            }
        }
        if (comptime x86_jit.enabled) {
            if (self.x86_jit_eng) |xj| {
                xj.invalidateCode();
                xj.flushTlb();
                cpu.x86_jit = xj;
            }
        }
        if (comptime wasm_jit.enabled) {
            if (self.wasm_jit_eng) |wj| {
                if (self.engine == .jit) {
                    if (!reuse_wasm_code) {
                        self.compiles_since_reset += 1;
                        if (self.compiles_since_reset >= 1024) {
                            self.compiles_since_reset = 0;
                            wj.resetAll();
                        } else {
                            wj.invalidateCode();
                        }
                    }
                    wj.cur_threshold = wasm_jit.jit_st_trigger;
                } else if (!reuse_wasm_code) {
                    wj.invalidateCode();
                }
                cpu.wasm_jit = wj;
            }
        }
        cpu.current_el = 0;
        cpu.daif = 0;
        cpu.regs = state.x;
        cpu.sp_el0 = state.sp;
        cpu.sp = vec_va + 0x800;
        cpu.nzcv = @truncate(state.nzcv & 0xf000_0000);
        cpu.fpcr = state.fpcr;
        cpu.fpsr = 0;
        cpu.vregs = state.v;
        cpu.tpidr_el0 = 0;
        cpu.cpacr_el1 = 3 << 20;
        cpu.vbar_el1 = vec_va;
        cpu.ttbr0_el1 = pa(l0_off);
        // T0SZ=16, TG0=4K, EPD1, TBI0 (as Linux sets for EL0).
        cpu.tcr_el1 = 16 | (1 << 23) | (1 << 37) | (5 << 32);
        cpu.mair_el1 = 0xff;
        // M, C, SA, SA0, I, DZE, UCT, nTWI, nTWE, UCI (Linux's EL0 view).
        cpu.sctlr_el1 = 1 | (1 << 2) | (1 << 3) | (1 << 4) | (1 << 12) | (1 << 14) | (1 << 15) | (1 << 16) | (1 << 18) | (1 << 26);

        const max_steps: u64 = if (self.loops) max_steps_loops else max_steps_forward;
        var err_name: ?[]const u8 = null;
        switch (self.engine) {
            .reference => {
                var steps: usize = 0;
                while (steps < max_steps and self.running(&cpu)) : (steps += 1) {
                    cpu.step(&self.mem) catch |err| {
                        err_name = @errorName(err);
                        break;
                    };
                }
            },
            .interpreter, .threaded, .aot => {
                // Whole blocks at a time, as the emulator runs a guest: the
                // exception lands on the `b .` vectors, which use up the
                // rest of the budget without touching the syndrome.
                while (cpu.insn_counter < max_steps and self.running(&cpu)) {
                    const before = cpu.insn_counter;
                    cpu.runForWithHooks(&self.mem, max_steps - cpu.insn_counter, wfi_hooks) catch |err| {
                        err_name = @errorName(err);
                        break;
                    };
                    cpu.power_down = false;
                    cpu.wfi_wait = false;
                    if (cpu.insn_counter == before) break;
                }
            },
            .fast, .aot_fast, .jit => {
                // Run in production non-exact fast/jit mode (>= 1_000_000 budget)
                // so SoftTLB, exec_cache/Xfer, and native JIT codegen are all
                // exercised. Exceptions land on WFI in the vector page and exit
                // immediately; infinite loops (e.g. `b .`) hit chunk budget and stop.
                var iters: usize = 0;
                while (iters < 16 and cpu.insn_counter < 200_000 and self.running(&cpu)) : (iters += 1) {
                    const before = cpu.insn_counter;
                    cpu.runForWithHooks(&self.mem, 2_000_000, wfi_hooks) catch |err| {
                        err_name = @errorName(err);
                        break;
                    };
                    const was_wfi = cpu.wfi_wait;
                    cpu.power_down = false;
                    cpu.wfi_wait = false;
                    if (!was_wfi and self.running(&cpu)) break;
                    if (cpu.insn_counter == before) break;
                }
            },
        }
        if (cpu.current_el == 0) {
            // Still at EL0: no exception within the budget, or the emulator
            // returned an error without taking one.
            out.pc = cpu.pc;
            out.sig = if (err_name == null) 14 else 0;
            out.code = if (err_name == null) 0 else -1;
            out.nzcv = cpu.nzcv & 0xf000_0000;
        } else {
            const ec = (cpu.esr_el1 >> 26) & 0x3f;
            const fsc = cpu.esr_el1 & 0x3f;
            // Linux reports the syndrome with memory faults only.
            out.esr = if (ec == 0x20 or ec == 0x24 or ec == 0x22 or ec == 0x26) cpu.esr_el1 else 0;
            out.pc = cpu.elr_el1;
            out.nzcv = cpu.spsr_el1 & 0xf000_0000;
            switch (ec) {
                0x00, 0x0e, 0x18 => {
                    out.sig = 4;
                    out.code = 1; // ILL_ILLOPC
                },
                0x15 => {
                    out.sig = 31;
                    out.code = 1; // SYS_SECCOMP
                },
                0x3c => {
                    out.sig = 5;
                    out.code = 1; // TRAP_BRKPT
                },
                0x20, 0x24 => {
                    // Linux's untagged_addr(): the top byte is cleared
                    // when bit 55 is clear, kept otherwise.
                    out.addr = if ((cpu.far_el1 >> 55) & 1 == 0) cpu.far_el1 & 0x00ff_ffff_ffff_ffff else cpu.far_el1;
                    switch (fsc) {
                        0x04...0x07 => {
                            out.sig = 11;
                            out.code = 1; // SEGV_MAPERR
                        },
                        0x08...0x0f => {
                            out.sig = 11;
                            out.code = 2; // SEGV_ACCERR
                        },
                        0x00...0x03 => {
                            out.sig = 11;
                            out.code = 1;
                        },
                        0x21 => {
                            out.sig = 7;
                            out.code = 1; // BUS_ADRALN
                        },
                        else => {
                            out.sig = 7;
                            out.code = 3; // BUS_OBJERR
                        },
                    }
                },
                0x22, 0x26 => {
                    out.sig = 7;
                    out.code = 1;
                    // Linux reports the pc or sp that is misaligned.
                    const addr = if (ec == 0x22) cpu.far_el1 else cpu.sp_el0;
                    out.addr = if ((addr >> 55) & 1 == 0) addr & 0x00ff_ffff_ffff_ffff else addr;
                },
                else => {
                    out.sig = 0;
                    out.code = -@as(i32, @intCast(ec)) - 100;
                },
            }
        }
        if (err_name) |name| {
            // Report unexpected emulator errors in the code field's place.
            if (out.sig == 0 or cpu.current_el == 0) {
                out.code = -1000 - @as(i32, @intCast(name.len));
                std.log.debug("0x{x:0>8}: {s}", .{ case.words[0], name });
            }
        }
        out.x = cpu.regs;
        if (self.loops) out.x[18] = 0; // syscall_handler, which not every engine runs at the end
        out.sp = cpu.sp_el0;
        out.fpcr = cpu.fpcr;
        out.fpsr = @truncate(cpu.fpsr);
        out.tpidr = cpu.tpidr_el0;
        out.v = cpu.vregs;
        const data = self.ram[data_off..][0..data_size];
        out.data_hash = dataHash(data);
        for (data, self.template, 0..) |a, b, i| {
            if (a != b) {
                if (out.mem_first == 0xffff_ffff) out.mem_first = @intCast(i);
                out.mem_last = @intCast(i);
            }
        }
        if (comptime !builtin.target.cpu.arch.isWasm()) {
            if (cpu.aot_blocks_installed != 0) _ = aot_installed.fetchAdd(cpu.aot_blocks_installed, .monotonic);
        }
    }
};

/// WFI/WFE: on hardware an event or the timer ends the wait at once; the run
/// loop would sleep until an interrupt that never comes. The hook, which the
/// loop calls on a wait (and, with this interval, at no other time), stops
/// the run instead, and the caller resumes after the instruction.
const wfi_hooks: Cpu.StepHooks = .{
    .context = undefined,
    .after_step = struct {
        fn stop(_: *anyopaque, cpu: *Cpu, _: *memory.MachineMemory) anyerror!void {
            if (cpu.wfi_wait) cpu.power_down = true;
        }
    }.stop,
    .interval = std.math.maxInt(u64),
};

fn workerMain(engine: Engine, loops: bool, states: []const State, cases: Cases, results: []Result, next: *std.atomic.Value(usize)) void {
    const w = Worker.init(engine) catch @panic("worker init failed");
    w.setVectors(loops);
    const chunk = 256;
    while (true) {
        const start = next.fetchAdd(chunk, .monotonic);
        if (start >= cases.len()) break;
        const end = @min(start + chunk, cases.len());
        for (start..end) |i| {
            const case = cases.get(i);
            if (case.state >= states.len or case.words.len == 0 or case.words.len > max_stream) {
                results[i] = std.mem.zeroes(Result);
                if (case.words.len > 0) results[i].word = case.words[0];
                continue;
            }
            w.run(case, &states[case.state], &results[i]);
        }
    }
    if (comptime arm64_jit.enabled) {
        if (w.jit_eng) |aj| {
            _ = jit_compiled_total.fetchAdd(aj.stats.compiles_ok, .monotonic);
            _ = jit_insns_total.fetchAdd(aj.stats.jit_insns, .monotonic);
        }
    }
    if (comptime x86_jit.enabled) {
        if (w.x86_jit_eng) |xj| {
            _ = jit_compiled_total.fetchAdd(xj.stats.compiles_ok, .monotonic);
            _ = jit_insns_total.fetchAdd(xj.stats.jit_insns, .monotonic);
        }
    }
}

fn usage() error{Usage} {
    std.debug.print("usage: isa-diff-runner <cases.bin> <results.bin> [--engine reference|interpreter|threaded|aot|fast|aot_fast|jit] [--threads N]\n", .{});
    return error.Usage;
}

pub const debug = if (builtin.target.cpu.arch.isWasm()) struct {
    pub fn getDebugInfoAllocator() std.mem.Allocator {
        return wasm_allocator.allocator;
    }
} else struct {};

pub const main = if (builtin.target.cpu.arch.isWasm() and !builtin.single_threaded) mainWasm else mainNative;

fn mainWasm(_: std.process.Init.Minimal) !void {}

fn mainNative(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var paths: [2][]const u8 = undefined;
    var npaths: usize = 0;
    var engine: Engine = .reference;
    var threads: usize = std.Thread.getCpuCount() catch 1;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--engine") and i + 1 < args.len) {
            i += 1;
            engine = std.meta.stringToEnum(Engine, args[i]) orelse return usage();
        } else if (std.mem.eql(u8, arg, "--threads") and i + 1 < args.len) {
            i += 1;
            threads = try std.fmt.parseUnsigned(usize, args[i], 10);
        } else if (npaths < 2) {
            paths[npaths] = arg;
            npaths += 1;
        } else return usage();
    }
    if (npaths != 2) return usage();

    const file = try std.Io.Dir.cwd().readFileAllocOptions(io, paths[0], arena, .unlimited, .of(u128), null);
    if (file.len < 16) return error.NotACaseFile;
    const loops = std.mem.eql(u8, file[0..8], "ISADIFF3");
    const streams = loops or std.mem.eql(u8, file[0..8], "ISADIFF2");
    if (!streams and !std.mem.eql(u8, file[0..8], "ISADIFF1")) return error.NotACaseFile;
    const nstates = std.mem.readInt(u32, file[8..12], .little);
    const ncases = std.mem.readInt(u32, file[12..16], .little);
    // States start at offset 16, which is not 16-byte aligned: copy them.
    const states = try arena.alloc(State, nstates);
    @memcpy(std.mem.sliceAsBytes(states), file[16..][0 .. nstates * @sizeOf(State)]);
    const case_off = 16 + nstates * @sizeOf(State);
    const cases: Cases = if (streams) blk: {
        const list_bytes = file[case_off..][0 .. ncases * @sizeOf(Stream)];
        const pool_off = case_off + list_bytes.len;
        const nwords = std.mem.readInt(u32, file[pool_off..][0..4], .little);
        break :blk .{ .streams = .{
            .list = std.mem.bytesAsSlice(Stream, list_bytes),
            .pool = std.mem.bytesAsSlice(u32, file[pool_off + 4 ..][0 .. nwords * 4]),
        } };
    } else .{ .single = std.mem.bytesAsSlice(Case, file[case_off..][0 .. ncases * @sizeOf(Case)]) };

    const results = try arena.alloc(Result, ncases);
    var next: std.atomic.Value(usize) = .init(0);
    threads = @max(1, @min(threads, 256));
    var pool: [256]std.Thread = undefined;
    for (pool[0..threads]) |*t| t.* = try std.Thread.spawn(.{}, workerMain, .{ engine, loops, states, cases, results, &next });
    for (pool[0..threads]) |t| t.join();

    var out = try std.Io.Dir.cwd().createFile(io, paths[1], .{ .truncate = true });
    defer out.close(io);
    const out_bytes = std.mem.sliceAsBytes(results);
    var written: usize = 0;
    while (written < out_bytes.len) {
        const chunk = @min(out_bytes.len - written, 256 * 1024 * 1024);
        try out.writeStreamingAll(io, out_bytes[written..][0..chunk]);
        written += chunk;
    }
    std.debug.print("isa-diff-runner: {d} cases, engine {t}, {d} threads\n", .{ ncases, engine, threads });
    if (engine == .aot or engine == .aot_fast) std.debug.print("isa-diff-runner: {d} AOT blocks installed\n", .{aot_installed.load(.monotonic)});
    if (engine == .jit) std.debug.print("isa-diff-runner: {d} JIT regions compiled, {d} JIT insns executed\n", .{ jit_compiled_total.load(.monotonic), jit_insns_total.load(.monotonic) });
}

// ---- Browser WebAssembly Shared-Memory Multi-Worker (`SMP`) Batch Harness ---
const wasm_smp_harness = if (builtin.target.cpu.arch.isWasm() and !builtin.single_threaded) struct {
    const max_wasm_workers = 16;
    const worker_arena_bytes: usize = 48 * 1024 * 1024;
    const worker_stack_bytes: usize = 512 * 1024;

    extern fn __wasm_init_tls(mem: [*]u8) void;

    inline fn tlsSize() u32 {
        return asm volatile (
            \\ .globaltype __tls_size, i32, immutable
            \\ global.get __tls_size
            \\ local.set %[ret]
            : [ret] "=r" (-> u32),
        );
    }

    var g_cases_buf: []align(16) u8 = &.{};
    var g_states_storage: []State = &.{};
    var g_states: []State = &.{};
    var g_cases: Cases = .{ .single = &.{} };
    var g_order: []u32 = &.{};
    var g_batch_out: []Result = &.{};
    var g_worker_arenas: [max_wasm_workers][]align(16) u8 = undefined;
    var g_worker_fbas: [max_wasm_workers]std.heap.FixedBufferAllocator = undefined;
    var g_worker_stacks: [max_wasm_workers]usize = @splat(0);
    var g_worker_tls: [max_wasm_workers][*]u8 = undefined;
    var g_workers: [max_wasm_workers]?*Worker = @splat(null);
    var g_num_workers: u32 = 0;

    var g_batch_next: std.atomic.Value(u32) = .init(0);
    var g_batch_start: u32 = 0;
    var g_batch_end: u32 = 0;

    fn allocShared(max_cases_bytes: usize, max_ncases: usize, batch_cap: usize, num_workers: u32) callconv(.c) i32 {
        if (num_workers == 0 or num_workers > max_wasm_workers) return -1;
        const a = wasm_allocator.allocator;
        g_cases_buf = a.alignedAlloc(u8, .@"16", max_cases_bytes) catch return -2;
        g_states_storage = a.alloc(State, 64) catch return -3;
        g_order = a.alloc(u32, max_ncases) catch return -4;
        g_batch_out = a.alloc(Result, batch_cap) catch return -5;
        const tls_sz: usize = @max(@as(usize, tlsSize()), 64);
        var w: u32 = 0;
        while (w < num_workers) : (w += 1) {
            g_worker_arenas[w] = a.alignedAlloc(u8, .@"16", worker_arena_bytes) catch return -6;
            const stk = a.alignedAlloc(u8, .@"16", worker_stack_bytes) catch return -7;
            g_worker_stacks[w] = @intFromPtr(stk.ptr) + stk.len;
            const tls = a.alignedAlloc(u8, .@"16", tls_sz) catch return -8;
            @memset(tls, 0);
            g_worker_tls[w] = tls.ptr;
        }
        g_num_workers = num_workers;
        return 0;
    }

    fn casesPtr() callconv(.c) usize {
        return @intFromPtr(g_cases_buf.ptr);
    }

    fn orderPtr() callconv(.c) usize {
        return @intFromPtr(g_order.ptr);
    }

    fn resultsPtr() callconv(.c) usize {
        return @intFromPtr(g_batch_out.ptr);
    }

    fn workerStackTop(w: u32) callconv(.c) usize {
        return if (w < g_num_workers) g_worker_stacks[w] else 0;
    }

    fn workerThreadInit(w: u32, jit_mode: u32) callconv(.c) i32 {
        if (w >= g_num_workers) return -1;
        if (tlsSize() > 0) {
            __wasm_init_tls(g_worker_tls[w]);
        }
        g_worker_fbas[w] = std.heap.FixedBufferAllocator.init(g_worker_arenas[w]);
        const eng: Engine = if (jit_mode != 0) .jit else .interpreter;
        const worker = Worker.initWithAllocator(g_worker_fbas[w].allocator(), eng) catch return -2;
        g_workers[w] = worker;
        if (comptime wasm_jit.enabled) {
            if (worker.wasm_jit_eng) |wj| {
                return @intCast(wj.caps);
            }
        }
        return 1;
    }

    fn loadSuite(cases_len: usize) callconv(.c) i32 {
        if (cases_len < 16 or cases_len > g_cases_buf.len) return -1;
        const file = g_cases_buf[0..cases_len];
        const loops = std.mem.eql(u8, file[0..8], "ISADIFF3");
        const streams = loops or std.mem.eql(u8, file[0..8], "ISADIFF2");
        if (!streams and !std.mem.eql(u8, file[0..8], "ISADIFF1")) return -2;
        const nstates = std.mem.readInt(u32, file[8..12], .little);
        const ncases = std.mem.readInt(u32, file[12..16], .little);
        if (nstates > g_states_storage.len or ncases > g_order.len) return -3;
        g_states = g_states_storage[0..nstates];
        @memcpy(std.mem.sliceAsBytes(g_states), file[16..][0 .. nstates * @sizeOf(State)]);
        const case_off = 16 + nstates * @sizeOf(State);
        g_cases = if (streams) blk: {
            const list_bytes = file[case_off..][0 .. ncases * @sizeOf(Stream)];
            const pool_off = case_off + list_bytes.len;
            const nwords = std.mem.readInt(u32, file[pool_off..][0..4], .little);
            break :blk .{ .streams = .{
                .list = std.mem.bytesAsSlice(Stream, list_bytes),
                .pool = std.mem.bytesAsSlice(u32, file[pool_off + 4 ..][0 .. nwords * 4]),
            } };
        } else .{ .single = std.mem.bytesAsSlice(Case, file[case_off..][0 .. ncases * @sizeOf(Case)]) };

        var i: u32 = 0;
        while (i < ncases) : (i += 1) g_order[i] = i;

        // Sort single-instruction cases by (word, fpcr_mode_bits, state) so all states
        // sharing (word, WasmJit mode_bits) execute consecutively through the compiled module!
        if (!streams) {
            const list = g_cases.single;
            const states_ref = g_states;
            const Ctx = struct {
                cases: []align(1) const Case,
                states: []const State,
                pub fn lessThan(ctx: @This(), a_idx: u32, b_idx: u32) bool {
                    const ca = ctx.cases[a_idx];
                    const cb = ctx.cases[b_idx];
                    if (ca.word != cb.word) return ca.word < cb.word;
                    const fa = Worker.wasmFpcrModeKey(ctx.states[ca.state].fpcr);
                    const fb = Worker.wasmFpcrModeKey(ctx.states[cb.state].fpcr);
                    if (fa != fb) return fa < fb;
                    return ca.state < cb.state;
                }
            };
            std.mem.sort(u32, g_order[0..ncases], Ctx{ .cases = list, .states = states_ref }, Ctx.lessThan);
        }

        for (g_workers[0..g_num_workers]) |w_opt| {
            if (w_opt) |worker| {
                worker.setVectors(loops);
                worker.prev_len = 0;
                worker.prev_fpcr = std.math.maxInt(u64);
                worker.compiles_since_reset = 0;
                if (comptime wasm_jit.enabled) {
                    if (worker.wasm_jit_eng) |wj| {
                        wj.resetAll();
                        if (worker.engine == .jit) {
                            wj.cur_threshold = wasm_jit.jit_st_trigger;
                        }
                    }
                }
            }
        }
        return @intCast(ncases);
    }

    fn prepareBatch(start: u32, end: u32) callconv(.c) void {
        g_batch_start = start;
        g_batch_end = end;
        g_batch_next.store(start, .seq_cst);
    }

    fn workerRunBatch(w: u32) callconv(.c) u32 {
        if (w >= g_num_workers) return 0;
        const worker = g_workers[w] orelse return 0;
        var processed: u32 = 0;
        const chunk: u32 = 128;
        while (true) {
            const s = g_batch_next.fetchAdd(chunk, .monotonic);
            if (s >= g_batch_end) break;
            const e = @min(s + chunk, g_batch_end);
            var k = s;
            while (k < e) : (k += 1) {
                const orig_idx = g_order[k];
                const case = g_cases.get(orig_idx);
                const out = &g_batch_out[k - g_batch_start];
                if (case.state >= g_states.len or case.words.len == 0 or case.words.len > max_stream) {
                    out.* = std.mem.zeroes(Result);
                    if (case.words.len > 0) out.word = case.words[0];
                } else {
                    worker.run(case, &g_states[case.state], out);
                }
                processed += 1;
            }
        }
        return processed;
    }

    fn workerJitCompiles(w: u32) callconv(.c) u64 {
        if (comptime wasm_jit.enabled) {
            if (w < g_num_workers) if (g_workers[w]) |worker| if (worker.wasm_jit_eng) |wj| return wj.stats.compiles_ok;
        }
        return 0;
    }

    fn workerJitInsns(w: u32) callconv(.c) u64 {
        if (comptime wasm_jit.enabled) {
            if (w < g_num_workers) if (g_workers[w]) |worker| if (worker.wasm_jit_eng) |wj| return wj.stats.jit_insns;
        }
        return 0;
    }

    fn workerJitFails(w: u32) callconv(.c) u64 {
        if (comptime wasm_jit.enabled) {
            if (w < g_num_workers) if (g_workers[w]) |worker| if (worker.wasm_jit_eng) |wj| return wj.stats.compiles_fail;
        }
        return 0;
    }

    comptime {
        @export(&allocShared, .{ .name = "wasm_isadiff_alloc_shared" });
        @export(&casesPtr, .{ .name = "wasm_isadiff_cases_ptr" });
        @export(&orderPtr, .{ .name = "wasm_isadiff_order_ptr" });
        @export(&resultsPtr, .{ .name = "wasm_isadiff_results_ptr" });
        @export(&workerStackTop, .{ .name = "wasm_isadiff_worker_stack_top" });
        @export(&workerThreadInit, .{ .name = "wasm_isadiff_worker_thread_init" });
        @export(&loadSuite, .{ .name = "wasm_isadiff_load_suite" });
        @export(&prepareBatch, .{ .name = "wasm_isadiff_prepare_batch" });
        @export(&workerRunBatch, .{ .name = "wasm_isadiff_worker_run_batch" });
        @export(&workerJitCompiles, .{ .name = "wasm_isadiff_worker_jit_compiles" });
        @export(&workerJitInsns, .{ .name = "wasm_isadiff_worker_jit_insns" });
        @export(&workerJitFails, .{ .name = "wasm_isadiff_worker_jit_fails" });
    }
} else struct {};
comptime {
    _ = wasm_smp_harness;
}
