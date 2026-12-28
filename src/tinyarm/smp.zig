//! Multi-core machines (`-smp N`, N > 1): one host thread per emulated core, all
//! sharing guest RAM, the device bus and a GICv3 (gicv3.zig).
//!
//! The boot core runs on the caller's thread, with the device hooks (virtio
//! runtime) as before; the others start powered off and run once the guest
//! turns them on with PSCI CPU_ON. What the cores must agree on lives here:
//!
//! - TLB maintenance. TLBs are per core. A broadcast TLBI asks the other cores
//!   that may use the entries to flush; the issuer's next DSB waits until each
//!   has, or is not running guest code (sleeping, parked, off). Every core acts
//!   on requests between chunks of instructions. A core whose current ASID is
//!   another one uses none of them, but may keep them for when it comes back
//!   (Cpu.switchUserSpace): it is only told (tlbi_skipped), and nobody waits.
//! - Decoded code. The bitmap of physical pages that hold decoded blocks and
//!   the per-page write epochs are shared, and decoded epochs come from one
//!   counter, so a store on any core to code any core decoded makes those blocks
//!   stale. Each core picks up a newer epoch between chunks, at ISB and when it
//!   takes an interrupt (the points where hardware may still run stale code
//!   are the same: an ISB is required after cross-modifying code). A core that
//!   changes code picks up its own epoch, and all before it, at once. An epoch is
//!   only ever taken with everything up to it done (Cpu.smpSyncDecodedEpoch): a
//!   DSB after an IC on another core goes by that number.
//! - Exclusives and atomics run as host atomics (compare-and-swap for
//!   store-exclusive), barriers as host barriers.
//! - Devices: MMIO and the runtime hooks run under one lock; the GIC has its
//!   own.
const std = @import("std");
const builtin = @import("builtin");
const cpu_profile_options = @import("cpu_profile_options");
const aarch64_cpu = @import("aarch64_cpu.zig");
const fast_engine = @import("aarch64_fast.zig");
const memory = @import("memory.zig");
const devices = @import("devices.zig");
const gicv3 = @import("gicv3.zig");
const virt = @import("virt.zig");
const host_device = @import("host_device.zig");
const hostwake = @import("hostwake.zig");
const host_clock = @import("host_clock.zig");
const atomic64 = @import("atomic64.zig");
const machine_info = @import("machine_info.zig");
const arm64_jit = @import("arm64_jit/runtime.zig");
const wasm_jit = @import("wasm_jit/runtime.zig");
const x86_jit = @import("x86_jit/runtime.zig");

pub const max_cpus = gicv3.max_cpus;
pub const code_inv_ring_size: usize = 64;

/// The physical page that the change of code with an epoch was in. The epoch's low bits
/// tell it from the one that had the place in the ring before. Both are in one word: a
/// core never reads the one with the other of the next change.
const CodeInvEntry = packed struct(u64) {
    epoch: u24,
    pfn: u40,

    const any_code = std.math.maxInt(u40);
};

/// Multi-core machines run on host threads (native OS threads, or Web Workers
/// sharing linear memory when built as multi-threaded wasm32).
pub const is_wasm_smp = builtin.target.cpu.arch.isWasm() and !builtin.single_threaded;
pub const enabled = !builtin.single_threaded;

pub inline fn yield() void {
    if (comptime is_wasm_smp) {
        _ = std.os.wasi.sched_yield();
    } else {
        std.Thread.yield() catch {};
    }
}

const WasmThread = struct {
    shared: *Shared,
    cpu_index: u32,
    stack_buf: []align(16) u8,
    stack_top: usize,
    tls_buf: []align(16) u8,
    done: std.atomic.Value(u32) = .init(0),
};

const wasm_smp_host = if (is_wasm_smp) struct {
    extern "tinyarm_host" fn tinyarm_wasm_spawn_cpu(cpu_index: u32, arg: usize, stack_top: usize) i32;
    extern fn __wasm_init_tls(mem: [*]u8) void;

    inline fn tlsSize() u32 {
        return asm volatile (
            \\ .globaltype __tls_size, i32, immutable
            \\ global.get __tls_size
            \\ local.set %[ret]
            : [ret] "=r" (-> u32),
        );
    }

    inline fn tlsAlign() u32 {
        return asm (
            \\ .globaltype __tls_align, i32, immutable
            \\ global.get __tls_align
            \\ local.set %[ret]
            : [ret] "=r" (-> u32),
        );
    }

    fn cpuEntry(arg: usize) callconv(.c) void {
        const wt: *WasmThread = @ptrFromInt(arg);
        if (wt.tls_buf.len > 0) {
            __wasm_init_tls(wt.tls_buf.ptr);
        }
        cpuThread(wt.shared, wt.cpu_index);
        wt.done.store(1, .seq_cst);
        asm volatile (
            \\ local.get %[ptr]
            \\ i32.const 1
            \\ memory.atomic.notify 0
            \\ drop
            :
            : [ptr] "r" (&wt.done.raw),
            : .{ .memory = true }
        );
    }

    fn cpuAbort(arg: usize) callconv(.c) void {
        if (arg == 0) return;
        const wt: *WasmThread = @ptrFromInt(arg);
        wt.shared.per_cpu[wt.cpu_index].running.store(0, .seq_cst);
        wt.shared.stopAll0();
        wt.done.store(1, .seq_cst);
        asm volatile (
            \\ local.get %[ptr]
            \\ i32.const 1
            \\ memory.atomic.notify 0
            \\ drop
            :
            : [ptr] "r" (&wt.done.raw),
            : .{ .memory = true }
        );
    }

    comptime {
        @export(&cpuEntry, .{ .name = "tinyarm_wasm_cpu_entry" });
        @export(&cpuAbort, .{ .name = "tinyarm_wasm_cpu_abort" });
    }
} else struct {};

pub const PowerState = enum(u32) { off, on_pending, on };

/// Host thread scheduling class (Darwin QoS). On Apple silicon it is the only
/// say a process has in where its threads run: the kernel offers no CPU
/// affinity, but keeps background (and mostly utility) threads on the
/// efficiency cores and prefers performance cores for the higher classes.
pub const HostQos = enum {
    default,
    interactive,
    initiated,
    utility,
    background,

    pub fn parse(text: []const u8) ?HostQos {
        inline for (@typeInfo(HostQos).@"enum".field_names) |name| {
            if (std.mem.eql(u8, text, name)) return @field(HostQos, name);
        }
        return null;
    }
};

/// State of one emulated core that the other cores read. Fields the owner alone writes are plain;
/// the atomics are read by other cores.
/// Pages a core keeps queued for TLBIs by VA from other cores; more between
/// two services make it flush everything. 512 covers 2 MiB munmap batches
/// without triggering full 32K TLB + xfer flushes on peer cores!
pub const tlb_page_slots = 512;
const full_flush_page = std.math.maxInt(u64);

pub const poll_stop: u32 = 1 << 0;
pub const poll_tlb: u32 = 1 << 1;
pub const poll_code: u32 = 1 << 2;
/// Set by a web host that has an interrupt for the guest (host_device.zig, docs/VIRT.md).
pub const poll_host: u32 = 1 << 3;

pub const PerCpu = struct {
    /// Single cache-line-isolated SMP poll word checked by compiled Wasm JIT
    /// back-edges (replaces 3 cross-core atomic loads on stop/epoch/tlb_req).
    poll_flags: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
    power: std.atomic.Value(PowerState) = .init(.off),
    /// 1 while the core runs guest code and so may use its translations. A core
    /// that is not running acts on TLB requests before it runs again.
    running: std.atomic.Value(u32) = .init(0),
    /// TLB shootdown generations: the highest one asked of this core, and the
    /// highest it has acted on.
    tlb_request: atomic64.Value = .init(0),
    tlb_done: atomic64.Value = .init(0),
    /// Highest decoded-code epoch this core has synced (cleared stale exec_cache /
    /// RAS / decoded blocks up to). Waited on by DSB after IC IVAU / IC IALLUIS.
    code_done: atomic64.Value = .init(1),
    /// TLBIs by VA for this core: a ring of user pages in the order of this
    /// core's own sequence (tlb_seq). A slot holds its sequence number once
    /// the page in it is complete; full_flush_page asks for a full flush.
    tlb_seq: atomic64.Value = .init(0),
    tlb_page: [tlb_page_slots]atomic64.Value = @splat(.init(0)),
    tlb_page_seq: [tlb_page_slots]atomic64.Value = @splat(.init(0)),

    /// TTBR0_EL1's ASID: a TLBI for another ASID's user addresses skips it.
    asid: atomic64.Value = .init(0),
    /// TLBIs for one ASID that other cores broadcast. After a skipped one the core
    /// may no longer use what it keeps of address spaces that are not current.
    tlbi_skipped: atomic64.Value = .init(0),
    /// 1 while the core may hold a global mapping of a user address (cleared by flushTlb).
    user_global: std.atomic.Value(u32) = .init(0),
    /// The idle wait of a secondary core (exact timeouts, see hostwake.zig);
    /// the boot core waits on hostwake's global waker instead.
    waker: hostwake.Waker = .{},
    /// Futex word, bumped to wake the core from WFI or power-off.
    wake: std.atomic.Value(u32) = .init(0),
    /// 1 while the core waits at a pause (pauseOthers) for a snapshot.
    paused: std.atomic.Value(u32) = .init(0),
    /// CPU_ON arguments, published by `power` = on_pending.
    entry: u64 = 0,
    context: u64 = 0,
    thread: if (is_wasm_smp) void else ?std.Thread = if (is_wasm_smp) {} else null,
    wasm_thread: if (is_wasm_smp) ?*WasmThread else void = if (is_wasm_smp) null else {},
    stats: Stats = .{},
    /// Keeps the next core's atomics off this one's cache lines.
    _pad: [std.atomic.cache_line]u8 = undefined,

    /// Queues `page` (or full_flush_page) for this core.
    fn queueTlbPage(self: *PerCpu, page: u64) void {
        const seq = self.tlb_seq.fetchAdd(1, .seq_cst) +% 1;
        const slot: usize = @intCast(seq % tlb_page_slots);
        // Readers check the sequence on both sides of reading the page.
        self.tlb_page_seq[slot].store(0, .seq_cst);
        self.tlb_page[slot].store(page, .seq_cst);
        self.tlb_page_seq[slot].store(seq, .seq_cst);
    }

    /// The page queued as `seq`, or null for a full flush.
    pub fn tlbQueuedPage(self: *PerCpu, seq: u64) ?u64 {
        const slot: usize = @intCast(seq % tlb_page_slots);
        if (self.tlb_page_seq[slot].load(.seq_cst) != seq) return null;
        const page = self.tlb_page[slot].load(.seq_cst);
        if (self.tlb_page_seq[slot].load(.seq_cst) != seq) return null;
        return if (page == full_flush_page) null else page;
    }
};

pub const Stats = struct {
    irqs_taken: u64 = 0,
    acks: u64 = 0,
    spurious_acks: u64 = 0,
    last_ack: u32 = 0,
    idle_ns: u64 = 0,
    wfi_sleeps: u64 = 0,
    tlb_flushes: u64 = 0,
    tlb_waits: u64 = 0,
    tlb_wait_ns: u64 = 0,
    /// How often a change of code by this core had to get a new epoch.
    code_retries: u64 = 0,
    /// Host CPU the thread ran on, sampled between chunks (Darwin).
    host_cpu_samples: [64]u32 = @splat(0),
};

pub const Shared = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cpu_count: u32,
    cpus: [max_cpus]*aarch64_cpu.Cpu = undefined,
    per_cpu: []PerCpu,
    mem: *memory.MachineMemory,
    bus: *devices.DeviceBus,
    gic: gicv3.Gic3,
    host_qos: HostQos = .default,
    /// Whole-machine stop: the boot core returned, the guest powered off, or a
    /// core failed.
    stop: std.atomic.Value(bool) = .init(false),
    failure_mutex: std.Io.Mutex = .init,
    failure: ?anyerror = null,
    failed_cpu: u32 = 0,
    tlb_generation: atomic64.Value = .init(0),
    /// Snapshots: the boot core stops the others between chunks
    /// (pauseOthers) while it saves the machine.
    pause_requested: std.atomic.Value(bool) = .init(false),
    pause_seq: std.atomic.Value(u32) = .init(0),
    /// Decoded epochs for all cores (see the file comment).
    /// `decoded_epoch_alloc` gives the next one to a core that changes code, and
    /// `decoded_epoch` is the highest that cores may take. In between is
    /// Cpu.smpPublishCodeChange.
    decoded_epoch_alloc: atomic64.Value align(std.atomic.cache_line) = .init(1),
    decoded_epoch: atomic64.Value align(std.atomic.cache_line) = .init(1),
    /// Cores whose change of code was overtaken by a later one, and is not published yet.
    code_changes_overtaken: std.atomic.Value(u32) = .init(0),
    /// The latest epochs' pages (`noteChangedPage`), by epoch.
    /// Lets `smpSyncDecodedEpoch` filter unrelated page zeroes via per-core
    /// Bloom filters instead of wiping `xfer` and invalidating all decoded blocks.
    code_inv_ring: [code_inv_ring_size]atomic64.Value = @splat(.init(std.math.maxInt(u64))),
    /// Shared read-only predecoded page pool for FastEngine on aarch64 hosts.
    fast_pages: ?*fast_engine.SharedFastPagePool = null,
    start_ns: i96 = 0,
    /// Where each core says what it has done, for the host's meters (machine_info.zig).
    core_info: []machine_info.Core = &.{},
    /// Shared monotonic floor for CNTVCT_EL0 across all SMP cores so cross-core
    /// migration never observes a backwards timer tick under browser timer jitter.
    timer_max_ticks: atomic64.Value align(std.atomic.cache_line) = .init(0),

    /// Builds the machine around the boot core, which keeps its own storage
    /// (and so its place on the caller's stack).
    pub fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        cpu_count: u32,
        boot_cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        bus: *devices.DeviceBus,
    ) !*Shared {
        // One core is a machine with a GICv3 too (the `virt` machine always has
        // it; the Linux one uses its GICv2 then and needs none of this).
        if (cpu_count < 1 or cpu_count > max_cpus) return error.InvalidCpuCount;
        if (builtin.single_threaded) return error.SmpNeedsThreads;
        const self = try allocator.create(Shared);
        errdefer allocator.destroy(self);
        const per_cpu = try allocator.alloc(PerCpu, cpu_count);
        errdefer allocator.free(per_cpu);
        @memset(per_cpu, .{});
        self.* = .{
            .allocator = allocator,
            .io = io,
            .cpu_count = cpu_count,
            .per_cpu = per_cpu,
            .mem = mem,
            .bus = bus,
            .gic = .init(io, cpu_count),
            .fast_pages = if (comptime fast_engine.enabled)
                try fast_engine.SharedFastPagePool.create(allocator, cpu_count)
            else
                null,
            .start_ns = std.Io.Timestamp.now(io, .awake).toNanoseconds(),
        };
        errdefer if (self.fast_pages) |pool| pool.destroy();
        self.gic.kick = .{ .context = self, .func = kickFromGic };
        self.cpus[0] = boot_cpu;
        var created: u32 = 1;
        errdefer for (self.cpus[1..created]) |cpu| {
            cpu.deinit();
            allocator.destroy(cpu);
        };
        while (created < cpu_count) : (created += 1) {
            const cpu = try allocator.create(aarch64_cpu.Cpu);
            errdefer allocator.destroy(cpu);
            cpu.* = try aarch64_cpu.Cpu.initWithAllocator(allocator, 0, 0);
            cpu.jit_enabled = boot_cpu.jit_enabled;
            self.cpus[created] = cpu;
        }
        for (self.cpus[0..cpu_count], 0..) |cpu, index| cpu.attachSmp(self, @intCast(index));
        // Without a waker a core falls back to the futex wait.
        for (per_cpu[1..]) |*per| _ = per.waker.open();
        // Secondaries start powered off (a restored snapshot overrides this).
        for (self.cpus[1..cpu_count]) |cpu| cpu.smp_parked = true;
        per_cpu[0].power.store(.on, .release);
        per_cpu[0].running.store(1, .release);
        bus.attachSmp(&self.gic, io, .{ .context = self, .func = kickBootCpu }, if (is_wasm_smp) .{ .context = self, .words = hostWakeWords } else null);
        for (bus.hosts) |*host| host.stop = &self.stop;
        return self;
    }

    /// Starts the threads of the secondary cores (powered off until CPU_ON).
    pub fn start(self: *Shared) !void {
        applyHostQos(self.host_qos);
        if (comptime is_wasm_smp) {
            for (1..self.cpu_count) |index| {
                const stack_size: usize = 1 << 20;
                const stack_buf = try self.allocator.alignedAlloc(u8, .@"16", stack_size);
                errdefer self.allocator.free(stack_buf);
                const tls_size: usize = wasm_smp_host.tlsSize();
                const tls_buf: []align(16) u8 = if (tls_size > 0)
                    try self.allocator.alignedAlloc(u8, .@"16", std.mem.alignForward(usize, tls_size, @max(16, wasm_smp_host.tlsAlign())))
                else
                    &.{};
                errdefer if (tls_buf.len > 0) self.allocator.free(tls_buf);
                const wt = try self.allocator.create(WasmThread);
                errdefer self.allocator.destroy(wt);
                const stack_top = std.mem.alignBackward(usize, @intFromPtr(stack_buf.ptr) + stack_buf.len, 16);
                wt.* = .{
                    .shared = self,
                    .cpu_index = @intCast(index),
                    .stack_buf = stack_buf,
                    .stack_top = stack_top,
                    .tls_buf = tls_buf,
                };
                self.per_cpu[index].wasm_thread = wt;
                const rc = wasm_smp_host.tinyarm_wasm_spawn_cpu(@intCast(index), @intFromPtr(wt), stack_top);
                if (rc < 0) {
                    self.per_cpu[index].wasm_thread = null;
                    std.log.err("tinyarm: no worker for core {d} (pass -smp {d} to the web host)", .{ index, self.cpu_count });
                    return error.SystemResources;
                }
            }
            return;
        }
        for (1..self.cpu_count) |index| {
            self.per_cpu[index].thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, cpuThread, .{ self, @as(u32, @intCast(index)) });
        }
    }

    /// Stops every core and waits for their threads.
    pub fn stopAll(self: *Shared) void {
        self.stop.store(true, .seq_cst);
        self.signalPollAll(poll_stop);
        for (0..self.cpu_count) |index| self.kick(@intCast(index));
        if (comptime is_wasm_smp) {
            for (self.per_cpu[1..]) |*per| {
                if (per.wasm_thread) |wt| {
                    var waited: u32 = 0;
                    while (wt.done.load(.seq_cst) == 0 and waited < 50) : (waited += 1) {
                        self.io.futexWaitTimeout(u32, &wt.done.raw, 0, .{ .duration = .{ .raw = .fromNanoseconds(100 * std.time.ns_per_ms), .clock = .awake } }) catch {};
                    }
                    if (wt.done.load(.seq_cst) != 0) {
                        if (wt.tls_buf.len > 0) self.allocator.free(wt.tls_buf);
                        self.allocator.free(wt.stack_buf);
                        self.allocator.destroy(wt);
                    }
                    per.wasm_thread = null;
                }
            }
            return;
        }
        for (self.per_cpu[1..]) |*per| {
            if (per.thread) |thread| thread.join();
            per.thread = null;
        }
    }

    pub fn destroy(self: *Shared) void {
        self.stopAll();
        self.bus.detachSmp();
        for (self.cpus[1..self.cpu_count]) |cpu| {
            cpu.deinit();
            self.allocator.destroy(cpu);
        }
        self.cpus[0].detachSmp();
        if (self.fast_pages) |pool| {
            pool.destroy();
            self.fast_pages = null;
        }
        for (self.per_cpu[1..]) |*per| per.waker.close();
        self.allocator.free(self.per_cpu);
        self.allocator.destroy(self);
    }

    /// The first error a secondary core stopped with, if any.
    pub fn takeFailure(self: *Shared) ?struct { err: anyerror, cpu: u32 } {
        const err = self.failure orelse return null;
        return .{ .err = err, .cpu = self.failed_cpu };
    }

    fn fail(self: *Shared, index: u32, err: anyerror) void {
        self.failure_mutex.lockUncancelable(self.io);
        if (self.failure == null) {
            self.failure = err;
            self.failed_cpu = index;
        }
        self.failure_mutex.unlock(self.io);
        self.stopAll0();
    }

    /// stopAll without joining (from a core thread).
    fn stopAll0(self: *Shared) void {
        self.stop.store(true, .seq_cst);
        self.signalPollAll(poll_stop);
        for (0..self.cpu_count) |index| self.kick(@intCast(index));
    }

    pub inline fn signalPollAll(self: *Shared, bits: u32) void {
        for (self.per_cpu) |*per| _ = per.poll_flags.fetchOr(bits, .seq_cst);
    }

    pub inline fn signalPollOthers(self: *Shared, from: u32, bits: u32) void {
        for (self.per_cpu, 0..) |*per, index| {
            if (index != from) _ = per.poll_flags.fetchOr(bits, .seq_cst);
        }
    }

    /// Wakes core `index` if it sleeps (WFI, power-off).
    pub fn kick(self: *Shared, index: u32) void {
        const per = &self.per_cpu[index];
        _ = per.wake.fetchAdd(1, .seq_cst);
        if (per.running.load(.seq_cst) == 0) {
            // Idle waits are on wakers (the boot core's also watches host
            // input); power-off, and cores without a waker, on the futex.
            if (index == 0) {
                hostwake.kick();
                if (comptime is_wasm_smp) {
                    self.io.futexWake(u32, &per.wake.raw, 1);
                } else if (per.power.load(.acquire) != .on) {
                    self.io.futexWake(u32, &per.wake.raw, 1);
                }
            } else if (per.power.load(.acquire) == .on and per.waker.ready.load(.acquire)) {
                per.waker.kick();
            } else {
                self.io.futexWake(u32, &per.wake.raw, 1);
            }
        }
    }

    fn kickFromGic(context: *anyopaque, index: u32) void {
        const self: *Shared = @ptrCast(@alignCast(context));
        self.kick(index);
    }

    /// A virtqueue notify: the boot core's hooks service the devices.
    fn kickBootCpu(context: *anyopaque, index: u32) void {
        _ = index;
        const self: *Shared = @ptrCast(@alignCast(context));
        self.kick(0);
    }

    /// The words that core `index` sleeps on and polls while it runs.
    fn hostWakeWords(context: *anyopaque, index: u32) host_device.WakeWords {
        const self: *Shared = @ptrCast(@alignCast(context));
        const per = &self.per_cpu[index];
        return .{ .wake = @intFromPtr(&per.wake.raw), .poll = @intFromPtr(&per.poll_flags.raw) };
    }

    /// Between chunks: interrupts that a host has set without calling us.
    pub fn serviceHosts(self: *Shared, index: u32) void {
        const per = &self.per_cpu[index];
        // First, as in smpServiceTlb: a host that sets the bit again after this one
        // was cleared is seen next time.
        if ((per.poll_flags.load(.monotonic) & poll_host) != 0) _ = per.poll_flags.fetchAnd(~poll_host, .seq_cst);
        self.bus.syncHostIrqs();
    }

    // -- PSCI ----------------------------------------------------------------

    pub const psci_success: u64 = 0;
    pub const psci_invalid_parameters: u64 = @bitCast(@as(i64, -2));
    pub const psci_already_on: u64 = @bitCast(@as(i64, -4));
    pub const psci_on_pending: u64 = @bitCast(@as(i64, -5));

    pub fn cpuOn(self: *Shared, target_mpidr: u64, entry: u64, context: u64) u64 {
        const index = gicv3.indexForAffinity(target_mpidr & 0xff_00ff_ffff, self.cpu_count) orelse return psci_invalid_parameters;
        const per = &self.per_cpu[index];
        switch (per.power.load(.acquire)) {
            .on => return psci_already_on,
            .on_pending => return psci_on_pending,
            .off => {},
        }
        per.entry = entry;
        per.context = context;
        per.power.store(.on_pending, .seq_cst);
        self.kick(index);
        return psci_success;
    }

    pub fn affinityInfo(self: *Shared, target_mpidr: u64, lowest_level: u64) u64 {
        if (lowest_level != 0) return psci_invalid_parameters;
        const index = gicv3.indexForAffinity(target_mpidr & 0xff_00ff_ffff, self.cpu_count) orelse return psci_invalid_parameters;
        return switch (self.per_cpu[index].power.load(.acquire)) {
            .on => 0,
            .off => 1,
            .on_pending => 2,
        };
    }

    pub fn systemOff(self: *Shared) void {
        self.stopAll0();
    }

    /// Core `cpu` turned itself off (PSCI CPU_OFF): waits until CPU_ON or the
    /// machine stops, then resets it to the CPU_ON entry point. The boot core
    /// keeps running its device hooks meanwhile.
    pub fn park(self: *Shared, cpu: *aarch64_cpu.Cpu, hooks: ?aarch64_cpu.Cpu.StepHooks) !void {
        const per = &self.per_cpu[cpu.cpu_index];
        // Only transition .on -> .off (CPU_OFF); never clobber an already-pending
        // CPU_ON (.on_pending) that arrived before a newly spawned core entered park().
        _ = per.power.cmpxchgStrong(.on, .off, .seq_cst, .seq_cst);
        self.publishCore(cpu, false);
        var promotions_at_gc: u32 = 0;
        while (!self.stop.load(.seq_cst)) {
            per.running.store(0, .seq_cst);
            const seq = per.wake.load(.seq_cst);
            // Seq-cst, as in cpuOn and pauseOthers: that did not wait for this core
            // if it was off then, and in that case the pause is seen here.
            if (per.power.load(.seq_cst) == .on_pending) {
                if (cpu.cpu_index == 0 or !self.pause_requested.load(.seq_cst)) break;
                self.pausePoint(cpu);
                continue;
            }
            if (comptime is_wasm_smp and wasm_jit.enabled) {
                if (cpu.wasm_jit) |wj| wj.whileIdle(cpu, true) else wasm_jit.collectWhileOff(&promotions_at_gc);
            }
            const timeout_ns: u64 = if (hooks != null) std.time.ns_per_ms else 100 * std.time.ns_per_ms;
            self.io.futexWaitTimeout(u32, &per.wake.raw, seq, .{ .duration = .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake } }) catch {};
            if (hooks) |step_hooks| {
                try step_hooks.after_step(step_hooks.context, cpu, self.mem);
                // The host stops the machine, or saves it. This core stays off, and
                // comes back here if the machine goes on.
                if (cpu.power_down) return;
            }
        }
        per.running.store(1, .seq_cst);
        if (self.stop.load(.seq_cst)) {
            cpu.power_down = true;
            return;
        }
        self.powerOn(cpu);
    }

    /// Carries out the CPU_ON that `cpu` has pending.
    fn powerOn(self: *Shared, cpu: *aarch64_cpu.Cpu) void {
        const per = &self.per_cpu[cpu.cpu_index];
        cpu.powerOnReset(per.entry, per.context);
        per.power.store(.on, .release);
    }

    // -- Snapshots -------------------------------------------------------------

    /// Stops every other core between two chunks, or where it waits powered
    /// off, so the boot core can save the machine. resumeOthers undoes it.
    /// A core that is off here may be turned on by one that has not stopped yet.
    /// It stays where it is all the same (park), and is saved as about to start.
    pub fn pauseOthers(self: *Shared) void {
        self.pause_requested.store(true, .seq_cst);
        self.signalPollAll(poll_stop);
        for (1..self.cpu_count) |index| self.kick(@intCast(index));
        for (self.per_cpu[1..]) |*per| {
            var spins: u32 = 0;
            while (per.paused.load(.seq_cst) == 0 and per.power.load(.seq_cst) != .off and !self.stop.load(.seq_cst)) {
                spins += 1;
                if (spins % 64 == 0) yield() else std.atomic.spinLoopHint();
            }
        }
        // A snapshot tells of the boot core that it is off, but has no place for a
        // CPU_ON that one of the others made before it stopped.
        if (self.per_cpu[0].power.load(.seq_cst) == .on_pending) self.powerOn(self.cpus[0]);
    }

    pub fn resumeOthers(self: *Shared) void {
        self.pause_requested.store(false, .seq_cst);
        _ = self.pause_seq.fetchAdd(1, .seq_cst);
        self.io.futexWake(u32, &self.pause_seq.raw, std.math.maxInt(u32));
    }

    /// A secondary core at a chunk boundary, or about to start, asked to pause.
    pub fn pausePoint(self: *Shared, cpu: *aarch64_cpu.Cpu) void {
        const per = &self.per_cpu[cpu.cpu_index];
        per.running.store(0, .seq_cst);
        // Again where the next pause began before `paused` was 0: that one takes
        // this core for paused.
        while (self.pause_requested.load(.seq_cst) and !self.stop.load(.seq_cst)) {
            per.paused.store(1, .seq_cst);
            while (self.pause_requested.load(.seq_cst) and !self.stop.load(.seq_cst)) {
                const seq = self.pause_seq.load(.seq_cst);
                if (!self.pause_requested.load(.seq_cst)) break;
                self.io.futexWaitTimeout(u32, &self.pause_seq.raw, seq, .{ .duration = .{ .raw = .fromNanoseconds(100 * std.time.ns_per_ms), .clock = .awake } }) catch {};
            }
            per.paused.store(0, .seq_cst);
        }
        per.running.store(1, .seq_cst);
    }

    /// Per-core state a snapshot keeps besides the Cpu: power and CPU_ON.
    pub const SavedCore = extern struct { power: u32, entry: u64, context: u64 };

    pub fn savedCore(self: *Shared, index: u32) SavedCore {
        const per = &self.per_cpu[index];
        return .{ .power = @intFromEnum(per.power.load(.acquire)), .entry = per.entry, .context = per.context };
    }

    /// After every core's Cpu was restored from a snapshot (before start).
    pub fn afterRestore(self: *Shared, saved: []const SavedCore) !void {
        if (saved.len != self.cpu_count) return error.SnapshotCoreCountMismatch;
        const boot_cpu = self.cpus[0];
        self.timer_max_ticks.store(0, .monotonic);
        boot_cpu.timer_local_max_ticks = 0;
        for (self.cpus[0..self.cpu_count], 0..) |cpu, index| {
            cpu.attachSmp(self, @intCast(index));
            // TLB and I-cache shootdown generations restart with this machine,
            // and what the core has seen of them too: with the saved machine's
            // numbers it would take new requests for ones it has acted on.
            cpu.smp_tlb_done = 0;
            cpu.smp_tlb_seq_done = 0;
            cpu.smp_tlbi_skipped = 0;
            cpu.smp_tlbi_generation = 0;
            cpu.smp_tlbi_targets = 0;
            cpu.smp_ic_generation = 0;
            cpu.smp_ic_last_page = std.math.maxInt(u64);
            cpu.smp_ic_targets = 0;
            // Published on TTBR/TCR writes, which a restored core has not
            // made: without it ASID-scoped shootdowns would skip the core.
            cpu.smpPublishAsid();
            self.per_cpu[index].user_global.store(0, .seq_cst);
            if (index == 0) {
                // Saved while it was off (`park`): the others can turn it on at once.
                if (cpu.smp_parked) self.per_cpu[0].power.store(.off, .release);
                continue;
            }
            // One machine clock: the boot core's.
            cpu.timer_started = boot_cpu.timer_started;
            cpu.timer_start_ns = boot_cpu.timer_start_ns;
            cpu.timer_start_insn = boot_cpu.timer_start_insn;
            cpu.timer_last_ns = boot_cpu.timer_last_ns;
            cpu.timer_base_ticks = 0;
            cpu.timer_sub_reads = 0;
            cpu.timer_local_max_ticks = 0;
            // A restored core never went through CPU_ON, which sets this:
            // without it its counter would stand still.
            cpu.timer_io = boot_cpu.timer_io orelse self.io;
            const per = &self.per_cpu[index];
            const power = std.enums.fromInt(PowerState, saved[index].power) orelse return error.SnapshotCorrupt;
            per.power.store(power, .release);
            per.entry = saved[index].entry;
            per.context = saved[index].context;
            // As it was saved, where it is on: after its CPU_OFF it is on until its
            // thread comes to `park`, and it may have been paused before that.
            cpu.smp_parked = cpu.smp_parked or power != .on;
        }
    }

    /// For the host's meters. Cheap, but not for every instruction: the core calls it
    /// between chunks of guest code and around its sleeps.
    pub fn publishCore(self: *Shared, cpu: *const aarch64_cpu.Cpu, active: bool) void {
        if (cpu.cpu_index >= self.core_info.len) return;
        const stats = &self.per_cpu[cpu.cpu_index].stats;
        self.core_info[cpu.cpu_index].publish(.{
            .idle_ns = stats.idle_ns,
            .insns = cpu.insn_counter,
            .sleeps = stats.wfi_sleeps,
            .active = active,
            .jit_blocks = if (comptime wasm_jit.enabled) (if (cpu.wasm_jit) |wj| wj.valid_count else 0) else 0,
        });
    }

    // -- Sleeping --------------------------------------------------------------

    /// WFI with nothing pending: sleeps up to `max_ns` or until kicked.
    pub fn idle(self: *Shared, cpu: *aarch64_cpu.Cpu, max_ns: u64, hooks: ?aarch64_cpu.Cpu.StepHooks) void {
        const per = &self.per_cpu[cpu.cpu_index];
        const began = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
        self.publishCore(cpu, false);
        per.running.store(0, .seq_cst);
        const seq = per.wake.load(.seq_cst);
        const idle_wait = if (hooks) |step_hooks| step_hooks.idle_wait else null;
        // Seq-cst loads after the store above: whoever changes these and
        // then kicks sees this core not running, or this core sees the change.
        const nothing_pending = !self.stop.load(.seq_cst) and
            !self.pause_requested.load(.seq_cst) and
            !self.bus.hostIrqPending() and
            self.gic.signal[cpu.cpu_index].val.load(.seq_cst) >= cpu.icc_pmr_el1 and
            (cpu.cpu_index != 0 or !self.bus.host_work.load(.seq_cst)) and
            (idle_wait == null or @atomicLoad(usize, &self.bus.pending_notify_len, .seq_cst) == 0);
        if (nothing_pending) {
            // The boot core waits through its hooks, which also end the wait
            // on host input; `kick` reaches it through hostwake.
            if (idle_wait) |wait| {
                wait(hooks.?.context, cpu, self.mem, max_ns);
            } else if (per.waker.ready.load(.acquire)) {
                var fds: [1]std.posix.pollfd = undefined;
                per.waker.wait(max_ns, &fds);
            } else {
                var wait_ns = max_ns;
                if (comptime is_wasm_smp) {
                    // Cap Wasm Worker `memory.atomic.wait32` sleep on all cores (5 ms
                    // on core 0, 10 ms on secondary cores) so an idle NO_HZ secondary
                    // core promptly crosses WASI `clock_time_get` into JS and services
                    // V8 cross-isolate `WASM_CODE_GC` StackGuard interrupts instead of
                    // stalling compiling sibling workers for 10-150s.
                    wait_ns = @min(wait_ns, (if (cpu.cpu_index == 0) @as(u64, 5) else 10) * std.time.ns_per_ms);
                    if (cpu.cpu_index == 0) {
                        // As in Runtime.idleWait: a held line waits for its end only.
                        for (self.bus.uarts()) |uart| {
                            if (uart.output_len > 0) wait_ns = @min(wait_ns, virt.uart_line_wait_ns);
                        }
                    }
                }
                self.io.futexWaitTimeout(u32, &per.wake.raw, seq, .{ .duration = .{ .raw = .fromNanoseconds(wait_ns), .clock = .awake } }) catch {};
            }
            per.stats.wfi_sleeps += 1;
        }
        // While others need not wait for this core, and its own timer is not about to end.
        if (comptime is_wasm_smp and wasm_jit.enabled) {
            const waited = std.Io.Timestamp.now(self.io, .awake).toNanoseconds() - began;
            const quiet = nothing_pending and per.wake.load(.seq_cst) == seq and
                waited + 10 * std.time.ns_per_ms < max_ns;
            if (cpu.wasm_jit) |wj| wj.whileIdle(cpu, quiet);
        }
        per.running.store(1, .seq_cst);
        const now = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
        per.stats.idle_ns += @intCast(@max(now - began, 0));
        self.publishCore(cpu, true);
    }

    /// Marks core `index` as not running guest code across a host wait (the
    /// boot core's device hooks), so TLB shootdowns need not wait for it.
    pub fn beginHostWait(self: *Shared, index: u32) void {
        self.per_cpu[index].running.store(0, .seq_cst);
    }

    pub fn endHostWait(self: *Shared, index: u32) void {
        self.per_cpu[index].running.store(1, .seq_cst);
    }

    // -- TLB shootdown ---------------------------------------------------------

    pub const TlbScope = union(enum) {
        all,
        /// Entries of one ASID's user (TTBR0) addresses only.
        asid: u16,
    };

    /// A broadcast TLBI from core `from` (already flushed locally): asks the
    /// cores that may hold affected entries to flush. Returns the generation
    /// and the cores a following DSB waits for.
    ///
    /// Another core can take a later number, ask and be answered between our taking of
    /// this one and our asking. The core we ask is past our number then: it would not
    /// look at what we queued, and we would not wait for it. Then we take a new one.
    pub fn requestTlbFlush(self: *Shared, from: u32, scope: TlbScope, page: ?u64) struct { generation: u64, targets: u64 } {
        var generation = self.tlb_generation.fetchAdd(1, .seq_cst) + 1;
        var targets: u64 = 0;
        for (self.per_cpu, 0..) |*per, index| {
            if (index == from) continue;
            switch (scope) {
                .all => {},
                .asid => |asid| {
                    // First, so that a core which changes to this ASID now is
                    // either asked below or sees the count (switchUserSpace).
                    _ = per.tlbi_skipped.fetchAdd(1, .seq_cst);
                    // By address it is for global mappings too, whatever the ASID.
                    const global = page != null and per.user_global.load(.seq_cst) != 0;
                    if (per.asid.load(.seq_cst) != asid and !global) continue;
                },
            }
            per.queueTlbPage(page orelse full_flush_page);
            while (per.tlb_request.fetchMax(generation, .seq_cst) >= generation) {
                generation = self.tlb_generation.fetchAdd(1, .seq_cst) + 1;
            }
            _ = per.poll_flags.fetchOr(poll_tlb, .seq_cst);
            targets |= @as(u64, 1) << @intCast(index);
        }
        return .{ .generation = generation, .targets = targets };
    }

    /// DSB after broadcast TLBIs: waits until every target acted on what
    /// was asked of it (up to `generation`) or stopped running guest code.
    /// Acts on requests to `cpu` meanwhile, so two cores waiting for each
    /// other both get through.
    pub fn waitTlbFlush(self: *Shared, cpu: *aarch64_cpu.Cpu, generation: u64, targets: u64) void {
        var pending = targets;
        var spins: u32 = 0;
        var wait_began: ?i96 = null;
        while (pending != 0) {
            var mask = pending;
            while (mask != 0) {
                const index: u32 = @intCast(@ctz(mask));
                mask &= mask - 1;
                const per = &self.per_cpu[index];
                // `generation` is the newest of the TLBIs since the last DSB,
                // and an ASID-scoped one may have skipped this core: what it
                // was asked for is its request, which our earlier TLBIs raised.
                // Waiting for `generation` itself would wait forever then.
                const want = @min(generation, per.tlb_request.load(.seq_cst));
                if (per.tlb_done.load(.seq_cst) >= want or per.running.load(.seq_cst) == 0) {
                    pending &= ~(@as(u64, 1) << @intCast(index));
                }
            }
            if (pending == 0 or self.stop.load(.monotonic)) break;
            if (wait_began == null) wait_began = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
            cpu.smpServiceTlb();
            cpu.smpSyncDecodedEpoch();
            spins += 1;
            if (spins % 64 == 0) yield() else std.atomic.spinLoopHint();
        }
        if (wait_began) |begin| {
            const per = &self.per_cpu[cpu.cpu_index];
            per.stats.tlb_waits += 1;
            const now = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
            per.stats.tlb_wait_ns += @intCast(@max(now - begin, 0));
        }
    }

    /// DSB after broadcast IC IVAU / IC IALLUIS: waits until every target
    /// core has synced decoded_epoch >= `generation` (flushing its exec_cache,
    /// RAS, and decoded blocks) or stopped running guest code. Services both
    /// TLB and code flushes on `cpu` meanwhile so mutual waits cannot deadlock.
    pub fn waitCodeFlush(self: *Shared, cpu: *aarch64_cpu.Cpu, generation: u64, targets: u64) void {
        var pending = targets;
        var spins: u32 = 0;
        while (pending != 0) {
            var mask = pending;
            while (mask != 0) {
                const index: u32 = @intCast(@ctz(mask));
                mask &= mask - 1;
                const per = &self.per_cpu[index];
                if (per.code_done.load(.seq_cst) >= generation or per.running.load(.seq_cst) == 0) {
                    pending &= ~(@as(u64, 1) << @intCast(index));
                }
            }
            if (pending == 0 or self.stop.load(.monotonic)) break;
            cpu.smpServiceTlb();
            cpu.smpSyncDecodedEpoch();
            spins += 1;
            if (spins % 64 == 0) yield() else std.atomic.spinLoopHint();
        }
    }

    /// An epoch for a change of code, which Cpu.smpPublishCodeChange gives to the others.
    /// First come the cores whose changes were overtaken. They wait for no other core.
    pub fn nextCodeEpoch(self: *Shared) u64 {
        var spins: u32 = 0;
        while (self.code_changes_overtaken.load(.monotonic) != 0 and !self.stop.load(.monotonic)) {
            spins += 1;
            if (spins % 64 == 0) yield() else std.atomic.spinLoopHint();
        }
        return self.takeCodeEpoch();
    }

    pub fn takeCodeEpoch(self: *Shared) u64 {
        return self.decoded_epoch_alloc.fetchAdd(1, .seq_cst) + 1;
    }

    /// `pa_page` is what changed with `epoch`; null: any code.
    pub fn noteChangedPage(self: *Shared, epoch: u64, pa_page: ?u64) void {
        const entry: CodeInvEntry = .{
            .epoch = @truncate(epoch),
            .pfn = if (pa_page) |page| @truncate(page >> 12) else CodeInvEntry.any_code,
        };
        self.code_inv_ring[@intCast(epoch % code_inv_ring_size)].store(@bitCast(entry), .seq_cst);
    }

    /// The page that changed with `epoch`, or null if it may be any: nobody noted it
    /// yet, or a later epoch has its place.
    pub fn changedPage(self: *const Shared, epoch: u64) ?u64 {
        const entry: CodeInvEntry = @bitCast(self.code_inv_ring[@intCast(epoch % code_inv_ring_size)].load(.seq_cst));
        if (entry.epoch != @as(u24, @truncate(epoch)) or entry.pfn == CodeInvEntry.any_code) return null;
        return @as(u64, entry.pfn) << 12;
    }

    // -- Devices ---------------------------------------------------------------

    /// Hook wrapper for the boot core: the device runtime runs under the bus
    /// lock, as not-running guest code.
    pub const HookContext = struct {
        shared: *Shared,
        inner: aarch64_cpu.Cpu.StepHooks,

        pub fn hooks(self: *HookContext) aarch64_cpu.Cpu.StepHooks {
            return .{
                .context = self,
                .after_step = afterStep,
                .interval = self.inner.interval,
                .idle_wait = if (self.inner.idle_wait != null) idleWait else null,
            };
        }

        /// Not under the device lock: the wait reads queue state other cores
        /// may change, which only decides whether to wake.
        fn idleWait(context: *anyopaque, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, max_ns: u64) void {
            const self: *HookContext = @ptrCast(@alignCast(context));
            self.inner.idle_wait.?(self.inner.context, cpu, mem, max_ns);
        }

        fn afterStep(context: *anyopaque, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory) anyerror!void {
            const self: *HookContext = @ptrCast(@alignCast(context));
            const shared = self.shared;
            shared.beginHostWait(cpu.cpu_index);
            defer shared.endHostWait(cpu.cpu_index);
            shared.bus.lockDevices();
            defer shared.bus.unlockDevices();
            try self.inner.after_step(self.inner.context, cpu, mem);
        }
    };

    // -- Reports ---------------------------------------------------------------

    pub fn sampleHostCpu(self: *Shared, index: u32) void {
        const host = currentHostCpu() orelse return;
        const samples = &self.per_cpu[index].stats.host_cpu_samples;
        samples[@min(host, samples.len - 1)] +|= 1;
    }

    pub fn printStats(self: *Shared, writer: *std.Io.Writer) !void {
        const now = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
        const wall_ns: u64 = @intCast(@max(now - self.start_ns, 1));
        try writer.print("tinyarm: smp {d} cores, host qos {t}, {d:.3} s\n", .{ self.cpu_count, self.host_qos, @as(f64, @floatFromInt(wall_ns)) / 1e9 });
        var total_insns: u64 = 0;
        for (self.cpus[0..self.cpu_count], self.per_cpu, 0..) |cpu, *per, index| {
            total_insns +%= cpu.insn_counter;
            const busy = 100.0 - @min(100.0, 100.0 * @as(f64, @floatFromInt(per.stats.idle_ns)) / @as(f64, @floatFromInt(wall_ns)));
            try writer.print("tinyarm: core {d}: pc=0x{x} el={d} daif=0x{x} pmr=0x{x} signal=0x{x}, {d} insns ({d:.0} MIPS busy), busy {d:.1}%, irqs {d} acks {d} spurious {d} last {d}, wfi sleeps {d}, tlb flushes {d}, tlb waits {d} ({d} us)", .{
                index,
                cpu.pc,
                cpu.current_el,
                cpu.daif,
                cpu.icc_pmr_el1,
                self.gic.signal[index].val.load(.monotonic),
                cpu.insn_counter,
                @as(f64, @floatFromInt(cpu.insn_counter)) / @max(1.0, (busy / 100.0) * @as(f64, @floatFromInt(wall_ns)) / 1e3),
                busy,
                per.stats.irqs_taken,
                per.stats.acks,
                per.stats.spurious_acks,
                per.stats.last_ack,
                per.stats.wfi_sleeps,
                per.stats.tlb_flushes,
                per.stats.tlb_waits,
                per.stats.tlb_wait_ns / 1000,
            });
            // Decoded-block cache refills, and those that evicted another block
            // (-Druntime-profile builds).
            if (cpu_profile_options.runtime_profile_enabled)
                try writer.print(", decoded fills {d} conflicts {d}", .{ cpu.decoded_fills, cpu.decoded_conflicts });
            var any = false;
            for (per.stats.host_cpu_samples, 0..) |count, host| {
                if (count == 0) continue;
                if (!any) try writer.writeAll(", host cpus");
                any = true;
                try writer.print(" {d}:{d}", .{ host, count });
            }
            try writer.writeByte('\n');
        }
        try writer.print("tinyarm: smp total {d} insns, {d:.0} MIPS\n", .{ total_insns, @as(f64, @floatFromInt(total_insns)) / (@as(f64, @floatFromInt(wall_ns)) / 1e3) });
    }
};

fn cpuThread(shared: *Shared, index: u32) void {
    applyHostQos(shared.host_qos);
    const cpu = shared.cpus[index];
    // A core restored from a snapshot goes on without a CPU_ON (see park), and
    // the others wait for it from here on. Before, it has no translations, and it
    // acts on what it was asked for before its first instruction (smpService).
    if (!cpu.smp_parked) shared.per_cpu[index].running.store(1, .seq_cst);
    cpu.runForWithHooks(shared.mem, std.math.maxInt(u64), null) catch |err| {
        std.log.err("tinyarm: cpu{d} stopped at pc=0x{x} with {t}", .{ index, cpu.pc, err });
        shared.fail(index, err);
        return;
    };
    // The guest powered the machine off.
    shared.stopAll0();
}

const darwin_qos = struct {
    const user_interactive: c_uint = 0x21;
    const user_initiated: c_uint = 0x19;
    const default: c_uint = 0x15;
    const utility: c_uint = 0x11;
    const background: c_uint = 0x09;
    extern "c" fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;
    extern "c" fn pthread_cpu_number_np(cpu_number_out: *usize) c_int;
};

/// Prepares the calling thread to run a core: `qos` on Darwin, the minimum
/// timer slack on Linux.
pub fn applyHostQos(qos: HostQos) void {
    if (comptime builtin.target.os.tag == .linux) {
        // Linux delays timeouts by the thread's timer slack (50 us by
        // default); guest high-resolution timers want them on time.
        _ = std.os.linux.prctl(@intFromEnum(std.os.linux.PR.SET_TIMERSLACK), 1, 0, 0, 0);
        return;
    }
    if (comptime !builtin.target.os.tag.isDarwin()) return;
    const class: c_uint = switch (qos) {
        .default => return,
        .interactive => darwin_qos.user_interactive,
        .initiated => darwin_qos.user_initiated,
        .utility => darwin_qos.utility,
        .background => darwin_qos.background,
    };
    _ = darwin_qos.pthread_set_qos_class_self_np(class, 0);
}

/// The host CPU the calling thread runs on, where the host says.
pub fn currentHostCpu() ?usize {
    if (comptime builtin.target.os.tag.isDarwin()) {
        var number: usize = 0;
        if (darwin_qos.pthread_cpu_number_np(&number) != 0) return null;
        return number;
    }
    if (comptime builtin.target.os.tag == .linux) {
        var cpu: usize = 0;
        if (std.os.linux.getcpu(&cpu, null) != 0) return null;
        return cpu;
    }
    return null;
}

/// Host barriers for guest DMB/DSB and acquire/release accesses. Inline asm
/// so neither the compiler nor the host CPU moves memory accesses across.
pub inline fn fenceFull() void {
    switch (builtin.target.cpu.arch) {
        .aarch64 => asm volatile ("dmb ish" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("mfence" ::: .{ .memory = true }),
        .wasm32, .wasm64 => if (comptime !builtin.single_threaded) {
            asm volatile ("atomic.fence" ::: .{ .memory = true });
        },
        else => {
            var dummy: u32 = 0;
            _ = @atomicRmw(u32, &dummy, .Add, 0, .seq_cst);
        },
    }
}

/// Orders earlier loads before later loads and stores (acquire).
pub inline fn fenceAcquire() void {
    switch (builtin.target.cpu.arch) {
        .aarch64 => asm volatile ("dmb ishld" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("" ::: .{ .memory = true }),
        else => fenceFull(),
    }
}

/// Orders earlier stores before later stores (DMB ISHST).
pub inline fn fenceStore() void {
    switch (builtin.target.cpu.arch) {
        .aarch64 => asm volatile ("dmb ishst" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("" ::: .{ .memory = true }),
        else => fenceFull(),
    }
}

/// Orders earlier loads and stores before later stores (release).
pub inline fn fenceRelease() void {
    switch (builtin.target.cpu.arch) {
        .aarch64 => asm volatile ("dmb ish" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("" ::: .{ .memory = true }),
        else => fenceFull(),
    }
}

fn emitTestMovz64(rd: u5, imm16: u16, shift: u6) u32 {
    return 0xd280_0000 | (@as(u32, shift / 16) << 21) | (@as(u32, imm16) << 5) | rd;
}

fn emitTestMovk64(rd: u5, imm16: u16, shift: u6) u32 {
    return 0xf280_0000 | (@as(u32, shift / 16) << 21) | (@as(u32, imm16) << 5) | rd;
}

fn emitTestLoadImm64(buf: *[64]u32, idx: *usize, rd: u5, val: u64) void {
    buf[idx.*] = emitTestMovz64(rd, @truncate(val), 0);
    idx.* += 1;
    inline for (.{ 16, 32, 48 }) |sh| {
        const part: u16 = @truncate(val >> sh);
        if (part != 0) {
            buf[idx.*] = emitTestMovk64(rd, part, sh);
            idx.* += 1;
        }
    }
}

fn emitTestBcond(cond: u4, rel: i32) u32 {
    return 0x5400_0000 | ((@as(u32, @bitCast(rel)) & 0x7_ffff) << 5) | cond;
}

fn emitTestB(rel: i32) u32 {
    return 0x1400_0000 | (@as(u32, @bitCast(rel)) & 0x03ff_ffff);
}

fn runSmpCrossCoreJitTest(fast_enabled: bool, use_ialluis: bool) !void {
    if (comptime !enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ram_base: u64 = @import("boot.zig").ram_base_addr;
    const ram_size: usize = 256 * 1024;
    const core0_pc: u64 = ram_base + 0x0000;
    const core1_pc: u64 = ram_base + 0x1000;
    const jit_page: u64 = ram_base + 0x2000; // Shared 4 KiB JIT page (warm helper at +0, slots at +0x100..+0xf00)
    const mbox_pub: u64 = ram_base + 0x4000; // packed: (seq << 48) | slot_addr
    const mbox_ack: u64 = ram_base + 0x4008; // Core 1 acks seq
    const mbox_err: u64 = ram_base + 0x4010; // Non-zero if mismatch
    const rounds: u16 = 64;

    const ram = try allocator.alignedAlloc(u8, .@"16", ram_size);
    defer allocator.free(ram);
    @memset(ram, 0);

    var bus: devices.DeviceBus = .{ .virtio = &.{} };
    var mem: memory.MachineMemory = .{
        .low_ram = &.{},
        .ram = ram,
        .devices = &bus,
    };

    // Warm helper at jit_page + 0: `add x0, x0, #1; ret`
    try mem.writeInt(u32, jit_page + 0, 0x9100_0400);
    try mem.writeInt(u32, jit_page + 4, 0xd65f_03c0);
    // Slots jit_page + 0x100..0xf80 remain 0x0000_0000 (UDF #0!) until Core 0 writes them.

    // Core 0 program:
    //   PSCI CPU_ON(1, core1_pc, 0)
    //   for x20 = 1..rounds:
    //     slot = jit_page + 0x100 + ((x20 & 31) << 6)
    //     w2 = 0xd2800000 | (x20 << 5)   // movz x0, #round
    //     w3 = 0xd65f03c0                // ret
    //     str w2, [slot]; str w3, [slot+4]
    //     dc cvau, slot; dsb ish; (ic ivau, slot | ic ialluis); dsb ish; isb
    //     stlr (x20 << 48) | slot, [mbox_pub]
    //     wait until ldar [mbox_ack] == x20 (or [mbox_err] != 0)
    //   PSCI SYSTEM_OFF
    var c0: [64]u32 = undefined;
    var n0: usize = 0;
    // PSCI CPU_ON: x0 = 0xc400_0003, x1 = 1, x2 = core1_pc, x3 = 0, hvc #0
    emitTestLoadImm64(&c0, &n0, 0, 0xc400_0003);
    c0[n0] = emitTestMovz64(1, 1, 0);
    n0 += 1;
    emitTestLoadImm64(&c0, &n0, 2, core1_pc);
    c0[n0] = emitTestMovz64(3, 0, 0);
    n0 += 1;
    c0[n0] = 0xd400_0002; // hvc #0
    n0 += 1;
    // Constants: x19 = jit_page + 0x100, x21 = mbox_pub, x22 = mbox_ack, x23 = 0xd2800000, x24 = 0xd65f03c0, x25 = rounds
    emitTestLoadImm64(&c0, &n0, 19, jit_page + 0x100);
    emitTestLoadImm64(&c0, &n0, 21, mbox_pub);
    emitTestLoadImm64(&c0, &n0, 22, mbox_ack);
    emitTestLoadImm64(&c0, &n0, 23, 0xd280_0000);
    emitTestLoadImm64(&c0, &n0, 24, 0xd65f_03c0);
    c0[n0] = emitTestMovz64(25, rounds, 0);
    n0 += 1;
    c0[n0] = emitTestMovz64(20, 1, 0); // round = 1
    n0 += 1;
    c0[n0] = emitTestMovz64(26, 31, 0); // mask 31 (so slots are allocated then overwritten!)
    n0 += 1;

    const c0_loop = n0;
    c0[n0] = 0x8a1a_0284; // and x4, x20, x26
    n0 += 1;
    c0[n0] = 0xd37a_e484; // lsl x4, x4, #6 (ubfm x4, x4, #58, #57)
    n0 += 1;
    c0[n0] = 0x8b04_0264; // add x4, x19, x4 (slot addr)
    n0 += 1;
    c0[n0] = 0xaa14_16e2; // orr x2, x23, x20, lsl #5  -> movz x0, #round
    n0 += 1;
    c0[n0] = 0xb900_0082; // str w2, [x4, #0]
    n0 += 1;
    c0[n0] = 0xb900_0498; // str w24, [x4, #4]
    n0 += 1;
    c0[n0] = 0xd50b_7b24; // dc cvau, x4
    n0 += 1;
    c0[n0] = 0xd503_3b9f; // dsb ish
    n0 += 1;
    c0[n0] = if (use_ialluis) 0xd508_711f else 0xd50b_7524; // ic ialluis / ic ivau, x4
    n0 += 1;
    c0[n0] = 0xd503_3b9f; // dsb ish
    n0 += 1;
    c0[n0] = 0xd503_3fdf; // isb
    n0 += 1;
    c0[n0] = 0xaa14_c085; // orr x5, x4, x20, lsl #48
    n0 += 1;
    c0[n0] = 0xc89f_fea5; // stlr x5, [x21]
    n0 += 1;
    const c0_wait = n0;
    c0[n0] = 0xc8df_fec6; // ldar x6, [x22] (mbox_ack)
    n0 += 1;
    c0[n0] = 0xeb14_00df; // cmp x6, x20
    n0 += 1;
    c0[n0] = emitTestBcond(1, @as(i32, @intCast(c0_wait)) - @as(i32, @intCast(n0))); // b.ne c0_wait
    n0 += 1;
    c0[n0] = 0x9100_0694; // add x20, x20, #1
    n0 += 1;
    c0[n0] = 0xeb19_029f; // cmp x20, x25
    n0 += 1;
    c0[n0] = emitTestBcond(13, @as(i32, @intCast(c0_loop)) - @as(i32, @intCast(n0))); // b.le c0_loop
    n0 += 1;
    // PSCI SYSTEM_OFF: x0 = 0x8400_0008, hvc #0
    emitTestLoadImm64(&c0, &n0, 0, 0x8400_0008);
    c0[n0] = 0xd400_0002; // hvc #0
    n0 += 1;

    for (c0[0..n0], 0..) |word, i| {
        try mem.writeInt(u32, core0_pc + i * 4, word);
    }

    // Core 1 program (NO ISB anywhere!):
    //   x19 = jit_page (warm helper), x20 = 0 (last_seq), x21 = mbox_pub, x22 = mbox_ack, x23 = mbox_err, x24 = 0x0000_ffff_ffff_ffff
    //   loop:
    //     blr x19              // keep jit_page hot in Core 1's exec_cache!
    //     ldar x5, [x21]
    //     lsr x6, x5, #48      // seq
    //     cmp x6, x20
    //     b.ls loop
    //     and x7, x5, x24      // slot_addr
    //     blr x7               // NO ISB! Must see newly written movz x0, #seq; ret!
    //     cmp x0, x6
    //     b.eq ok
    //     str x0, [x23]        // record mismatch
    //   ok:
    //     mov x20, x6
    //     stlr x20, [x22]
    //     b loop
    var c1: [64]u32 = undefined;
    var n1: usize = 0;
    emitTestLoadImm64(&c1, &n1, 19, jit_page);
    c1[n1] = emitTestMovz64(20, 0, 0);
    n1 += 1;
    emitTestLoadImm64(&c1, &n1, 21, mbox_pub);
    emitTestLoadImm64(&c1, &n1, 22, mbox_ack);
    emitTestLoadImm64(&c1, &n1, 23, mbox_err);
    emitTestLoadImm64(&c1, &n1, 24, 0x0000_ffff_ffff_ffff);

    const c1_loop = n1;
    c1[n1] = 0xd63f_0260; // blr x19 (warm helper at jit_page + 0)
    n1 += 1;
    c1[n1] = 0xc8df_fea5; // ldar x5, [x21]
    n1 += 1;
    c1[n1] = 0xd370_fca6; // lsr x6, x5, #48
    n1 += 1;
    c1[n1] = 0xeb14_00df; // cmp x6, x20
    n1 += 1;
    c1[n1] = emitTestBcond(9, @as(i32, @intCast(c1_loop)) - @as(i32, @intCast(n1))); // b.ls c1_loop
    n1 += 1;
    c1[n1] = 0x8a18_00a7; // and x7, x5, x24
    n1 += 1;
    c1[n1] = 0xd63f_00e0; // blr x7 (NO ISB!)
    n1 += 1;
    c1[n1] = 0xeb06_001f; // cmp x0, x6
    n1 += 1;
    c1[n1] = emitTestBcond(0, 2); // b.eq +2 (skip str)
    n1 += 1;
    c1[n1] = 0xf900_02e0; // str x0, [x23]
    n1 += 1;
    c1[n1] = 0xaa06_03f4; // mov x20, x6
    n1 += 1;
    c1[n1] = 0xc89f_fed4; // stlr x20, [x22]
    n1 += 1;
    c1[n1] = emitTestB(@as(i32, @intCast(c1_loop)) - @as(i32, @intCast(n1)));
    n1 += 1;

    for (c1[0..n1], 0..) |word, i| {
        try mem.writeInt(u32, core1_pc + i * 4, word);
    }

    var boot_cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, core0_pc, ram_base + 0x8000);
    defer boot_cpu.deinit();
    boot_cpu.fast_enabled = fast_enabled;

    const shared = try Shared.create(allocator, io, 2, &boot_cpu, &mem, &bus);
    defer shared.destroy();
    try shared.start();

    try boot_cpu.runForWithHooks(&mem, 50_000_000, null);
    shared.stopAll();

    try std.testing.expect(shared.takeFailure() == null);
    try std.testing.expectEqual(@as(u64, rounds), try mem.readInt(u64, mbox_ack, .read));
    try std.testing.expectEqual(@as(u64, 0), try mem.readInt(u64, mbox_err, .read));
}

fn runSmpMutualIcDsbTest(fast_enabled: bool) !void {
    if (comptime !enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const ram_base: u64 = @import("boot.zig").ram_base_addr;
    const ram_size: usize = 256 * 1024;
    const core0_pc: u64 = ram_base + 0x0000;
    const core1_pc: u64 = ram_base + 0x1000;
    const jit_page: u64 = ram_base + 0x2000;
    const slot0: u64 = jit_page + 0x100;
    const slot1: u64 = jit_page + 0x200;
    const done1_addr: u64 = ram_base + 0x4000;
    const rounds: u16 = 40;

    const ram = try allocator.alignedAlloc(u8, .@"16", ram_size);
    defer allocator.free(ram);
    @memset(ram, 0);

    var bus: devices.DeviceBus = .{ .virtio = &.{} };
    var mem: memory.MachineMemory = .{
        .low_ram = &.{},
        .ram = ram,
        .devices = &bus,
    };

    // Initial valid functions in both slots so both cores can execute jit_page immediately.
    try mem.writeInt(u32, slot0, 0xd280_0000); // movz x0, #0
    try mem.writeInt(u32, slot0 + 4, 0xd65f_03c0); // ret
    try mem.writeInt(u32, slot1, 0xd280_0000); // movz x0, #0
    try mem.writeInt(u32, slot1 + 4, 0xd65f_03c0); // ret

    // Both cores simultaneously rewrite their own slot on the same page,
    // issue IC IVAU + DSB ISH, and execute their slot across `rounds` iterations.
    var c0: [64]u32 = undefined;
    var n0: usize = 0;
    emitTestLoadImm64(&c0, &n0, 0, 0xc400_0003);
    c0[n0] = emitTestMovz64(1, 1, 0);
    n0 += 1;
    emitTestLoadImm64(&c0, &n0, 2, core1_pc);
    c0[n0] = emitTestMovz64(3, 0, 0);
    n0 += 1;
    c0[n0] = 0xd400_0002; // hvc #0
    n0 += 1;
    emitTestLoadImm64(&c0, &n0, 19, slot0);
    emitTestLoadImm64(&c0, &n0, 21, done1_addr);
    emitTestLoadImm64(&c0, &n0, 23, 0xd280_0000);
    emitTestLoadImm64(&c0, &n0, 24, 0xd65f_03c0);
    c0[n0] = emitTestMovz64(25, rounds, 0);
    n0 += 1;
    c0[n0] = emitTestMovz64(20, 1, 0);
    n0 += 1;
    const c0_loop = n0;
    c0[n0] = 0xaa14_16e2; // orr x2, x23, x20, lsl #5
    n0 += 1;
    c0[n0] = 0xb900_0262; // str w2, [x19]
    n0 += 1;
    c0[n0] = 0xb900_0678; // str w24, [x19, #4]
    n0 += 1;
    c0[n0] = 0xd50b_7b33; // dc cvau, x19
    n0 += 1;
    c0[n0] = 0xd503_3b9f; // dsb ish
    n0 += 1;
    c0[n0] = 0xd50b_7533; // ic ivau, x19
    n0 += 1;
    c0[n0] = 0xd503_3b9f; // dsb ish
    n0 += 1;
    c0[n0] = 0xd503_3fdf; // isb
    n0 += 1;
    c0[n0] = 0xd63f_0260; // blr x19
    n0 += 1;
    c0[n0] = 0x9100_0694; // add x20, x20, #1
    n0 += 1;
    c0[n0] = 0xeb19_029f; // cmp x20, x25
    n0 += 1;
    c0[n0] = emitTestBcond(13, @as(i32, @intCast(c0_loop)) - @as(i32, @intCast(n0)));
    n0 += 1;
    // Wait for Core 1 to finish all rounds too
    const c0_wait = n0;
    c0[n0] = 0xc8df_fea6; // ldar x6, [x21]
    n0 += 1;
    c0[n0] = 0xeb19_00df; // cmp x6, x25
    n0 += 1;
    c0[n0] = emitTestBcond(1, @as(i32, @intCast(c0_wait)) - @as(i32, @intCast(n0)));
    n0 += 1;
    emitTestLoadImm64(&c0, &n0, 0, 0x8400_0008);
    c0[n0] = 0xd400_0002; // hvc #0 (SYSTEM_OFF)
    n0 += 1;

    var c1: [64]u32 = undefined;
    var n1: usize = 0;
    emitTestLoadImm64(&c1, &n1, 19, slot1);
    emitTestLoadImm64(&c1, &n1, 21, done1_addr);
    emitTestLoadImm64(&c1, &n1, 23, 0xd280_0000);
    emitTestLoadImm64(&c1, &n1, 24, 0xd65f_03c0);
    c1[n1] = emitTestMovz64(25, rounds, 0);
    n1 += 1;
    c1[n1] = emitTestMovz64(20, 1, 0);
    n1 += 1;
    const c1_loop = n1;
    c1[n1] = 0xaa14_16e2;
    n1 += 1;
    c1[n1] = 0xb900_0262;
    n1 += 1;
    c1[n1] = 0xb900_0678;
    n1 += 1;
    c1[n1] = 0xd50b_7b33; // dc cvau, x19
    n1 += 1;
    c1[n1] = 0xd503_3b9f; // dsb ish
    n1 += 1;
    c1[n1] = 0xd50b_7533; // ic ivau, x19
    n1 += 1;
    c1[n1] = 0xd503_3b9f; // dsb ish
    n1 += 1;
    c1[n1] = 0xd503_3fdf; // isb
    n1 += 1;
    c1[n1] = 0xd63f_0260; // blr x19
    n1 += 1;
    c1[n1] = 0x9100_0694;
    n1 += 1;
    c1[n1] = 0xeb19_029f;
    n1 += 1;
    c1[n1] = emitTestBcond(13, @as(i32, @intCast(c1_loop)) - @as(i32, @intCast(n1)));
    n1 += 1;
    c1[n1] = 0xc89f_feb9; // stlr x25, [x21] (done1 = rounds)
    n1 += 1;
    const c1_park = n1;
    c1[n1] = emitTestB(@as(i32, @intCast(c1_park)) - @as(i32, @intCast(n1)));
    n1 += 1;

    for (c0[0..n0], 0..) |word, i| try mem.writeInt(u32, core0_pc + i * 4, word);
    for (c1[0..n1], 0..) |word, i| try mem.writeInt(u32, core1_pc + i * 4, word);

    var boot_cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, core0_pc, ram_base + 0x8000);
    defer boot_cpu.deinit();
    boot_cpu.fast_enabled = fast_enabled;

    const shared = try Shared.create(allocator, io, 2, &boot_cpu, &mem, &bus);
    defer shared.destroy();
    try shared.start();

    try boot_cpu.runForWithHooks(&mem, 50_000_000, null);
    shared.stopAll();

    try std.testing.expect(shared.takeFailure() == null);
    try std.testing.expectEqual(@as(u64, rounds), try mem.readInt(u64, done1_addr, .read));
}

test "smp cross-core JIT publication into hot page without reader ISB (IC IVAU)" {
    try runSmpCrossCoreJitTest(true, false);
    try runSmpCrossCoreJitTest(false, false);
}

test "smp cross-core JIT publication into hot page without reader ISB (IC IALLUIS)" {
    try runSmpCrossCoreJitTest(true, true);
    try runSmpCrossCoreJitTest(false, true);
}

test "smp mutual concurrent IC IVAU + DSB ISH never deadlocks" {
    try runSmpMutualIcDsbTest(true);
    try runSmpMutualIcDsbTest(false);
}

/// Two cores pass the counter's value to and fro while the host's own counter jumps. Neither may
/// read less than the other had.
fn runSmpCounterTest(engine: enum { interpreter, fast, jit }) !void {
    if (comptime !enabled or !host_clock.uses_counter) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    host_clock.testing.restart(null);
    defer host_clock.testing.restart(null);

    const ram_base: u64 = @import("boot.zig").ram_base_addr;
    const core_pc = [2]u64{ ram_base, ram_base + 0x1000 };
    const mailbox = [2]u64{ ram_base + 0x4000, ram_base + 0x4100 };
    const went_back: u64 = ram_base + 0x4200;
    const rounds: u64 = ram_base + 0x4300;
    const stop: u64 = ram_base + 0x4400;

    const ram = try allocator.alignedAlloc(u8, .@"16", 256 * 1024);
    defer allocator.free(ram);
    @memset(ram, 0);
    var bus: devices.DeviceBus = .{ .virtio = &.{} };
    var mem: memory.MachineMemory = .{ .low_ram = &.{}, .ram = ram, .devices = &bus };

    for (0..2) |core| {
        var code: [64]u32 = undefined;
        var n: usize = 0;
        if (core == 0) { // PSCI CPU_ON
            emitTestLoadImm64(&code, &n, 0, 0xc400_0003);
            emitTestLoadImm64(&code, &n, 1, 1);
            emitTestLoadImm64(&code, &n, 2, core_pc[1]);
            emitTestLoadImm64(&code, &n, 3, 0);
            code[n] = 0xd400_0002; // hvc #0
            n += 1;
        }
        emitTestLoadImm64(&code, &n, 20, 0);
        emitTestLoadImm64(&code, &n, 21, mailbox[1 - core]);
        emitTestLoadImm64(&code, &n, 22, stop);
        emitTestLoadImm64(&code, &n, 23, went_back);
        emitTestLoadImm64(&code, &n, 24, mailbox[core]);
        emitTestLoadImm64(&code, &n, 25, rounds);
        for ([_]u32{
            0xc8df_fea5, // l: ldar x5, [x21]
            0xd503_3fdf, //    isb
            0xd53b_e040, //    mrs  x0, cntvct_el0
            0xeb05_001f, //    cmp  x0, x5
            emitTestBcond(2, 2), // b.hs ok
            0xf900_02e5, //    str  x5, [x23]  (it is not 0)
            0xc89f_ff00, // ok: stlr x0, [x24]
            0x9100_0694, //    add  x20, x20, #1
            0xf940_02c6, //    ldr  x6, [x22]
            0xb4ff_fee6, //    cbz  x6, l
        }) |insn| {
            code[n] = insn;
            n += 1;
        }
        if (core == 0) { // PSCI SYSTEM_OFF
            code[n] = 0xf900_0334; // str x20, [x25]
            n += 1;
            emitTestLoadImm64(&code, &n, 0, 0x8400_0008);
            code[n] = 0xd400_0002; // hvc #0
        } else {
            code[n] = emitTestB(0);
        }
        n += 1;
        for (code[0..n], 0..) |word, i| try mem.writeInt(u32, core_pc[core] + i * 4, word);
    }

    var boot_cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, core_pc[0], ram_base + 0x8000);
    defer boot_cpu.deinit();
    boot_cpu.aot_enabled = false;
    boot_cpu.fast_enabled = engine == .fast;
    boot_cpu.jit_enabled = engine == .jit;
    boot_cpu.jit_threshold = 2;
    boot_cpu.updateTimer(io);
    const began = std.Io.Timestamp.now(io, .awake).toNanoseconds();
    const start = boot_cpu.genericTimerCounter();

    const shared = try Shared.create(allocator, io, 2, &boot_cpu, &mem, &bus);
    defer shared.destroy();
    try shared.start();

    const Host = struct {
        const changes = 60;

        fn run(host_io: std.Io, stop_word: *u64) void {
            for (0..changes) |i| {
                host_io.sleep(.fromMilliseconds(3), .awake) catch {};
                host_clock.testing.change(i, changes);
            }
            @atomicStore(u64, stop_word, 1, .release);
        }
    };
    const host = try std.Thread.spawn(.{}, Host.run, .{ io, @as(*u64, @ptrCast(@alignCast(ram[@intCast(stop - ram_base)..].ptr))) });
    try boot_cpu.runForWithHooks(&mem, std.math.maxInt(u64), null);
    host.join();
    shared.stopAll();

    try std.testing.expect(shared.takeFailure() == null);
    try std.testing.expectEqual(@as(u64, 0), try mem.readInt(u64, went_back, .read));
    const reads = try mem.readInt(u64, rounds, .read);
    try std.testing.expect(reads > 1000);
    if (comptime arm64_jit.enabled) {
        if (engine == .jit) try std.testing.expect(boot_cpu.arm64_jit.?.stats.jit_insns > reads);
    }
    // The counter never stood still: it has all the time the host was awake.
    const counted = @as(i96, boot_cpu.genericTimerCounter() - start) * 16;
    const awake = std.Io.Timestamp.now(io, .awake).toNanoseconds() - began;
    try std.testing.expect(counted >= Host.changes * 3 * std.time.ns_per_ms - 16);
    try std.testing.expect(counted <= awake + (Host.changes + 1) * host_clock.testing.windowNs());
}

test "smp cores never read the counter behind each other while the host's counter jumps" {
    try runSmpCounterTest(.interpreter);
    try runSmpCounterTest(.fast);
    try runSmpCounterTest(.jit);
}

test "a core keeps no address space that a TLBI of another core may still be for" {
    if (comptime !enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const ram_base = @import("boot.zig").ram_base_addr;
    const ram = try allocator.alignedAlloc(u8, .@"16", 0x10000);
    defer allocator.free(ram);
    var bus: devices.DeviceBus = .{ .virtio = &.{} };
    var mem: memory.MachineMemory = .{ .low_ram = &.{}, .ram = ram, .devices = &bus };
    var cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, ram_base, 0);
    defer cpu.deinit();
    const shared = try Shared.create(allocator, std.testing.io, 2, &cpu, &mem, &bus);
    defer shared.destroy();
    const ttbr = struct {
        fn ttbr(asid: u64) u64 {
            return asid << 48 | asid << 12;
        }
    }.ttbr;
    const kept = struct {
        fn kept(of: *const aarch64_cpu.Cpu, asid: u16) bool {
            for (of.user_spaces) |space| {
                if (space.asid == asid and space.cache_epoch == of.cache_epoch) return true;
            }
            return false;
        }
    }.kept;

    for (1..4) |asid| _ = cpu.writeTtbr0Fast(ttbr(asid));
    try std.testing.expect(kept(&cpu, 1));

    // Asked for the whole ASID, as it runs it: what it keeps goes when it answers,
    // and only then.
    _ = shared.requestTlbFlush(1, .{ .asid = 3 }, null);
    cpu.smpServiceTlb();
    try std.testing.expect(!kept(&cpu, 1));
    _ = cpu.writeTtbr0Fast(ttbr(4));
    try std.testing.expect(kept(&cpu, 3));

    // Told, as it runs ASID 4: they go at the next switch.
    _ = shared.requestTlbFlush(1, .{ .asid = 3 }, null);
    cpu.smpServiceTlb();
    try std.testing.expect(kept(&cpu, 3));
    _ = cpu.writeTtbr0Fast(ttbr(5));
    try std.testing.expect(!kept(&cpu, 3));

    // Asked for one page of ASID 5, while the other core has counted a TLBI for
    // another page and not yet looked which ASID runs here. It finds ASID 6, and
    // does not ask: so ASID 5 may not be kept.
    _ = shared.requestTlbFlush(1, .{ .asid = 5 }, ram_base);
    _ = shared.per_cpu[0].tlbi_skipped.fetchAdd(1, .seq_cst);
    cpu.smpServiceTlb();
    _ = cpu.writeTtbr0Fast(ttbr(6));
    try std.testing.expect(!kept(&cpu, 5));
}

test "a full TLB flush clears PerCpu.user_global so ASID-scoped TLBIs by VA skip other cores again" {
    if (comptime !enabled) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const ram_base = @import("boot.zig").ram_base_addr;
    const ram = try allocator.alignedAlloc(u8, .@"16", 0x10000);
    defer allocator.free(ram);
    @memset(ram, 0);
    var bus: devices.DeviceBus = .{ .virtio = &.{} };
    var mem: memory.MachineMemory = .{ .low_ram = &.{}, .ram = ram, .devices = &bus };

    const code_pa: u64 = ram_base + 0x0000;
    const k_l1: u64 = ram_base + 0x1000;
    const k_l2: u64 = ram_base + 0x2000;
    const k_l3: u64 = ram_base + 0x3000;
    const u_l1: u64 = ram_base + 0x4000;
    const u_l2: u64 = ram_base + 0x5000;
    const u_l3: u64 = ram_base + 0x6000;
    const data_pa: u64 = ram_base + 0x7000;
    const kernel_code_va: u64 = 0xffff_ff80_0000_0000;
    const nonglobal_va: u64 = 0x0000;
    const global_va: u64 = 0x1000;

    const pte_table: u64 = 0x3;
    const pte_page: u64 = 0x403; // valid | page | AF, EL1 RWX
    const pte_ng: u64 = 1 << 11;

    try mem.writeInt(u64, k_l1, k_l2 | pte_table);
    try mem.writeInt(u64, k_l2, k_l3 | pte_table);
    try mem.writeInt(u64, k_l3, code_pa | pte_page);
    try mem.writeInt(u64, u_l1, u_l2 | pte_table);
    try mem.writeInt(u64, u_l2, u_l3 | pte_table);
    try mem.writeInt(u64, u_l3 + 0, data_pa | pte_page | pte_ng);
    try mem.writeInt(u64, u_l3 + 8, data_pa | pte_page);
    try mem.writeInt(u32, code_pa, 0xd508_871f); // tlbi vmalle1

    var cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, kernel_code_va, 0);
    defer cpu.deinit();
    const shared = try Shared.create(allocator, std.testing.io, 2, &cpu, &mem, &bus);
    defer shared.destroy();

    cpu.tcr_el1 = 0x12_b519_3519; // 39-bit 4 KiB TTBR0/TTBR1, 16-bit ASID in TTBR0
    cpu.ttbr1_el1 = k_l1;
    cpu.ttbr0_el1 = (@as(u64, 1) << 48) | u_l1;
    cpu.sctlr_el1 = 1; // MMU on
    cpu.smpPublishAsid();

    // Non-global TTBR0 walk leaves user_global clear; another ASID's TLBI by VA skips core 0.
    try std.testing.expectEqual(data_pa, try cpu.translateAddress(&mem, nonglobal_va, .read));
    try std.testing.expectEqual(@as(u32, 0), shared.per_cpu[0].user_global.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, 0), shared.requestTlbFlush(1, .{ .asid = 2 }, nonglobal_va).targets);

    // Global TTBR0 walk (like Linux's boot idmap) sets user_global; by-VA TLBIs of any ASID target core 0.
    try std.testing.expectEqual(data_pa, try cpu.translateAddress(&mem, global_va, .read));
    try std.testing.expectEqual(@as(u32, 1), shared.per_cpu[0].user_global.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, 1), shared.requestTlbFlush(1, .{ .asid = 2 }, global_va).targets);
    // ASID-only TLBI (without a VA) still skips core 0.
    try std.testing.expectEqual(@as(u64, 0), shared.requestTlbFlush(1, .{ .asid = 2 }, null).targets);

    // Switching TTBR0 or servicing a single-page TLBI must NOT clear user_global while a kept space
    // or another page may still hold a global user mapping.
    cpu.smpServiceTlb();
    try std.testing.expectEqual(@as(u32, 1), shared.per_cpu[0].user_global.load(.seq_cst));
    _ = cpu.writeTtbr0Fast((@as(u64, 3) << 48) | u_l1);
    try std.testing.expectEqual(@as(u32, 1), shared.per_cpu[0].user_global.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, 1), shared.requestTlbFlush(1, .{ .asid = 2 }, nonglobal_va).targets);
    cpu.smpServiceTlb();

    // Full TLB flush (TLBI VMALLE1) drops all current and kept global entries and clears user_global.
    try cpu.step(&mem);
    try std.testing.expectEqual(@as(u32, 0), shared.per_cpu[0].user_global.load(.seq_cst));
    try std.testing.expectEqual(data_pa, try cpu.translateAddress(&mem, nonglobal_va, .read));
    try std.testing.expectEqual(@as(u32, 0), shared.per_cpu[0].user_global.load(.seq_cst));
    // Unrelated ASID skips core 0 again; core 0's current ASID (3) still targets core 0.
    try std.testing.expectEqual(@as(u64, 0), shared.requestTlbFlush(1, .{ .asid = 2 }, nonglobal_va).targets);
    try std.testing.expectEqual(@as(u64, 1), shared.requestTlbFlush(1, .{ .asid = 3 }, nonglobal_va).targets);
    cpu.smpServiceTlb();

    // Walking a global TTBR0 entry again re-arms user_global.
    try std.testing.expectEqual(data_pa, try cpu.translateAddress(&mem, global_va, .read));
    try std.testing.expectEqual(@as(u32, 1), shared.per_cpu[0].user_global.load(.seq_cst));
    try std.testing.expectEqual(@as(u64, 1), shared.requestTlbFlush(1, .{ .asid = 2 }, global_va).targets);
    cpu.smpServiceTlb();

    // PSCI CPU_ON reset also clears user_global.
    cpu.powerOnReset(ram_base, 0);
    try std.testing.expectEqual(@as(u32, 0), shared.per_cpu[0].user_global.load(.seq_cst));
}

/// Two cores, of which core 1 goes on where a snapshot left it, with page tables: at
/// `kernel_va` are the first pages of RAM, and user address 0 (not global) is page 2,
/// until `map` gives a page another place.
const RestoredCores = struct {
    const kernel_va: u64 = 0xffff_ff80_0000_0000;
    const pages = 5;
    const pte_page: u64 = 0x403; // valid | page | AF, EL1 RWX
    const pte_ng: u64 = 1 << 11;
    const base = @import("boot.zig").ram_base_addr;

    ram: []align(16) u8,
    bus: devices.DeviceBus,
    mem: memory.MachineMemory,
    boot_cpu: aarch64_cpu.Cpu,
    shared: *Shared,

    fn init(self: *RestoredCores) !void {
        const allocator = std.testing.allocator;
        self.ram = try allocator.alignedAlloc(u8, .@"16", 0x10000);
        errdefer allocator.free(self.ram);
        @memset(self.ram, 0);
        self.bus = .{ .virtio = &.{} };
        self.mem = .{ .low_ram = &.{}, .ram = self.ram, .devices = &self.bus };
        self.boot_cpu = try aarch64_cpu.Cpu.initWithAllocator(allocator, base, 0);
        errdefer self.boot_cpu.deinit();
        self.shared = try Shared.create(allocator, std.testing.io, 2, &self.boot_cpu, &self.mem, &self.bus);
        for ([_]u64{ 0x8000, 0xb000 }) |l1| { // TTBR1's tables, and TTBR0's
            self.word(l1).* = base + l1 + 0x1000 | 0x3;
            self.word(l1 + 0x1000).* = base + l1 + 0x2000 | 0x3;
        }
        for (0..pages) |page| self.map(page, page);
        const cpu = self.shared.cpus[1];
        cpu.pc = kernel_va;
        cpu.tcr_el1 = 0x12_b519_3519; // 39-bit 4 KiB TTBR0/TTBR1, 16-bit ASID in TTBR0
        cpu.ttbr1_el1 = base + 0x8000;
        cpu.ttbr0_el1 = 1 << 48 | base + 0xb000;
        cpu.sctlr_el1 = 1; // MMU on
        cpu.smp_parked = false; // It ran.
    }

    fn deinit(self: *RestoredCores) void {
        self.shared.destroy();
        self.boot_cpu.deinit();
        std.testing.allocator.free(self.ram);
    }

    fn word(self: *RestoredCores, offset: u64) *u64 {
        return @ptrCast(@alignCast(self.ram[@intCast(offset)..][0..8]));
    }

    fn map(self: *RestoredCores, page: u64, to: u64) void {
        self.word(0xa000 + page * 8).* = base + to * 0x1000 | pte_page;
        if (page == 2) self.word(0xd000).* = base + to * 0x1000 | pte_page | pte_ng;
    }

    fn restored(self: *RestoredCores) !void {
        try self.shared.afterRestore(&.{ .{ .power = 2, .entry = 0, .context = 0 }, .{ .power = 2, .entry = 0, .context = 0 } });
    }

    /// Runs `code`, which counts at `kernel_va` + 0x1000, on core 1's thread.
    fn start(self: *RestoredCores, code: []const u32) !void {
        for (code, 0..) |insn, i| try self.mem.writeInt(u32, base + i * 4, insn);
        self.shared.cpus[1].regs[20] = kernel_va + 0x1000;
        try self.restored();
        try self.shared.start();
        try self.goesOn();
    }

    /// Waits until core 1 ran another two rounds.
    fn goesOn(self: *RestoredCores) !void {
        const from = @atomicLoad(u64, self.word(0x1000), .acquire);
        for (0..30_000) |_| {
            if (@atomicLoad(u64, self.word(0x1000), .acquire) >= from + 2) return;
            std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        return error.CoreStandsStill;
    }
};

test "a core restored from a snapshot is waited for from its first instruction" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    // It never idles, which would also have shown the others that it runs.
    try cores.start(&.{
        0xf940_0280, // l: ldr x0, [x20]
        0x9100_0400, //    add x0, x0, #1
        0xf900_0280, //    str x0, [x20]
        emitTestB(-3),
    });
    const shared = cores.shared;
    const per = &shared.per_cpu[1];
    try std.testing.expectEqual(@as(u32, 1), per.running.load(.seq_cst));
    for (0..100) |_| {
        const request = shared.requestTlbFlush(0, .all, null);
        shared.waitTlbFlush(&cores.boot_cpu, request.generation, request.targets);
        try std.testing.expect(per.tlb_done.load(.seq_cst) >= request.generation);
    }
}

test "a core restored from a snapshot takes no TLBI for one it acted on before" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    const cpu = cores.shared.cpus[1];
    // The saved machine's core had seen as many as this one is about to see.
    cpu.smp_tlb_seq_done = 1;
    try cores.restored();
    try std.testing.expectEqual(RestoredCores.base + 0x2000, try cpu.translateAddress(&cores.mem, 0, .read));
    cores.map(2, 3);
    try std.testing.expectEqual(2, cores.shared.requestTlbFlush(0, .{ .asid = 1 }, 0).targets);
    cpu.smpServiceTlb();
    try std.testing.expectEqual(RestoredCores.base + 0x3000, try cpu.translateAddress(&cores.mem, 0, .read));
}

test "a TLBI that another core's later one overtakes is not lost" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    const shared = cores.shared;
    const cpu = shared.cpus[1];
    const per = &shared.per_cpu[1];
    try cores.restored();
    try std.testing.expectEqual(RestoredCores.base + 0x2000, try cpu.translateAddress(&cores.mem, 0, .read));
    cores.map(2, 3);
    // A third core took the number after the one that this TLBI gets, and had its answer.
    const later = shared.tlb_generation.load(.seq_cst) + 2;
    per.tlb_request.store(later, .seq_cst);
    per.tlb_done.store(later, .seq_cst);
    cpu.smp_tlb_done = later;
    const request = shared.requestTlbFlush(0, .{ .asid = 1 }, 0);
    try std.testing.expect(per.tlb_done.load(.seq_cst) < @min(request.generation, per.tlb_request.load(.seq_cst)));
    cpu.smpServiceTlb();
    try std.testing.expectEqual(RestoredCores.base + 0x3000, try cpu.translateAddress(&cores.mem, 0, .read));
}

test "a core that was off does not get its timer's interrupt from before" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    const cpu = cores.shared.cpus[1];
    const state = &cores.shared.gic.cpus[1];
    cpu.cntv_ctl_el0 = 1; // and the time it waits for is 0
    cpu.smpRefreshTimers(cores.shared);
    try std.testing.expectEqual(1 << 27, state.level);
    cpu.powerOnReset(RestoredCores.base, 0);
    cpu.smpRefreshTimers(cores.shared);
    try std.testing.expectEqual(0, state.level);
}

test "a paused core acts on TLBIs before it goes on" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    // Page 2's word is never behind the one at [x20, #8], which a round of the
    // host below raises last.
    cores.shared.cpus[1].regs[21] = RestoredCores.kernel_va + 0x2000;
    try cores.start(&.{
        0xf940_0680, // l:  ldr x0, [x20, #8]
        0xf940_02a1, //     ldr x1, [x21]
        0xeb00_003f, //     cmp x1, x0
        emitTestBcond(2, 2), // b.hs ok
        0xf900_0a80, //     str x0, [x20, #16]
        0x9100_0442, // ok: add x2, x2, #1
        0xf900_0282, //     str x2, [x20]
        emitTestB(-7),
    });
    const shared = cores.shared;
    for (1..5) |round| {
        shared.pauseOthers();
        // Another core went on before this one, and changed the mapping.
        const to = 2 + round % 2;
        cores.word(to * 0x1000).* = round;
        cores.map(2, to);
        const request = shared.requestTlbFlush(0, .all, null);
        shared.waitTlbFlush(&cores.boot_cpu, request.generation, request.targets);
        cores.word(0x1008).* = round;
        shared.resumeOthers();
        try cores.goesOn();
    }
    try std.testing.expectEqual(0, @atomicLoad(u64, cores.word(0x1010), .acquire));
}

/// Counts at its context, x0, after CPU_ON at RAM's start.
const counter = [_]u32{
    0xaa00_03f4, //    mov x20, x0
    0xf940_0280, // l: ldr x0, [x20]
    0x9100_0400, //    add x0, x0, #1
    0xf900_0280, //    str x0, [x20]
    emitTestB(-3),
};

test "a core that was saved while it turned itself off is off" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    const shared = cores.shared;
    const per = &shared.per_cpu[1];
    for (counter, 0..) |insn, i| try cores.mem.writeInt(u32, RestoredCores.base + i * 4, insn);
    // It has made the call (smpPsciCall), and was paused before it came to `park`,
    // which says so to the others.
    shared.cpus[1].smp_parked = true;
    shared.cpus[1].regs[0] = RestoredCores.kernel_va + 0x1000;
    try cores.restored();
    try shared.start();
    const count: *u64 = cores.word(0x1000);
    for (0..30_000) |_| {
        if (per.power.load(.seq_cst) == .off or @atomicLoad(u64, count, .seq_cst) != 0) break;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(.off, per.power.load(.seq_cst));
    try std.testing.expectEqual(0, @atomicLoad(u64, count, .seq_cst));
    // And another core can turn it on again.
    try std.testing.expectEqual(Shared.psci_success, shared.cpuOn(1, RestoredCores.base, RestoredCores.base + 0x1000));
    try cores.goesOn();
}

test "a core that is turned on has the machine's clock, the boot core too" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    const boot = &cores.boot_cpu;
    boot.updateTimer(std.testing.io);
    for ([_]u32{ 1, 0, 1 }) |index| {
        var given: u64 = 0;
        while (given < 1000) given = boot.genericTimerCounter();
        cores.shared.cpus[index].powerOnReset(RestoredCores.base, 0);
        const counter_now = cores.shared.cpus[index].genericTimerCounter();
        try std.testing.expect(counter_now >= given and counter_now - given < std.time.ns_per_min / 16);
    }
}

test "a core that is turned on while the machine is saved starts after that" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    const shared = cores.shared;
    const per = &shared.per_cpu[1];
    for (counter, 0..) |insn, i| try cores.mem.writeInt(u32, RestoredCores.base + i * 4, insn);
    try shared.afterRestore(&.{ .{ .power = 2, .entry = 0, .context = 0 }, .{ .power = 0, .entry = 0, .context = 0 } });
    per.running.store(1, .seq_cst); // until it is in `park`
    try shared.start();
    for (0..30_000) |_| {
        if (per.running.load(.seq_cst) == 0) break;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    } else return error.NotParked;
    // Nobody waits for core 1, which is off. But another one that has not stopped
    // yet turns it on.
    shared.pauseOthers();
    try std.testing.expectEqual(Shared.psci_success, shared.cpuOn(1, RestoredCores.base, RestoredCores.base + 0x1000));
    for (0..30_000) |_| {
        if (per.paused.load(.seq_cst) != 0) break;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    } else return error.NotPaused;
    try std.testing.expectEqual(0, @atomicLoad(u64, cores.word(0x1000), .seq_cst));
    try std.testing.expectEqual(Shared.SavedCore{
        .power = @backingInt(PowerState.on_pending),
        .entry = RestoredCores.base,
        .context = RestoredCores.base + 0x1000,
    }, shared.savedCore(1));
    shared.resumeOthers();
    try cores.goesOn();
}

test "the host stops and saves a machine whose boot core is off" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    try cores.start(counter[1..]);
    const shared = cores.shared;
    const boot = &cores.boot_cpu;
    const power = &shared.per_cpu[0].power;
    const Host = struct {
        power: *std.atomic.Value(PowerState),
        asked: u32 = 0,

        /// As Runtime.stepHook, for a host that asks when the core is off.
        fn hook(context: *anyopaque, cpu: *aarch64_cpu.Cpu, _: *memory.MachineMemory) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.power.load(.seq_cst) != .off) return;
            self.asked += 1;
            if (self.asked > 100) return error.CoreStaysParked;
            cpu.power_down = true;
        }
    };
    var host: Host = .{ .power = power };
    var hooks: Shared.HookContext = .{ .shared = shared, .inner = .{ .context = &host, .after_step = Host.hook, .interval = 1000 } };
    var code: [64]u32 = undefined;
    var n: usize = 0;
    emitTestLoadImm64(&code, &n, 0, 0x8400_0002); // PSCI CPU_OFF
    code[n] = 0xd400_0002; // hvc #0
    for (code[0 .. n + 1], 0..) |insn, i| try cores.mem.writeInt(u32, RestoredCores.base + 0x3000 + i * 4, insn);
    boot.pc = RestoredCores.base + 0x3000;

    // It leaves each time, and stays off. A save goes on after the first one.
    for (0..2) |_| {
        boot.power_down = false;
        host.asked = 0;
        try boot.runForWithHooks(&cores.mem, std.math.maxInt(u64), hooks.hooks());
        try std.testing.expect(boot.power_down and boot.smp_parked);
        shared.pauseOthers();
        try std.testing.expectEqual(.off, power.load(.seq_cst));
        shared.resumeOthers();
        try cores.goesOn();
    }
    // Another core turns it on before that one is stopped too. It is saved as one that
    // is about to start.
    const entry = RestoredCores.base + 0x4000;
    try std.testing.expectEqual(Shared.psci_success, shared.cpuOn(0, entry, 7));
    shared.pauseOthers();
    try std.testing.expectEqual(.on, power.load(.seq_cst));
    try std.testing.expect(!boot.smp_parked and !boot.power_down);
    try std.testing.expectEqual(entry, boot.pc);
    try std.testing.expectEqual(7, boot.regs[0]);
    shared.resumeOthers();
}

test "a boot core that was saved while it was off can be turned on at once" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    cores.boot_cpu.smp_parked = true;
    try cores.restored();
    try std.testing.expectEqual(Shared.psci_success, cores.shared.cpuOn(0, RestoredCores.base, 0));
}

test "no core runs while the machine is saved, however soon after the last time" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    try cores.start(counter[1..]);
    const count: *u64 = cores.word(0x1000);
    for (0..50_000) |_| {
        cores.shared.pauseOthers();
        const from = @atomicLoad(u64, count, .seq_cst);
        for (0..200) |_| std.atomic.spinLoopHint();
        try std.testing.expectEqual(from, @atomicLoad(u64, count, .seq_cst));
        cores.shared.resumeOthers();
    }
}

/// Core 0 of two calls the functions at `q` and `p`, which are changed meanwhile.
const ChangingCode = struct {
    const Engine = enum { interpreter, threaded, fast, jit };
    const engines = std.enums.values(Engine);
    const base = RestoredCores.base;
    const q = base + 0x1000;
    const p = base + 0x2000;
    const calls = 50;

    cores: RestoredCores,

    fn use(cpu: *aarch64_cpu.Cpu, engine: Engine) void {
        cpu.aot_enabled = false;
        cpu.threaded_enabled = engine != .interpreter;
        cpu.fast_enabled = engine == .fast or engine == .jit;
        cpu.jit_enabled = engine == .jit;
        cpu.jit_threshold = 2;
    }

    fn init(self: *ChangingCode, engine: Engine) !void {
        try self.cores.init();
        errdefer self.cores.deinit();
        const cpu = &self.cores.boot_cpu;
        use(cpu, engine);
        cpu.regs[20] = q;
        cpu.regs[21] = p;
        cpu.regs[22] = base + 0x4000;
        for ([_]u32{
            0xd280_0005, //    mov x5, #0
            0xd280_0000 | calls << 5 | 3, // mov x3, #calls
            0xd63f_02a0, // l: blr x21
            0xd63f_0280, //    blr x20
            0x8b00_00a5, //    add x5, x5, x0
            0xf100_0463, //    subs x3, x3, #1
            0x54ff_ff81, //    b.ne l
            0xd503_207f, //    wfi
        }, 0..) |insn, i| try self.cores.mem.writeInt(u32, base + i * 4, insn);
        try self.write(p, 1);
        try self.write(q, 1);
        // Often enough for the x86 JIT, whose threshold is its own.
        for (0..20) |_| try self.expectFromQ(1);
        if (engine != .jit) return;
        if (comptime arm64_jit.enabled) {
            const jit = cpu.arm64_jit orelse return error.JitNotUsed;
            if (jit.isAvailable()) try std.testing.expect(jit.stats.compiles_ok > 0);
        }
        if (comptime x86_jit.enabled) {
            const jit = cpu.x86_jit orelse return error.JitNotUsed;
            if (jit.isAvailable()) try std.testing.expect(jit.stats.compiles_ok > 0);
        }
    }

    fn deinit(self: *ChangingCode) void {
        self.cores.deinit();
    }

    /// A function that returns `value`, written as a device does it. Its first
    /// instruction stays the same.
    fn write(self: *ChangingCode, at: u64, value: u16) !void {
        for ([_]u32{ 0xd503_201f, emitTestMovz64(0, value, 0), 0xd65f_03c0 }, 0..) |insn, i| {
            try self.cores.mem.writeInt(u32, at + i * 4, insn);
        }
    }

    /// Core 0 runs `insn`, and does not look at what the others ask of it before.
    fn step(self: *ChangingCode, insn: u32) !void {
        try self.cores.mem.writeInt(u32, base + 0x3000, insn);
        self.cores.boot_cpu.pc = base + 0x3000;
        try self.cores.boot_cpu.step(&self.cores.mem);
    }

    /// Core 0 goes on, which begins as an ISB does. Returns the sum of what the calls
    /// of `q` returned.
    fn run(self: *ChangingCode) !u64 {
        const cpu = &self.cores.boot_cpu;
        cpu.pc = base;
        cpu.power_down = false;
        // Enough steps that the engines do not count them exactly.
        try cpu.runForWithHooks(&self.cores.mem, 100_000_000, .{ .context = undefined, .after_step = atWfi, .interval = 1000 });
        try std.testing.expect(cpu.power_down);
        cpu.wfi_wait = false;
        return cpu.regs[5];
    }

    /// Each call of `q` has to return `value` from now on.
    fn expectFromQ(self: *ChangingCode, value: u16) !void {
        try std.testing.expectEqual(@as(u64, value) * calls, try self.run());
    }

    fn atWfi(_: *anyopaque, cpu: *aarch64_cpu.Cpu, _: *memory.MachineMemory) anyerror!void {
        if (cpu.wfi_wait) cpu.power_down = true;
    }
};

test "a core that changes code itself acts on what another one changed before" {
    if (comptime !enabled) return error.SkipZigTest;
    for (ChangingCode.engines) |engine| {
        for ([_]u32{
            0xd50b_7536, // ic ivau, x22: a page without code
            0xd50b_7535, // ic ivau, x21: and one that has some
            0xf900_22bf, // str xzr, [x21, #64]
            0xd508_711f, // ic ialluis
        }) |own| {
            errdefer std.debug.print("{t}, after {x}\n", .{ engine, own });
            var code: ChangingCode = undefined;
            try code.init(engine);
            defer code.deinit();
            const shared = code.cores.shared;
            try code.write(ChangingCode.q, 2);
            shared.cpus[1].smpInvalidateDecodedAt(ChangingCode.q);
            const changed = shared.decoded_epoch.load(.seq_cst);
            try code.step(own);
            // The other core's DSB does not wait for this one now.
            try std.testing.expect(shared.per_cpu[0].code_done.load(.seq_cst) >= changed);
            try code.expectFromQ(2);
        }
    }
}

test "a change of code that a later one overtakes is not lost" {
    if (comptime !enabled) return error.SkipZigTest;
    for (ChangingCode.engines) |engine| {
        errdefer std.debug.print("{t}\n", .{engine});
        var code: ChangingCode = undefined;
        try code.init(engine);
        defer code.deinit();
        const shared = code.cores.shared;
        // Core 1 has changed q. It has the epoch when the host stops its thread.
        try code.write(ChangingCode.q, 2);
        const epoch = shared.nextCodeEpoch();
        // Core 0 tells of another page meanwhile, and goes on with what it has of q.
        try code.step(0xd50b_7536); // ic ivau, x22
        _ = try code.run();
        try std.testing.expect(shared.decoded_epoch.load(.seq_cst) > epoch);
        // Then core 1 goes on too.
        shared.cpus[1].smpPublishCodeChange(shared, ChangingCode.q, epoch);
        try code.expectFromQ(2);
    }
}

/// Guests that go on for ever without a jump back that an engine counts.
const Lost = enum {
    no_vectors, // Its vectors are where no memory is.
    no_page_tables,
    same_svc, // The handler goes back to the SVC.
    same_load, // The handlers of these three do nothing.
    same_fetch,
    odd_pc,
    ret_to_itself, // By a function that did not keep its return address.
    tagged_jump, // To itself, with a tag in the address.
    load_in_handler, // The handler of a load that faults has the same load.
    sp_in_handler, // The same with an SP that is not aligned.
    jump_in_handler, // It jumps to where no memory is.

    const base = RestoredCores.base;
    const nowhere = 0x1000;
    const eret = 0xd69f_03e0;

    fn begin(self: Lost, cpu: *aarch64_cpu.Cpu, mem: *memory.MachineMemory, engine: ChangingCode.Engine) !void {
        ChangingCode.use(cpu, engine);
        cpu.pc = switch (self) {
            .same_fetch => nowhere,
            .odd_pc => base + 2,
            else => base,
        };
        cpu.vbar_el1 = if (self == .no_vectors) nowhere else base + 0x1000;
        cpu.regs[20] = if (self == .tagged_jump) 0x3c << 56 | base else nowhere;
        if (self == .sp_in_handler) {
            cpu.sp = base + 0x4004;
            cpu.sctlr_el1 = 1 << 3;
        }
        cpu.tcr_el1 = 0x12_b519_3519 | 1 << 37;
        if (self == .no_page_tables) {
            cpu.ttbr0_el1 = base + 0xe000;
            cpu.sctlr_el1 = 1;
        }
        const code: []const u32 = switch (self) {
            .same_load, .load_in_handler => &.{0xf940_0280}, // ldr x0, [x20]
            .sp_in_handler => &.{0xf940_03e0}, // ldr x0, [sp]
            .jump_in_handler => &.{0xf940_0680}, // ldr x0, [x20, #8]
            .tagged_jump => &.{0xd61f_0280}, // br x20
            .ret_to_itself => &.{
                0xd280_0500, //    mov x0, #40
                0xf100_0400, // l: subs x0, x0, #1
                emitTestBcond(0, 2),
                0x97ff_fffe, //    bl l
                0xd65f_03c0, //    ret
            },
            else => &.{0xd400_0001}, // svc #0
        };
        const handler: []const u32 = switch (self) {
            .same_svc => &.{
                0xd538_4020, // mrs x0, elr_el1
                0xd100_1000, // sub x0, x0, #4
                0xd518_4020, // msr elr_el1, x0
                eret,
            },
            .load_in_handler, .sp_in_handler => code,
            .jump_in_handler => &.{0xd61f_0280}, // br x20
            else => &.{eret},
        };
        for (code, 0..) |insn, i| try mem.writeInt(u32, base + i * 4, insn);
        for (handler, 0..) |insn, i| try mem.writeInt(u32, base + 0x1200 + i * 4, insn);
    }

    /// The core on a thread of its own, with the host's hook.
    const Running = struct {
        cpu: *aarch64_cpu.Cpu,
        mem: *memory.MachineMemory,
        thread: std.Thread = undefined,
        stop: bool = false,
        ended: u64 = 0,

        fn run(self: *Running) void {
            self.cpu.runForWithHooks(self.mem, std.math.maxInt(u64), .{ .context = self, .after_step = atHook, .interval = 10_000 }) catch |err| {
                std.debug.print("ended with {t}\n", .{err});
                return;
            };
            @atomicStore(u64, &self.ended, 1, .release);
        }

        fn atHook(context: *anyopaque, cpu: *aarch64_cpu.Cpu, _: *memory.MachineMemory) anyerror!void {
            const self: *Running = @ptrCast(@alignCast(context));
            if (@atomicLoad(bool, &self.stop, .acquire)) cpu.power_down = true;
        }

        fn until(value: *const u64, least: u64) !void {
            for (0..10_000) |_| {
                if (@atomicLoad(u64, value, .acquire) >= least) return;
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            return error.CoreDoesNotLook;
        }

        /// Ends the thread also when the core looks at nothing that it is asked for.
        fn join(self: *Running) void {
            @atomicStore(bool, &self.cpu.power_down, true, .release);
            if (@atomicLoad(u64, &self.ended, .acquire) == 0) {
                if (self.cpu.fast_engine) |fe| {
                    for (&fe.state.ras) |*entry| @atomicStore(u64, &entry.pc, 1, .release);
                }
            }
            self.thread.join();
        }
    };

    fn check(self: Lost, engine: ChangingCode.Engine, comptime with_others: bool) !void {
        var cores: RestoredCores = undefined;
        try cores.init();
        defer cores.deinit();
        const shared = cores.shared;
        var alone = try aarch64_cpu.Cpu.initWithAllocator(std.testing.allocator, base, 0);
        defer alone.deinit();
        const cpu = if (with_others) &cores.boot_cpu else &alone;
        try self.begin(cpu, &cores.mem, engine);
        var running: Running = .{ .cpu = cpu, .mem = &cores.mem };
        running.thread = try std.Thread.spawn(.{}, Running.run, .{&running});
        defer running.join();
        if (with_others) {
            // What another core's DSB waits for: after a TLBI, and after an IC.
            const per = &shared.per_cpu[0];
            for (0..3) |_| {
                const request = shared.requestTlbFlush(1, .all, null);
                try std.testing.expectEqual(1, request.targets);
                try Running.until(&per.tlb_done.raw, request.generation);
            }
            shared.cpus[1].smpInvalidateDecodedAt(base + 0x4000);
            try Running.until(&per.code_done.raw, shared.cpus[1].decoded_epoch);
        } else {
            std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        @atomicStore(bool, &running.stop, true, .release);
        try Running.until(&running.ended, 1);
    }
};

test "a guest that is lost can be stopped" {
    if (comptime !enabled) return error.SkipZigTest;
    for (std.enums.values(Lost)) |lost| {
        for (ChangingCode.engines) |engine| {
            errdefer std.debug.print("{t}, {t}\n", .{ lost, engine });
            try lost.check(engine, false);
        }
    }
}

test "a core that is lost answers the others" {
    if (comptime !enabled) return error.SkipZigTest;
    for (std.enums.values(Lost)) |lost| {
        for (ChangingCode.engines) |engine| {
            errdefer std.debug.print("{t}, {t}\n", .{ lost, engine });
            try lost.check(engine, true);
        }
    }
}

test "each engine counts the exceptions of a guest that is lost" {
    if (comptime !enabled) return error.SkipZigTest;
    for (std.enums.values(Lost)) |lost| {
        var expected: ?[8]u64 = null;
        for (ChangingCode.engines) |engine| {
            errdefer std.debug.print("{t}, {t}\n", .{ lost, engine });
            var cores: RestoredCores = undefined;
            try cores.init();
            defer cores.deinit();
            const cpu = &cores.boot_cpu;
            try lost.begin(cpu, &cores.mem, engine);
            // So few that the engines count each instruction.
            try cpu.runForWithHooks(&cores.mem, 100_001, null);
            const now = [_]u64{ cpu.insn_counter, cpu.pc, cpu.elr_el1, cpu.spsr_el1, cpu.esr_el1, cpu.far_el1, cpu.daif, cpu.regs[0] };
            try std.testing.expectEqual(100_001, cpu.insn_counter);
            try std.testing.expectEqual(expected orelse now, now);
            expected = now;
        }
    }
}

test "an exception of a core that another one waits for ends its chunk" {
    if (comptime !enabled) return error.SkipZigTest;
    for (std.enums.values(Lost)) |lost| {
        switch (lost) {
            .same_svc, .ret_to_itself, .tagged_jump => continue, // They take no faults.
            else => {},
        }
        for ([_]ChangingCode.Engine{ .interpreter, .threaded }) |engine| {
            errdefer std.debug.print("{t}, {t}\n", .{ lost, engine });
            var cores: RestoredCores = undefined;
            try cores.init();
            defer cores.deinit();
            const cpu = &cores.boot_cpu;
            try lost.begin(cpu, &cores.mem, engine);
            try std.testing.expect(try cpu.runDecodedBlockHot(&cores.mem, 4096, null) > 1000);
            _ = cores.shared.requestTlbFlush(1, .all, null);
            try std.testing.expect(try cpu.runDecodedBlockHot(&cores.mem, 4096, null) < 10);
        }
    }
}

test "a change of its own code by a core that another one waits for ends its chunk" {
    if (comptime !enabled) return error.SkipZigTest;
    for ([_]ChangingCode.Engine{ .interpreter, .threaded, .fast }) |engine| {
        if (engine == .fast and !fast_engine.enabled) continue;
        errdefer std.debug.print("{t}\n", .{engine});
        var cores: RestoredCores = undefined;
        try cores.init();
        defer cores.deinit();
        const cpu = &cores.boot_cpu;
        ChangingCode.use(cpu, engine);
        cpu.pc = Lost.base;
        cpu.regs[21] = Lost.base + 0x800;
        for ([_]u32{
            0x9100_0400, // l: add x0, x0, #1
            0xf900_02a0, //    str x0, [x21]: in the page of this code
            emitTestB(-2),
        }, 0..) |insn, i| try cores.mem.writeInt(u32, Lost.base + i * 4, insn);
        try cpu.runForWithHooks(&cores.mem, 2_000_000, null);
        try std.testing.expect(cpu.regs[0] > 1000);
        _ = cores.shared.requestTlbFlush(1, .all, null);
        const before = cpu.regs[0];
        if (engine == .fast) {
            _ = try cpu.fast_engine.?.run(cpu, &cores.mem, 2_000_000, false, null);
        } else {
            _ = try cpu.runDecodedBlockHot(&cores.mem, 4096, null);
        }
        try std.testing.expect(cpu.regs[0] - before < 10);
    }
}

test "the steps of a guest with many exceptions are not counted far too high" {
    if (comptime !enabled) return error.SkipZigTest;
    for (ChangingCode.engines) |engine| {
        errdefer std.debug.print("{t}\n", .{engine});
        var cores: RestoredCores = undefined;
        try cores.init();
        defer cores.deinit();
        const cpu = &cores.boot_cpu;
        ChangingCode.use(cpu, engine);
        cpu.pc = Lost.base;
        cpu.vbar_el1 = Lost.base + 0x1000;
        for ([_]u32{
            0xd400_0001, // l: svc #0
            0x9100_0400, //    add x0, x0, #1
            emitTestB(-2),
        }, 0..) |insn, i| try cores.mem.writeInt(u32, Lost.base + i * 4, insn);
        try cores.mem.writeInt(u32, Lost.base + 0x1200, Lost.eret);
        // Enough steps that the fast engine only estimates them.
        try cpu.runForWithHooks(&cores.mem, 20_000_000, null);
        const steps = cpu.regs[0] * 4;
        errdefer std.debug.print("{d} steps, counted as {d}\n", .{ steps, cpu.insn_counter });
        try std.testing.expect(cpu.insn_counter < steps * 10 and steps < cpu.insn_counter * 10);
    }
}

test "a change of all code comes through while other cores change code all the time" {
    if (comptime !enabled) return error.SkipZigTest;
    // Core 1's guest does, and these as more cores would.
    const Others = struct {
        cpu: *aarch64_cpu.Cpu,
        ended: bool = false,

        fn run(self: *@This()) void {
            const shared = self.cpu.smpShared().?;
            while (!@atomicLoad(bool, &self.ended, .acquire)) {
                self.cpu.smpPublishCodeChange(shared, Lost.base + 0x4000, shared.nextCodeEpoch());
            }
        }
    };
    for (ChangingCode.engines) |engine| {
        errdefer std.debug.print("{t}\n", .{engine});
        var cores: RestoredCores = undefined;
        try cores.init();
        defer cores.deinit();
        const shared = cores.shared;
        for ([_]u32{
            0xd280_0c83, //    mov x3, #100
            0xd508_711f, // l: ic ialluis
            0xf100_0463, //    subs x3, x3, #1
            emitTestBcond(1, -2), // b.ne l
            0xf900_0295, //    str x21, [x20]
            emitTestB(0),
        }, 0..) |insn, i| try cores.mem.writeInt(u32, Lost.base + 0x3000 + i * 4, insn);
        const cpu = &cores.boot_cpu;
        ChangingCode.use(cpu, engine);
        cpu.pc = Lost.base + 0x3000;
        cpu.regs[20] = Lost.base + 0x2000;
        cpu.regs[21] = 1;
        ChangingCode.use(shared.cpus[1], engine);
        shared.cpus[1].regs[21] = RestoredCores.kernel_va + 0x800;
        try cores.start(&.{
            0xf940_0280, // l: ldr x0, [x20]
            0x9100_0400, //    add x0, x0, #1
            0xf900_0280, //    str x0, [x20]
            0xf900_02a0, //    str x0, [x21]: in the page of this code
            emitTestB(-4),
        });
        var running: Lost.Running = .{ .cpu = cpu, .mem = &cores.mem };
        running.thread = try std.Thread.spawn(.{}, Lost.Running.run, .{&running});
        var others: Others = .{ .cpu = shared.cpus[1] };
        var threads: [3]std.Thread = undefined;
        for (&threads) |*thread| thread.* = try std.Thread.spawn(.{}, Others.run, .{&others});
        defer {
            // First those that core 0 may still wait for.
            @atomicStore(bool, &others.ended, true, .release);
            for (threads) |thread| thread.join();
            shared.stopAll();
            running.join();
        }
        try Lost.Running.until(cores.word(0x2000), 1);
        // Each of the others can be ahead once more, as it had its epoch already.
        try std.testing.expect(shared.per_cpu[0].stats.code_retries < 100 * 10);
    }
}

test "the page of a change of code is known until a later one takes its place" {
    if (comptime !enabled) return error.SkipZigTest;
    var cores: RestoredCores = undefined;
    try cores.init();
    defer cores.deinit();
    const shared = cores.shared;
    const page = 0x000f_ffff_ffff_e000; // the last but one that an address can have
    shared.noteChangedPage(1000, page);
    shared.noteChangedPage(1001, null);
    try std.testing.expectEqual(page, shared.changedPage(1000));
    for ([_]u64{ 1000 - code_inv_ring_size, 1000 + code_inv_ring_size, 1001, 1002, 1 << 24 }) |epoch| {
        try std.testing.expectEqual(null, shared.changedPage(epoch));
    }
    shared.noteChangedPage(1000 + code_inv_ring_size, 0x4000_0000);
    try std.testing.expectEqual(null, shared.changedPage(1000));
    try std.testing.expectEqual(0x4000_0000, shared.changedPage(1000 + code_inv_ring_size));
}
