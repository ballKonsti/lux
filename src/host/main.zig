//! lux-host: capture Hyprland (wlr-screencopy) -> NVENC HEVC -> file or UDP.
const std = @import("std");
const wire = @import("wire");
const c = wire.c;
const Capture = @import("screencopy.zig").Capture;
const Encoder = @import("encoder.zig").Encoder;
const Injector = @import("uinput.zig").Injector;

const Opts = struct {
    out: ?[]const u8 = null,
    udp: ?[]const u8 = null,
    replay: ?[]const u8 = null,
    drop_every: u32 = 0,
    fps: u32 = 60,
    frames: u32 = 0,
    seconds: u32 = 0,
    bitrate: u32 = 20000,
    output: []const u8 = "",
    input_port: u16 = wire.DEFAULT_INPUT_PORT,
    input: bool = true,
    intra: bool = true,
    keyint: u32 = 300,
    capture_only: bool = false,
};

var want_idr = std.atomic.Value(bool).init(false);

const Sink = struct {
    file_fd: c_int = -1,
    udp: ?wire.Udp = null,
    dest: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in),
    seq: u32 = 0,
    frame_id: u32 = 0,
    pkts_sent: u64 = 0,
    bytes: u64 = 0,
    parity_sent: u64 = 0,
    width: u16 = 0,
    height: u16 = 0,
    keyframes: u64 = 0,
    total_frames: u64 = 0,
    drop_every: u32 = 0,
    drop_counter: u32 = 0,
};

fn onPacket(user: ?*anyopaque, data: []const u8, keyframe: bool) void {
    const s: *Sink = @ptrCast(@alignCast(user.?));
    s.total_frames += 1;
    if (keyframe) s.keyframes += 1;
    s.bytes += data.len;

    if (s.file_fd >= 0) {
        var off: usize = 0;
        while (off < data.len) {
            const n = c.write(s.file_fd, data.ptr + off, data.len - off);
            if (n <= 0) return;
            off += @intCast(n);
        }
        return;
    }

    const sock = &(s.udp orelse return);
    const ts = wire.nowUs();
    const n_pkts: u16 = @intCast((data.len + wire.MAX_PAYLOAD - 1) / wire.MAX_PAYLOAD);

    var out: [wire.MAX_PKT]u8 = undefined;
    var par: [wire.MAX_PAYLOAD]u8 = std.mem.zeroes([wire.MAX_PAYLOAD]u8);
    var group_start: u16 = 0;
    var in_group: u16 = 0;
    var idx: u16 = 0;
    var off: usize = 0;

    while (off < data.len) : (idx += 1) {
        const chunk = data[off..@min(off + wire.MAX_PAYLOAD, data.len)];
        off += chunk.len;

        var h = wire.VideoHdr{
            .seq = s.seq,
            .frame = s.frame_id,
            .ts_us = ts,
            .frame_bytes = @intCast(data.len),
            .pkt_count = n_pkts,
            .pkt_index = idx,
            .width = s.width,
            .height = s.height,
        };
        if (keyframe) h.flags |= wire.Flags.keyframe;
        if (idx == n_pkts - 1) h.flags |= wire.Flags.end_of_frame;

        const pkt = wire.packVideo(&out, h, chunk);
        s.drop_counter += 1;
        const drop = s.drop_every > 0 and (s.drop_counter % s.drop_every) == 0;
        if (!drop) _ = sock.send(pkt) catch {};
        s.seq +%= 1;
        s.pkts_sent += 1;

        for (chunk, 0..) |b, i| par[i] ^= b;
        in_group += 1;
        if (in_group == wire.FEC_GROUP) {
            sendParity(s, sock, &par, &out, ts, group_start, in_group);
            in_group = 0;
            group_start = idx + 1;
            par = std.mem.zeroes([wire.MAX_PAYLOAD]u8);
        }
    }
    if (in_group > 0) sendParity(s, sock, &par, &out, ts, group_start, in_group);

    s.frame_id +%= 1;
}

fn sendParity(s: *Sink, sock: *wire.Udp, par: *const [wire.MAX_PAYLOAD]u8, out: *[wire.MAX_PKT]u8, ts: u64, group_start: u16, count: u16) void {
    const h = wire.VideoHdr{
        .kind = wire.Kind.parity,
        .flags = wire.Flags.parity,
        .seq = s.seq,
        .frame = s.frame_id,
        .ts_us = ts,
        .frame_bytes = wire.MAX_PAYLOAD,
        .pkt_count = count,
        .pkt_index = group_start,
        .width = s.width,
        .height = s.height,
    };
    const pkt = wire.packVideo(out, h, par[0..]);
    _ = sock.send(pkt) catch {};
    s.seq +%= 1;
    s.parity_sent += 1;
}

fn inputThreadEntry(ctx: *InputCtx) void {
    var buf: [2048]u8 = undefined;
    while (true) {
        const n = ctx.sock.recvTimeout(&buf, 500) catch continue;
        if (n == 0) continue;
        // video-request packets
        if (wire.unpackVideoHdr(buf[0..n])) |h| {
            if (h.kind == wire.Kind.idr_req) want_idr.store(true, .release);
            continue;
        }
        if (wire.unpackInputHdr(buf[0..n])) |h| {
            if (ctx.inj) |inj| inj.apply(h);
        }
    }
}

const InputCtx = struct {
    sock: wire.Udp,
    inj: ?*Injector,
};

pub fn main(init: std.process.Init.Minimal) u8 {
    const gpa = std.heap.c_allocator;
    var argv = std.ArrayList([]const u8).empty;
    var it = init.args.iterate();
    const exe = it.next() orelse "lux-host";
    _ = exe;
    while (it.next()) |a| argv.append(gpa, a) catch {};

    var o = Opts{};
    var i: usize = 0;
    while (i < argv.items.len) : (i += 1) {
        const a = argv.items[i];
        const val = struct {
            fn get(list: [][]const u8, idx: *usize) ?[]const u8 {
                if (idx.* + 1 >= list.len) return null;
                idx.* += 1;
                return list[idx.*];
            }
        }.get;
        if (std.mem.eql(u8, a, "--out")) {
            o.out = val(argv.items, &i) orelse return usage();
        } else if (std.mem.eql(u8, a, "--udp")) {
            o.udp = val(argv.items, &i) orelse return usage();
        } else if (std.mem.eql(u8, a, "--fps")) {
            o.fps = std.fmt.parseInt(u32, val(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--frames")) {
            o.frames = std.fmt.parseInt(u32, val(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--seconds")) {
            o.seconds = std.fmt.parseInt(u32, val(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--bitrate")) {
            o.bitrate = std.fmt.parseInt(u32, val(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--output")) {
            o.output = val(argv.items, &i) orelse return usage();
        } else if (std.mem.eql(u8, a, "--input-port")) {
            o.input_port = std.fmt.parseInt(u16, val(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--capture-only")) {
            o.capture_only = true;
        } else if (std.mem.eql(u8, a, "--no-input")) {
            o.input = false;
        } else if (std.mem.eql(u8, a, "--no-intra-refresh")) {
            o.intra = false;
        } else if (std.mem.eql(u8, a, "--drop-every")) {
            o.drop_every = std.fmt.parseInt(u32, val(argv.items, &i) orelse return usage(), 10) catch return usage();
        } else if (std.mem.eql(u8, a, "--replay")) {
            o.replay = val(argv.items, &i) orelse return usage();
        } else if (std.mem.eql(u8, a, "--help")) {
            return usage();
        }
    }

    if (o.replay != null) return replay(o);

    if (o.capture_only) {
        const c2 = Capture.init(o.output) catch |e| {
            wire.log("capture init failed: {s}", .{@errorName(e)});
            return 1;
        };
        const t0 = wire.nowUs();
        var got: u64 = 0;
        var bytes: u64 = 0;
        while (true) {
            if (o.frames > 0 and got >= o.frames) break;
            if (o.seconds > 0 and (wire.nowUs() - t0) / 1_000_000 >= @as(u64, o.seconds)) break;
            if (try c2.next()) |f| {
                got += 1;
                bytes += f.data.len;
                c2.release(f);
                // touch a pixel so the compiler cannot elide the copy
                bytes +%= f.data[0];
            } else {
                wire.sleepUs(500);
            }
            c2.pump();
            const want = t0 + got * (1_000_000 / o.fps);
            const nowt = wire.nowUs();
            if (want > nowt) wire.sleepUs(want - nowt);
        }
        const dt = @as(f64, @floatFromInt(wire.nowUs() - t0)) / 1_000_000.0;
        wire.log("capture-only: {d} frames in {d:.2}s = {d:.1} fps, {d} MB/s", .{
            got, dt, @as(f64, @floatFromInt(got)) / dt,
            @as(f64, @floatFromInt(bytes)) / (1_000_000.0 * dt),
        });
        return if (got > 0) 0 else 1;
    }

    if (o.out == null and o.udp == null) {
        wire.log("error: need --out FILE or --udp IP:PORT", .{});
        return usage();
    }

    const cap = Capture.init(o.output) catch |e| {
        wire.log("capture init failed: {s}", .{@errorName(e)});
        return 1;
    };

    var sink = Sink{};
    if (o.out) |path| {
        const fd = c.open(@ptrCast(@constCast(path.ptr)), c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c.mode_t, 0o644));
        if (fd < 0) {
            wire.log("cannot open {s}: {s}", .{ path, wire.errnoStr() });
            return 1;
        }
        sink.file_fd = fd;
    } else if (o.udp) |spec| {
        const dest = wire.parseAddr(spec, wire.DEFAULT_VIDEO_PORT) catch {
            wire.log("bad udp address: {s}", .{spec});
            return 1;
        };
        var sock = wire.Udp.open() catch return 1;
        sock.setSndBuf(4 * 1024 * 1024);
        sock.connectTo(&dest) catch {
            wire.log("udp connect failed", .{});
            return 1;
        };
        sink.udp = sock;
        wire.log("streaming to {s}", .{spec});
    }

    const enc = Encoder.init(.{
        .width = cap.width,
        .height = cap.height,
        .fps = o.fps,
        .bitrate_kbps = o.bitrate,
        .keyint = o.keyint,
        .intra_refresh = o.intra,
        .src_pix_fmt = if (cap.shm_format == wire.c.WL_SHM_FORMAT_ARGB8888) wire.c.AV_PIX_FMT_BGRA else wire.c.AV_PIX_FMT_BGR0,
    }, onPacket, &sink) catch |e| {
        wire.log("encoder init failed: {s}", .{@errorName(e)});
        return 1;
    };
    sink.width = @intCast(cap.width);
    sink.height = @intCast(cap.height);

    // input injection + idr-request listener
    var input_ctx: ?*InputCtx = null;
    if (o.udp != null and o.input) {
        var inj: ?*Injector = null;
        inj = Injector.init(cap.width, cap.height) catch |e| blk: {
            wire.log("input injection disabled: {s}", .{@errorName(e)});
            break :blk null;
        };
        var ctx = gpa.create(InputCtx) catch return 1;
        ctx.* = .{ .sock = wire.Udp.open() catch return 1, .inj = inj };
        ctx.sock.bind(o.input_port) catch return 1;
        ctx.sock.setRcvBuf(2 * 1024 * 1024);
        input_ctx = ctx;
        const t = std.Thread.spawn(.{}, inputThreadEntry, .{ctx}) catch null;
        if (t) |th| th.detach();
        wire.log("input listener on udp :{d}", .{o.input_port});
    }

    const start_us = wire.nowUs();

    var last_report_us = start_us;
    var last_frames = sink.total_frames;
    var last_bytes = sink.bytes;
    var captured: u64 = 0;

    while (true) {
        if (o.frames > 0 and captured >= o.frames) break;
        if (o.seconds > 0 and (wire.nowUs() - start_us) / 1_000_000 >= @as(u64, o.seconds)) break;

        if (want_idr.swap(false, .acq_rel)) enc.requestIdr();

        const t0 = wire.nowUs();
        const fr = cap.next() catch |e| {
            wire.log("capture error: {s}", .{@errorName(e)});
            break;
        };
        if (fr) |f| {
            enc.encode(f.data, f.stride) catch {
                wire.log("encode error, stopping", .{});
                break;
            };
            captured += 1;
            cap.release(f);
        } else {
            wire.sleepUs(1000);
        }
        cap.pump();

        // pace to target fps
        const elapsed = wire.nowUs() - t0;
        const budget = @as(u64, 1_000_000) / o.fps;
        if (elapsed < budget) wire.sleepUs(budget - elapsed);

        const now = wire.nowUs();
        if (now - last_report_us >= 1_000_000) {
            const dt = @as(f64, @floatFromInt(now - last_report_us)) / 1_000_000.0;
            const df = @as(f64, @floatFromInt(sink.total_frames - last_frames));
            const db = @as(f64, @floatFromInt(sink.bytes - last_bytes));
            wire.log("cap={d} fps={d:.1} kbps={d:.0} frames={d} key={d} pkts={d}", .{
                captured, df / dt, (db * 8.0) / (1000.0 * dt), sink.total_frames, sink.keyframes, sink.pkts_sent,
            });
            last_report_us = now;
            last_frames = sink.total_frames;
            last_bytes = sink.bytes;
        }
    }

    enc.flush();
    if (sink.file_fd >= 0) _ = c.close(sink.file_fd);
    wire.log("done: {d} frames, {d} packets, {d} parity, {d} bytes, {d} keyframes", .{
        sink.total_frames, sink.pkts_sent, sink.parity_sent, sink.bytes, sink.keyframes,
    });
    return 0;
}

/// Streams an existing Annex-B HEVC file through the real wire packetizer.
/// Used to validate transport/FEC/latency without a GPU (e.g. on the laptop).
fn replay(o: Opts) u8 {
    const path = o.replay.?;
    const gpa = std.heap.c_allocator;

    var sink = Sink{ .drop_every = o.drop_every };
    const dest = wire.parseAddr(o.udp orelse return usage(), wire.DEFAULT_VIDEO_PORT) catch return usage();
    var sock = wire.Udp.open() catch return 1;
    sock.setSndBuf(8 * 1024 * 1024);
    sock.connectTo(&dest) catch return 1;
    sink.udp = sock;

    var path_buf: [512]u8 = std.mem.zeroes([512]u8);
    const plen = @min(path.len, path_buf.len - 1);
    @memcpy(path_buf[0..plen], path[0..plen]);
    const fd = c.open(@ptrCast(&path_buf), c.O_RDONLY);
    if (fd < 0) {
        wire.log("cannot open {s}", .{path});
        return 1;
    }

    const codec = c.avcodec_find_decoder_by_name("hevc") orelse return 1;
    const avctx = c.avcodec_alloc_context3(codec) orelse return 1;
    if (c.avcodec_open2(avctx, codec, null) < 0) return 1;
    const parser = c.av_parser_init(codec.*.id) orelse return 1;
    const pkt = c.av_packet_alloc() orelse return 1;

    const chunk = gpa.alloc(u8, 1024 * 1024) catch return 1;
    const start = wire.nowUs();
    var frames_sent: u64 = 0;
    var last_report = start;
    var last_frames: u64 = 0;

    replayLoop: while (true) {
        if (o.seconds > 0 and (wire.nowUs() - start) / 1_000_000 >= @as(u64, o.seconds)) break;
        if (o.frames > 0 and frames_sent >= o.frames) break;
        const n = c.read(fd, chunk.ptr, chunk.len);
        if (n <= 0) break;
        var ptr: [*c]const u8 = chunk.ptr;
        var rem: usize = @intCast(n);
        while (rem > 0) {
            const used = c.av_parser_parse2(parser, avctx, &pkt.*.data, &pkt.*.size, ptr, @intCast(rem), c.AV_NOPTS_VALUE, c.AV_NOPTS_VALUE, 0);
            if (used < 0) break :replayLoop;
            ptr += @intCast(used);
            rem -= @intCast(used);
            if (pkt.*.size > 0) {
                const data: []const u8 = pkt.*.data[0..@intCast(pkt.*.size)];
                sink.width = 3440;
                sink.height = 1440;
                onPacket(&sink, data, (pkt.*.flags & c.AV_PKT_FLAG_KEY) != 0);
                frames_sent += 1;
                c.av_packet_unref(pkt);
                const want = start + frames_sent * (1_000_000 / o.fps);
                const nowt = wire.nowUs();
                if (want > nowt) wire.sleepUs(want - nowt);
                if (nowt - last_report >= 1_000_000) {
                    const dt = @as(f64, @floatFromInt(nowt - last_report)) / 1_000_000.0;
                    const df = @as(f64, @floatFromInt(frames_sent - last_frames));
                    wire.log("replay fps={d:.1} frames={d} pkts={d} par={d}", .{ df / dt, frames_sent, sink.pkts_sent, sink.parity_sent });
                    last_report = nowt;
                    last_frames = frames_sent;
                }
            }
        }
    }
    _ = c.close(fd);
    wire.log("replay done: {d} frames, {d} packets, {d} parity", .{ frames_sent, sink.pkts_sent, sink.parity_sent });
    return 0;
}

fn usage() u8 {
    wire.log(
        \\usage: lux-host --replay FILE --udp IP:PORT [--fps 60]
        \\       lux-host --out FILE [--frames N] [--fps 60]
        \\       lux-host --udp IP:PORT [--bitrate 20000] [--input-port 47998] [--no-input]
        \\         [--output NAME] [--seconds N] [--no-intra-refresh]
    , .{});
    return 2;
}
