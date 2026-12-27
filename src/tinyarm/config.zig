const std = @import("std");

pub const max_drive_devices = 4;
pub const max_fs_devices = 4;
pub const max_eth_devices = 1;
/// Single-port virtio consoles (hvc0..hvcN-1): `consoles` in the config.
/// Stock Linux allocates 8 hvc tty lines, so more than 8 needs a kernel with
/// a larger HVC_ALLOC_TTY_ADAPTERS; for more terminals use `ports`.
pub const max_console_devices = 16;
pub const default_console_devices = 8;
/// Ports of the multiport virtio console (`ports` in the config): byte
/// streams the host adds and removes while the guest runs, /dev/vportXpN in
/// the guest. Each port costs the guest two virtqueues (and its receive
/// buffers once added).
pub const max_ports = 64;
/// Host channel numbers (the C API, MTMUX frames) of ports: port N is
/// channel port_channel_base + N; channels below are the consoles.
pub const port_channel_base = 64;
/// Longest port name the guest is told (PORT_NAME).
pub const max_port_name = 64;
pub const config_version = 1;
/// `images`, `words`, `displays` and `uarts` of the `virt` machine.
pub const max_images = 16;
pub const max_words = 256;
pub const max_displays = 2;
pub const max_uarts = 2;
/// virtio-mmio transports of the `virt` machine, as on QEMU's.
pub const virt_virtio_slots = 32;
/// Devices of the `virt` machine whose queues the host serves (`hostN`), and what
/// one has room for in its record (host_device.zig).
pub const max_host_devices = 4;
pub const max_host_queues = 4;
pub const host_config_size = 64;

/// `machine` in the config.
pub const Machine = enum {
    /// Boots an arm64 Linux Image: initrd, command line, device tree, virtio
    /// consoles and 9p shares.
    aarch64,
    /// QEMU `virt`'s memory map with a GICv3, for guests that bring their own
    /// loader (seL4 systems, bare-metal images): `images` and `words` are
    /// placed in RAM as given and the boot core enters `entry` at EL1 with the
    /// MMU off. No device tree; PL011 consoles, virtio devices in the slots
    /// the config names.
    virt,
};

/// A file loaded into guest RAM at a guest-physical address (`images`).
pub const Image = struct {
    file: []const u8,
    addr: u64,
};

/// A 32-bit little-endian word stored in guest RAM before the boot, after the
/// images (`words`).
pub const Word = struct {
    addr: u64,
    value: u32,
};

/// A framebuffer the guest keeps in its RAM (`displays`). TinyARM does not
/// draw it: hosts read the pixels in place (machine_info.zig).
pub const Display = struct {
    addr: u64,
    width: u32,
    height: u32,
    /// Bytes per row; 0: tightly packed.
    stride: u32 = 0,
    /// DRM fourcc of the pixels, e.g. XR24 (0xXXRRGGBB little-endian).
    format: u32 = fourcc("XR24"),
    /// Guest-physical address of a word the guest changes when it has drawn
    /// a frame; 0: none, compare the pixels.
    frame_addr: u64 = 0,

    /// Whether the format is one of the RGB formats with 32 bits per pixel.
    /// Any other needs a `stride` in the config.
    fn isRgb32(self: Display) bool {
        const name: [4]u8 = @bitCast(std.mem.nativeToLittle(u32, self.format));
        const depth = name[2..];
        const order = name[0..2];
        if (!std.mem.eql(u8, depth, "24") and !std.mem.eql(u8, depth, "30")) return false;
        for ([_][]const u8{ "XR", "AR", "XB", "AB", "RX", "RA", "BX", "BA" }) |known| {
            if (std.mem.eql(u8, order, known)) return true;
        }
        return false;
    }

    pub fn rowBytes(self: Display) u64 {
        return if (self.stride != 0) self.stride else @as(u64, self.width) * 4;
    }
};

pub fn fourcc(text: *const [4]u8) u32 {
    return std.mem.readInt(u32, text, .little);
}

/// The `virt` machine's generation ID (`generation`): 16 random bytes at `addr` that are
/// others whenever a machine starts or goes on from a file, and the SPI that says so to a
/// guest that goes on. Linux gives them to its random numbers (`microsoft,vmgenid` in the
/// device tree), so that two machines from one file do not draw the same ones.
pub const Generation = struct {
    addr: u64,
    irq: u32,
};

pub const Drive = struct {
    file: []const u8,
    device: ?[]const u8 = null,
    /// `readonly: false` makes the guest's writes reach the file. When unset,
    /// drive0 (the root filesystem) is read-only and further drives are
    /// writable data disks.
    readonly: ?bool = null,
    /// The virtio-mmio transport on the `virt` machine; null: the first free.
    slot: ?u8 = null,

    pub fn isReadOnly(self: Drive, index: usize) bool {
        return self.readonly orelse (index == 0);
    }

    pub fn deinit(self: Drive, allocator: std.mem.Allocator) void {
        allocator.free(self.file);
        if (self.device) |device| allocator.free(device);
    }
};

pub const Eth = struct {
    driver: []const u8,
    ifname: ?[]const u8 = null,
    /// The NIC's address, "52:54:00:12:34:56"; null: network.default_mac.
    mac: ?[]const u8 = null,
    /// The virtio-mmio transport on the `virt` machine; null: the first free.
    slot: ?u8 = null,

    pub fn deinit(self: Eth, allocator: std.mem.Allocator) void {
        allocator.free(self.driver);
        if (self.ifname) |ifname| allocator.free(ifname);
        if (self.mac) |mac| allocator.free(mac);
    }
};

/// A virtio device whose queues the host serves: TinyARM is only its transport
/// (host_device.zig).
pub const HostDevice = struct {
    /// The virtio device ID, 16 for a GPU.
    device_id: u32,
    /// Bits of the features that the host offers. VIRTIO_F_VERSION_1 always is.
    features: u64 = 0,
    queues: u8 = 1,
    /// The largest queue that a driver may make, a power of two.
    queue_size: u16 = 256,
    /// The device's config space at the start.
    config: [host_config_size]u8 = @splat(0),
    /// The host can go on with a saved machine whose driver uses the device (docs/VIRT.md).
    resumable: bool = false,
    /// The virtio-mmio transport; null: the first free.
    slot: ?u8 = null,
};

/// How a 9p share presents ownership and permissions to the guest. `fsN`
/// configures the share the guest mounts with tag `wasiN` (0: the host
/// root, 1: the pack, 2: the workspace).
pub const SecurityModel = enum {
    /// Every file is owned by whichever guest user asks, and modes the guest
    /// sets on the workspace are kept in a metadata file. The default: the
    /// behaviour before shares could be configured.
    attach,
    /// Files are owned by `uid`:`gid` unless the guest made them someone
    /// else's (created them as another user, or chowned them); that, and
    /// modes the host permissions cannot carry, live in an extended attribute
    /// on the host file (QEMU's mapped-xattr). Host files stay readable and
    /// writable by the host user.
    mapped,
    /// Files are always owned by `uid`:`gid`; chown is accepted and ignored.
    /// Modes live in the host permissions, which keep the host user's read
    /// and write bits.
    none,
};

pub const Share = struct {
    security_model: SecurityModel = .attach,
    uid: u32 = 0,
    gid: u32 = 0,
};

/// A byte range of the config source.
pub const Span = struct {
    start: usize,
    end: usize,
};

pub const FileEntry = struct {
    filename: ?[]const u8 = null,
    data: ?[]u8 = null,

    pub fn releaseData(self: *FileEntry, allocator: std.mem.Allocator) void {
        if (self.data) |data| {
            allocator.free(data);
            self.data = null;
        }
    }

    pub fn deinit(self: FileEntry, allocator: std.mem.Allocator) void {
        if (self.filename) |filename| allocator.free(filename);
        if (self.data) |data| allocator.free(data);
    }
};

pub const Config = struct {
    cfg_filename: []const u8,
    machine: []const u8,
    memory_size_mib: u64,
    ram_size: u64,
    bios: FileEntry = .{},
    kernel: FileEntry = .{},
    initrd: FileEntry = .{},
    cmdline: ?[]const u8 = null,
    drives: []Drive = &.{},
    eths: []Eth = &.{},
    rtc_local_time: bool = false,
    /// Single-port consoles, hvc0..hvc(consoles-1).
    consoles: u8 = default_console_devices,
    /// Ports of the multiport console device; 0: no such device.
    ports: u8 = 0,
    shares: [max_fs_devices]Share = @splat(.{}),
    /// Where the `fsN` entries are in the source. They are host policy, not
    /// part of the machine, so a snapshot's pack identity leaves them out.
    share_spans: [max_fs_devices]?Span = @splat(null),
    /// Cores of the machine; -smp overrides it.
    cpus: u32 = 1,
    /// The `virt` machine: what is in RAM at power-on and where it starts.
    images: []Image = &.{},
    words: []Word = &.{},
    entry: ?u64 = null,
    /// PL011 UARTs: 0x0900_0000 (console channel 0), 0x0904_0000 (channel 1).
    uarts: u8 = 1,
    /// A virtio entropy device, and its transport (null: the first free).
    rng: bool = false,
    rng_slot: ?u8 = null,
    displays: []Display = &.{},
    host_devices: []HostDevice = &.{},
    generation: ?Generation = null,

    pub fn machineKind(self: Config) ?Machine {
        return std.meta.stringToEnum(Machine, self.machine);
    }

    pub fn parse(allocator: std.mem.Allocator, cfg_filename: []const u8, source: []const u8) !Config {
        var parser = Parser{
            .allocator = allocator,
            .source = source,
        };
        return parser.parseConfig(cfg_filename);
    }

    pub fn deinit(self: Config, allocator: std.mem.Allocator) void {
        allocator.free(self.cfg_filename);
        allocator.free(self.machine);
        self.bios.deinit(allocator);
        self.kernel.deinit(allocator);
        self.initrd.deinit(allocator);
        if (self.cmdline) |cmdline| allocator.free(cmdline);
        for (self.drives) |drive| drive.deinit(allocator);
        allocator.free(self.drives);
        for (self.eths) |eth| eth.deinit(allocator);
        allocator.free(self.eths);
        for (self.images) |image| allocator.free(image.file);
        allocator.free(self.images);
        allocator.free(self.words);
        allocator.free(self.displays);
        allocator.free(self.host_devices);
    }

    /// Feeds the source to `hasher`, minus the `fsN` entries.
    pub fn hashIdentitySource(self: Config, hasher: anytype, source: []const u8) void {
        var spans: [max_fs_devices]Span = undefined;
        var count: usize = 0;
        for (self.share_spans) |maybe| {
            const span = maybe orelse continue;
            var at = count;
            while (at > 0 and spans[at - 1].start > span.start) : (at -= 1) spans[at] = spans[at - 1];
            spans[at] = span;
            count += 1;
        }
        var pos: usize = 0;
        for (spans[0..count]) |span| {
            if (span.start > pos) hasher.update(source[pos..span.start]);
            pos = @max(pos, span.end);
        }
        if (pos < source.len) hasher.update(source[pos..]);
    }

    pub fn getBootCmdline(self: Config, allocator: std.mem.Allocator) ![]const u8 {
        if (self.cmdline) |cmdline| {
            return substituteCmdline(allocator, cmdline);
        }
        return allocator.dupe(u8, "");
    }
};

pub fn resolvePath(allocator: std.mem.Allocator, base_filename: []const u8, filename: []const u8) ![]const u8 {
    if (filename.len == 0) return allocator.dupe(u8, filename);
    if (filename[0] == '/' or std.mem.indexOfScalar(u8, filename, ':') != null) {
        return allocator.dupe(u8, filename);
    }
    if (std.fs.path.dirname(base_filename)) |dirname| {
        // "../x" is resolved lexically, so a pack directory reached through a
        // symlink (sandbox/pack -> shared pack) names files next to the link.
        if (std.mem.indexOf(u8, filename, "..") != null) {
            return std.fs.path.resolveAllocPosix(allocator, &.{ dirname, filename });
        }
        return std.fs.path.join(allocator, &.{ dirname, filename });
    }
    return allocator.dupe(u8, filename);
}

fn substituteCmdline(allocator: std.mem.Allocator, cmdline: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < cmdline.len) {
        if (cmdline[i] == '$' and i + 1 < cmdline.len and cmdline[i + 1] == '{') {
            i += 2;
            const start = i;
            while (i < cmdline.len and cmdline[i] != '}') i += 1;
            const name = cmdline[start..i];
            if (i < cmdline.len and cmdline[i] == '}') i += 1;
            if (std.mem.eql(u8, name, "TZ")) {
                try out.appendSlice(allocator, "UTC");
            }
            continue;
        }
        try out.append(allocator, cmdline[i]);
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

const Parser = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    pos: usize = 0,

    fn parseConfig(self: *Parser, cfg_filename: []const u8) !Config {
        var version: ?u64 = null;
        var machine: ?[]const u8 = null;
        var memory_size_mib: ?u64 = null;
        var consoles: u8 = default_console_devices;
        var ports: u8 = 0;
        var bios: FileEntry = .{};
        var kernel: FileEntry = .{};
        var initrd: FileEntry = .{};
        var cmdline: ?[]const u8 = null;
        var drives: std.ArrayList(Drive) = .empty;
        var eths: std.ArrayList(Eth) = .empty;
        var shares: [max_fs_devices]Share = @splat(.{});
        var share_spans: [max_fs_devices]?Span = @splat(null);
        var images: std.ArrayList(Image) = .empty;
        var words: std.ArrayList(Word) = .empty;
        var displays: std.ArrayList(Display) = .empty;
        var host_devices: std.ArrayList(HostDevice) = .empty;
        var entry: ?u64 = null;
        var uarts: u8 = 1;
        var cpus: u32 = 1;
        var rng = false;
        var rng_slot: ?u8 = null;
        var generation: ?Generation = null;
        errdefer {
            for (images.items) |image| self.allocator.free(image.file);
            images.deinit(self.allocator);
            words.deinit(self.allocator);
            displays.deinit(self.allocator);
            host_devices.deinit(self.allocator);
            if (machine) |value| self.allocator.free(value);
            bios.deinit(self.allocator);
            kernel.deinit(self.allocator);
            initrd.deinit(self.allocator);
            if (cmdline) |value| self.allocator.free(value);
            for (drives.items) |drive| drive.deinit(self.allocator);
            drives.deinit(self.allocator);
            for (eths.items) |eth| eth.deinit(self.allocator);
            eths.deinit(self.allocator);
        }

        try self.expectByte('{');
        while (true) {
            // An fsN entry's span starts here, with the space before it.
            const entry_start = self.pos;
            self.skipSpacesAndComments();
            if (self.consumeByte('}')) break;

            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');

            if (isNumberedKey(key, "fs")) {
                const index = std.fmt.parseUnsigned(usize, key[2..], 10) catch return error.TooManyShares;
                if (index >= max_fs_devices) return error.TooManyShares;
                shares[index] = try self.parseShare();
                var end = self.pos;
                self.skipSpacesAndComments();
                if (!self.eof() and self.source[self.pos] == ',') end = self.pos + 1;
                share_spans[index] = .{ .start = entry_start, .end = end };
            } else if (std.mem.eql(u8, key, "version")) {
                version = try self.parseInteger();
            } else if (std.mem.eql(u8, key, "machine")) {
                if (machine) |old| self.allocator.free(old);
                machine = try self.parseString();
            } else if (std.mem.eql(u8, key, "memory_size")) {
                memory_size_mib = try self.parseInteger();
            } else if (std.mem.eql(u8, key, "bios")) {
                if (bios.filename) |old| self.allocator.free(old);
                bios.filename = try self.parseString();
            } else if (std.mem.eql(u8, key, "kernel")) {
                if (kernel.filename) |old| self.allocator.free(old);
                kernel.filename = try self.parseString();
            } else if (std.mem.eql(u8, key, "initrd")) {
                if (initrd.filename) |old| self.allocator.free(old);
                initrd.filename = try self.parseString();
            } else if (std.mem.eql(u8, key, "cmdline")) {
                if (cmdline) |old| self.allocator.free(old);
                cmdline = try self.parseString();
            } else if (isNumberedKey(key, "drive")) {
                if (drives.items.len == max_drive_devices) return error.TooManyDrives;
                try drives.append(self.allocator, try self.parseDrive());
            } else if (isNumberedKey(key, "eth")) {
                if (eths.items.len == max_eth_devices) return error.TooManyNetworkDevices;
                try eths.append(self.allocator, try self.parseEth());
            } else if (std.mem.eql(u8, key, "consoles")) {
                const count = try self.parseInteger();
                if (count < 1 or count > max_console_devices) return error.InvalidConsoleCount;
                consoles = @intCast(count);
            } else if (std.mem.eql(u8, key, "ports")) {
                const count = try self.parseInteger();
                if (count > max_ports) return error.TooManyPorts;
                ports = @intCast(count);
            } else if (std.mem.eql(u8, key, "rtc_local_time")) {
                _ = try self.parseBool();
            } else if (std.mem.eql(u8, key, "entry")) {
                entry = try self.parseInteger();
            } else if (std.mem.eql(u8, key, "cpus")) {
                cpus = try self.parseU32();
                if (cpus == 0) return error.InvalidCoreCount;
            } else if (std.mem.eql(u8, key, "uarts")) {
                const count = try self.parseInteger();
                if (count > max_uarts) return error.TooManyUarts;
                uarts = @intCast(count);
            } else if (std.mem.eql(u8, key, "rng")) {
                rng = true;
                rng_slot = try self.parseRng();
            } else if (std.mem.eql(u8, key, "generation")) {
                generation = try self.parseGeneration();
            } else if (std.mem.eql(u8, key, "images")) {
                try self.expectByte('[');
                while (!self.consumeByte(']')) {
                    if (images.items.len == max_images) return error.TooManyImages;
                    const image = try self.parseImage();
                    images.append(self.allocator, image) catch |err| {
                        self.allocator.free(image.file);
                        return err;
                    };
                    try self.endArrayItem();
                }
            } else if (std.mem.eql(u8, key, "words")) {
                try self.expectByte('[');
                while (!self.consumeByte(']')) {
                    if (words.items.len == max_words) return error.TooManyWords;
                    try words.append(self.allocator, try self.parseWord());
                    try self.endArrayItem();
                }
            } else if (std.mem.eql(u8, key, "displays")) {
                try self.expectByte('[');
                while (!self.consumeByte(']')) {
                    if (displays.items.len == max_displays) return error.TooManyDisplays;
                    try displays.append(self.allocator, try self.parseDisplay());
                    try self.endArrayItem();
                }
            } else if (isNumberedKey(key, "host")) {
                if (host_devices.items.len == max_host_devices) return error.TooManyHostDevices;
                try host_devices.append(self.allocator, try self.parseHostDevice());
            } else {
                try self.skipValue();
            }

            self.skipSpacesAndComments();
            if (self.consumeByte(',')) continue;
            if (self.peekByte() == '}') continue;
            return error.ExpectedCommaOrObjectEnd;
        }
        self.skipSpacesAndComments();
        if (!self.eof()) return error.TrailingCharacters;

        if (version == null) return error.MissingVersion;
        if (version.? != config_version) return error.UnsupportedConfigVersion;
        if (machine == null) return error.MissingMachine;
        if (memory_size_mib == null) return error.MissingMemorySize;

        const ram_size = try std.math.mul(u64, memory_size_mib.?, 1024 * 1024);

        const cfg_filename_copy = try self.allocator.dupe(u8, cfg_filename);
        errdefer self.allocator.free(cfg_filename_copy);

        const owned_drives = try drives.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_drives) |drive| drive.deinit(self.allocator);
            self.allocator.free(owned_drives);
        }
        const owned_eths = try eths.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_eths) |eth| eth.deinit(self.allocator);
            self.allocator.free(owned_eths);
        }
        const owned_images = try images.toOwnedSlice(self.allocator);
        errdefer {
            for (owned_images) |image| self.allocator.free(image.file);
            self.allocator.free(owned_images);
        }
        const owned_words = try words.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_words);
        const owned_displays = try displays.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_displays);
        const owned_host_devices = try host_devices.toOwnedSlice(self.allocator);
        return .{
            .cfg_filename = cfg_filename_copy,
            .machine = machine.?,
            .memory_size_mib = memory_size_mib.?,
            .ram_size = ram_size,
            .bios = bios,
            .kernel = kernel,
            .initrd = initrd,
            .cmdline = cmdline,
            .drives = owned_drives,
            .eths = owned_eths,
            .consoles = consoles,
            .ports = ports,
            .shares = shares,
            .share_spans = share_spans,
            .images = owned_images,
            .words = owned_words,
            .entry = entry,
            .cpus = cpus,
            .uarts = uarts,
            .rng = rng,
            .rng_slot = rng_slot,
            .displays = owned_displays,
            .host_devices = owned_host_devices,
            .generation = generation,
        };
    }

    /// After an array item: a comma, or the end of the array (left for the
    /// caller's loop).
    fn endArrayItem(self: *Parser) !void {
        if (self.consumeByte(',')) return;
        if (self.peekByte() != ']') return error.ExpectedCommaOrArrayEnd;
    }

    /// After an object member: whether another may follow.
    fn endMember(self: *Parser) !void {
        if (self.consumeByte(',')) return;
        if (self.peekByte() != '}') return error.ExpectedCommaOrObjectEnd;
    }

    fn parseU32(self: *Parser) !u32 {
        return std.math.cast(u32, try self.parseInteger()) orelse error.IntegerTooLarge;
    }

    fn parseSlot(self: *Parser) !u8 {
        const slot = try self.parseInteger();
        if (slot >= virt_virtio_slots) return error.InvalidVirtioSlot;
        return @intCast(slot);
    }

    /// `rng: { slot: N }`; `rng: {}` leaves the transport open.
    fn parseRng(self: *Parser) !?u8 {
        var slot: ?u8 = null;
        try self.expectByte('{');
        while (!self.consumeByte('}')) {
            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "slot")) slot = try self.parseSlot() else try self.skipValue();
            try self.endMember();
        }
        return slot;
    }

    /// `{ addr: 0x7ffff000, irq: 9 }`.
    fn parseGeneration(self: *Parser) !Generation {
        var addr: ?u64 = null;
        var irq: ?u32 = null;
        try self.expectByte('{');
        while (!self.consumeByte('}')) {
            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "addr")) {
                addr = try self.parseInteger();
            } else if (std.mem.eql(u8, key, "irq")) {
                irq = try self.parseU32();
            } else {
                try self.skipValue();
            }
            try self.endMember();
        }
        return .{ .addr = addr orelse return error.MissingGenerationAddress, .irq = irq orelse return error.MissingGenerationIrq };
    }

    /// `{ file: "kernel.bin", addr: 0x48000000 }`.
    fn parseImage(self: *Parser) !Image {
        var file: ?[]const u8 = null;
        errdefer if (file) |value| self.allocator.free(value);
        var addr: ?u64 = null;
        try self.expectByte('{');
        while (!self.consumeByte('}')) {
            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "file")) {
                if (file) |old| self.allocator.free(old);
                file = null;
                file = try self.parseString();
            } else if (std.mem.eql(u8, key, "addr")) {
                addr = try self.parseInteger();
            } else {
                try self.skipValue();
            }
            try self.endMember();
        }
        const load_addr = addr orelse return error.MissingImageAddress;
        return .{ .file = file orelse return error.MissingImageFile, .addr = load_addr };
    }

    /// `{ addr: 0x49000000, value: 1 }`.
    fn parseWord(self: *Parser) !Word {
        var addr: ?u64 = null;
        var value: ?u32 = null;
        try self.expectByte('{');
        while (!self.consumeByte('}')) {
            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "addr")) {
                addr = try self.parseInteger();
            } else if (std.mem.eql(u8, key, "value")) {
                value = try self.parseU32();
            } else {
                try self.skipValue();
            }
            try self.endMember();
        }
        return .{ .addr = addr orelse return error.MissingWordAddress, .value = value orelse return error.MissingWordValue };
    }

    fn parseDisplay(self: *Parser) !Display {
        var addr: ?u64 = null;
        var display: Display = .{ .addr = 0, .width = 0, .height = 0 };
        try self.expectByte('{');
        while (!self.consumeByte('}')) {
            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "addr")) {
                addr = try self.parseInteger();
            } else if (std.mem.eql(u8, key, "width")) {
                display.width = try self.parseU32();
            } else if (std.mem.eql(u8, key, "height")) {
                display.height = try self.parseU32();
            } else if (std.mem.eql(u8, key, "stride")) {
                display.stride = try self.parseU32();
            } else if (std.mem.eql(u8, key, "format")) {
                const name = try self.parseString();
                defer self.allocator.free(name);
                if (name.len != 4) return error.InvalidDisplayFormat;
                display.format = fourcc(name[0..4]);
            } else if (std.mem.eql(u8, key, "frame_addr")) {
                display.frame_addr = try self.parseInteger();
            } else {
                try self.skipValue();
            }
            try self.endMember();
        }
        display.addr = addr orelse return error.MissingDisplayAddress;
        if (display.width == 0 or display.height == 0) return error.MissingDisplaySize;
        // Hosts get the row size as 32 bits.
        const row = display.rowBytes();
        if (row > std.math.maxInt(u32)) return error.InvalidDisplayStride;
        if (if (display.isRgb32()) row < @as(u64, display.width) * 4 else display.stride == 0) return error.InvalidDisplayStride;
        return display;
    }

    /// `{ device_id: 16, features: "0x3", queues: 2, config: [0, 0, 0, 0, 1], slot: 4 }`.
    fn parseHostDevice(self: *Parser) !HostDevice {
        var device: HostDevice = .{ .device_id = 0 };
        try self.expectByte('{');
        while (!self.consumeByte('}')) {
            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "device_id")) {
                device.device_id = try self.parseU32();
            } else if (std.mem.eql(u8, key, "features")) {
                device.features = try self.parseBits();
            } else if (std.mem.eql(u8, key, "queues")) {
                const count = try self.parseInteger();
                if (count < 1 or count > max_host_queues) return error.InvalidQueueCount;
                device.queues = @intCast(count);
            } else if (std.mem.eql(u8, key, "queue_size")) {
                const size = try self.parseInteger();
                if (!std.math.isPowerOfTwo(size) or size > 1024) return error.InvalidQueueSize;
                device.queue_size = @intCast(size);
            } else if (std.mem.eql(u8, key, "config")) {
                try self.expectByte('[');
                var len: usize = 0;
                while (!self.consumeByte(']')) : (len += 1) {
                    if (len == host_config_size) return error.DeviceConfigTooLarge;
                    device.config[len] = std.math.cast(u8, try self.parseInteger()) orelse return error.IntegerTooLarge;
                    try self.endArrayItem();
                }
            } else if (std.mem.eql(u8, key, "slot")) {
                device.slot = try self.parseSlot();
            } else if (std.mem.eql(u8, key, "resumable")) {
                device.resumable = try self.parseBool();
            } else {
                try self.skipValue();
            }
            try self.endMember();
        }
        if (device.device_id == 0) return error.MissingDeviceId;
        return device;
    }

    /// 64 bits: a number, or one in a string, for what JSON writers round.
    fn parseBits(self: *Parser) !u64 {
        if (self.peekByte() != '"') return self.parseInteger();
        const text = try self.parseString();
        defer self.allocator.free(text);
        return std.fmt.parseInt(u64, text, 0);
    }

    fn parseShare(self: *Parser) !Share {
        var share: Share = .{};
        var model: ?SecurityModel = null;
        var owned = false;
        try self.expectByte('{');
        while (true) {
            self.skipSpacesAndComments();
            if (self.consumeByte('}')) break;

            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "uid")) {
                share.uid = std.math.cast(u32, try self.parseInteger()) orelse return error.InvalidShareOwner;
                owned = true;
            } else if (std.mem.eql(u8, key, "gid")) {
                share.gid = std.math.cast(u32, try self.parseInteger()) orelse return error.InvalidShareOwner;
                owned = true;
            } else if (std.mem.eql(u8, key, "security_model")) {
                const name = try self.parseString();
                defer self.allocator.free(name);
                model = std.meta.stringToEnum(SecurityModel, name) orelse return error.UnknownSecurityModel;
            } else {
                try self.skipValue();
            }

            self.skipSpacesAndComments();
            if (self.consumeByte(',')) continue;
            if (self.peekByte() == '}') continue;
            return error.ExpectedCommaOrObjectEnd;
        }
        // An owner alone asks for it to be shown: the mapped model.
        share.security_model = model orelse if (owned) .mapped else .attach;
        return share;
    }

    fn parseDrive(self: *Parser) !Drive {
        var file: ?[]const u8 = null;
        var device: ?[]const u8 = null;
        var readonly: ?bool = null;
        var slot: ?u8 = null;
        errdefer {
            if (file) |value| self.allocator.free(value);
            if (device) |value| self.allocator.free(value);
        }

        try self.expectByte('{');
        while (true) {
            self.skipSpacesAndComments();
            if (self.consumeByte('}')) break;

            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "file")) {
                if (file) |old| self.allocator.free(old);
                file = try self.parseString();
            } else if (std.mem.eql(u8, key, "device")) {
                if (device) |old| self.allocator.free(old);
                device = try self.parseString();
            } else if (std.mem.eql(u8, key, "readonly")) {
                readonly = try self.parseBool();
            } else if (std.mem.eql(u8, key, "slot")) {
                slot = try self.parseSlot();
            } else {
                try self.skipValue();
            }

            self.skipSpacesAndComments();
            if (self.consumeByte(',')) continue;
            if (self.peekByte() == '}') continue;
            return error.ExpectedCommaOrObjectEnd;
        }

        return .{
            .file = file orelse return error.MissingDriveFile,
            .device = device,
            .readonly = readonly,
            .slot = slot,
        };
    }

    fn parseEth(self: *Parser) !Eth {
        var driver: ?[]const u8 = null;
        var ifname: ?[]const u8 = null;
        var mac: ?[]const u8 = null;
        var slot: ?u8 = null;
        errdefer {
            if (driver) |value| self.allocator.free(value);
            if (ifname) |value| self.allocator.free(value);
            if (mac) |value| self.allocator.free(value);
        }

        try self.expectByte('{');
        while (true) {
            self.skipSpacesAndComments();
            if (self.consumeByte('}')) break;

            const key = try self.parsePropertyName();
            defer self.allocator.free(key);
            try self.expectByte(':');
            if (std.mem.eql(u8, key, "driver")) {
                if (driver) |old| self.allocator.free(old);
                driver = try self.parseString();
            } else if (std.mem.eql(u8, key, "ifname")) {
                if (ifname) |old| self.allocator.free(old);
                ifname = try self.parseString();
            } else if (std.mem.eql(u8, key, "mac")) {
                if (mac) |old| self.allocator.free(old);
                mac = null;
                mac = try self.parseString();
            } else if (std.mem.eql(u8, key, "slot")) {
                slot = try self.parseSlot();
            } else {
                try self.skipValue();
            }

            self.skipSpacesAndComments();
            if (self.consumeByte(',')) continue;
            if (self.peekByte() == '}') continue;
            return error.ExpectedCommaOrObjectEnd;
        }

        return .{
            .driver = driver orelse return error.MissingNetworkDriver,
            .ifname = ifname,
            .mac = mac,
            .slot = slot,
        };
    }

    fn skipValue(self: *Parser) !void {
        self.skipSpacesAndComments();
        const c = self.peekByte();
        switch (c) {
            '"' => {
                const value = try self.parseString();
                self.allocator.free(value);
            },
            '{' => {
                try self.expectByte('{');
                while (true) {
                    self.skipSpacesAndComments();
                    if (self.consumeByte('}')) break;
                    const key = try self.parsePropertyName();
                    self.allocator.free(key);
                    try self.expectByte(':');
                    try self.skipValue();
                    self.skipSpacesAndComments();
                    if (self.consumeByte(',')) continue;
                    if (self.peekByte() == '}') continue;
                    return error.ExpectedCommaOrObjectEnd;
                }
            },
            '[' => {
                try self.expectByte('[');
                while (true) {
                    self.skipSpacesAndComments();
                    if (self.consumeByte(']')) break;
                    try self.skipValue();
                    self.skipSpacesAndComments();
                    if (self.consumeByte(',')) continue;
                    if (self.peekByte() == ']') continue;
                    return error.ExpectedCommaOrArrayEnd;
                }
            },
            '0'...'9' => _ = try self.parseInteger(),
            else => {
                if (isIdentFirst(c)) {
                    const ident = try self.parseIdent();
                    defer self.allocator.free(ident);
                    if (!(std.mem.eql(u8, ident, "true") or std.mem.eql(u8, ident, "false") or std.mem.eql(u8, ident, "null"))) {
                        return error.UnknownIdentifier;
                    }
                    return;
                }
                return error.UnexpectedCharacter;
            },
        }
    }

    fn parseBool(self: *Parser) !bool {
        const ident = try self.parseIdent();
        defer self.allocator.free(ident);
        if (std.mem.eql(u8, ident, "true")) return true;
        if (std.mem.eql(u8, ident, "false")) return false;
        return error.ExpectedBool;
    }

    fn parsePropertyName(self: *Parser) ![]const u8 {
        self.skipSpacesAndComments();
        return if (self.peekByte() == '"') self.parseString() else self.parseIdent();
    }

    fn parseString(self: *Parser) ![]const u8 {
        try self.expectByte('"');
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (true) {
            if (self.eof()) return error.UnterminatedString;
            const c = self.source[self.pos];
            self.pos += 1;
            if (c == '"') break;
            if (c == '\n') return error.UnterminatedString;
            if (c != '\\') {
                try out.append(self.allocator, c);
                continue;
            }
            if (self.eof()) return error.UnterminatedString;
            const escaped = self.source[self.pos];
            self.pos += 1;
            switch (escaped) {
                '\'', '"', '\\' => try out.append(self.allocator, escaped),
                'n' => try out.append(self.allocator, '\n'),
                'r' => try out.append(self.allocator, '\r'),
                't' => try out.append(self.allocator, '\t'),
                'x' => {
                    if (self.pos + 2 > self.source.len) return error.InvalidHexEscape;
                    const hi = try parseHexNibble(self.source[self.pos]);
                    const lo = try parseHexNibble(self.source[self.pos + 1]);
                    self.pos += 2;
                    try out.append(self.allocator, (hi << 4) | lo);
                },
                else => return error.UnknownEscape,
            }
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn parseIdent(self: *Parser) ![]const u8 {
        self.skipSpacesAndComments();
        if (!isIdentFirst(self.peekByte())) return error.ExpectedIdentifier;
        const start = self.pos;
        self.pos += 1;
        while (!self.eof() and (isIdentFirst(self.source[self.pos]) or std.ascii.isDigit(self.source[self.pos]))) {
            self.pos += 1;
        }
        return self.allocator.dupe(u8, self.source[start..self.pos]);
    }

    fn parseInteger(self: *Parser) !u64 {
        self.skipSpacesAndComments();
        const start = self.pos;
        if (self.eof() or !std.ascii.isDigit(self.source[self.pos])) return error.ExpectedInteger;
        self.pos += 1;
        while (!self.eof() and (std.ascii.isAlphanumeric(self.source[self.pos]) or self.source[self.pos] == 'x' or self.source[self.pos] == 'X')) {
            self.pos += 1;
        }
        return std.fmt.parseInt(u64, self.source[start..self.pos], 0);
    }

    fn expectByte(self: *Parser, expected: u8) !void {
        self.skipSpacesAndComments();
        if (self.eof() or self.source[self.pos] != expected) return error.UnexpectedCharacter;
        self.pos += 1;
    }

    fn consumeByte(self: *Parser, byte: u8) bool {
        self.skipSpacesAndComments();
        if (!self.eof() and self.source[self.pos] == byte) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn peekByte(self: *Parser) u8 {
        self.skipSpacesAndComments();
        if (self.eof()) return 0;
        return self.source[self.pos];
    }

    fn eof(self: Parser) bool {
        return self.pos >= self.source.len;
    }

    fn skipSpacesAndComments(self: *Parser) void {
        while (!self.eof()) {
            const c = self.source[self.pos];
            if (std.ascii.isWhitespace(c)) {
                self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') {
                self.pos += 2;
                while (!self.eof() and self.source[self.pos] != '\n') self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.source.len and !(self.source[self.pos] == '*' and self.source[self.pos + 1] == '/')) self.pos += 1;
                if (self.pos + 1 < self.source.len) self.pos += 2;
                continue;
            }
            break;
        }
    }
};

fn isIdentFirst(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$';
}

fn isNumberedKey(key: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, key, prefix)) return false;
    if (key.len == prefix.len) return false;
    for (key[prefix.len..]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn parseHexNibble(c: u8) !u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => 10 + c - 'a',
        'A'...'F' => 10 + c - 'A',
        else => error.InvalidHexEscape,
    };
}

test "parse generated microterm config shape" {
    const source =
        \\{
        \\    version: 1,
        \\    machine: "aarch64",
        \\    memory_size: 320,
        \\    kernel: "/pack/bzImage",
        \\    cmdline: "console=hvc0 root=/dev/vda ro",
        \\    drive0: { file: "/pack/rootfs.bin" },
        \\    eth0: { driver: "wsproxy" },
        \\}
    ;
    const allocator = std.testing.allocator;
    var cfg = try Config.parse(allocator, "/pack/config", source);
    defer cfg.deinit(allocator);

    try std.testing.expectEqualStrings("aarch64", cfg.machine);
    try std.testing.expectEqual(@as(u64, 320), cfg.memory_size_mib);
    try std.testing.expectEqual(@as(u64, 320 * 1024 * 1024), cfg.ram_size);
    try std.testing.expect(cfg.bios.filename == null);
    try std.testing.expectEqualStrings("/pack/bzImage", cfg.kernel.filename.?);
    try std.testing.expectEqual(@as(usize, 1), cfg.drives.len);
    try std.testing.expectEqualStrings("/pack/rootfs.bin", cfg.drives[0].file);
    try std.testing.expectEqual(@as(usize, 1), cfg.eths.len);
    try std.testing.expectEqualStrings("wsproxy", cfg.eths[0].driver);
    try std.testing.expectEqual(@as(u8, default_console_devices), cfg.consoles);
    try std.testing.expectEqual(@as(u8, 0), cfg.ports);
}

test "consoles and ports" {
    const allocator = std.testing.allocator;
    var cfg = try Config.parse(allocator, "c",
        \\{ version: 1, machine: "aarch64", memory_size: 64, consoles: 3, ports: 64 }
    );
    defer cfg.deinit(allocator);
    try std.testing.expectEqual(@as(u8, 3), cfg.consoles);
    try std.testing.expectEqual(@as(u8, 64), cfg.ports);
    try std.testing.expectError(error.InvalidConsoleCount, Config.parse(allocator, "c",
        \\{ version: 1, machine: "aarch64", memory_size: 64, consoles: 0 }
    ));
    try std.testing.expectError(error.InvalidConsoleCount, Config.parse(allocator, "c",
        \\{ version: 1, machine: "aarch64", memory_size: 64, consoles: 17 }
    ));
    try std.testing.expectError(error.TooManyPorts, Config.parse(allocator, "c",
        \\{ version: 1, machine: "aarch64", memory_size: 64, ports: 65 }
    ));
}

test "the virt machine" {
    const allocator = std.testing.allocator;
    var cfg = try Config.parse(allocator, "c",
        \\{ version: 1, machine: "virt", memory_size: 1024, cpus: 4,
        \\  entry: 0x48000000, uarts: 2, rng: { slot: 30 },
        \\  images: [
        \\    { file: "kernel.bin", addr: 0x48000000 },
        \\    { addr: 0x4a000000, file: "initfs.cpio" },
        \\  ],
        \\  words: [{ addr: 0x4900003c, value: 0x44424c31 }],
        \\  displays: [{ addr: 0x79450000, width: 720, height: 1600, stride: 2944,
        \\               format: "AB24", frame_addr: 0x798b500c }],
        \\  drive0: { file: "data.img", readonly: false, slot: 31 },
        \\  eth0: { driver: "wsproxy", mac: "52:54:00:12:34:56", slot: 29 },
        \\  host0: { device_id: 16, features: "0x8000000000000003", queues: 2, queue_size: 128,
        \\           config: [0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0x02], slot: 28 },
        \\  host1: { device_id: 4, features: 0x10 } }
    );
    defer cfg.deinit(allocator);
    try std.testing.expectEqual(Machine.virt, cfg.machineKind().?);
    try std.testing.expectEqual(@as(u32, 4), cfg.cpus);
    try std.testing.expectEqual(@as(?u64, 0x4800_0000), cfg.entry);
    try std.testing.expectEqual(@as(u8, 2), cfg.uarts);
    try std.testing.expect(cfg.rng);
    try std.testing.expectEqual(@as(?u8, 30), cfg.rng_slot);
    try std.testing.expectEqual(@as(usize, 2), cfg.images.len);
    try std.testing.expectEqualStrings("initfs.cpio", cfg.images[1].file);
    try std.testing.expectEqual(@as(u64, 0x4a00_0000), cfg.images[1].addr);
    try std.testing.expectEqualSlices(Word, &.{.{ .addr = 0x4900_003c, .value = 0x4442_4c31 }}, cfg.words);
    try std.testing.expectEqualSlices(Display, &.{.{
        .addr = 0x7945_0000,
        .width = 720,
        .height = 1600,
        .stride = 2944,
        .format = fourcc("AB24"),
        .frame_addr = 0x798b_500c,
    }}, cfg.displays);
    try std.testing.expectEqual(@as(u64, 2944), cfg.displays[0].rowBytes());
    try std.testing.expectEqual(@as(?u8, 31), cfg.drives[0].slot);
    try std.testing.expect(!cfg.drives[0].isReadOnly(0));
    try std.testing.expectEqualStrings("52:54:00:12:34:56", cfg.eths[0].mac.?);
    try std.testing.expectEqual(@as(?u8, 29), cfg.eths[0].slot);
    const gpu: HostDevice = .{
        .device_id = 16,
        .features = 1 << 63 | 0b11,
        .queues = 2,
        .queue_size = 128,
        .config = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2 } ++ @as([51]u8, @splat(0)),
        .slot = 28,
    };
    try std.testing.expectEqualDeep(@as([]const HostDevice, &.{ gpu, .{ .device_id = 4, .features = 0x10 } }), cfg.host_devices);
}

test "virt defaults leave the other machine as it was" {
    const allocator = std.testing.allocator;
    var cfg = try Config.parse(allocator, "c",
        \\{ version: 1, machine: "aarch64", memory_size: 64, drive0: { file: "a" }, eth0: { driver: "wsproxy" } }
    );
    defer cfg.deinit(allocator);
    try std.testing.expectEqual(Machine.aarch64, cfg.machineKind().?);
    try std.testing.expectEqual(@as(u32, 1), cfg.cpus);
    try std.testing.expectEqual(@as(?u64, null), cfg.entry);
    try std.testing.expectEqual(@as(u8, 1), cfg.uarts);
    try std.testing.expect(!cfg.rng);
    try std.testing.expectEqual(@as(usize, 0), cfg.images.len + cfg.words.len + cfg.displays.len + cfg.host_devices.len);
    try std.testing.expectEqual(@as(?u8, null), cfg.drives[0].slot);
    try std.testing.expectEqual(@as(?[]const u8, null), cfg.eths[0].mac);
}

test "mistakes in a virt config are errors" {
    // The allocator also checks that a failed parse frees what it had.
    const allocator = std.testing.allocator;
    const zeroes_8 = "0, 0, 0, 0, 0, 0, 0, 0, ";
    const zeroes_64 = zeroes_8 ++ zeroes_8 ++ zeroes_8 ++ zeroes_8 ++ zeroes_8 ++ zeroes_8 ++ zeroes_8 ++ zeroes_8;
    const host = "host0: { device_id: 16 }, ";
    const cases = [_]struct { []const u8, anyerror }{
        .{ "images: [{ file: \"a\" }]", error.MissingImageAddress },
        .{ "images: [{ addr: 1 }]", error.MissingImageFile },
        .{ "images: [{ file: \"a\", addr: 1 } { file: \"b\", addr: 2 }]", error.ExpectedCommaOrArrayEnd },
        .{ "images: [{ file: \"a\", addr: 1 }], words: [{ value: 1 }]", error.MissingWordAddress },
        .{ "words: [{ addr: 1 }]", error.MissingWordValue },
        .{ "words: [{ addr: 1, value: 0x100000000 }]", error.IntegerTooLarge },
        .{ "words: [{ addr: 1 value: 2 }]", error.ExpectedCommaOrObjectEnd },
        .{ "displays: [{ width: 8, height: 8 }]", error.MissingDisplayAddress },
        .{ "displays: [{ addr: 0x40000000, width: 8 }]", error.MissingDisplaySize },
        .{ "displays: [{ addr: 0x40000000, width: 8, height: 8, stride: 31 }]", error.InvalidDisplayStride },
        .{ "displays: [{ addr: 0x40000000, width: 8, height: 8, format: \"RGB\" }]", error.InvalidDisplayFormat },
        .{ "displays: [{ addr: 0x40000000, width: 8, height: 8, format: \"RG16\" }]", error.InvalidDisplayStride },
        .{ "drive0: { file: \"a\", slot: 32 }", error.InvalidVirtioSlot },
        .{ "rng: { slot: 32 }", error.InvalidVirtioSlot },
        .{ "displays: [{ addr: 0x40000000, width: 0x40000000, height: 1 }]", error.InvalidDisplayStride },
        .{ "displays: [{ addr: 0x40000000, width: 8, height: 8 }], memory_size: 0x100000000000", error.Overflow },
        .{ "uarts: 3", error.TooManyUarts },
        .{ "cpus: 0", error.InvalidCoreCount },
        .{ "host0: { queues: 1 }", error.MissingDeviceId },
        .{ "host0: { device_id: 16, queues: 5 }", error.InvalidQueueCount },
        .{ "host0: { device_id: 16, queue_size: 100 }", error.InvalidQueueSize },
        .{ "host0: { device_id: 16, queue_size: 2048 }", error.InvalidQueueSize },
        .{ "host0: { device_id: 16, features: \"0x10000000000000000\" }", error.Overflow },
        .{ "host0: { device_id: 16, config: [256] }", error.IntegerTooLarge },
        .{ "host0: { device_id: 16, config: [" ++ zeroes_64 ++ "0] }", error.DeviceConfigTooLarge },
        .{ "host0: { device_id: 16, slot: 32 }", error.InvalidVirtioSlot },
        .{ "displays: [{ addr: 0x40000000, width: 8, height: 8 }], " ++ host ++ host ++ host ++ host ++ host, error.TooManyHostDevices },
    };
    for (cases) |case| {
        const text, const expected = case;
        const source = try std.fmt.allocPrint(allocator, "{{ version: 1, machine: \"virt\", memory_size: 64, {s} }}", .{text});
        defer allocator.free(source);
        if (Config.parse(allocator, "c", source)) |parsed| {
            var cfg = parsed;
            cfg.deinit(allocator);
            std.debug.print("accepted: {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |err| if (err != expected) {
            std.debug.print("{s}: {t}, expected {t}\n", .{ text, err, expected });
            return error.TestUnexpectedResult;
        }
    }
}

test resolvePath {
    const allocator = std.testing.allocator;
    const absolute = try resolvePath(allocator, "/tmp/config", "/pack/rootfs.bin");
    defer allocator.free(absolute);
    try std.testing.expectEqualStrings("/pack/rootfs.bin", absolute);

    const relative = try resolvePath(allocator, "/tmp/vm/config", "rootfs.bin");
    defer allocator.free(relative);
    try std.testing.expectEqualStrings("/tmp/vm/rootfs.bin", relative);

    const sibling = try resolvePath(allocator, "pack/config", "../home.img");
    defer allocator.free(sibling);
    try std.testing.expectEqualStrings("home.img", sibling);
}

test "drive readonly defaults" {
    const source =
        \\{ version: 1, machine: "aarch64", memory_size: 64, kernel: "k",
        \\  drive0: { file: "rootfs.bin" }, drive1: { file: "../home.img" },
        \\  drive2: { file: "scratch.img", readonly: true } }
    ;
    const allocator = std.testing.allocator;
    var cfg = try Config.parse(allocator, "pack/config", source);
    defer cfg.deinit(allocator);
    try std.testing.expect(cfg.drives[0].isReadOnly(0));
    try std.testing.expect(!cfg.drives[1].isReadOnly(1));
    try std.testing.expect(cfg.drives[2].isReadOnly(2));
}

test "share options" {
    const source =
        \\{ version: 1, machine: "aarch64", memory_size: 64, kernel: "k",
        \\  fs2: { uid: 1000, gid: 1001, security_model: "mapped" },
        \\  fs1: { security_model: "none", uid: 5 }, fs0: { gid: 7 } }
    ;
    const allocator = std.testing.allocator;
    var cfg = try Config.parse(allocator, "config", source);
    defer cfg.deinit(allocator);
    try std.testing.expectEqual(SecurityModel.mapped, cfg.shares[2].security_model);
    try std.testing.expectEqual(@as(u32, 1000), cfg.shares[2].uid);
    try std.testing.expectEqual(@as(u32, 1001), cfg.shares[2].gid);
    try std.testing.expectEqual(SecurityModel.none, cfg.shares[1].security_model);
    try std.testing.expectEqual(@as(u32, 5), cfg.shares[1].uid);
    try std.testing.expectEqual(@as(u32, 0), cfg.shares[1].gid);
    try std.testing.expectEqual(SecurityModel.mapped, cfg.shares[0].security_model);
    try std.testing.expectEqual(SecurityModel.attach, cfg.shares[3].security_model);

    try std.testing.expectError(error.UnknownSecurityModel, Config.parse(allocator, "config",
        \\{ version: 1, machine: "aarch64", memory_size: 64, fs2: { security_model: "passthrough" } }
    ));
    try std.testing.expectError(error.TooManyShares, Config.parse(allocator, "config",
        \\{ version: 1, machine: "aarch64", memory_size: 64, fs9: { uid: 1 } }
    ));
}

test "share options are not part of the identity source" {
    const allocator = std.testing.allocator;
    const plain =
        \\{ version: 1, machine: "aarch64", memory_size: 64,
        \\  drive0: { file: "rootfs.bin" },
        \\}
    ;
    const with_share =
        \\{ version: 1, machine: "aarch64", memory_size: 64,
        \\  drive0: { file: "rootfs.bin" },
        \\  fs2: { uid: 1000, gid: 1000 },
        \\}
    ;
    const other_share =
        \\{ version: 1, machine: "aarch64", memory_size: 64,
        \\  drive0: { file: "rootfs.bin" },
        \\  fs2: { uid: 0, security_model: "none" },
        \\}
    ;
    const Collect = struct {
        list: *std.ArrayList(u8),
        pub fn update(self: @This(), bytes: []const u8) void {
            self.list.appendSlice(std.testing.allocator, bytes) catch unreachable;
        }
    };
    for ([_][]const u8{ plain, with_share, other_share }) |source| {
        var cfg = try Config.parse(allocator, "config", source);
        defer cfg.deinit(allocator);
        var stripped: std.ArrayList(u8) = .empty;
        defer stripped.deinit(allocator);
        cfg.hashIdentitySource(Collect{ .list = &stripped }, source);
        try std.testing.expectEqualStrings(plain, stripped.items);
    }
}
