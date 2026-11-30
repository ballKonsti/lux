//! VA-API (iHD) HEVC decoder; frames stay as VAAPI surfaces and are exported
//! as DRM PRIME 2 DMA-BUFs for zero-copy Wayland presentation.
const std = @import("std");
const wire = @import("wire");
pub const c = wire.c;

pub const FrameFn = *const fn (user: ?*anyopaque, frame: *c.AVFrame) void;
pub const ErrFn = *const fn (user: ?*anyopaque, msg: []const u8) void;

pub const Dmabuf = struct {
    n_planes: u32 = 1,
    fds: [4]c_int = .{ -1, -1, -1, -1 },
    offsets: [4]u32 = .{ 0, 0, 0, 0 },
    strides: [4]u32 = .{ 0, 0, 0, 0 },
    fourcc: u32 = 0,
    modifier: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,

    /// Closes every unique plane fd (called once the wl_buffer has been created).
    pub fn closeFds(self: *const Dmabuf) void {
        var i: u32 = 0;
        while (i < self.n_planes) : (i += 1) {
            var dup = false;
            var j: u32 = 0;
            while (j < i) : (j += 1) {
                if (self.fds[j] == self.fds[i]) dup = true;
            }
            if (!dup and self.fds[i] >= 0) _ = c.close(self.fds[i]);
        }
    }
};

pub const Decoder = struct {
    ctx: ?*c.AVCodecContext = null,
    parser: ?*c.AVCodecParserContext = null,
    pkt: ?*c.AVPacket = null,
    dev: ?*c.AVBufferRef = null,
    display: c.VADisplay = null,
    on_frame: FrameFn = undefined,
    user: ?*anyopaque = null,
    on_err: ?ErrFn = null,
    hw: bool = false,
    frames_decoded: u64 = 0,
    decode_us: u64 = 0,
    last_frame: ?*c.AVFrame = null,

    pub fn init(on_frame: FrameFn, user: ?*anyopaque) !*Decoder {
        const self = try std.heap.c_allocator.create(Decoder);
        self.* = .{ .on_frame = on_frame, .user = user };

        const codec = c.avcodec_find_decoder_by_name("hevc") orelse return error.NoHevcDecoder;
        const ctx = c.avcodec_alloc_context3(codec) orelse return error.ContextAlloc;
        self.ctx = ctx;

        // hardware first: VA-API on the Intel iGPU
        var dev: ?*c.AVBufferRef = null;
        if (c.av_hwdevice_ctx_create(&dev, c.AV_HWDEVICE_TYPE_VAAPI, "/dev/dri/renderD128", null, 0) >= 0) {
            self.dev = dev;
            ctx.*.hw_device_ctx = c.av_buffer_ref(dev);
            ctx.*.get_format = getFormat;
            self.hw = true;
            const hwctx: *c.struct_AVHWDeviceContext = @ptrCast(@alignCast(dev.?.data));
            const vactx: *c.struct_AVVAAPIDeviceContext = @ptrCast(@alignCast(hwctx.hwctx));
            self.display = vactx.display;
            wire.log("decode: VA-API device ready (iHD)", .{});
        } else {
            wire.log("decode: VA-API unavailable, falling back to software", .{});
        }

        ctx.*.flags |= c.AV_CODEC_FLAG_LOW_DELAY;
        ctx.*.thread_count = 1;
        const ret = c.avcodec_open2(ctx, codec, null);
        if (ret < 0) {
            wire.log("decode: avcodec_open2 failed: {s}", .{avErr(ret)});
            return error.OpenFailed;
        }
        self.parser = c.av_parser_init(codec.*.id);
        self.pkt = c.av_packet_alloc() orelse return error.PacketAlloc;
        self.last_frame = c.av_frame_alloc() orelse return error.FrameAlloc;
        return self;
    }

    /// Feeds raw Annex-B bytes.
    pub fn feed(self: *Decoder, data: []const u8) !void {
        var ptr: [*c]const u8 = data.ptr;
        var remaining: usize = data.len;
        const parser = self.parser orelse return error.NoParser;
        while (remaining > 0) {
            const ret = c.av_parser_parse2(
                parser,
                self.ctx,
                &self.pkt.?.data,
                &self.pkt.?.size,
                ptr,
                @intCast(remaining),
                c.AV_NOPTS_VALUE,
                c.AV_NOPTS_VALUE,
                0,
            );
            if (ret < 0) return error.ParseFailed;
            ptr += @intCast(ret);
            remaining -= @intCast(ret);
            if (self.pkt.?.size > 0) try self.decodePacket();
        }
    }

    fn decodePacket(self: *Decoder) !void {
        const t0 = wire.nowUs();
        var ret = c.avcodec_send_packet(self.ctx, self.pkt);
        if (ret < 0 and ret != c.AVERROR(c.EAGAIN)) {
            wire.log("decode: send_packet failed: {s}", .{avErr(ret)});
            return;
        }
        while (true) {
            const f = self.last_frame.?;
            ret = c.avcodec_receive_frame(self.ctx, f);
            if (ret == c.AVERROR(c.EAGAIN) or ret == c.AVERROR_EOF) break;
            if (ret < 0) {
                wire.log("decode: receive_frame failed: {s}", .{avErr(ret)});
                break;
            }
            self.frames_decoded += 1;
            self.decode_us += wire.nowUs() - t0;
            // hand off; the callback owns unref'ing
            self.on_frame(self.user, f);
            if (ret == 0) _ = c.av_frame_unref(f);
        }
    }

    /// Exports a decoded VAAPI frame as a single-layer DRM PRIME 2 DMA-BUF.
    pub fn exportDmabuf(self: *Decoder, frame: *c.AVFrame) !Dmabuf {
        if (!self.hw) return error.NotHardware;
        const sid: c.VASurfaceID = @intCast(@intFromPtr(frame.data[3]));
        var desc: c.VADRMPRIMESurfaceDescriptor = std.mem.zeroes(c.VADRMPRIMESurfaceDescriptor);
        const st = c.vaExportSurfaceHandle(
            self.display,
            sid,
            c.VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
            c.VA_EXPORT_SURFACE_READ_ONLY | c.VA_EXPORT_SURFACE_COMPOSED_LAYERS,
            &desc,
        );
        if (st != c.VA_STATUS_SUCCESS) return error.ExportFailed;
        if (desc.num_layers == 0 or desc.num_objects == 0) return error.EmptyExport;
        const layer = desc.layers[0];
        var d = Dmabuf{
            .n_planes = @min(layer.num_planes, 4),
            .fourcc = layer.drm_format,
            .modifier = desc.objects[layer.object_index[0]].drm_format_modifier,
            .width = desc.width,
            .height = desc.height,
        };
        var i: u32 = 0;
        while (i < d.n_planes) : (i += 1) {
            const obj = layer.object_index[i];
            d.fds[i] = desc.objects[obj].fd;
            d.offsets[i] = layer.offset[i];
            d.strides[i] = layer.pitch[i];
        }
        return d;
    }

    pub fn flush(self: *Decoder) void {
        _ = c.avcodec_send_packet(self.ctx, null);
        while (true) {
            const f = self.last_frame.?;
            const ret = c.avcodec_receive_frame(self.ctx, f);
            if (ret < 0) break;
            self.frames_decoded += 1;
            self.on_frame(self.user, f);
            _ = c.av_frame_unref(f);
        }
    }

    fn getFormat(ctx: ?*c.AVCodecContext, pix_fmts: [*c]const c.AVPixelFormat) callconv(.c) c.AVPixelFormat {
        _ = ctx;
        var p = pix_fmts;
        while (p.* != c.AV_PIX_FMT_NONE) : (p += 1) {
            if (p.* == c.AV_PIX_FMT_VAAPI) return c.AV_PIX_FMT_VAAPI;
        }
        return pix_fmts[0];
    }
};

fn avErr(code: c_int) []const u8 {
    const S = struct {
        var buf: [256]u8 = undefined;
    };
    if (c.av_strerror(code, &S.buf, S.buf.len) < 0) return "unknown";
    return std.mem.sliceTo(&S.buf, 0);
}
