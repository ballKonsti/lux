//! Zig wrapper over the NVENC SDK shim (src/host/nvenc_shim.c).
//! Direct SDK use (API 13.0) is required because FFmpeg's own hevc_nvenc wrapper
//! refuses anything below API 13.1, which the 580 driver branch never provides
//! on Pascal.
const std = @import("std");
const wire = @import("wire");

pub const PacketFn = *const fn (user: ?*anyopaque, data: []const u8, keyframe: bool) void;

const NSWS: usize = 4;

const ConvJob = struct {
    sws: *wire.c.struct_SwsContext,
    src: [*]const u8,
    src_stride: usize,
    dst_y: [*]u8,
    dst_uv: [*]u8,
    pitch: usize,
    y0: usize,
    rows: usize,
};

fn convWorker(job: *ConvJob) void {
    const c = wire.c;
    var src: [4][*c]const u8 = .{ job.src + job.y0 * job.src_stride, null, null, null };
    var sstride: [4]c_int = .{ @intCast(job.src_stride), 0, 0, 0 };
    var dst: [4][*c]u8 = .{
        job.dst_y + job.y0 * job.pitch,
        job.dst_uv + (job.y0 / 2) * job.pitch,
        null,
        null,
    };
    var dstride: [4]c_int = .{ @intCast(job.pitch), @intCast(job.pitch), 0, 0 };
    _ = c.sws_scale(job.sws, @ptrCast(&src), @ptrCast(&sstride), 0, @intCast(job.rows), @ptrCast(&dst), @ptrCast(&dstride));
}

const Cb = *const fn (user: ?*anyopaque, data: ?*const anyopaque, len: c_int, key: c_int) callconv(.c) void;

extern fn lux_nv_create(
    w: c_int,
    h: c_int,
    fps: c_int,
    kbps: c_int,
    keyint: c_int,
    intra: c_int,
    slices: c_int,
    rgb: c_int,
    err: [*]u8,
    errlen: c_int,
) ?*anyopaque;
extern fn lux_nv_encode(e: ?*anyopaque, data: [*]const u8, stride: c_int, force_idr: c_int, cb: Cb, user: ?*anyopaque) c_int;
extern fn lux_nv_flush(e: ?*anyopaque, cb: Cb, user: ?*anyopaque) void;
extern fn lux_nv_destroy(e: ?*anyopaque) void;

pub const Config = struct {
    width: u32,
    height: u32,
    fps: u32 = 60,
    bitrate_kbps: u32 = 20000,
    keyint: u32 = 300,
    intra_refresh: bool = true,
    slices: u32 = 4,
    /// Feed ARGB/ABGR straight to NVENC (skips the CPU NV12 conversion).
    rgb: bool = false,
    /// AVPixelFormat of the incoming capture buffer (BGR0 or BGRA).
    src_pix_fmt: c_int = 0,
};

pub const Encoder = struct {
    handle: ?*anyopaque = null,
    sws: [NSWS]?*wire.c.struct_SwsContext = .{ null, null, null, null },
    yuv: []u8 = &.{},
    rgb: bool = false,
    sws_us: u64 = 0,
    cfg: Config = undefined,
    on_packet: PacketFn = undefined,
    user: ?*anyopaque = null,
    force_idr: bool = false,
    frames_sent: u64 = 0,
    bytes_out: u64 = 0,
    name: []const u8 = "hevc_nvenc (SDK 13.0)",
    software: bool = false,

    pub fn init(cfg: Config, on_packet: PacketFn, user: ?*anyopaque) !*Encoder {
        const self = try std.heap.c_allocator.create(Encoder);
        self.* = .{ .cfg = cfg, .on_packet = on_packet, .user = user };

        var errbuf: [256]u8 = std.mem.zeroes([256]u8);
        const h = lux_nv_create(
            @intCast(cfg.width),
            @intCast(cfg.height),
            @intCast(cfg.fps),
            @intCast(cfg.bitrate_kbps),
            @intCast(cfg.keyint),
            @intFromBool(cfg.intra_refresh),
            @intCast(cfg.slices),
            @intFromBool(cfg.rgb),
            &errbuf,
            @intCast(errbuf.len),
        );
        if (h == null) {
            wire.log("nvenc: {s}", .{std.mem.sliceTo(&errbuf, 0)});
            return error.NvencInitFailed;
        }
        self.handle = h;
        const c = wire.c;
        self.rgb = cfg.rgb;
        if (cfg.rgb) {
            wire.log("nvenc: RGB input (no CPU colour conversion)", .{});
            return self;
        }
        // one context per worker: SwsContext is not thread-safe
        for (&self.sws) |*sp| {
            sp.* = c.sws_getContext(
                @intCast(cfg.width),
                @intCast(cfg.height),
                @intCast(cfg.src_pix_fmt),
                @intCast(cfg.width),
                @intCast(cfg.height),
                c.AV_PIX_FMT_NV12,
                c.SWS_POINT, // nearest-neighbour chroma: fastest screen-content conversion
                null,
                null,
                null,
            );
            if (sp.* == null) return error.SwsFailed;
        }
        self.yuv = try std.heap.c_allocator.alloc(u8, @as(usize, cfg.width) * cfg.height * 3 / 2);
        wire.log("nvenc: SDK session {d}x{d} @{d}fps {d}kbps intra_refresh={} slices={d}", .{
            cfg.width, cfg.height, cfg.fps, cfg.bitrate_kbps, cfg.intra_refresh, cfg.slices,
        });
        return self;
    }

    pub fn requestIdr(self: *Encoder) void {
        self.force_idr = true;
    }

    pub fn encode(self: *Encoder, data: []const u8, stride: usize) !void {
        const w: usize = self.cfg.width;
        const h: usize = self.cfg.height;
        const t_conv = wire.nowUs();
        // BGRA/XRGB -> NV12, split into NSWS horizontal bands (even row counts so
        // the 4:2:0 chroma rows stay aligned).
        const band: usize = ((h / NSWS) / 2) * 2;
        var jobs: [NSWS]ConvJob = undefined;
        var threads: [NSWS]?std.Thread = std.mem.zeroes([NSWS]?std.Thread);
        for (0..NSWS) |i| {
            const y0 = i * band;
            const rows = if (i == NSWS - 1) h - y0 else band;
            jobs[i] = .{
                .sws = self.sws[i].?,
                .src = data.ptr,
                .src_stride = stride,
                .dst_y = self.yuv.ptr,
                .dst_uv = self.yuv.ptr + w * h,
                .pitch = w,
                .y0 = y0,
                .rows = rows,
            };
            threads[i] = std.Thread.spawn(.{}, convWorker, .{&jobs[i]}) catch null;
        }
        for (0..NSWS) |i| {
            if (threads[i]) |t| t.join() else convWorker(&jobs[i]);
        }

        self.sws_us += wire.nowUs() - t_conv;
        const payload = if (self.rgb) data else self.yuv;
        const pstride: usize = if (self.rgb) stride else @as(usize, self.cfg.width);
        const force = self.force_idr or self.frames_sent == 0;
        const rc = lux_nv_encode(
            self.handle,
            payload.ptr,
            @intCast(pstride),
            @intFromBool(force),
            trampoline,
            self,
        );
        if (rc != 0) {
            wire.log("nvenc: encode failed ({d})", .{rc});
            return error.EncodeFailed;
        }
        self.force_idr = false;
        self.frames_sent += 1;
    }

    pub fn flush(self: *Encoder) void {
        lux_nv_flush(self.handle, trampoline, self);
    }

    fn trampoline(user: ?*anyopaque, data: ?*const anyopaque, len: c_int, key: c_int) callconv(.c) void {
        const self: *Encoder = @ptrCast(@alignCast(user.?));
        if (len <= 0 or data == null) return;
        const bytes: []const u8 = @as([*]const u8, @ptrCast(data.?))[0..@intCast(len)];
        self.bytes_out += bytes.len;
        self.on_packet(self.user, bytes, key != 0);
    }
};
