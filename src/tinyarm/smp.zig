//! Multi-core machines (`-smp N`, N > 1): one host thread per emulated core, all
//! sharing guest RAM, the device bus and a GICv3 (gicv3.zig).
//!
//! The boot core runs on the caller's thread, with the device hooks (virtio
//! runtime) as before; the others start powered off and run once the guest
//! turns them on with PSCI CPU_ON. What the cores must agree on lives here:
//!
//! - TLB maintenance. TLBs are per core (and flushed on every TTBR change, so
//!   they only hold the current ASID's user entries). A broadcast TLBI asks
//!   the other cores that may hold the entries to flush; the issuer's next DSB
//!   waits until each has, or is not running guest code (sleeping, parked,
//!   off). Every core acts on requests between chunks of instructions.
//! - Decoded code. The bitmap of physical pages that hold decoded blocks and
//!   the per-page write epochs are shared, and decoded epochs come from one
//!   counter, so a store on any core to code any core decoded makes those blocks
//!   stale. Each core picks up a newer epoch between chunks, at ISB and when it
//!   takes an interrupt (the points where hardware may still run stale code
//!   are the same: an ISB is required after cross-modifying code).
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
const hostwake = @import("hostwake.zig");

pub const max_cpus = gicv3.max_cpus;

/// Multi-core machines need host threads and 64-bit atomics (not wasm32).
pub const enabled = !builtin.single_threaded and !builtin.target.cpu.arch.isWasm();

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
/// two services make it flush everything.
pub const tlb_page_slots = 64;
const full_flush_page = std.math.maxInt(u64);

pub const PerCpu = struct {
    power: std.atomic.Value(PowerState) = .init(.off),
    /// 1 while the core runs guest code and so may use its translations. A core
    /// that is not running acts on TLB requests before it runs again.
    running: std.atomic.Value(u32) = .init(0),
    /// TLB shootdown generations: the highest one asked of this core, and the
    /// highest it has acted on.
    tlb_request: std.atomic.Value(u64) = .init(0),
    tlb_done: std.atomic.Value(u64) = .init(0),
    /// TLBIs by VA for this core: a ring of user pages in the order of this
    /// core's own sequence (tlb_seq). A slot holds its sequence number once
    /// the page in it is complete; full_flush_page asks for a full flush.
    tlb_seq: std.atomic.Value(u64) = .init(0),
    tlb_page: [tlb_page_slots]std.atomic.Value(u64) = @splat(.init(0)),
    tlb_page_seq: [tlb_page_slots]std.atomic.Value(u64) = @splat(.init(0)),

    /// TTBR0_EL1's ASID: a TLBI for another ASID's user addresses skips it.
    asid: std.atomic.Value(u64) = .init(0),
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
    thread: ?std.Thread = null,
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
    tlb_generation: std.atomic.Value(u64) = .init(0),
    /// Snapshots: the boot core stops the others between chunks
    /// (pauseOthers) while it saves the machine.
    pause_requested: std.atomic.Value(bool) = .init(false),
    pause_seq: std.atomic.Value(u32) = .init(0),
    /// Decoded epochs for all cores (see the file comment).
    decoded_epoch: std.atomic.Value(u64) = .init(1),
    /// Shared read-only predecoded page pool for FastEngine on aarch64 hosts.
    fast_pages: ?*fast_engine.SharedFastPagePool = null,
    start_ns: i96 = 0,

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
        if (cpu_count < 2 or cpu_count > max_cpus) return error.InvalidCpuCount;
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
            self.cpus[created] = cpu;
        }
        for (self.cpus[0..cpu_count], 0..) |cpu, index| cpu.attachSmp(self, @intCast(index));
        // Without a waker a core falls back to the futex wait.
        for (per_cpu[1..]) |*per| _ = per.waker.open();
        // Secondaries start powered off (a restored snapshot overrides this).
        for (self.cpus[1..cpu_count]) |cpu| cpu.smp_parked = true;
        per_cpu[0].power.store(.on, .release);
        per_cpu[0].running.store(1, .release);
        bus.attachSmp(&self.gic, io, .{ .context = self, .func = kickBootCpu });
        return self;
    }

    /// Starts the threads of the secondary cores (powered off until CPU_ON).
    pub fn start(self: *Shared) !void {
        applyHostQos(self.host_qos);
        for (1..self.cpu_count) |index| {
            self.per_cpu[index].thread = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, cpuThread, .{ self, @as(u32, @intCast(index)) });
        }
    }

    /// Stops every core and waits for their threads.
    pub fn stopAll(self: *Shared) void {
        self.stop.store(true, .seq_cst);
        for (0..self.cpu_count) |index| self.kick(@intCast(index));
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
        for (0..self.cpu_count) |index| self.kick(@intCast(index));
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
                if (per.power.load(.acquire) != .on) self.io.futexWake(u32, &per.wake.raw, 1);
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
        per.power.store(.on_pending, .release);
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
        per.power.store(.off, .release);
        while (!self.stop.load(.seq_cst)) {
            per.running.store(0, .seq_cst);
            const seq = per.wake.load(.seq_cst);
            if (per.power.load(.acquire) == .on_pending) break;
            const timeout_ns: u64 = if (hooks != null) std.time.ns_per_ms else 100 * std.time.ns_per_ms;
            self.io.futexWaitTimeout(u32, &per.wake.raw, seq, .{ .duration = .{ .raw = .fromNanoseconds(timeout_ns), .clock = .awake } }) catch {};
            if (hooks) |step_hooks| try step_hooks.after_step(step_hooks.context, cpu, self.mem);
        }
        per.running.store(1, .seq_cst);
        if (self.stop.load(.seq_cst)) {
            cpu.power_down = true;
            return;
        }
        cpu.powerOnReset(per.entry, per.context);
        per.power.store(.on, .release);
    }

    // -- Snapshots -------------------------------------------------------------

    /// Stops every other core between two chunks, or where it waits powered
    /// off, so the boot core can save the machine. resumeOthers undoes it.
    pub fn pauseOthers(self: *Shared) void {
        self.pause_requested.store(true, .seq_cst);
        for (1..self.cpu_count) |index| self.kick(@intCast(index));
        for (self.per_cpu[1..]) |*per| {
            var spins: u32 = 0;
            while (per.paused.load(.seq_cst) == 0 and per.power.load(.seq_cst) != .off and !self.stop.load(.seq_cst)) {
                spins += 1;
                if (spins % 64 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
            }
        }
    }

    pub fn resumeOthers(self: *Shared) void {
        self.pause_requested.store(false, .seq_cst);
        _ = self.pause_seq.fetchAdd(1, .seq_cst);
        self.io.futexWake(u32, &self.pause_seq.raw, std.math.maxInt(u32));
    }

    /// A secondary core at a chunk boundary, asked to pause.
    pub fn pausePoint(self: *Shared, cpu: *aarch64_cpu.Cpu) void {
        const per = &self.per_cpu[cpu.cpu_index];
        per.running.store(0, .seq_cst);
        per.paused.store(1, .seq_cst);
        while (self.pause_requested.load(.seq_cst) and !self.stop.load(.seq_cst)) {
            const seq = self.pause_seq.load(.seq_cst);
            if (!self.pause_requested.load(.seq_cst)) break;
            self.io.futexWaitTimeout(u32, &self.pause_seq.raw, seq, .{ .duration = .{ .raw = .fromNanoseconds(100 * std.time.ns_per_ms), .clock = .awake } }) catch {};
        }
        per.paused.store(0, .seq_cst);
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
        for (self.cpus[0..self.cpu_count], 0..) |cpu, index| {
            cpu.attachSmp(self, @intCast(index));
            // TLB request generations restart with this machine.
            cpu.smp_tlb_done = 0;
            cpu.smp_tlbi_targets = 0;
            // Published on TTBR/TCR writes, which a restored core has not
            // made: without it ASID-scoped shootdowns would skip the core.
            cpu.smpPublishAsid();
            if (index == 0) continue;
            // One machine clock: the boot core's.
            cpu.timer_started = boot_cpu.timer_started;
            cpu.timer_start_ns = boot_cpu.timer_start_ns;
            cpu.timer_start_insn = boot_cpu.timer_start_insn;
            cpu.timer_last_ns = boot_cpu.timer_last_ns;
            // A restored core never went through CPU_ON, which sets this:
            // without it its counter would stand still.
            cpu.timer_io = boot_cpu.timer_io orelse self.io;
            const per = &self.per_cpu[index];
            const power = std.enums.fromInt(PowerState, saved[index].power) orelse return error.SnapshotCorrupt;
            per.power.store(power, .release);
            per.entry = saved[index].entry;
            per.context = saved[index].context;
            cpu.smp_parked = power != .on;
        }
    }

    // -- Sleeping --------------------------------------------------------------

    /// WFI with nothing pending: sleeps up to `max_ns` or until kicked.
    pub fn idle(self: *Shared, cpu: *aarch64_cpu.Cpu, max_ns: u64, hooks: ?aarch64_cpu.Cpu.StepHooks) void {
        const per = &self.per_cpu[cpu.cpu_index];
        const began = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
        per.running.store(0, .seq_cst);
        const seq = per.wake.load(.seq_cst);
        const idle_wait = if (hooks) |step_hooks| step_hooks.idle_wait else null;
        // Seq-cst loads after the store above: whoever changes these and
        // then kicks sees this core not running, or this core sees the change.
        const nothing_pending = !self.stop.load(.seq_cst) and
            self.gic.signal[cpu.cpu_index].load(.seq_cst) >= cpu.icc_pmr_el1 and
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
                self.io.futexWaitTimeout(u32, &per.wake.raw, seq, .{ .duration = .{ .raw = .fromNanoseconds(max_ns), .clock = .awake } }) catch {};
            }
            per.stats.wfi_sleeps += 1;
        }
        per.running.store(1, .seq_cst);
        const now = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
        per.stats.idle_ns += @intCast(@max(now - began, 0));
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
    pub fn requestTlbFlush(self: *Shared, from: u32, scope: TlbScope, page: ?u64) struct { generation: u64, targets: u64 } {
        const generation = self.tlb_generation.fetchAdd(1, .seq_cst) + 1;
        var targets: u64 = 0;
        for (self.per_cpu, 0..) |*per, index| {
            if (index == from) continue;
            switch (scope) {
                .all => {},
                .asid => |asid| if (per.asid.load(.seq_cst) != asid) continue,
            }
            per.queueTlbPage(page orelse full_flush_page);
            _ = per.tlb_request.fetchMax(generation, .seq_cst);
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
            spins += 1;
            if (spins % 64 == 0) std.Thread.yield() catch {} else std.atomic.spinLoopHint();
        }
        if (wait_began) |begin| {
            const per = &self.per_cpu[cpu.cpu_index];
            per.stats.tlb_waits += 1;
            const now = std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
            per.stats.tlb_wait_ns += @intCast(@max(now - begin, 0));
        }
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
                self.gic.signal[index].load(.monotonic),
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
