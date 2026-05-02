const std = @import("std");

const linux = std.os.linux;

const default_target = "192.168.127.1";
const default_port = 31337;
const default_payload_len = 1200;
const default_duration_ms = 3000;
const default_drain_ms = 5000;
const default_window = 256;
const max_payload_len = 1472;
const default_tcp_chunk_len = 16 * 1024;
const default_download_bytes = 8 * 1024 * 1024;

const BenchError = error{
    InvalidArguments,
    InvalidIpv4Address,
    InvalidPayloadLength,
    ClockFailed,
    SocketFailed,
    ConnectFailed,
    SendFailed,
    RecvFailed,
    PollFailed,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len > 1 and std.mem.eql(u8, args[1], "tcp-upload")) return runTcpUpload(io, args[2..]);
    if (args.len > 1 and std.mem.eql(u8, args[1], "tcp-download")) return runTcpDownload(io, args[2..]);
    const udp_args = if (args.len > 1 and std.mem.eql(u8, args[1], "udp")) args[2..] else args[1..];
    return runUdp(io, udp_args);
}

fn runUdp(io: std.Io, args: []const []const u8) !void {
    const target_text = if (args.len > 0) args[0] else default_target;
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else default_port;
    const payload_len = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else default_payload_len;
    const duration_ms = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else default_duration_ms;
    const label = if (args.len > 4) args[4] else "net-bench";
    const window = if (args.len > 5) try std.fmt.parseInt(u64, args[5], 10) else default_window;
    const drain_ms = if (args.len > 6) try std.fmt.parseInt(u64, args[6], 10) else default_drain_ms;

    if (args.len > 7 or duration_ms == 0 or drain_ms == 0 or window == 0) return usage(io);
    if (payload_len == 0 or payload_len > max_payload_len) {
        try std.Io.File.stdout().writeStreamingAll(io, "tinyarm-net-bench: invalid payload length\n");
        return BenchError.InvalidPayloadLength;
    }

    const target_ip = try parseIpv4(target_text);
    const fd_rc = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, linux.IPPROTO.UDP);
    switch (linux.errno(fd_rc)) {
        .SUCCESS => {},
        else => return BenchError.SocketFailed,
    }
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var target_addr: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = ipv4Addr(target_ip),
    };
    const sockaddr: *const linux.sockaddr = @ptrCast(&target_addr);

    var payload: [max_payload_len]u8 = undefined;
    var recv_buf: [max_payload_len + 64]u8 = undefined;
    var result: Result = .{};

    const start_ns = try monotonicNs();
    const end_send_ns = start_ns + @as(i128, duration_ms) * std.time.ns_per_ms;
    var now_ns = start_ns;
    var seq: u64 = 0;
    var outstanding: u64 = 0;

    while (now_ns < end_send_ns) {
        var progressed = false;

        while (outstanding < window and now_ns < end_send_ns) {
            fillPayload(payload[0..payload_len], seq);
            const rc = linux.sendto(
                fd,
                payload[0..payload_len].ptr,
                payload_len,
                linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL,
                sockaddr,
                @sizeOf(linux.sockaddr.in),
            );
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    result.sent_pkts += 1;
                    result.sent_bytes += payload_len;
                    outstanding += 1;
                    seq += 1;
                    progressed = true;
                },
                .AGAIN => {
                    result.send_eagain += 1;
                    break;
                },
                .INTR => {},
                else => return BenchError.SendFailed,
            }
            now_ns = try monotonicNs();
        }

        const drained = drainReceives(fd, recv_buf[0..], &result, &outstanding) catch |err| return err;
        if (drained > 0) progressed = true;
        now_ns = try monotonicNs();
        if (!progressed) try pollSocket(fd, 1);
    }

    const finish_send_ns = try monotonicNs();
    const drain_deadline_ns = finish_send_ns + @as(i128, drain_ms) * std.time.ns_per_ms;
    while (result.recv_pkts < result.sent_pkts and (try monotonicNs()) < drain_deadline_ns) {
        const drained = drainReceives(fd, recv_buf[0..], &result, &outstanding) catch |err| return err;
        if (drained == 0) try pollSocket(fd, 2);
    }

    const duration_ns_i = finish_send_ns - start_ns;
    const duration_ns: u128 = @intCast(if (duration_ns_i <= 0) 1 else duration_ns_i);
    const sent_bytes: u128 = result.sent_bytes;
    const recv_bytes: u128 = result.recv_bytes;
    const sent_pkts: u128 = result.sent_pkts;
    const recv_pkts: u128 = result.recv_pkts;
    const tx_mbps_x100 = (sent_bytes * 800_000) / duration_ns;
    const rx_mbps_x100 = (recv_bytes * 800_000) / duration_ns;
    const tx_pps_x100 = (sent_pkts * 100_000_000_000) / duration_ns;
    const rx_pps_x100 = (recv_pkts * 100_000_000_000) / duration_ns;

    var out_buf: [1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try out.interface.print(
        "TINYARM_NET_BENCH label={s} target={s} port={d} payload={d} duration_ns={d} drain_ms={d} sent_pkts={d} recv_pkts={d} sent_bytes={d} recv_bytes={d} tx_mbps_x100={d} rx_mbps_x100={d} tx_pps_x100={d} rx_pps_x100={d} send_eagain={d} recv_eagain={d}\n",
        .{
            label,
            target_text,
            port,
            payload_len,
            duration_ns,
            drain_ms,
            result.sent_pkts,
            result.recv_pkts,
            result.sent_bytes,
            result.recv_bytes,
            tx_mbps_x100,
            rx_mbps_x100,
            tx_pps_x100,
            rx_pps_x100,
            result.send_eagain,
            result.recv_eagain,
        },
    );
    try out.flush();
}

fn runTcpUpload(io: std.Io, args: []const []const u8) !void {
    const target_text = if (args.len > 0) args[0] else default_target;
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else default_port;
    const chunk_len = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else default_tcp_chunk_len;
    const duration_ms = if (args.len > 3) try std.fmt.parseInt(u64, args[3], 10) else default_duration_ms;
    const label = if (args.len > 4) args[4] else "tcp-upload";
    if (args.len > 5 or chunk_len == 0 or chunk_len > 64 * 1024 or duration_ms == 0) return usage(io);

    const target_ip = try parseIpv4(target_text);
    const fd = try connectTcp(target_ip, port);
    defer _ = linux.close(fd);
    try sendAllBlocking(fd, "SINK\n");

    var payload: [64 * 1024]u8 = undefined;
    fillPayload(payload[0..chunk_len], 0);

    var sent_bytes: u128 = 0;
    var send_calls: u128 = 0;
    var send_eagain: u128 = 0;
    const start_ns = try monotonicNs();
    const end_ns = start_ns + @as(i128, duration_ms) * std.time.ns_per_ms;
    while ((try monotonicNs()) < end_ns) {
        const rc = linux.sendto(fd, payload[0..chunk_len].ptr, chunk_len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) break;
                sent_bytes += n;
                send_calls += 1;
            },
            .AGAIN => {
                send_eagain += 1;
                try pollFd(fd, linux.POLL.OUT, 2);
            },
            .INTR => {},
            .CONNRESET, .PIPE => break,
            else => return BenchError.SendFailed,
        }
    }
    const finish_ns = try monotonicNs();
    _ = linux.shutdown(fd, linux.SHUT.WR);

    const duration_ns_i = finish_ns - start_ns;
    const duration_ns: u128 = @intCast(if (duration_ns_i <= 0) 1 else duration_ns_i);
    const mbps_x100 = (sent_bytes * 800_000) / duration_ns;

    var out_buf: [768]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try out.interface.print(
        "TINYARM_NET_TCP_BENCH label={s} kind=upload target={s} port={d} chunk={d} duration_ns={d} bytes={d} mbps_x100={d} calls={d} send_eagain={d}\n",
        .{ label, target_text, port, chunk_len, duration_ns, sent_bytes, mbps_x100, send_calls, send_eagain },
    );
    try out.flush();
}

fn runTcpDownload(io: std.Io, args: []const []const u8) !void {
    const target_text = if (args.len > 0) args[0] else default_target;
    const port = if (args.len > 1) try std.fmt.parseInt(u16, args[1], 10) else default_port;
    const expected_bytes = if (args.len > 2) try std.fmt.parseInt(u128, args[2], 10) else default_download_bytes;
    const label = if (args.len > 3) args[3] else "tcp-download";
    if (args.len > 4 or expected_bytes == 0) return usage(io);

    const target_ip = try parseIpv4(target_text);
    const fd = try connectTcp(target_ip, port);
    defer _ = linux.close(fd);

    var request_buf: [64]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "GET {d}\n", .{expected_bytes});
    try sendAllBlocking(fd, request);

    var recv_buf: [32 * 1024]u8 = undefined;
    var recv_bytes: u128 = 0;
    var recv_calls: u128 = 0;
    var recv_eagain: u128 = 0;
    const start_ns = try monotonicNs();
    while (recv_bytes < expected_bytes) {
        const rc = linux.recvfrom(fd, recv_buf[0..].ptr, recv_buf.len, linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) break;
                recv_bytes += n;
                recv_calls += 1;
            },
            .AGAIN => {
                recv_eagain += 1;
                try pollFd(fd, linux.POLL.IN, 5);
            },
            .INTR => {},
            .CONNRESET => break,
            else => return BenchError.RecvFailed,
        }
    }
    const finish_ns = try monotonicNs();
    const duration_ns_i = finish_ns - start_ns;
    const duration_ns: u128 = @intCast(if (duration_ns_i <= 0) 1 else duration_ns_i);
    const mbps_x100 = (recv_bytes * 800_000) / duration_ns;

    var out_buf: [768]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try out.interface.print(
        "TINYARM_NET_TCP_BENCH label={s} kind=download target={s} port={d} expected_bytes={d} duration_ns={d} bytes={d} mbps_x100={d} calls={d} recv_eagain={d}\n",
        .{ label, target_text, port, expected_bytes, duration_ns, recv_bytes, mbps_x100, recv_calls, recv_eagain },
    );
    try out.flush();
}

const Result = struct {
    sent_pkts: u128 = 0,
    recv_pkts: u128 = 0,
    sent_bytes: u128 = 0,
    recv_bytes: u128 = 0,
    send_eagain: u128 = 0,
    recv_eagain: u128 = 0,
};

fn drainReceives(fd: i32, recv_buf: []u8, result: *Result, outstanding: *u64) BenchError!u64 {
    var drained: u64 = 0;
    while (true) {
        const rc = linux.recvfrom(fd, recv_buf.ptr, recv_buf.len, linux.MSG.DONTWAIT, null, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                result.recv_pkts += 1;
                result.recv_bytes += n;
                if (outstanding.* > 0) outstanding.* -= 1;
                drained += 1;
            },
            .AGAIN => {
                result.recv_eagain += 1;
                return drained;
            },
            .INTR => {},
            else => return BenchError.RecvFailed,
        }
    }
}

fn pollSocket(fd: i32, timeout_ms: i32) BenchError!void {
    return pollFd(fd, linux.POLL.IN | linux.POLL.OUT, timeout_ms);
}

fn pollFd(fd: i32, events: i16, timeout_ms: i32) BenchError!void {
    var fds = [_]linux.pollfd{.{
        .fd = fd,
        .events = events,
        .revents = 0,
    }};
    const rc = linux.poll(fds[0..].ptr, fds.len, timeout_ms);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => {},
        else => return BenchError.PollFailed,
    }
}

fn connectTcp(target_ip: [4]u8, port: u16) BenchError!i32 {
    const fd_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
    switch (linux.errno(fd_rc)) {
        .SUCCESS => {},
        else => return BenchError.SocketFailed,
    }
    const fd: i32 = @intCast(fd_rc);
    errdefer _ = linux.close(fd);

    var target_addr: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = ipv4Addr(target_ip),
    };
    while (true) {
        const rc = linux.connect(fd, &target_addr, @sizeOf(linux.sockaddr.in));
        switch (linux.errno(rc)) {
            .SUCCESS => return fd,
            .INTR => continue,
            else => return BenchError.ConnectFailed,
        }
    }
}

fn sendAllBlocking(fd: i32, bytes: []const u8) BenchError!void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const chunk = bytes[offset..];
        const rc = linux.sendto(fd, chunk.ptr, chunk.len, linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) return BenchError.SendFailed;
                offset += n;
            },
            .INTR => {},
            .CONNRESET, .PIPE => return BenchError.SendFailed,
            else => return BenchError.SendFailed,
        }
    }
}

fn monotonicNs() BenchError!i128 {
    var ts: linux.timespec = undefined;
    const rc = linux.clock_gettime(.MONOTONIC, &ts);
    switch (linux.errno(rc)) {
        .SUCCESS => return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec,
        else => return BenchError.ClockFailed,
    }
}

fn fillPayload(payload: []u8, seq: u64) void {
    for (payload, 0..) |*byte, index| {
        byte.* = @truncate(seq +% @as(u64, @intCast(index * 31)));
    }
    if (payload.len >= 8) std.mem.writeInt(u64, payload[0..8], seq, .little);
}

fn parseIpv4(text: []const u8) BenchError![4]u8 {
    var ip: [4]u8 = undefined;
    var index: usize = 0;
    var parts = std.mem.splitScalar(u8, text, '.');
    while (parts.next()) |part| {
        if (index >= ip.len or part.len == 0) return BenchError.InvalidIpv4Address;
        ip[index] = std.fmt.parseInt(u8, part, 10) catch return BenchError.InvalidIpv4Address;
        index += 1;
    }
    if (index != ip.len) return BenchError.InvalidIpv4Address;
    return ip;
}

fn ipv4Addr(ip: [4]u8) u32 {
    const value = (@as(u32, ip[0]) << 24) |
        (@as(u32, ip[1]) << 16) |
        (@as(u32, ip[2]) << 8) |
        ip[3];
    return std.mem.nativeToBig(u32, value);
}

fn usage(io: std.Io) BenchError {
    std.Io.File.stdout().writeStreamingAll(
        io,
        "usage: tinyarm-net-bench [udp] [target-ip] [port] [payload-bytes] [duration-ms] [label] [window] [drain-ms]\n       tinyarm-net-bench tcp-upload [target-ip] [port] [chunk-bytes] [duration-ms] [label]\n       tinyarm-net-bench tcp-download [target-ip] [port] [bytes] [label]\n",
    ) catch {};
    return BenchError.InvalidArguments;
}
