//! Shared wire contract + libc syscall wrappers.
//! Zig 0.17.x: std.posix has no socket/net helpers anymore, so all networking,
//! time and memory calls go straight through libc via @cImport.
const std = @import("std");

/// Zig 0.17 removed @cImport: the "c" module is produced by `b.addTranslateC`
/// over src/c_host.h or src/c_client.h depending on the binary.
pub const c = @import("c");

// ---------------------------------------------------------------- constants

pub const MAGIC: u32 = 0x3158_554C; // "LUX1"
pub const WIRE_VERSION: u8 = 1;

/// Datagram cap: keeps every packet inside a 1280-byte tunnel MTU
/// (WireGuard/Tailscale) so nothing ever fragments.
pub const MAX_PKT: usize = 1200;
pub const VIDEO_HDR_LEN: usize = 40;
pub const MAX_PAYLOAD: usize = MAX_PKT - VIDEO_HDR_LEN; // 1160

pub const FEC_GROUP: u16 = 4; // data packets per parity packet
pub const DEFAULT_VIDEO_PORT: u16 = 47999;
pub const DEFAULT_INPUT_PORT: u16 = 47998;

pub const Kind = struct {
    pub const video: u8 = 0;
    pub const parity: u8 = 1;
    pub const idr_req: u8 = 2;
    pub const input: u8 = 3;
    pub const hello: u8 = 4;
};

pub const Flags = struct {
    pub const keyframe: u16 = 1 << 0;
    pub const end_of_frame: u16 = 1 << 1;
    pub const parity: u16 = 1 << 2;
};

pub const Evt = struct {
    pub const key: u16 = 0;
    pub const rel: u16 = 1;
    pub const btn: u16 = 2;
    pub const scroll: u16 = 3;
    pub const abs: u16 = 4;
};

// ------------------------------------------------------------------ headers

/// 40 bytes on x86-64 (4+1+1+2+4+4+8+4+2+2+2+2+2 = 38 -> padded to 40).
pub const VideoHdr = extern struct {
    magic: u32 = MAGIC,
    version: u8 = WIRE_VERSION,
    kind: u8 = Kind.video,
    flags: u16 = 0,
    seq: u32 = 0,
    frame: u32 = 0,
    ts_us: u64 = 0,
    frame_bytes: u32 = 0,
    pkt_count: u16 = 0,
    pkt_index: u16 = 0,
    payload_len: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
};

/// 32 bytes (28 -> padded to 32).
pub const InputHdr = extern struct {
    magic: u32 = MAGIC,
    version: u8 = WIRE_VERSION,
    kind: u8 = Kind.input,
    evt: u16 = 0,
    code: u16 = 0,
    _pad: u16 = 0,
    value: i32 = 0,
    seq: u32 = 0,
    ts_us: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(VideoHdr) == VIDEO_HDR_LEN);
    std.debug.assert(@sizeOf(InputHdr) == 32);
    std.debug.assert(@sizeOf(VideoHdr) + MAX_PAYLOAD == MAX_PKT);
}

// ------------------------------------------------------------------ helpers

pub fn nowUs() u64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.tv_sec)) *% 1_000_000 +% @as(u64, @intCast(ts.tv_nsec)) / 1000;
}

pub fn sleepUs(us: u64) void {
    var ts = c.struct_timespec{
        .tv_sec = @intCast(us / 1_000_000),
        .tv_nsec = @intCast((us % 1_000_000) * 1000),
    };
    _ = c.nanosleep(&ts, null);
}

pub fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("[lux] " ++ fmt ++ "\n", args);
}

pub fn errnoStr() []const u8 {
    const e = c.strerror(c.__errno_location().*);
    if (e == null) return "?";
    return std.mem.span(e);
}

/// Parses "a.b.c.d:port" (port optional, default `def_port`).
pub fn parseAddr(spec: []const u8, def_port: u16) !c.struct_sockaddr_in {
    var host_buf: [64]u8 = undefined;
    var host: []const u8 = spec;
    var port: u16 = def_port;
    if (std.mem.lastIndexOfScalar(u8, spec, ':')) |i| {
        host = spec[0..i];
        port = try std.fmt.parseInt(u16, spec[i + 1 ..], 10);
    }
    if (host.len >= host_buf.len) return error.AddressTooLong;
    @memcpy(host_buf[0..host.len], host);
    host_buf[host.len] = 0;

    var sa: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
    sa.sin_family = c.AF_INET;
    sa.sin_port = c.htons(port);
    if (c.inet_pton(c.AF_INET, @ptrCast(&host_buf), &sa.sin_addr) != 1) return error.BadAddress;
    return sa;
}

pub const Udp = struct {
    fd: c_int = -1,

    pub fn open() !Udp {
        const fd = c.socket(c.AF_INET, c.SOCK_DGRAM, 0);
        if (fd < 0) return error.SocketFailed;
        return .{ .fd = fd };
    }

    pub fn bind(self: Udp, port: u16) !void {
        var sa: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
        sa.sin_family = c.AF_INET;
        sa.sin_port = c.htons(port);
        sa.sin_addr.s_addr = c.htonl(c.INADDR_ANY);
        if (c.bind(self.fd, @ptrCast(&sa), @sizeOf(c.struct_sockaddr_in)) != 0) return error.BindFailed;
    }

    pub fn setRcvBuf(self: Udp, bytes: c_int) void {
        var v: c_int = bytes;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_RCVBUF, &v, @sizeOf(c_int));
    }

    pub fn setSndBuf(self: Udp, bytes: c_int) void {
        var v: c_int = bytes;
        _ = c.setsockopt(self.fd, c.SOL_SOCKET, c.SO_SNDBUF, &v, @sizeOf(c_int));
    }

    pub fn connectTo(self: Udp, dest: *const c.struct_sockaddr_in) !void {
        if (c.connect(self.fd, @ptrCast(dest), @sizeOf(c.struct_sockaddr_in)) != 0) return error.ConnectFailed;
    }

    pub fn send(self: Udp, buf: []const u8) !usize {
        const n = c.send(self.fd, buf.ptr, buf.len, 0);
        if (n < 0) return error.SendFailed;
        return @intCast(n);
    }

    pub fn sendTo(self: Udp, buf: []const u8, dest: *const c.struct_sockaddr_in) !usize {
        const n = c.sendto(self.fd, buf.ptr, buf.len, 0, @ptrCast(dest), @sizeOf(c.struct_sockaddr_in));
        if (n < 0) return error.SendFailed;
        return @intCast(n);
    }

    pub fn recv(self: Udp, buf: []u8) !usize {
        const n = c.recv(self.fd, buf.ptr, buf.len, 0);
        if (n < 0) return error.RecvFailed;
        return @intCast(n);
    }

    /// Returns 0 on timeout, packet length otherwise.
    pub fn recvTimeout(self: Udp, buf: []u8, timeout_ms: i32) !usize {
        var pfd = c.struct_pollfd{ .fd = self.fd, .events = c.POLLIN, .revents = 0 };
        const r = c.poll(&pfd, 1, timeout_ms);
        if (r < 0) return error.PollFailed;
        if (r == 0) return 0;
        if ((pfd.revents & c.POLLIN) == 0) return 0;
        return self.recv(buf);
    }

    pub fn close(self: Udp) void {
        if (self.fd >= 0) _ = c.close(self.fd);
    }
};

/// Writes the header + payload of one video packet into `out` (len <= MAX_PKT).
pub fn packVideo(out: []u8, hdr: VideoHdr, payload: []const u8) []u8 {
    var h = hdr;
    h.payload_len = @intCast(payload.len);
    @memcpy(out[0..VIDEO_HDR_LEN], std.mem.asBytes(&h));
    @memcpy(out[VIDEO_HDR_LEN .. VIDEO_HDR_LEN + payload.len], payload);
    return out[0 .. VIDEO_HDR_LEN + payload.len];
}

pub fn unpackVideoHdr(buf: []const u8) ?VideoHdr {
    if (buf.len < VIDEO_HDR_LEN) return null;
    var h: VideoHdr = undefined;
    @memcpy(std.mem.asBytes(&h), buf[0..VIDEO_HDR_LEN]);
    if (h.magic != MAGIC or h.version != WIRE_VERSION) return null;
    return h;
}

pub fn packInput(out: []u8, h: InputHdr) []u8 {
    @memcpy(out[0..32], std.mem.asBytes(&h));
    return out[0..32];
}

pub fn unpackInputHdr(buf: []const u8) ?InputHdr {
    if (buf.len < 32) return null;
    var h: InputHdr = undefined;
    @memcpy(std.mem.asBytes(&h), buf[0..32]);
    if (h.magic != MAGIC or h.version != WIRE_VERSION) return null;
    return h;
}
