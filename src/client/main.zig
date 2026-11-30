//! lux-client: UDP (or file) HEVC -> VA-API iHD decode -> zero-copy DMA-BUF
//! Wayland presentation, plus Wayland input capture forwarded to the host.
const std = @import("std");
const wire = @import("wire");
const c = wire.c;
const Presenter = @import("present.zig").Presenter;
const Decoder = @import("decoder.zig").Decoder;

var g_pres: ?*Presenter = null;
var g_dec: ?*Decoder = null;
var g_frames: u64 = 0;
var g_presented: u64 = 0;
var g_busy_drops: u64 = 0;
var g_export_err: u64 = 0;
var g_input_sock: ?wire.Udp = null;
var g_input_dest: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
var g_input_enabled: bool = true;

fn sendIdrReq() void {
    const sock = &(g_input_sock orelse return);
    var buf: [@sizeOf(wire.VideoHdr)]u8 = undefined;
    const req = wire.VideoHdr{ .kind = wire.Kind.idr_req };
    _ = sock.send(wire.packVideo(&buf, req, "")) catch {};
}

fn frameFree(tag: ?*anyopaque) void {
    var f: ?*c.AVFrame = @ptrCast(@alignCast(tag));
    c.av_frame_free(&f);
}

fn onFrame(user: ?*anyopaque, frame: *c.AVFrame) void {
    _ = user;
    const pres = g_pres orelse return;
    const dec = g_dec orelse return;
    g_frames += 1;

    const d = dec.exportDmabuf(frame) catch {
        g_export_err += 1;
        if (g_export_err <= 3) wire.log("present: dmabuf export failed", .{});
        return;
    };
    var clone: ?*c.AVFrame = c.av_frame_alloc();
    if (clone == null) {
        d.closeFds();
        return;
    }
    _ = c.av_frame_ref(clone, frame);
    const ok = pres.submitKeep(d, @ptrCast(clone)) catch false;
    d.closeFds(); // the compositor already duplicated the descriptors
    if (ok) {
        g_presented += 1;
    } else {
        g_busy_drops += 1;
        c.av_frame_free(&clone);
    }
}

fn onInput(user: ?*anyopaque, h: wire.InputHdr) void {
    _ = user;
    if (!g_input_enabled) return;
    const sock = &(g_input_sock orelse return);
    var buf: [@sizeOf(wire.InputHdr)]u8 = undefined;
    const pkt = wire.packInput(&buf, h);
    _ = sock.send(pkt) catch {};
}

// ------------------------------------------------------------------- rtp/fec

const MAX_PKTS: usize = 4096;
const MAX_PARITY: usize = 512;

const Parity = struct {
    start: u16 = 0,
    count: u16 = 0,
    data: [wire.MAX_PAYLOAD]u8 = std.mem.zeroes([wire.MAX_PAYLOAD]u8),
};

const Asm = struct {
    buf: []u8,
    have: []bool,
    par: []Parity,
    id: u32 = 0xFFFF_FFFF,
    size: u32 = 0,
    n_pkts: u16 = 0,
    got: u16 = 0,
    n_par: u16 = 0,
    keyframe: bool = false,
    active: bool = false,

    fn init(gpa: std.mem.Allocator) !Asm {
        return .{
            .buf = try gpa.alloc(u8, 16 * 1024 * 1024),
            .have = try gpa.alloc(bool, MAX_PKTS),
            .par = try gpa.alloc(Parity, MAX_PARITY),
        };
    }

    fn reset(self: *Asm, id: u32, size: u32, n_pkts: u16, keyframe: bool) void {
        self.id = id;
        self.size = size;
        self.n_pkts = @min(n_pkts, MAX_PKTS);
        self.got = 0;
        self.n_par = 0;
        self.keyframe = keyframe;
        self.active = true;
        @memset(self.have[0..self.n_pkts], false);
    }

    fn insert(self: *Asm, h: wire.VideoHdr, payload: []const u8) void {
        if (h.pkt_index >= self.n_pkts) return;
        if (self.have[h.pkt_index]) return;
        const off = @as(usize, h.pkt_index) * wire.MAX_PAYLOAD;
        if (off + payload.len > self.buf.len) return;
        @memcpy(self.buf[off .. off + payload.len], payload);
        // zero-fill tail so XOR recovery is deterministic
        if (payload.len < wire.MAX_PAYLOAD) {
            @memset(self.buf[off + payload.len .. off + wire.MAX_PAYLOAD], 0);
        }
        self.have[h.pkt_index] = true;
        self.got += 1;
    }

    fn insertParity(self: *Asm, h: wire.VideoHdr, payload: []const u8) void {
        if (self.n_par >= MAX_PARITY) return;
        var p = &self.par[self.n_par];
        p.start = h.pkt_index;
        p.count = h.pkt_count;
        @memcpy(p.data[0..payload.len], payload);
        self.n_par += 1;
    }

    /// Rebuilds missing packets from the XOR parity groups. Returns recovered count.
    fn repair(self: *Asm) u16 {
        var recovered: u16 = 0;
        var g: usize = 0;
        while (g < self.n_par) : (g += 1) {
            const p = &self.par[g];
            var missing: i32 = -1;
            var miss_count: u32 = 0;
            var i: u16 = p.start;
            while (i < p.start + p.count and i < self.n_pkts) : (i += 1) {
                if (!self.have[i]) {
                    missing = i;
                    miss_count += 1;
                }
            }
            if (miss_count != 1) continue;
            const idx: u16 = @intCast(missing);
            const off = @as(usize, idx) * wire.MAX_PAYLOAD;
            @memcpy(self.buf[off .. off + wire.MAX_PAYLOAD], p.data[0..]);
            var j: u16 = p.start;
            while (j < p.start + p.count and j < self.n_pkts) : (j += 1) {
                if (j == idx) continue;
                const joff = @as(usize, j) * wire.MAX_PAYLOAD;
                var k: usize = 0;
                while (k < wire.MAX_PAYLOAD) : (k += 1) {
                    self.buf[off + k] ^= self.buf[joff + k];
                }
            }
            self.have[idx] = true;
            self.got += 1;
            recovered += 1;
        }
        return recovered;
    }

    fn complete(self: *Asm) bool {
        return self.got >= self.n_pkts;
    }

    fn payloadLen(self: *Asm) usize {
        const total = @as(usize, self.size);
        if (total > 0 and total <= self.buf.len) return total;
        return @min(@as(usize, self.n_pkts) * wire.MAX_PAYLOAD, self.buf.len);
    }
};

// ---------------------------------------------------------------------- main

const Opts = struct {
    file: ?[]const u8 = null,
    listen: ?[]const u8 = null,
    host: ?[]const u8 = null,
    frames: u32 = 0,
    seconds: u32 = 0,
    input: bool = true,
};

fn usage() u8 {
    wire.log(
        \\usage: lux-client --file PATH [--frames N]
        \\       lux-client --listen 0.0.0.0:47999 --host 192.168.68.133:47998 [--seconds N]
    , .{});
    return 2;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const gpa = std.heap.c_allocator;
    var argv = std.ArrayList([]const u8).empty;
    var it = init.args.iterate();
    _ = it.next();
    while (it.next()) |a| argv.append(gpa, a) catch {};

    var o = Opts{};
    var i: usize = 0;
    while (i < argv.items.len) : (i += 1) {
        const a = argv.items[i];
        const nextArg = struct {
            fn get(list: [][]const u8, idx: *usize) ?[]const u8 {
                if (idx.* + 1 >= list.len) return null;
                idx.* += 1;
                return list[idx.*];
            }
        }.get;
        if (std.mem.eql(u8, a, "--file")) {
            o.file = nextArg(argv.items, &i) orelse return usage();
        } else if (std.mem.eql(u8, a, "--listen")) {
            o.listen = nextArg(argv.items, &i) orelse return usage();
        } else if (std.mem.eql(u8, a, "--host")) {
            o.host = nextArg(argv.items, &i) orelse return usage();
        } else if (std.mem.eql(u8, a, "--frames")) {
            o.frames = std.fmt.parseInt(u32, nextArg(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--seconds")) {
            o.seconds = std.fmt.parseInt(u32, nextArg(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--no-input")) {
            o.input = false;
        } else if (std.mem.eql(u8, a, "--help")) {
            return usage();
        }
    }
    g_input_enabled = o.input;

    if (o.host) |spec| {
        g_input_dest = wire.parseAddr(spec, wire.DEFAULT_INPUT_PORT) catch return usage();
        var s = wire.Udp.open() catch return 1;
        s.setSndBuf(1 * 1024 * 1024);
        s.connectTo(&g_input_dest) catch return 1;
        g_input_sock = s;
    }

    Presenter.tagRelease = frameFree;
    const pres = Presenter.init(0, 0, onInput, null) catch |e| {
        wire.log("wayland init failed: {s}", .{@errorName(e)});
        return 1;
    };
    g_pres = pres;

    const dec = Decoder.init(onFrame, null) catch |e| {
        wire.log("decoder init failed: {s}", .{@errorName(e)});
        return 1;
    };
    g_dec = dec;

    if (o.file) |path| return runFile(path, o);
    if (o.listen) |spec| return runUdp(spec, o);

    wire.log("error: need --file or --listen", .{});
    return usage();
}

fn pumpAndSleep(ms: u64) void {
    const pres = g_pres.?;
    const end = wire.nowUs() + ms * 1000;
    while (wire.nowUs() < end) {
        pres.pump();
        wire.sleepUs(2_000);
    }
}

fn runFile(path: []const u8, o: Opts) u8 {
    var path_buf: [512]u8 = std.mem.zeroes([512]u8);
    const plen = @min(path.len, path_buf.len - 1);
    @memcpy(path_buf[0..plen], path[0..plen]);
    const fd = c.open(@ptrCast(&path_buf), c.O_RDONLY);
    if (fd < 0) {
        wire.log("cannot open {s}: {s}", .{ path, wire.errnoStr() });
        return 1;
    }

    const dec = g_dec.?;
    const gpa = std.heap.c_allocator;
    const chunk = gpa.alloc(u8, 256 * 1024) catch return 1;
    const start = wire.nowUs();
    var total: usize = 0;

    while (true) {
        const n = c.read(fd, chunk.ptr, chunk.len);
        if (n <= 0) break;
        total += @intCast(n);
        dec.feed(chunk[0..@intCast(n)]) catch |e| {
            wire.log("decode error: {s}", .{@errorName(e)});
            break;
        };
        // pace: 60 fps target so the compositor can keep up with our buffers
        const target = wire.nowUs() - start;
        const want_us = (@as(u64, g_frames) * 1_000_000) / 60;
        if (want_us > target) wire.sleepUs(want_us - target);
        pumpAndSleep(1);
        if (o.frames > 0 and g_frames >= o.frames) break;
    }
    _ = c.close(fd);

    dec.flush();
    pumpAndSleep(150);

    const dt = @as(f64, @floatFromInt(wire.nowUs() - start)) / 1_000_000.0;
    wire.log("file: {d} bytes, decoded={d} presented={d} busy_drops={d} export_err={d} in {d:.2}s ({d:.1} fps)", .{
        total, g_frames, g_presented, g_busy_drops, g_export_err, dt, @as(f64, @floatFromInt(g_frames)) / dt,
    });
    const avg = if (g_frames > 0) dec.decode_us / g_frames else 0;
    wire.log("decode: avg {d} us/frame, hw={}", .{ avg, dec.hw });
    if (g_presented == 0) {
        wire.log("FAIL: nothing was presented", .{});
        return 1;
    }
    wire.log("OK: zero-copy DMA-BUF presentation ran cleanly", .{});
    return 0;
}

fn runUdp(spec: []const u8, o: Opts) u8 {
    const gpa = std.heap.c_allocator;
    var asm_ = Asm.init(gpa) catch return 1;

    var port: u16 = wire.DEFAULT_VIDEO_PORT;
    if (std.mem.lastIndexOfScalar(u8, spec, ':')) |ci| {
        port = std.fmt.parseInt(u16, spec[ci + 1 ..], 10) catch return usage();
    }

    var sock = wire.Udp.open() catch return 1;
    sock.bind(port) catch {
        wire.log("bind failed on udp :{d}", .{port});
        return 1;
    };
    sock.setRcvBuf(16 * 1024 * 1024);
    wire.log("listen: udp :{d}", .{port});
    // bootstrap: without an IDR the decoder has no SPS/PPS after a mid-stream join
    var bootstrap: u32 = 0;
    while (bootstrap < 3) : (bootstrap += 1) {
        sendIdrReq();
        wire.sleepUs(150_000);
    }

    const dec = g_dec.?;
    const pktbuf = gpa.alloc(u8, wire.MAX_PKT) catch return 1;

    const start = wire.nowUs();
    var last_report = start;
    var last_frames = g_frames;
    var packets: u64 = 0;
    var bytes: u64 = 0;
    var par_used: u64 = 0;
    var last_packet_us: u64 = start;
    var frames_dropped: u64 = 0;
    var damaged_streak: u32 = 0;
    var last_idr_req = start;

    while (true) {
        if (o.seconds > 0 and (wire.nowUs() - start) / 1_000_000 >= @as(u64, o.seconds)) break;

        const n = sock.recvTimeout(pktbuf, 100) catch |e| {
            wire.log("recv error: {s}", .{@errorName(e)});
            return 1;
        };
        if (n == 0) {
            g_pres.?.pump();
            if (wire.nowUs() - last_packet_us > 1_000_000) {
                wire.log("idle: no packets for {d} ms (rx so far {d})", .{ (wire.nowUs() - last_packet_us) / 1000, packets });
                last_packet_us = wire.nowUs();
            }
            continue;
        }
        last_packet_us = wire.nowUs();
        packets += 1;
        bytes += n;

        const h = wire.unpackVideoHdr(pktbuf[0..n]) orelse continue;
        const payload = pktbuf[wire.VIDEO_HDR_LEN..n];

        if (h.kind == wire.Kind.parity) {
            if (asm_.active and h.frame == asm_.id) asm_.insertParity(h, payload);
            continue;
        }
        if (h.kind != wire.Kind.video) continue;

        if (!asm_.active or h.frame != asm_.id) {
            // finalize previous frame
            if (asm_.active) {
                const rec = asm_.repair();
                par_used += rec;
                if (asm_.complete()) {
                    dec.feed(asm_.buf[0..asm_.payloadLen()]) catch {};
                    damaged_streak = 0;
                } else {
                    frames_dropped += 1;
                    damaged_streak += 1;
                }
            }
            if (asm_.active and h.frame > asm_.id + 1) {
                frames_dropped += @min(h.frame - asm_.id - 1, 600);
            }
            asm_.reset(h.frame, h.frame_bytes, h.pkt_count, (h.flags & wire.Flags.keyframe) != 0);
        }
        asm_.insert(h, payload);

        g_pres.?.pump();

        // keep asking while nothing decodes at all (mid-stream join)
        if (g_frames == 0 and wire.nowUs() - last_idr_req > 400_000) {
            sendIdrReq();
            last_idr_req = wire.nowUs();
        }
        if (damaged_streak >= 8 and wire.nowUs() - last_idr_req > 500_000) {
            var buf: [@sizeOf(wire.VideoHdr)]u8 = undefined;
            const req = wire.VideoHdr{ .kind = wire.Kind.idr_req };
            if (g_input_sock) |*is| {
                _ = is.send(wire.packVideo(&buf, req, "")) catch {};
            }
            last_idr_req = wire.nowUs();
            damaged_streak = 0;
        }

        const nowt = wire.nowUs();
        if (nowt - last_report >= 1_000_000) {
            const dt = @as(f64, @floatFromInt(nowt - last_report)) / 1_000_000.0;
            const df = @as(f64, @floatFromInt(g_frames - last_frames));
            const avg_us = if (g_frames > 0) dec.decode_us / g_frames else 0;
            wire.log("fps={d:.1} kbps={d:.0} frames={d} dropped={d} fec={d} decode={d}us present={d} busy={d} evt={d}", .{
                df / dt,
                @as(f64, @floatFromInt(bytes)) * 8.0 / (1000.0 * dt),
                g_frames,
                frames_dropped,
                par_used,
                avg_us,
                g_presented,
                g_busy_drops,
                g_pres.?.sent_events,
            });
            bytes = 0;
            last_report = nowt;
            last_frames = g_frames;
        }
    }

    if (asm_.active) {
        _ = asm_.repair();
        if (asm_.complete()) dec.feed(asm_.buf[0..asm_.payloadLen()]) catch {};
    }
    dec.flush();
    pumpAndSleep(100);

    const dt = @as(f64, @floatFromInt(wire.nowUs() - start)) / 1_000_000.0;
    wire.log("session: {d:.1}s packets={d} frames={d} presented={d} dropped={d} fec_recovered={d} export_err={d}", .{
        dt, packets, g_frames, g_presented, frames_dropped, par_used, g_export_err,
    });
    if (g_frames == 0) return 1;
    return 0;
}

