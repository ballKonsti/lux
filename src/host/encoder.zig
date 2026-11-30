//! HEVC encoder through libavcodec.
//! Primary path is NVENC (host has no nvEncodeAPI.h, so libavcodec is used).
//! Ultra-low-latency settings mirror reference/Sunshine/src/nvenc/nvenc_base.cpp:
//! frameIntervalP=1 (bf=0), CBR, zeroReorderDelay, no lookahead, infinite GOP +
//! intra refresh, ULL tuning. Falls back to libx265 (software) so the pipeline can
//! be exercised on machines without a usable NVENC.
const std = @import("std");
const wire = @import("wire");

pub const ca = wire.c;

pub const PacketFn = *const fn (user: ?*anyopaque, data: []const u8, keyframe: bool) void;

pub const Config = struct {
    width: u32,
    height: u32,
    fps: u32 = 60,
    bitrate_kbps: u32 = 20000,
    keyint: u32 = 300,
    intra_refresh: bool = true,
    slices: u32 = 4,
    /// "auto" tries hevc_nvenc then libx265.
    encoder_name: []const u8 = "auto",
    /// Pixel format of the capture buffers (BGR0 for XRGB8888, BGRA for ARGB8888).
    src_pix_fmt: ca.AVPixelFormat = ca.AV_PIX_FMT_BGR0,
};

pub const Encoder = struct {
    ctx: ?*ca.AVCodecContext = null,
    frame: ?*ca.AVFrame = null,
    pkt: ?*ca.AVPacket = null,
    sws: ?*ca.struct_SwsContext = null,
    cfg: Config = undefined,
    on_packet: PacketFn = undefined,
    user: ?*anyopaque = null,
    force_idr: bool = false,
    frames_sent: u64 = 0,
    bytes_out: u64 = 0,
    first_keyframe_seen: bool = false,
    name: []const u8 = "?",
    software: bool = false,

    pub fn init(cfg: Config, on_packet: PacketFn, user: ?*anyopaque) !*Encoder {
        const self = try std.heap.c_allocator.create(Encoder);
        self.* = .{ .cfg = cfg, .on_packet = on_packet, .user = user };

        if (std.mem.eql(u8, cfg.encoder_name, "auto")) {
            if (self.tryInit("hevc_nvenc")) |_| {
                self.finishInit() catch |e| return e;
                return self;
            } else |_| {
                wire.log("encoder: hevc_nvenc unavailable, falling back", .{});
            }
            try self.tryInit("libx265");
        } else {
            try self.tryInit(cfg.encoder_name);
        }
        try self.finishInit();
        return self;
    }

    fn tryInit(self: *Encoder, name: []const u8) !void {
        const cfg = self.cfg;
        const software = std.mem.eql(u8, name, "libx265") or std.mem.eql(u8, name, "libx264");
        const codec = ca.avcodec_find_encoder_by_name(@ptrCast(name.ptr)) orelse return error.NoSuchEncoder;
        const ctx = ca.avcodec_alloc_context3(codec) orelse return error.ContextAlloc;

        ctx.*.width = @intCast(cfg.width);
        ctx.*.height = @intCast(cfg.height);
        ctx.*.time_base = .{ .num = 1, .den = @intCast(1_000_000) };
        ctx.*.framerate = .{ .num = @intCast(cfg.fps), .den = 1 };
        ctx.*.bit_rate = @intCast(@as(u64, cfg.bitrate_kbps) * 1000);
        ctx.*.rc_max_rate = @intCast(@as(u64, cfg.bitrate_kbps) * 1000);
        ctx.*.rc_buffer_size = @intCast(@as(u64, cfg.bitrate_kbps) * 1000);
        ctx.*.gop_size = @intCast(cfg.keyint);
        ctx.*.max_b_frames = 0;
        ctx.*.thread_count = if (software) 0 else 1; // 0 = auto (all cores)
        ctx.*.flags |= ca.AV_CODEC_FLAG_LOW_DELAY;

        if (software) {
            ctx.*.pix_fmt = ca.AV_PIX_FMT_YUV420P;
        } else {
            ctx.*.pix_fmt = if (cfg.src_pix_fmt == ca.AV_PIX_FMT_BGRA) ca.AV_PIX_FMT_BGRA else ca.AV_PIX_FMT_BGR0;
        }

        const p = ctx.*.priv_data;
        var ret: c_int = 0;
        if (!software) {
            // NVENC: p1 + ull + cbr, zero reorder delay, no lookahead.
            _ = opt(p, "preset", "p1");
            _ = opt(p, "tune", "ull");
            _ = opt(p, "rc", "cbr");
            _ = opt(p, "zerolatency", "1");
            _ = opt(p, "bf", "0");
            _ = opt(p, "delay", "0");
            _ = opt(p, "multipass", "disabled");
            _ = opt(p, "spatial_aq", "0");
            _ = opt(p, "temporal-aq", "0");
            _ = opt(p, "forced-idr", "1");
            _ = opt(p, "profile", "main");
            _ = opt(p, "no-scenecut", "1");
            _ = opt(p, "b_ref_mode", "disabled");
            var slices_buf: [8]u8 = std.mem.zeroes([8]u8);
            const sl = std.fmt.bufPrint(&slices_buf, "{d}", .{cfg.slices}) catch "4";
            _ = opt(p, "slices", @ptrCast(sl.ptr));
            if (cfg.intra_refresh) {
                _ = opt(p, "intra-refresh", "1");
            }
        } else {
            _ = opt(p, "preset", "ultrafast");
            _ = opt(p, "tune", "zerolatency");
            ctx.*.bit_rate = 0; // let x265 pick crf behaviour
            ctx.*.rc_max_rate = 0;
            ctx.*.rc_buffer_size = 0;
            var xp: [96]u8 = std.mem.zeroes([96]u8);
            const xps = std.fmt.bufPrint(&xp, "bframes=0:repeat-headers=1:keyint={d}:log-level=none", .{cfg.keyint}) catch "bframes=0";
            _ = opt(p, "x265-params", @ptrCast(xps.ptr));
        }

        ret = ca.avcodec_open2(ctx, codec, null);
        if (ret < 0) {
            wire.log("encoder: {s} open failed: {s}", .{ name, avErr(ret) });
            // retry without intra refresh once (some Pascal drivers reject it)
            if (!software and cfg.intra_refresh) {
                _ = opt(p, "intra-refresh", "0");
                ctx.*.gop_size = @intCast(@min(cfg.keyint, 60));
                ret = ca.avcodec_open2(ctx, codec, null);
            }
            if (ret < 0) {
                var ctxi: [*c]ca.AVCodecContext = ctx;
                ca.avcodec_free_context(&ctxi);
                return error.OpenFailed;
            }
        }

        self.ctx = ctx;
        self.software = software;
        self.name = name;
    }

    fn finishInit(self: *Encoder) !void {
        const cfg = self.cfg;
        const ctx = self.ctx orelse return error.NoContext;

        self.frame = ca.av_frame_alloc() orelse return error.FrameAlloc;
        self.frame.?.*.format = ctx.*.pix_fmt;
        self.frame.?.*.width = @intCast(cfg.width);
        self.frame.?.*.height = @intCast(cfg.height);
        if (ca.av_frame_get_buffer(self.frame, 32) < 0) return error.FrameBuffer;
        self.pkt = ca.av_packet_alloc() orelse return error.PacketAlloc;

        if (self.software) {
            self.sws = ca.sws_getContext(
                @intCast(cfg.width),
                @intCast(cfg.height),
                cfg.src_pix_fmt,
                @intCast(cfg.width),
                @intCast(cfg.height),
                ca.AV_PIX_FMT_YUV420P,
                ca.SWS_BILINEAR,
                null,
                null,
                null,
            );
            if (self.sws == null) return error.SwsFailed;
        }

        wire.log("encoder: {s} {d}x{d} @{d}fps {d}kbps intra_refresh={} software={}", .{
            self.name, cfg.width, cfg.height, cfg.fps, cfg.bitrate_kbps, cfg.intra_refresh, self.software,
        });
    }

    pub fn requestIdr(self: *Encoder) void {
        self.force_idr = true;
    }

    /// Encodes one captured frame (capture stride in bytes).
    pub fn encode(self: *Encoder, data: []const u8, stride: usize) !void {
        const f = self.frame.?;
        if (ca.av_frame_make_writable(f) < 0) return error.FrameNotWritable;

        if (self.software) {
            var src: [4][*c]const u8 = .{ data.ptr, null, null, null };
            var src_stride: [4]c_int = .{ @intCast(stride), 0, 0, 0 };
            var dst: [4][*c]u8 = .{ f.*.data[0], f.*.data[1], f.*.data[2], f.*.data[3] };
            var dst_stride: [4]c_int = .{ f.*.linesize[0], f.*.linesize[1], f.*.linesize[2], f.*.linesize[3] };
            _ = ca.sws_scale(self.sws, @ptrCast(&src), @ptrCast(&src_stride), 0, @intCast(self.cfg.height), @ptrCast(&dst), @ptrCast(&dst_stride));
        } else {
            const w_bytes = @as(usize, self.cfg.width) * 4;
            var y: usize = 0;
            while (y < self.cfg.height) : (y += 1) {
                const src = data[y * stride .. y * stride + w_bytes];
                const dst = f.*.data[0][y * @as(usize, @intCast(f.*.linesize[0])) ..][0..w_bytes];
                @memcpy(dst, src);
            }
        }

        f.*.pts = @intCast(self.frames_sent * (1_000_000 / self.cfg.fps));
        if (self.force_idr or self.frames_sent == 0) {
            f.*.pict_type = ca.AV_PICTURE_TYPE_I;
            f.*.flags |= ca.AV_FRAME_FLAG_KEY;
            self.force_idr = false;
        } else {
            f.*.pict_type = ca.AV_PICTURE_TYPE_NONE;
        }

        const ret = ca.avcodec_send_frame(self.ctx, f);
        if (ret < 0) {
            wire.log("encoder: send_frame failed: {s}", .{avErr(ret)});
            return error.SendFailed;
        }
        self.frames_sent += 1;
        try self.drain();
    }

    pub fn drain(self: *Encoder) !void {
        while (true) {
            const ret = ca.avcodec_receive_packet(self.ctx, self.pkt);
            if (ret == ca.AVERROR(ca.EAGAIN) or ret == ca.AVERROR_EOF) return;
            if (ret < 0) {
                wire.log("encoder: receive_packet failed: {s}", .{avErr(ret)});
                return error.ReceiveFailed;
            }
            const p = self.pkt.?;
            const n: usize = @intCast(p.size);
            const buf: []const u8 = p.data[0..n];
            const key = (p.flags & ca.AV_PKT_FLAG_KEY) != 0;
            self.bytes_out += n;
            if (key) self.first_keyframe_seen = true;
            self.on_packet(self.user, buf, key);
            ca.av_packet_unref(p);
        }
    }

    pub fn flush(self: *Encoder) void {
        _ = ca.avcodec_send_frame(self.ctx, null);
        self.drain() catch {};
    }
};

fn opt(priv_data: ?*anyopaque, name: [*:0]const u8, value: [*:0]const u8) c_int {
    return ca.av_opt_set(priv_data, name, value, 0);
}

fn avErr(code: c_int) []const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    if (ca.av_strerror(code, &S.buf, S.buf.len) < 0) return "unknown";
    return std.mem.sliceTo(&S.buf, 0);
}
