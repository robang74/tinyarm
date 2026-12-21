const std = @import("std");
const builtin = @import("builtin");

/// Non-blocking socket I/O for the native wsproxy backend. Linux issues raw
/// syscalls (the build does not link libc); Apple platforms must go through
/// libSystem and suppress SIGPIPE per socket via SO_NOSIGPIPE.
const sock = struct {
    const is_linux = builtin.target.os.tag == .linux;
    const sys = if (is_linux) std.os.linux else std.c;
    const dontwait: u32 = sys.MSG.DONTWAIT;
    const nosignal: u32 = if (is_linux) sys.MSG.NOSIGNAL else 0;

    const Result = struct { n: usize, errno: std.posix.E };

    fn result(rc: anytype) Result {
        const errno = std.posix.errno(rc);
        return .{ .n = if (errno == .SUCCESS) @intCast(rc) else 0, .errno = errno };
    }

    fn send(fd: std.posix.socket_t, bytes: []const u8, flags: u32) Result {
        return result(sys.sendto(fd, bytes.ptr, bytes.len, flags | nosignal, null, 0));
    }

    fn recv(fd: std.posix.socket_t, dest: []u8, flags: u32) Result {
        return result(sys.recvfrom(fd, dest.ptr, dest.len, flags, null, null));
    }

    fn disableSigpipe(fd: std.posix.socket_t) void {
        if (comptime !builtin.target.os.tag.isDarwin()) return;
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
};
const config = @import("config.zig");
const simd = @import("simd.zig");
const wasi = std.os.wasi;

pub const default_mac: [6]u8 = .{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 };

pub const SocketBackendSpec = struct {
    listen_fd: wasi.fd_t = 3,
};

pub const BackendSpec = union(enum) {
    none,
    wsproxy: []const u8,
    socket: SocketBackendSpec,
};

const default_wsproxy_endpoint = "127.0.0.1:8888";

pub const DeviceSpec = struct {
    backend: BackendSpec,
    mac: [6]u8 = default_mac,
};

pub const RuntimeConfig = struct {
    devices: []DeviceSpec,

    pub fn deinit(self: RuntimeConfig, allocator: std.mem.Allocator) void {
        allocator.free(self.devices);
    }
};

pub fn buildRuntimeConfig(
    allocator: std.mem.Allocator,
    eths: []const config.Eth,
    cli_net: ?[]const u8,
    cli_mac: ?[]const u8,
) !RuntimeConfig {
    if (cli_mac != null and cli_net == null and eths.len == 0) return error.MacRequiresNetwork;

    var devices: std.ArrayList(DeviceSpec) = .empty;
    errdefer devices.deinit(allocator);

    if (cli_net) |mode_text| {
        const backend = try parseBackendSpec(mode_text);
        if (backend != .none) {
            // -net says what the NIC is connected to, not which one it is.
            const mac = if (eths.len > 0) eths[0].mac else null;
            try devices.append(allocator, .{ .backend = backend, .mac = if (mac) |text| try parseMac(text) else default_mac });
        }
    } else {
        for (eths) |eth| {
            if (devices.items.len == config.max_eth_devices) return error.TooManyNetworkDevices;
            try devices.append(allocator, .{
                .backend = try backendFromConfigDriver(eth),
                .mac = if (eth.mac) |text| try parseMac(text) else default_mac,
            });
        }
    }

    if (cli_mac) |mac_text| {
        if (devices.items.len == 0) return error.MacRequiresNetwork;
        devices.items[0].mac = try parseMac(mac_text);
    }

    return .{ .devices = try devices.toOwnedSlice(allocator) };
}

fn backendFromConfigDriver(eth: config.Eth) !BackendSpec {
    // A NIC with nothing at the other end: the guest finds the device, what it
    // sends goes nowhere.
    if (std.mem.eql(u8, eth.driver, "none")) return .none;
    if (std.mem.eql(u8, eth.driver, "wsproxy") or std.mem.eql(u8, eth.driver, "layers-net")) {
        return .{ .wsproxy = eth.ifname orelse default_wsproxy_endpoint };
    }
    if (std.mem.eql(u8, eth.driver, "socket")) {
        if (eth.ifname) |ifname| {
            if (std.mem.eql(u8, ifname, "socket") or std.mem.startsWith(u8, ifname, "socket=")) {
                return parseBackendSpec(ifname);
            }
            return parseSocketBackendSpec(ifname);
        }
        return .{ .socket = .{} };
    }
    return error.UnsupportedNetworkDriver;
}

pub fn parseBackendSpec(text: []const u8) !BackendSpec {
    if (std.mem.eql(u8, text, "none") or std.mem.eql(u8, text, "off") or std.mem.eql(u8, text, "disabled")) {
        return .none;
    }
    if (std.mem.eql(u8, text, "wsproxy") or std.mem.eql(u8, text, "layers-net")) {
        return .{ .wsproxy = default_wsproxy_endpoint };
    }
    if (std.mem.startsWith(u8, text, "wsproxy=")) {
        const endpoint = text["wsproxy=".len..];
        if (endpoint.len == 0) return error.MissingSocketEndpoint;
        return .{ .wsproxy = endpoint };
    }
    if (std.mem.startsWith(u8, text, "layers-net=")) {
        const endpoint = text["layers-net=".len..];
        if (endpoint.len == 0) return error.MissingSocketEndpoint;
        return .{ .wsproxy = endpoint };
    }
    if (std.mem.eql(u8, text, "socket")) {
        return .{ .socket = .{} };
    }
    if (std.mem.startsWith(u8, text, "socket=")) {
        const options = text["socket=".len..];
        if (options.len == 0) return error.MissingSocketEndpoint;
        return parseSocketBackendSpec(options);
    }
    return error.UnsupportedNetworkMode;
}

fn parseSocketBackendSpec(text: []const u8) !BackendSpec {
    if (std.mem.startsWith(u8, text, "listenfd=")) {
        const fd_text = text["listenfd=".len..];
        if (fd_text.len == 0) return error.InvalidNetworkEndpoint;
        const listen_fd = std.fmt.parseInt(wasi.fd_t, fd_text, 10) catch return error.InvalidNetworkEndpoint;
        if (listen_fd < 0) return error.InvalidNetworkEndpoint;
        return .{ .socket = .{ .listen_fd = listen_fd } };
    }
    if (std.mem.startsWith(u8, text, "fd=")) {
        const fd_text = text["fd=".len..];
        if (fd_text.len == 0) return error.InvalidNetworkEndpoint;
        const listen_fd = std.fmt.parseInt(wasi.fd_t, fd_text, 10) catch return error.InvalidNetworkEndpoint;
        if (listen_fd < 0) return error.InvalidNetworkEndpoint;
        return .{ .socket = .{ .listen_fd = listen_fd } };
    }
    return error.UnsupportedNetworkMode;
}

pub fn parseMac(text: []const u8) ![6]u8 {
    var mac: [6]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, ':');
    var index: usize = 0;
    while (parts.next()) |part| {
        if (index >= mac.len or part.len != 2) return error.InvalidMacAddress;
        mac[index] = std.fmt.parseInt(u8, part, 16) catch return error.InvalidMacAddress;
        index += 1;
    }
    if (index != mac.len) return error.InvalidMacAddress;
    return mac;
}

pub fn formatMac(buffer: *[17]u8, mac: [6]u8) ![]const u8 {
    return std.fmt.bufPrint(
        buffer,
        "{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}:{x:0>2}",
        .{ mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] },
    );
}

pub const Backend = union(enum) {
    none,
    wsproxy: WsProxyBackend,
    socket: SocketBackend,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, spec: DeviceSpec) !Backend {
        return switch (spec.backend) {
            .none => .none,
            .wsproxy => |endpoint| .{ .wsproxy = try WsProxyBackend.connect(allocator, io, endpoint, spec.mac) },
            .socket => |socket| .{ .socket = try SocketBackend.open(socket) },
        };
    }

    pub fn deinit(self: *Backend, allocator: std.mem.Allocator, io: std.Io) void {
        switch (self.*) {
            .none => {},
            .wsproxy => |*wsproxy| wsproxy.deinit(allocator, io),
            .socket => |*socket| socket.deinit(allocator),
        }
        self.* = .none;
    }

    pub fn sendPacket(self: *Backend, allocator: std.mem.Allocator, packet: []const u8) !void {
        switch (self.*) {
            .none => {},
            .wsproxy => |*wsproxy| try wsproxy.sendPacket(allocator, packet),
            .socket => |*socket| try socket.sendPacket(allocator, packet),
        }
    }

    /// The next received packet, in the backend's buffer: valid until the
    /// next pollPacket or flush.
    pub fn pollPacket(self: *Backend, allocator: std.mem.Allocator) !?[]const u8 {
        return switch (self.*) {
            .none => null,
            .wsproxy => |*wsproxy| try wsproxy.pollPacket(allocator),
            .socket => |*socket| try socket.pollPacket(allocator),
        };
    }

    /// For an idle wait (hostwake.zig): the socket and the events that need
    /// attention. Input only matters when the guest has receive buffers
    /// (`rx_room`); otherwise readable data would end every wait, unread.
    pub fn idlePollFd(self: *Backend, rx_room: bool) ?std.posix.pollfd {
        return switch (self.*) {
            .wsproxy => |*wsproxy| wsproxy.idlePollFd(rx_room),
            else => null,
        };
    }

    /// A whole packet already read from the socket, waiting for the guest.
    pub fn hasQueuedPacket(self: *const Backend) bool {
        return switch (self.*) {
            .wsproxy => |*wsproxy| wsproxy.hasQueuedPacket(),
            else => false,
        };
    }

    pub fn flush(self: *Backend) !void {
        switch (self.*) {
            .none => {},
            .wsproxy => |*wsproxy| try wsproxy.flushPendingWrites(),
            .socket => |*socket| try socket.flushPendingWrites(),
        }
    }
};

pub const SocketBackend = struct {
    listen_fd: wasi.fd_t,
    fd: ?wasi.fd_t = null,
    rx_raw: std.ArrayList(u8) = .empty,
    /// Bytes of rx_raw already taken (compactRx).
    rx_head: usize = 0,
    tx_pending: std.ArrayList(u8) = .empty,

    const max_packet_size = 64 * 1024;
    const max_rx_raw_size = 1024 * 1024;
    const max_tx_pending_size = 16 * 1024 * 1024;

    pub fn open(spec: SocketBackendSpec) !SocketBackend {
        if (builtin.target.os.tag != .wasi) return error.UnsupportedNetworkMode;
        return .{ .listen_fd = spec.listen_fd };
    }

    fn deinit(self: *SocketBackend, allocator: std.mem.Allocator) void {
        self.closeConnection();
        self.rx_raw.deinit(allocator);
        self.tx_pending.deinit(allocator);
    }

    fn sendPacket(self: *SocketBackend, allocator: std.mem.Allocator, packet: []const u8) !void {
        if (packet.len > max_packet_size) return error.PacketTooLarge;
        try self.flushPendingWrites();
        if (!try self.ensureAccepted()) return error.WouldBlock;

        const frame_len = 4 + packet.len;
        if (self.tx_pending.items.len + frame_len > max_tx_pending_size) return error.WouldBlock;

        const frame = try allocator.alloc(u8, frame_len);
        defer allocator.free(frame);
        std.mem.writeInt(u32, frame[0..4], @intCast(packet.len), .big);
        @memcpy(frame[4..], packet);
        try self.tx_pending.appendSlice(allocator, frame);
        try self.flushPendingWrites();
    }

    fn pollPacket(self: *SocketBackend, allocator: std.mem.Allocator) !?[]const u8 {
        compactRx(&self.rx_raw, &self.rx_head);
        try self.flushPendingWrites();
        if (try self.takeQueuedPacket()) |packet| return packet;
        if (!try self.ensureAccepted()) return null;

        var tmp: [4096]u8 = undefined;
        var reads: usize = 0;
        while (reads < 32) : (reads += 1) {
            const n = try self.readSome(&tmp);
            if (n == 0) break;
            if (self.rx_raw.items.len + n > max_rx_raw_size) return error.PacketTooLarge;
            try self.rx_raw.appendSlice(allocator, tmp[0..n]);
            if (try self.takeQueuedPacket()) |packet| return packet;
        }

        return null;
    }

    fn takeQueuedPacket(self: *SocketBackend) !?[]const u8 {
        return takeRxPacket(&self.rx_raw, &self.rx_head, max_packet_size);
    }

    fn ensureAccepted(self: *SocketBackend) !bool {
        if (self.fd != null) return true;
        if (builtin.target.os.tag != .wasi) return error.UnsupportedNetworkMode;

        var accepted_fd: wasi.fd_t = -1;
        const errno = wasi.sock_accept(self.listen_fd, .{ .NONBLOCK = true }, &accepted_fd);
        switch (errno) {
            .SUCCESS => {
                self.fd = accepted_fd;
                return true;
            },
            .AGAIN, .INTR => return false,
            else => return error.NetworkSocketFailed,
        }
    }

    fn flushPendingWrites(self: *SocketBackend) !void {
        if (self.tx_pending.items.len == 0) return;
        if (!try self.ensureAccepted()) return;

        while (self.tx_pending.items.len > 0) {
            const n = try self.writeSome(self.tx_pending.items);
            if (n == 0) return;
            self.discardTx(n);
        }
    }

    fn readSome(self: *SocketBackend, dest: []u8) !usize {
        if (dest.len == 0) return 0;
        const fd = self.fd orelse return 0;
        if (builtin.target.os.tag != .wasi) return error.UnsupportedNetworkMode;

        var iovs = [_]wasi.iovec_t{.{ .base = dest.ptr, .len = dest.len }};
        var nread: usize = 0;
        const errno = wasi.fd_read(fd, iovs[0..].ptr, iovs.len, &nread);
        switch (errno) {
            .SUCCESS => {
                if (nread == 0) self.closeConnection();
                return nread;
            },
            .AGAIN, .INTR => return 0,
            .CONNRESET, .PIPE, .NOTCONN => {
                self.closeConnection();
                return 0;
            },
            else => {
                self.closeConnection();
                return error.NetworkSocketFailed;
            },
        }
    }

    fn writeSome(self: *SocketBackend, bytes: []const u8) !usize {
        if (bytes.len == 0) return 0;
        const fd = self.fd orelse return 0;
        if (builtin.target.os.tag != .wasi) return error.UnsupportedNetworkMode;

        const iovs = [_]wasi.ciovec_t{.{ .base = bytes.ptr, .len = bytes.len }};
        var nwritten: usize = 0;
        const errno = wasi.fd_write(fd, iovs[0..].ptr, iovs.len, &nwritten);
        switch (errno) {
            .SUCCESS => {
                if (nwritten == 0) self.closeConnection();
                return nwritten;
            },
            .AGAIN, .INTR => return 0,
            .CONNRESET, .PIPE, .NOTCONN => {
                self.closeConnection();
                return 0;
            },
            else => {
                self.closeConnection();
                return error.NetworkSocketFailed;
            },
        }
    }

    fn closeConnection(self: *SocketBackend) void {
        const fd = self.fd orelse return;
        if (builtin.target.os.tag == .wasi) {
            _ = wasi.fd_close(fd);
        }
        self.fd = null;
        self.rx_raw.shrinkRetainingCapacity(0);
        self.rx_head = 0;
    }

    fn discardTx(self: *SocketBackend, count: usize) void {
        std.mem.copyForwards(u8, self.tx_pending.items[0..], self.tx_pending.items[count..]);
        self.tx_pending.shrinkRetainingCapacity(self.tx_pending.items.len - count);
    }
};

/// Drops a consumed prefix of a receive buffer: all of it once everything
/// was read, or once it passes 64 KiB (rather than moving the rest down after
/// every packet, which costs the whole buffer per packet).
fn compactRx(buf: *std.ArrayList(u8), head: *usize) void {
    if (head.* == 0) return;
    if (head.* == buf.items.len) {
        buf.shrinkRetainingCapacity(0);
        head.* = 0;
    } else if (head.* >= 64 * 1024) {
        std.mem.copyForwards(u8, buf.items[0..], buf.items[head.*..]);
        buf.shrinkRetainingCapacity(buf.items.len - head.*);
        head.* = 0;
    }
}

/// The next length-prefixed packet in `buf` past `head`, in place (valid
/// until the buffer next changes); `head` moves past it.
fn takeRxPacket(buf: *std.ArrayList(u8), head: *usize, max_size: usize) !?[]const u8 {
    const pending = buf.items[head.*..];
    if (pending.len < 4) return null;
    const packet_len = std.mem.readInt(u32, pending[0..4], .big);
    if (packet_len > max_size) return error.PacketTooLarge;
    if (pending.len < 4 + packet_len) return null;
    head.* += 4 + packet_len;
    return pending[4..][0..packet_len];
}

pub const WsProxyBackend = struct {
    stream: std.Io.net.Stream,
    connected: bool = true,
    ws_rx_raw: std.ArrayList(u8) = .empty,
    qemu_rx: std.ArrayList(u8) = .empty,
    /// Bytes of qemu_rx already taken (compactRx).
    qemu_rx_head: usize = 0,
    ws_tx_pending: std.ArrayList(u8) = .empty,
    mask_counter: u32 = 0x6d2b_79f5,

    const max_packet_size = 64 * 1024;
    const max_ws_frame_size = 1024 * 1024;
    const max_tx_pending_size = 16 * 1024 * 1024;
    const websocket_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, endpoint: []const u8, mac: [6]u8) !WsProxyBackend {
        if (builtin.target.os.tag == .wasi) return error.UnsupportedNetworkMode;
        const host = endpointHost(endpoint);
        var address = try parseSocketEndpoint(host);
        var backend = WsProxyBackend{ .stream = try std.Io.net.IpAddress.connect(&address, io, .{
            .mode = .stream,
        }) };
        errdefer backend.stream.close(io);
        sock.disableSigpipe(backend.stream.socket.handle);

        var mac_buf: [17]u8 = undefined;
        const mac_text = try formatMac(&mac_buf, mac);
        try backend.websocketHandshake(allocator, host, mac_text);
        return backend;
    }

    fn deinit(self: *WsProxyBackend, allocator: std.mem.Allocator, io: std.Io) void {
        self.ws_rx_raw.deinit(allocator);
        self.qemu_rx.deinit(allocator);
        self.ws_tx_pending.deinit(allocator);
        if (self.connected) self.stream.close(io);
        self.connected = false;
    }

    fn sendPacket(self: *WsProxyBackend, allocator: std.mem.Allocator, packet: []const u8) !void {
        if (!self.connected) return;
        if (packet.len > max_packet_size) return error.PacketTooLarge;

        const payload_len = packet.len + 4;
        const header_len: usize = if (payload_len < 126) 6 else if (payload_len <= 0xffff) 8 else 14;
        const frame = try allocator.alloc(u8, header_len + payload_len);
        defer allocator.free(frame);

        var header_offset: usize = 0;
        frame[header_offset] = 0x82;
        header_offset += 1;
        if (payload_len < 126) {
            frame[header_offset] = 0x80 | @as(u8, @intCast(payload_len));
            header_offset += 1;
        } else if (payload_len <= 0xffff) {
            frame[header_offset] = 0x80 | 126;
            header_offset += 1;
            std.mem.writeInt(u16, frame[header_offset..][0..2], @intCast(payload_len), .big);
            header_offset += 2;
        } else {
            frame[header_offset] = 0x80 | 127;
            header_offset += 1;
            std.mem.writeInt(u64, frame[header_offset..][0..8], @intCast(payload_len), .big);
            header_offset += 8;
        }

        const mask_key = self.nextMask();
        @memcpy(frame[header_offset..][0..4], &mask_key);
        header_offset += 4;

        const payload = frame[header_offset..];
        std.mem.writeInt(u32, payload[0..4], @intCast(packet.len), .big);
        @memcpy(payload[4..], packet);
        simd.xorMask4(payload, mask_key, 0);
        try self.queueFrame(allocator, frame);
    }

    fn pollPacket(self: *WsProxyBackend, allocator: std.mem.Allocator) !?[]const u8 {
        if (!self.connected) return null;
        compactRx(&self.qemu_rx, &self.qemu_rx_head);
        try self.flushPendingWrites();
        if (try self.takeQueuedPacket()) |packet| return packet;

        var tmp: [4096]u8 = undefined;
        while (self.readable()) {
            const n = try self.readSome(&tmp);
            if (n == 0) break;
            try self.ws_rx_raw.appendSlice(allocator, tmp[0..n]);
            try self.drainWebSocketFrames(allocator);
            if (try self.takeQueuedPacket()) |packet| return packet;
        }

        return null;
    }

    fn idlePollFd(self: *WsProxyBackend, rx_room: bool) ?std.posix.pollfd {
        if (!self.connected) return null;
        var events: i16 = 0;
        if (rx_room) events |= std.posix.POLL.IN;
        if (self.ws_tx_pending.items.len > 0) events |= std.posix.POLL.OUT;
        if (events == 0) return null;
        return .{ .fd = self.stream.socket.handle, .events = events, .revents = 0 };
    }

    fn hasQueuedPacket(self: *const WsProxyBackend) bool {
        const pending = self.qemu_rx.items[self.qemu_rx_head..];
        if (pending.len < 4) return false;
        const packet_len = std.mem.readInt(u32, pending[0..4], .big);
        return pending.len >= 4 + @as(usize, packet_len);
    }

    fn takeQueuedPacket(self: *WsProxyBackend) !?[]const u8 {
        return takeRxPacket(&self.qemu_rx, &self.qemu_rx_head, max_packet_size);
    }

    fn websocketHandshake(self: *WsProxyBackend, allocator: std.mem.Allocator, host: []const u8, mac_text: []const u8) !void {
        const nonce = [16]u8{ 0x74, 0x65, 0x6d, 0x75, 0x2d, 0x7a, 0x69, 0x67, 0x2d, 0x77, 0x73, 0x70, 0x72, 0x6f, 0x78, 0x79 };
        var key_buf: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &nonce);
        var accept_buf: [28]u8 = undefined;
        const expected_accept = websocketAccept(&accept_buf, key);

        const request = try allocator.print(
            "GET /join/{s} HTTP/1.1\r\nHost: {s}\r\nOrigin: http://{s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ mac_text, host, host, key },
        );
        defer allocator.free(request);
        try self.writeBlocking(request);

        var response: std.ArrayList(u8) = .empty;
        defer response.deinit(allocator);
        var tmp: [1024]u8 = undefined;
        while (std.mem.indexOf(u8, response.items, "\r\n\r\n") == null) {
            if (response.items.len >= 8192) return error.WebSocketUpgradeFailed;
            if (!try self.waitReadable(5000)) return error.NetworkBackendTimeout;
            const n = try self.readBlockingSome(&tmp);
            if (n == 0) return error.WebSocketUpgradeFailed;
            try response.appendSlice(allocator, tmp[0..n]);
        }
        if (std.mem.indexOf(u8, response.items, " 101 ") == null or
            std.mem.indexOf(u8, response.items, expected_accept) == null)
        {
            return error.WebSocketUpgradeFailed;
        }
    }

    fn drainWebSocketFrames(self: *WsProxyBackend, allocator: std.mem.Allocator) !void {
        var offset: usize = 0;
        while (self.ws_rx_raw.items.len - offset >= 2) {
            const data = self.ws_rx_raw.items[offset..];
            const b0 = data[0];
            const b1 = data[1];
            const opcode = b0 & 0x0f;
            const masked = (b1 & 0x80) != 0;
            var payload_len: usize = b1 & 0x7f;
            var header_len: usize = 2;
            if (payload_len == 126) {
                if (data.len < header_len + 2) break;
                payload_len = std.mem.readInt(u16, data[header_len..][0..2], .big);
                header_len += 2;
            } else if (payload_len == 127) {
                if (data.len < header_len + 8) break;
                const wide_len = std.mem.readInt(u64, data[header_len..][0..8], .big);
                if (wide_len > max_ws_frame_size) return error.PacketTooLarge;
                payload_len = @intCast(wide_len);
                header_len += 8;
            }
            if (payload_len > max_ws_frame_size) return error.PacketTooLarge;
            const mask_offset = header_len;
            if (masked) header_len += 4;
            if (data.len < header_len + payload_len) break;

            const payload = data[header_len..][0..payload_len];
            switch (opcode) {
                0x0, 0x1, 0x2 => {
                    if (masked) {
                        const mask = data[mask_offset..][0..4];
                        const start = self.qemu_rx.items.len;
                        try self.qemu_rx.appendSlice(allocator, payload);
                        simd.xorMask4(self.qemu_rx.items[start..], mask.*, 0);
                    } else {
                        try self.qemu_rx.appendSlice(allocator, payload);
                    }
                },
                0x8 => self.connected = false,
                0x9 => try self.sendControlFrame(allocator, 0x0a, payload),
                else => {},
            }
            offset += header_len + payload_len;
        }

        if (offset > 0) {
            std.mem.copyForwards(u8, self.ws_rx_raw.items[0..], self.ws_rx_raw.items[offset..]);
            try self.ws_rx_raw.resize(allocator, self.ws_rx_raw.items.len - offset);
        }
    }

    fn sendControlFrame(self: *WsProxyBackend, allocator: std.mem.Allocator, opcode: u8, payload: []const u8) !void {
        if (payload.len > 125) return;
        const frame = try allocator.alloc(u8, 2 + 4 + payload.len);
        defer allocator.free(frame);
        frame[0] = 0x80 | opcode;
        frame[1] = 0x80 | @as(u8, @intCast(payload.len));
        const mask_key = self.nextMask();
        @memcpy(frame[2..6], &mask_key);
        @memcpy(frame[6..], payload);
        simd.xorMask4(frame[6..], mask_key, 0);
        try self.queueFrame(allocator, frame);
    }

    fn nextMask(self: *WsProxyBackend) [4]u8 {
        self.mask_counter +%= 0x9e37_79b9;
        var x = self.mask_counter;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        var out: [4]u8 = undefined;
        std.mem.writeInt(u32, &out, x, .big);
        return out;
    }

    fn queueFrame(self: *WsProxyBackend, allocator: std.mem.Allocator, frame: []const u8) !void {
        try self.flushPendingWrites();
        if (self.ws_tx_pending.items.len + frame.len > max_tx_pending_size) return error.WouldBlock;
        try self.ws_tx_pending.appendSlice(allocator, frame);
        try self.flushPendingWrites();
    }

    fn flushPendingWrites(self: *WsProxyBackend) !void {
        if (builtin.target.os.tag == .wasi) {
            return error.UnsupportedNetworkMode;
        }
        while (self.connected and self.ws_tx_pending.items.len > 0) {
            const pending = self.ws_tx_pending.items;
            const rc = sock.send(self.stream.socket.handle, pending, sock.dontwait);
            switch (rc.errno) {
                .SUCCESS => {
                    const n = rc.n;
                    if (n == 0) return error.WouldBlock;
                    self.discardTx(n);
                },
                .AGAIN => return,
                .INTR => {},
                .CONNRESET, .PIPE => {
                    self.connected = false;
                    return;
                },
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }

    fn discardTx(self: *WsProxyBackend, count: usize) void {
        std.mem.copyForwards(u8, self.ws_tx_pending.items[0..], self.ws_tx_pending.items[count..]);
        self.ws_tx_pending.shrinkRetainingCapacity(self.ws_tx_pending.items.len - count);
    }

    fn readable(self: WsProxyBackend) bool {
        if (builtin.target.os.tag == .wasi) return false;
        var fds = [_]std.posix.pollfd{.{
            .fd = self.stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const count = std.posix.poll(&fds, 0) catch return false;
        return count > 0 and (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0;
    }

    fn waitReadable(self: WsProxyBackend, timeout_ms: i32) !bool {
        if (builtin.target.os.tag == .wasi) {
            return error.UnsupportedNetworkMode;
        }
        var fds = [_]std.posix.pollfd{.{
            .fd = self.stream.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const count = try std.posix.poll(&fds, timeout_ms);
        return count > 0 and (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR)) != 0;
    }

    fn readSome(self: *WsProxyBackend, dest: []u8) !usize {
        if (dest.len == 0) return 0;
        if (builtin.target.os.tag == .wasi) {
            return error.UnsupportedNetworkMode;
        }
        const rc = sock.recv(self.stream.socket.handle, dest, sock.dontwait);
        switch (rc.errno) {
            .SUCCESS => {
                const n = rc.n;
                if (n == 0) {
                    self.connected = false;
                    return 0;
                }
                return n;
            },
            .AGAIN => return 0,
            .INTR => return 0,
            .CONNRESET, .PIPE => {
                self.connected = false;
                return 0;
            },
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }

    fn readBlockingSome(self: *WsProxyBackend, dest: []u8) !usize {
        if (dest.len == 0) return 0;
        if (builtin.target.os.tag == .wasi) {
            return error.UnsupportedNetworkMode;
        }
        const rc = sock.recv(self.stream.socket.handle, dest, 0);
        switch (rc.errno) {
            .SUCCESS => {
                const n = rc.n;
                if (n == 0) self.connected = false;
                return n;
            },
            .INTR => return 0,
            .CONNRESET, .PIPE => {
                self.connected = false;
                return 0;
            },
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }

    fn writeAll(self: *WsProxyBackend, bytes: []const u8) !void {
        if (builtin.target.os.tag == .wasi) {
            return error.UnsupportedNetworkMode;
        }
        var offset: usize = 0;
        while (offset < bytes.len) {
            const chunk = bytes[offset..];
            const rc = sock.send(self.stream.socket.handle, chunk, sock.dontwait);
            switch (rc.errno) {
                .SUCCESS => {
                    const n = rc.n;
                    if (n == 0) return error.WouldBlock;
                    offset += n;
                },
                .AGAIN => return error.WouldBlock,
                .INTR => {},
                .CONNRESET, .PIPE => {
                    self.connected = false;
                    return;
                },
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }

    fn writeBlocking(self: *WsProxyBackend, bytes: []const u8) !void {
        if (builtin.target.os.tag == .wasi) {
            return error.UnsupportedNetworkMode;
        }
        var offset: usize = 0;
        while (offset < bytes.len) {
            const chunk = bytes[offset..];
            const rc = sock.send(self.stream.socket.handle, chunk, 0);
            switch (rc.errno) {
                .SUCCESS => {
                    const n = rc.n;
                    if (n == 0) return error.WouldBlock;
                    offset += n;
                },
                .INTR => {},
                .CONNRESET, .PIPE => {
                    self.connected = false;
                    return;
                },
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }
};

pub fn parseSocketEndpoint(endpoint: []const u8) !std.Io.net.IpAddress {
    if (std.mem.startsWith(u8, endpoint, "localhost:")) {
        const port = try std.fmt.parseInt(u16, endpoint["localhost:".len..], 10);
        return .{ .ip4 = std.Io.net.Ip4Address.loopback(port) };
    }
    if (std.mem.startsWith(u8, endpoint, "127.0.0.1:") or
        std.mem.startsWith(u8, endpoint, "0.0.0.0:") or
        (endpoint.len > 0 and endpoint[0] == '['))
    {
        return std.Io.net.IpAddress.parseLiteral(endpoint) catch return error.InvalidNetworkEndpoint;
    }
    return error.InvalidNetworkEndpoint;
}

fn endpointHost(endpoint: []const u8) []const u8 {
    const without_scheme = if (std.mem.startsWith(u8, endpoint, "ws://"))
        endpoint["ws://".len..]
    else if (std.mem.startsWith(u8, endpoint, "http://"))
        endpoint["http://".len..]
    else
        endpoint;
    if (std.mem.indexOfScalar(u8, without_scheme, '/')) |slash| return without_scheme[0..slash];
    return without_scheme;
}

fn websocketAccept(buffer: *[28]u8, key: []const u8) []const u8 {
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(key);
    sha1.update(WsProxyBackend.websocket_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha1.final(&digest);
    return std.base64.standard.Encoder.encode(buffer, &digest);
}

test "parse network CLI modes" {
    try std.testing.expectEqual(BackendSpec.none, try parseBackendSpec("none"));
    const wsproxy = try parseBackendSpec("wsproxy=127.0.0.1:8888");
    try std.testing.expect(wsproxy == .wsproxy);
    try std.testing.expectEqualStrings("127.0.0.1:8888", wsproxy.wsproxy);
    const socket = try parseBackendSpec("socket=listenfd=4");
    try std.testing.expect(socket == .socket);
    try std.testing.expectEqual(@as(wasi.fd_t, 4), socket.socket.listen_fd);
    const socket_default = try parseBackendSpec("socket");
    try std.testing.expect(socket_default == .socket);
    try std.testing.expectEqual(@as(wasi.fd_t, 3), socket_default.socket.listen_fd);
    try std.testing.expectError(error.UnsupportedNetworkMode, parseBackendSpec("user"));
    try std.testing.expectError(error.UnsupportedNetworkMode, parseBackendSpec("slirp"));
    try std.testing.expectError(error.UnsupportedNetworkMode, parseBackendSpec("c2w"));
    try std.testing.expectError(error.UnsupportedNetworkMode, parseBackendSpec("socket=127.0.0.1:1234"));
}

test "parse mac address" {
    try std.testing.expectEqualSlices(u8, &default_mac, &(try parseMac("02:00:00:00:00:01")));
    try std.testing.expectError(error.InvalidMacAddress, parseMac("02:00:00:00:01"));
}

test "format mac address" {
    var buffer: [17]u8 = undefined;
    try std.testing.expectEqualStrings(
        "02:00:00:00:00:0a",
        try formatMac(&buffer, .{ 0x02, 0, 0, 0, 0, 0x0a }),
    );
}

test "network runtime config combines config and CLI" {
    const allocator = std.testing.allocator;
    const eths = [_]config.Eth{.{ .driver = "wsproxy", .ifname = "127.0.0.1:8888" }};
    const runtime = try buildRuntimeConfig(allocator, &eths, "wsproxy=127.0.0.1:2222", "02:00:00:00:00:02");
    defer runtime.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), runtime.devices.len);
    try std.testing.expect(runtime.devices[0].backend == .wsproxy);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0, 0, 0, 0, 2 }, &runtime.devices[0].mac);
}

test "-net keeps the address the config gives the NIC" {
    const allocator = std.testing.allocator;
    const eths = [_]config.Eth{.{ .driver = "none", .mac = "52:54:00:12:34:56" }};
    const from_config = try buildRuntimeConfig(allocator, &eths, "wsproxy", null);
    defer from_config.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &.{ 0x52, 0x54, 0, 0x12, 0x34, 0x56 }, &from_config.devices[0].mac);
    const from_cli = try buildRuntimeConfig(allocator, &eths, "wsproxy", "02:00:00:00:00:03");
    defer from_cli.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0, 0, 0, 0, 3 }, &from_cli.devices[0].mac);
}

test "network runtime config supports WASI socket listenfd" {
    const allocator = std.testing.allocator;
    const runtime = try buildRuntimeConfig(allocator, &.{}, "socket=listenfd=4", "02:00:00:00:00:03");
    defer runtime.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), runtime.devices.len);
    try std.testing.expect(runtime.devices[0].backend == .socket);
    try std.testing.expectEqual(@as(wasi.fd_t, 4), runtime.devices[0].backend.socket.listen_fd);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 0, 0, 0, 0, 3 }, &runtime.devices[0].mac);
}

test "socket backend decodes framed packets" {
    const allocator = std.testing.allocator;
    var backend = SocketBackend{ .listen_fd = 4 };
    defer backend.deinit(allocator);

    var frame: [9]u8 = undefined;
    std.mem.writeInt(u32, frame[0..4], 5, .big);
    @memcpy(frame[4..], "hello");
    try backend.rx_raw.appendSlice(allocator, &frame);

    const packet = try backend.takeQueuedPacket() orelse return error.ExpectedPacket;
    try std.testing.expectEqualStrings("hello", packet);
    compactRx(&backend.rx_raw, &backend.rx_head);
    try std.testing.expectEqual(@as(usize, 0), backend.rx_raw.items.len);
}
