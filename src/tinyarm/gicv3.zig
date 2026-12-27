//! GICv3 interrupt controller for multi-core machines (`-smp N`, N > 1).
//!
//! GICv2 addresses at most 8 cores, so SMP machines get a GICv3 instead: a
//! distributor (SPIs, routed to one core each by GICD_IROUTER), one
//! redistributor per core (that core's SGIs and PPIs) and the CPU interface,
//! which is the ICC_* system registers (aarch64_cpu.zig calls in here).
//! Single-core machines keep the GICv2 model in devices.zig.
//!
//! The model is what Linux uses: affinity routing only (ARE always on), a
//! single security state (DS reads 1), group 1 interrupts, no LPIs or ITS.
//! Priorities are kept and compared, so PMR masking and running priority work
//! as on hardware; Linux runs every interrupt at the same priority, so they
//! never preempt each other.
//!
//! All state is behind one mutex. cores do not take it to poll for interrupts:
//! each recompute publishes, per core, the priority of the interrupt it would
//! signal (`signal`), which the core compares with its PMR. A core that sleeps
//! in WFI is woken through `kick` when that changes.
const std = @import("std");
const boot = @import("boot.zig");
const devices = @import("devices.zig");

pub const max_cpus = 64;
pub const max_irqs = devices.gic_max_irqs;
const spi_words = devices.gic_irq_words - 1;
const spi_count = spi_words * 32;

pub const dist_size: u64 = 0x1_0000;
/// RD_base and SGI_base, 64 KiB each.
pub const redist_stride: u64 = 0x2_0000;
pub const redist_base_addr: u64 = boot.gic_redist_base_addr;

/// `signal` value for "nothing to signal".
pub const no_irq: u32 = 0x100;
pub const spurious: u32 = 1023;

const icc_ctlr_eoimode: u64 = 1 << 1;
/// ICC_CTLR_EL1.PRIbits = 7: 8 bits of priority.
const icc_ctlr_ro: u64 = 7 << 8;

const gicd_ctlr_grp1ns: u32 = 1 << 1;
const gicd_ctlr_are_ns: u32 = 1 << 4;
const gicd_ctlr_ds: u32 = 1 << 6;
const pidr2_gicv3: u32 = 0x3b;
const iidr: u32 = 0x0300_043b;
const waker_processor_sleep: u32 = 1 << 1;
const waker_children_asleep: u32 = 1 << 2;
const irouter_irm: u64 = 1 << 31;

/// Affinity of core `index`, as MPIDR_EL1 reports it (without bit 31): 16 cores
/// per Aff1 cluster, the most an SGI target list addresses.
pub fn affinity(index: u32) u64 {
    return @as(u64, index % 16) | (@as(u64, index / 16) << 8);
}

/// The core with MPIDR affinity `aff` (Aff3..Aff0 as in MPIDR_EL1), if any.
pub fn indexForAffinity(aff: u64, cpu_count: u32) ?u32 {
    const aff0: u32 = @intCast(aff & 0xff);
    const aff1: u32 = @intCast((aff >> 8) & 0xff);
    if ((aff >> 16) & 0xff != 0 or (aff >> 32) & 0xff != 0) return null;
    if (aff0 >= 16) return null;
    const index = aff1 * 16 + aff0;
    return if (index < cpu_count) index else null;
}

pub const Active = struct { intid: u16, prio: u8 };

/// One core's redistributor (SGIs 0..15, PPIs 16..31) and CPU interface.
pub const CpuState = struct {
    enabled: u32 = 0,
    /// Pending state set by an edge, ISPENDR or an SGI.
    latch: u32 = 0,
    /// Input level of level-sensitive lines (the timers).
    level: u32 = 0,
    active: u32 = 0,
    /// ICFGR: edge-triggered lines. SGIs are always edge-triggered.
    edge: u32 = 0x0000_ffff,
    group: u32 = 0,
    prio: [32]u8 = @splat(0),
    waker: u32 = waker_processor_sleep | waker_children_asleep,

    igrpen1: bool = false,
    ctlr: u64 = 0,
    bpr1: u64 = 0,
    /// Interrupts acknowledged and not yet priority-dropped, newest last.
    running: [8]Active = undefined,
    running_len: u8 = 0,

    fn runningPriority(self: *const CpuState) u32 {
        if (self.running_len == 0) return no_irq;
        return self.running[self.running_len - 1].prio;
    }
};

pub const Kick = struct {
    context: *anyopaque,
    /// Called (with the GIC unlocked) when core `index` may have something new
    /// to take: it must notice even if it sleeps in WFI.
    func: *const fn (context: *anyopaque, index: u32) void,
};

pub const SignalSlot = struct {
    val: std.atomic.Value(u32) align(128) = .init(no_irq),
};

pub const Gic3 = struct {
    mutex: std.Io.Mutex = .init,
    io: std.Io,
    cpu_count: u32,
    kick: ?Kick = null,

    ctlr: u32 = 0,
    spi_enabled: [spi_words]u32 = @splat(0),
    spi_latch: [spi_words]u32 = @splat(0),
    spi_level: [spi_words]u32 = @splat(0),
    spi_active: [spi_words]u32 = @splat(0),
    spi_edge: [spi_words]u32 = @splat(0),
    spi_group: [spi_words]u32 = @splat(0),
    spi_prio: [spi_count]u8 = @splat(0),
    spi_route: [spi_count]u64 = @splat(0),
    cpus: [max_cpus]CpuState = @splat(.{}),
    /// Per core: the priority of the interrupt it would signal now, or no_irq.
    /// Read by the core without the lock; cache-line-isolated (128 B for Apple Silicon).
    signal: [max_cpus]SignalSlot = @splat(.{}),

    pub fn init(io: std.Io, cpu_count: u32) Gic3 {
        std.debug.assert(cpu_count >= 1 and cpu_count <= max_cpus);
        return .{ .io = io, .cpu_count = cpu_count };
    }

    /// Snapshot support (snapshot.zig): the distributor and the first
    /// `cpu_count` cores' state, as raw bytes; `signal` is recomputed.
    pub fn stateSize(cpu_count: u32) usize {
        return @sizeOf(u32) + 6 * @sizeOf([spi_words]u32) + @sizeOf([spi_count]u8) + @sizeOf([spi_count]u64) + cpu_count * @sizeOf(CpuState);
    }

    pub fn writeState(self: *Gic3, w: *std.Io.Writer) !void {
        self.lock();
        defer self.unlock();
        try w.writeAll(std.mem.asBytes(&self.ctlr));
        inline for (.{ &self.spi_enabled, &self.spi_latch, &self.spi_level, &self.spi_active, &self.spi_edge, &self.spi_group }) |words| {
            try w.writeAll(std.mem.asBytes(words));
        }
        try w.writeAll(std.mem.asBytes(&self.spi_prio));
        try w.writeAll(std.mem.asBytes(&self.spi_route));
        try w.writeAll(std.mem.sliceAsBytes(self.cpus[0..self.cpu_count]));
    }

    /// `saved_cpus`: the cores of the machine that was saved. Of cores that only one of
    /// the two machines has nothing is restored: they are off (Snapshot.restore).
    pub fn readState(self: *Gic3, saved_cpus: u32, bytes: []const u8) !void {
        if (bytes.len != stateSize(saved_cpus)) return error.SnapshotCorrupt;
        const cpu_count = @min(saved_cpus, self.cpu_count);
        var r: std.Io.Reader = .fixed(bytes);
        self.lock();
        @memcpy(std.mem.asBytes(&self.ctlr), try r.take(@sizeOf(u32)));
        inline for (.{ &self.spi_enabled, &self.spi_latch, &self.spi_level, &self.spi_active, &self.spi_edge, &self.spi_group }) |words| {
            @memcpy(std.mem.asBytes(words), try r.take(@sizeOf([spi_words]u32)));
        }
        @memcpy(std.mem.asBytes(&self.spi_prio), try r.take(@sizeOf([spi_count]u8)));
        @memcpy(std.mem.asBytes(&self.spi_route), try r.take(@sizeOf([spi_count]u64)));
        @memcpy(std.mem.sliceAsBytes(self.cpus[0..cpu_count]), try r.take(cpu_count * @sizeOf(CpuState)));
        var kicks: KickSet = .{};
        self.recomputeAll(&kicks);
        self.unlock();
        self.sendKicks(kicks);
    }

    pub fn redistSize(self: *const Gic3) u64 {
        return redist_stride * self.cpu_count;
    }

    fn lock(self: *Gic3) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Gic3) void {
        self.mutex.unlock(self.io);
    }

    /// Whether `addr` is in the distributor or a redistributor.
    pub fn claims(self: *const Gic3, addr: u64) bool {
        if (addr >= boot.gic_dist_base_addr and addr < boot.gic_dist_base_addr + dist_size) return true;
        return addr >= redist_base_addr and addr < redist_base_addr + self.redistSize();
    }

    // -- Inputs ------------------------------------------------------------

    /// Sets the input level of SPI `intid` (a device line).
    pub fn setSpiLevel(self: *Gic3, intid: u32, level: bool) void {
        if (intid < 32 or intid >= max_irqs) return;
        const word = (intid - 32) / 32;
        const bit = @as(u32, 1) << @intCast(intid % 32);
        self.lock();
        const old = self.spi_level[word];
        if (level) self.spi_level[word] |= bit else self.spi_level[word] &= ~bit;
        // An edge-triggered line latches on its rising edge.
        if (level and old & bit == 0 and self.spi_edge[word] & bit != 0) self.spi_latch[word] |= bit;
        const changed = old != self.spi_level[word];
        var kicks: KickSet = .{};
        if (changed) self.recompute(&kicks, self.spiTarget(intid));
        self.unlock();
        self.sendKicks(kicks);
    }

    /// Sets the input level of PPI `intid` (16..31) of core `cpu`.
    pub fn setPpiLevel(self: *Gic3, cpu: u32, intid: u32, level: bool) void {
        const bit = @as(u32, 1) << @intCast(intid);
        self.lock();
        const state = &self.cpus[cpu];
        const old = state.level;
        if (level) state.level |= bit else state.level &= ~bit;
        if (level and old & bit == 0 and state.edge & bit != 0) state.latch |= bit;
        var kicks: KickSet = .{};
        if (old != state.level) self.recompute(&kicks, cpu);
        self.unlock();
        self.sendKicks(kicks);
    }

    /// The core that SPI `intid` goes to now.
    pub fn spiCpu(self: *Gic3, intid: u32) u32 {
        self.lock();
        defer self.unlock();
        return self.spiTarget(intid);
    }

    // -- CPU interface (ICC_* system registers) -----------------------------

    /// ICC_IAR1_EL1: acknowledges the interrupt core `cpu` signals, if its
    /// priority beats `pmr`.
    pub fn acknowledge(self: *Gic3, cpu: u32, pmr: u64) u32 {
        self.lock();
        defer self.unlock();
        const best = self.highestPending(cpu);
        if (best.intid == spurious or best.prio >= pmr) return spurious;
        const state = &self.cpus[cpu];
        if (best.intid < 32) {
            const bit = @as(u32, 1) << @intCast(best.intid);
            state.latch &= ~bit;
            state.active |= bit;
        } else {
            const n = best.intid - 32;
            const bit = @as(u32, 1) << @intCast(n % 32);
            self.spi_latch[n / 32] &= ~bit;
            self.spi_active[n / 32] |= bit;
        }
        if (state.running_len < state.running.len) {
            state.running[state.running_len] = .{ .intid = @intCast(best.intid), .prio = @intCast(best.prio) };
            state.running_len += 1;
        }
        var kicks: KickSet = .{};
        self.recompute(&kicks, cpu);
        return best.intid;
    }

    /// ICC_EOIR1_EL1: priority drop, and with EOImode 0 deactivation too.
    pub fn endOfInterrupt(self: *Gic3, cpu: u32, value: u64) void {
        const intid: u32 = @intCast(value & 0xff_ffff);
        if (intid >= max_irqs) return;
        self.lock();
        const state = &self.cpus[cpu];
        // Priority drop: the newest acknowledged interrupt (EOIs nest).
        var i: usize = state.running_len;
        while (i > 0) {
            i -= 1;
            if (state.running[i].intid == intid) {
                std.mem.copyForwards(Active, state.running[i .. state.running_len - 1], state.running[i + 1 .. state.running_len]);
                state.running_len -= 1;
                break;
            }
        }
        if (state.ctlr & icc_ctlr_eoimode == 0) self.deactivateLocked(cpu, intid);
        var kicks: KickSet = .{};
        self.recomputeAll(&kicks);
        self.unlock();
        self.sendKicks(kicks);
    }

    /// ICC_DIR_EL1 (EOImode 1).
    pub fn deactivate(self: *Gic3, cpu: u32, value: u64) void {
        const intid: u32 = @intCast(value & 0xff_ffff);
        if (intid >= max_irqs) return;
        self.lock();
        self.deactivateLocked(cpu, intid);
        var kicks: KickSet = .{};
        self.recomputeAll(&kicks);
        self.unlock();
        self.sendKicks(kicks);
    }

    fn deactivateLocked(self: *Gic3, cpu: u32, intid: u32) void {
        if (intid < 32) {
            self.cpus[cpu].active &= ~(@as(u32, 1) << @intCast(intid));
        } else {
            const n = intid - 32;
            self.spi_active[n / 32] &= ~(@as(u32, 1) << @intCast(n % 32));
        }
    }

    /// ICC_HPPIR1_EL1.
    pub fn highestPendingId(self: *Gic3, cpu: u32) u32 {
        self.lock();
        defer self.unlock();
        return self.highestPending(cpu).intid;
    }

    /// ICC_RPR_EL1.
    pub fn runningPriority(self: *Gic3, cpu: u32) u64 {
        self.lock();
        defer self.unlock();
        const prio = self.cpus[cpu].runningPriority();
        return if (prio == no_irq) 0xff else prio;
    }

    /// ICC_SGI1R_EL1: software-generated interrupts (IPIs).
    pub fn sendSgi(self: *Gic3, from: u32, value: u64) void {
        const intid: u32 = @intCast((value >> 24) & 0xf);
        const bit = @as(u32, 1) << @intCast(intid);
        var kicks: KickSet = .{};
        self.lock();
        if (value & (1 << 40) != 0) {
            // IRM: every core but this one.
            for (0..self.cpu_count) |index| {
                if (index == from) continue;
                self.cpus[index].latch |= bit;
                self.recompute(&kicks, @intCast(index));
            }
        } else {
            const aff1 = (value >> 16) & 0xff;
            const aff2 = (value >> 32) & 0xff;
            const aff3 = (value >> 48) & 0xff;
            const range_selector = (value >> 44) & 0xf;
            const targets: u16 = @truncate(value);
            if (aff2 == 0 and aff3 == 0) {
                for (0..16) |slot| {
                    if (targets & (@as(u16, 1) << @intCast(slot)) == 0) continue;
                    const aff0 = range_selector * 16 + slot;
                    const index = indexForAffinity(aff0 | (aff1 << 8), self.cpu_count) orelse continue;
                    self.cpus[index].latch |= bit;
                    self.recompute(&kicks, index);
                }
            }
        }
        self.unlock();
        self.sendKicks(kicks);
    }

    pub fn readCpuRegister(self: *Gic3, cpu: u32, comptime which: CpuRegister) u64 {
        self.lock();
        defer self.unlock();
        const state = &self.cpus[cpu];
        return switch (which) {
            .ctlr => (state.ctlr & icc_ctlr_eoimode) | icc_ctlr_ro,
            .igrpen1 => @intFromBool(state.igrpen1),
            .bpr1 => state.bpr1,
        };
    }

    pub fn writeCpuRegister(self: *Gic3, cpu: u32, comptime which: CpuRegister, value: u64) void {
        self.lock();
        const state = &self.cpus[cpu];
        switch (which) {
            .ctlr => state.ctlr = value & icc_ctlr_eoimode,
            .igrpen1 => state.igrpen1 = value & 1 != 0,
            .bpr1 => state.bpr1 = value & 0x7,
        }
        var kicks: KickSet = .{};
        self.recompute(&kicks, cpu);
        self.unlock();
        self.sendKicks(kicks);
    }

    pub const CpuRegister = enum { ctlr, igrpen1, bpr1 };

    /// Whether a write to `addr` may send an SPI to another core.
    pub fn isRoute(addr: u64) bool {
        return addr >= boot.gic_dist_base_addr + 0x6000 and addr < boot.gic_dist_base_addr + 0x6000 + 8 * max_irqs;
    }

    // -- MMIO ----------------------------------------------------------------

    pub fn read(self: *Gic3, addr: u64, size: devices.AccessSize) u64 {
        self.lock();
        defer self.unlock();
        const aligned = addr & ~@as(u64, 3);
        const shift: u6 = @intCast((addr & 3) * 8);
        const raw: u64 = if (addr >= redist_base_addr)
            self.readRedist32(aligned - redist_base_addr)
        else
            self.readDist32(aligned - boot.gic_dist_base_addr);
        const mask: u64 = switch (size) {
            .u8 => 0xff,
            .u16 => 0xffff,
            .u32, .u64 => 0xffff_ffff,
        };
        return (raw >> shift) & mask;
    }

    pub fn write(self: *Gic3, addr: u64, value: u64, size: devices.AccessSize) void {
        var kicks: KickSet = .{};
        self.lock();
        if (addr >= redist_base_addr) {
            const offset = addr - redist_base_addr;
            const cpu: u32 = @intCast(offset / redist_stride);
            self.writeRedist(cpu, offset % redist_stride, value, size);
            self.recompute(&kicks, cpu);
        } else {
            self.writeDist(addr - boot.gic_dist_base_addr, value, size);
            self.recomputeAll(&kicks);
        }
        self.unlock();
        self.sendKicks(kicks);
    }

    fn readDist32(self: *Gic3, offset: u64) u32 {
        if (offset >= 0x6000 and offset < 0x6000 + 8 * max_irqs) {
            const n: u32 = @intCast((offset - 0x6000) / 8);
            if (n < 32) return 0;
            const route = self.spi_route[n - 32];
            return @truncate(if (offset & 4 != 0) route >> 32 else route);
        }
        if (offset >= 0x400 and offset < 0x400 + max_irqs) {
            const first: u32 = @intCast(offset - 0x400);
            var value: u32 = 0;
            for (0..4) |i| {
                const intid = first + @as(u32, @intCast(i));
                if (intid >= 32) value |= @as(u32, self.spi_prio[intid - 32]) << @intCast(i * 8);
            }
            return value;
        }
        if (offset >= 0xc00 and offset < 0xc00 + 8 * devices.gic_irq_words) {
            const word: u32 = @intCast((offset - 0xc00) / 4);
            if (word < 2) return if (word == 0) 0xaaaa_aaaa else 0;
            return expandEdge(self.spi_edge[(word - 2) / 2] >> @intCast(((word - 2) % 2) * 16));
        }
        if (offset >= 0x080 and offset < 0x400) {
            const reg: u32 = @intCast((offset - 0x080) / 0x80);
            const word: u32 = @intCast(((offset - 0x080) % 0x80) / 4);
            if (word == 0 or word > spi_words) return 0;
            const w = word - 1;
            return switch (reg) {
                0 => self.spi_group[w],
                1, 2 => self.spi_enabled[w],
                3, 4 => self.spi_latch[w] | (self.spi_level[w] & ~self.spi_edge[w]),
                5, 6 => self.spi_active[w],
                else => 0,
            };
        }
        return switch (offset) {
            0x0000 => self.ctlr | gicd_ctlr_are_ns | gicd_ctlr_ds,
            // ITLinesNumber, CPUNumber, IDbits = 9 (10-bit INTIDs).
            0x0004 => @as(u32, devices.gic_irq_words - 1) | ((@as(u32, @min(self.cpu_count, 8)) - 1) << 5) | (@as(u32, 9) << 19),
            0x0008 => iidr,
            0xffe8 => pidr2_gicv3,
            else => 0,
        };
    }

    fn writeDist(self: *Gic3, offset: u64, value: u64, size: devices.AccessSize) void {
        if (offset >= 0x400 and offset < 0x400 + max_irqs) {
            const first: u32 = @intCast(offset - 0x400);
            for (0..size.bytes()) |i| {
                const intid = first + @as(u32, @intCast(i));
                if (intid >= 32 and intid < max_irqs) self.spi_prio[intid - 32] = @truncate(value >> @intCast(i * 8));
            }
            return;
        }
        if (size != .u32 or offset & 3 != 0) return;
        const v: u32 = @truncate(value);
        if (offset >= 0x6000 and offset < 0x6000 + 8 * max_irqs) {
            const n: u32 = @intCast((offset - 0x6000) / 8);
            if (n < 32) return;
            const route = &self.spi_route[n - 32];
            if (offset & 4 != 0) {
                route.* = (route.* & 0xffff_ffff) | (@as(u64, v & 0xff) << 32);
            } else {
                route.* = (route.* & ~@as(u64, 0xffff_ffff)) | (v & (0x00ff_ffff | irouter_irm));
            }
            return;
        }
        if (offset >= 0xc00 and offset < 0xc00 + 8 * devices.gic_irq_words) {
            const word: u32 = @intCast((offset - 0xc00) / 4);
            if (word < 2) return;
            const w = (word - 2) / 2;
            const half: u5 = @intCast(((word - 2) % 2) * 16);
            const mask = @as(u32, 0xffff) << half;
            self.spi_edge[w] = (self.spi_edge[w] & ~mask) | (compressEdge(v) << half);
            return;
        }
        if (offset >= 0x080 and offset < 0x400) {
            const reg: u32 = @intCast((offset - 0x080) / 0x80);
            const word: u32 = @intCast(((offset - 0x080) % 0x80) / 4);
            if (word == 0 or word > spi_words) return;
            const w = word - 1;
            switch (reg) {
                0 => self.spi_group[w] = v,
                1 => self.spi_enabled[w] |= v,
                2 => self.spi_enabled[w] &= ~v,
                3 => self.spi_latch[w] |= v,
                4 => self.spi_latch[w] &= ~v,
                5 => self.spi_active[w] |= v,
                6 => self.spi_active[w] &= ~v,
                else => {},
            }
            return;
        }
        if (offset == 0) self.ctlr = v & gicd_ctlr_grp1ns;
    }

    fn readRedist32(self: *Gic3, offset: u64) u32 {
        const cpu: u32 = @intCast(offset / redist_stride);
        const frame = offset % redist_stride;
        const state = &self.cpus[cpu];
        if (frame >= 0x1_0000) {
            const sgi = frame - 0x1_0000;
            if (sgi >= 0x400 and sgi < 0x420) {
                const first: usize = @intCast(sgi - 0x400);
                return std.mem.readInt(u32, state.prio[first..][0..4], .little);
            }
            return switch (sgi) {
                0x080 => state.group,
                0x100, 0x180 => state.enabled,
                0x200, 0x280 => state.latch | (state.level & ~state.edge),
                0x300, 0x380 => state.active,
                0xc00 => 0xaaaa_aaaa,
                0xc04 => expandEdge(state.edge >> 16),
                else => 0,
            };
        }
        return switch (frame) {
            0x0000 => 0,
            0x0004 => iidr,
            // GICR_TYPER: processor number, Last for the final frame.
            0x0008 => (cpu << 8) | if (cpu + 1 == self.cpu_count) @as(u32, 1 << 4) else 0,
            0x000c => @intCast(affinity(cpu)),
            0x0014 => state.waker,
            0xffe8 => pidr2_gicv3,
            else => 0,
        };
    }

    fn writeRedist(self: *Gic3, cpu: u32, frame: u64, value: u64, size: devices.AccessSize) void {
        const state = &self.cpus[cpu];
        if (frame >= 0x1_0000) {
            const sgi = frame - 0x1_0000;
            if (sgi >= 0x400 and sgi < 0x420) {
                const first: usize = @intCast(sgi - 0x400);
                for (0..size.bytes()) |i| {
                    if (first + i < 32) state.prio[first + i] = @truncate(value >> @intCast(i * 8));
                }
                return;
            }
            if (size != .u32) return;
            const v: u32 = @truncate(value);
            switch (sgi) {
                0x080 => state.group = v,
                0x100 => state.enabled |= v,
                0x180 => state.enabled &= ~v,
                0x200 => state.latch |= v,
                0x280 => state.latch &= ~v,
                0x300 => state.active |= v,
                0x380 => state.active &= ~v,
                0xc04 => state.edge = (state.edge & 0xffff) | (compressEdge(v) << 16),
                else => {},
            }
            return;
        }
        if (frame == 0x0014 and size == .u32) {
            // ChildrenAsleep follows ProcessorSleep at once.
            const sleep = value & waker_processor_sleep != 0;
            state.waker = if (sleep) waker_processor_sleep | waker_children_asleep else 0;
        }
    }

    // -- Delivery ------------------------------------------------------------

    const Pending = struct { intid: u32, prio: u32 };

    fn spiTarget(self: *const Gic3, intid: u32) u32 {
        const route = self.spi_route[intid - 32];
        if (route & irouter_irm != 0) return 0;
        // IROUTER has Aff3 at bits 39:32, like MPIDR_EL1.
        return indexForAffinity(route & 0xff_00ff_ffff, self.cpu_count) orelse 0;
    }

    /// The highest-priority interrupt core `cpu` could take (lowest INTID on
    /// ties), ignoring PMR.
    fn highestPending(self: *const Gic3, cpu: u32) Pending {
        const state = &self.cpus[cpu];
        var best: Pending = .{ .intid = spurious, .prio = no_irq };
        if (self.ctlr & gicd_ctlr_grp1ns == 0 or !state.igrpen1) return best;
        if (state.waker & waker_processor_sleep != 0) return best;
        var private = (state.latch | (state.level & ~state.edge)) & state.enabled & ~state.active;
        while (private != 0) {
            const bit: u5 = @intCast(@ctz(private));
            private &= private - 1;
            if (state.prio[bit] < best.prio) best = .{ .intid = bit, .prio = state.prio[bit] };
        }
        for (0..spi_words) |w| {
            var mask = (self.spi_latch[w] | (self.spi_level[w] & ~self.spi_edge[w])) & self.spi_enabled[w] & ~self.spi_active[w];
            while (mask != 0) {
                const bit: u5 = @intCast(@ctz(mask));
                mask &= mask - 1;
                const intid: u32 = 32 + @as(u32, @intCast(w)) * 32 + bit;
                if (self.spiTarget(intid) != cpu) continue;
                const prio = self.spi_prio[intid - 32];
                if (prio < best.prio) best = .{ .intid = intid, .prio = prio };
            }
        }
        // Only an interrupt above the running priority preempts.
        if (best.prio >= state.runningPriority()) return .{ .intid = spurious, .prio = no_irq };
        return best;
    }

    const KickSet = struct {
        mask: u64 = 0,
    };

    fn recompute(self: *Gic3, kicks: *KickSet, cpu: u32) void {
        const prio = self.highestPending(cpu).prio;
        const old = self.signal[cpu].val.swap(prio, .seq_cst);
        if (prio < old) kicks.mask |= @as(u64, 1) << @intCast(cpu);
    }

    fn recomputeAll(self: *Gic3, kicks: *KickSet) void {
        for (0..self.cpu_count) |cpu| self.recompute(kicks, @intCast(cpu));
    }

    fn sendKicks(self: *Gic3, kicks: KickSet) void {
        const kick = self.kick orelse return;
        var mask = kicks.mask;
        while (mask != 0) {
            const cpu: u32 = @intCast(@ctz(mask));
            mask &= mask - 1;
            kick.func(kick.context, cpu);
        }
    }
};

/// ICFGR: 2 bits per interrupt, bit 1 set for edge-triggered.
fn expandEdge(bits: u32) u32 {
    var value: u32 = 0;
    for (0..16) |i| {
        if ((bits >> @intCast(i)) & 1 != 0) value |= @as(u32, 2) << @intCast(i * 2);
    }
    return value;
}

fn compressEdge(value: u32) u32 {
    var bits: u32 = 0;
    for (0..16) |i| {
        if ((value >> @intCast(i * 2 + 1)) & 1 != 0) bits |= @as(u32, 1) << @intCast(i);
    }
    return bits;
}

/// One that is on and takes every interrupt that a test enables.
pub fn testGic(cpu_count: u32) Gic3 {
    var gic = Gic3.init(std.testing.io, cpu_count);
    gic.ctlr = gicd_ctlr_grp1ns;
    for (0..cpu_count) |cpu| {
        gic.cpus[cpu].igrpen1 = true;
        gic.cpus[cpu].waker = 0;
        @memset(&gic.cpus[cpu].prio, 0xa0);
    }
    @memset(&gic.spi_prio, 0xa0);
    return gic;
}

test "gicv3 sgi reaches its target cpu only" {
    var gic = testGic(4);
    gic.cpus[2].enabled = 1 << 3;
    // SGI 3 to Aff0 = 2.
    gic.sendSgi(0, (3 << 24) | (1 << 2));
    try std.testing.expectEqual(@as(u32, 0xa0), gic.signal[2].val.load(.monotonic));
    try std.testing.expectEqual(no_irq, gic.signal[1].val.load(.monotonic));
    try std.testing.expectEqual(spurious, gic.acknowledge(2, 0x80));
    try std.testing.expectEqual(@as(u32, 3), gic.acknowledge(2, 0xf0));
    try std.testing.expectEqual(no_irq, gic.signal[2].val.load(.monotonic));
    gic.endOfInterrupt(2, 3);
    try std.testing.expectEqual(@as(u32, 0), gic.cpus[2].active);
}

test "gicv3 spi follows irouter and stays pending while its level is high" {
    var gic = testGic(2);
    gic.write(boot.gic_dist_base_addr + 0x100 + 4, 1 << 1, .u32); // enable SPI 33
    gic.write(boot.gic_dist_base_addr + 0x6000 + 8 * 33, 1, .u32); // route to Aff0 = 1
    gic.setSpiLevel(33, true);
    try std.testing.expectEqual(no_irq, gic.signal[0].val.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 33), gic.acknowledge(1, 0xf0));
    gic.endOfInterrupt(1, 33);
    try std.testing.expectEqual(@as(u32, 33), gic.highestPendingId(1));
    gic.setSpiLevel(33, false);
    try std.testing.expectEqual(spurious, gic.highestPendingId(1));
}

test "gicv3 redistributor frames identify their cpu" {
    var gic = testGic(3);
    const frame2 = redist_base_addr + 2 * redist_stride;
    try std.testing.expectEqual(@as(u64, (2 << 8) | (1 << 4)), gic.read(frame2 + 0x8, .u32));
    try std.testing.expectEqual(@as(u64, 2), gic.read(frame2 + 0xc, .u32));
    try std.testing.expectEqual(@as(u64, 0x3b), gic.read(frame2 + 0xffe8, .u32) & 0xff);
    gic.write(frame2 + 0x14, 0, .u32);
    try std.testing.expectEqual(@as(u64, 0), gic.read(frame2 + 0x14, .u32));
}
