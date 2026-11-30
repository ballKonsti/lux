//! Wayland client: xdg-shell window + zwp_linux_dmabuf_v1 zero-copy presentation
//! + wl_seat capture (keyboard / pointer -> wire input events).
const std = @import("std");
const wire = @import("wire");
pub const c = wire.c;
const dbuf = @import("decoder.zig");

pub const InputFn = *const fn (user: ?*anyopaque, evt: wire.InputHdr) void;

const NSLOT: usize = 8;

const Slot = struct {
    busy: bool = false,
    buffer: ?*c.struct_wl_buffer = null,
    tag: ?*anyopaque = null,
};

pub const Presenter = struct {
    display: ?*c.struct_wl_display = null,
    registry: ?*c.struct_wl_registry = null,
    compositor: ?*c.struct_wl_compositor = null,
    xdg_wm_base: ?*c.struct_xdg_wm_base = null,
    dmabuf: ?*c.struct_zwp_linux_dmabuf_v1 = null,
    seat: ?*c.struct_wl_seat = null,
    keyboard: ?*c.struct_wl_keyboard = null,
    pointer: ?*c.struct_wl_pointer = null,

    surface: ?*c.struct_wl_surface = null,
    xdg_surface: ?*c.struct_xdg_surface = null,
    xdg_toplevel: ?*c.struct_xdg_toplevel = null,

    width: u32 = 0,
    height: u32 = 0,
    stream_w: u32 = 0,
    stream_h: u32 = 0,
    configured: bool = false,
    title: [:0]const u8 = "lux-client",

    slots: [NSLOT]Slot = std.mem.zeroes([NSLOT]Slot),
    input_cb: ?InputFn = null,
    tag_cb: ?*const fn (tag: ?*anyopaque) void = null,
    input_user: ?*anyopaque = null,
    last_x: f64 = 0,
    last_y: f64 = 0,
    have_last: bool = false,
    sent_events: u64 = 0,
    seq: u32 = 0,
    presents: u64 = 0,
    busy_drops: u64 = 0,
    int_dmabuf: bool = false,

    pub var tagRelease: ?*const fn (tag: ?*anyopaque) void = null;

    pub fn init(width: u32, height: u32, input_cb: ?InputFn, input_user: ?*anyopaque) !*Presenter {
        const self = try std.heap.c_allocator.create(Presenter);
        self.* = .{ .width = width, .height = height, .input_cb = input_cb, .input_user = input_user };

        self.display = c.wl_display_connect(null);
        if (self.display == null) return error.WaylandConnectFailed;
        self.registry = c.wl_display_get_registry(self.display);
        _ = c.wl_registry_add_listener(self.registry, &registry_listener, self);
        _ = c.wl_display_roundtrip(self.display);
        _ = c.wl_display_roundtrip(self.display);

        if (self.compositor == null) return error.NoCompositor;
        if (self.xdg_wm_base == null) return error.NoXdgShell;
        if (self.dmabuf == null) return error.NoLinuxDmabuf;

        self.surface = c.wl_compositor_create_surface(self.compositor);
        self.xdg_surface = c.xdg_wm_base_get_xdg_surface(self.xdg_wm_base, self.surface);
        _ = c.xdg_surface_add_listener(self.xdg_surface, &xdg_surface_listener, self);
        self.xdg_toplevel = c.xdg_surface_get_toplevel(self.xdg_surface);
        _ = c.xdg_toplevel_add_listener(self.xdg_toplevel, &toplevel_listener, self);
        c.xdg_toplevel_set_title(self.xdg_toplevel, self.title.ptr);
        c.xdg_toplevel_set_app_id(self.xdg_toplevel, "lux");
        c.wl_surface_commit(self.surface);

        var spins: usize = 0;
        while (!self.configured and spins < 64) : (spins += 1) {
            if (c.wl_display_dispatch(self.display) < 0) return error.DispatchFailed;
        }
        if (!self.configured) return error.NotConfigured;
        wire.log("present: window {d}x{d} ready (dmabuf={})", .{ self.width, self.height, self.int_dmabuf });
        return self;
    }

    /// Pushes one exported DMA-BUF. Returns false when every slot is still held.
    pub fn submit(self: *Presenter, d: dbuf.Dmabuf) !bool {
        return self.submitKeep(d, null);
    }

    /// Same as submit(), but attaches `tag` to the slot; tag_cb() runs on release.
    pub fn submitKeep(self: *Presenter, d: dbuf.Dmabuf, tag: ?*anyopaque) !bool {
        var idx: ?usize = null;
        for (self.slots, 0..) |s, i| {
            if (!s.busy) {
                idx = i;
                break;
            }
        }
        const i = idx orelse {
            self.busy_drops += 1;
            return false;
        };

        const params = c.zwp_linux_dmabuf_v1_create_params(self.dmabuf);
        if (params == null) return error.NoParams;
        const mod_hi: u32 = @intCast((d.modifier >> 32) & 0xffff_ffff);
        const mod_lo: u32 = @intCast(d.modifier & 0xffff_ffff);
        var pl: u32 = 0;
        while (pl < d.n_planes) : (pl += 1) {
            c.zwp_linux_buffer_params_v1_add(params, d.fds[pl], @intCast(pl), d.offsets[pl], d.strides[pl], mod_hi, mod_lo);
        }
        const buf = c.zwp_linux_buffer_params_v1_create_immed(params, @intCast(d.width), @intCast(d.height), d.fourcc, 0);
        c.zwp_linux_buffer_params_v1_destroy(params);
        if (buf == null) return error.BufferFailed;

        self.slots[i].busy = true;
        self.slots[i].buffer = buf;
        self.slots[i].tag = tag;
        _ = c.wl_buffer_add_listener(buf, &buffer_listener, &self.slots[i]);

        c.wl_surface_attach(self.surface, buf, 0, 0);
        c.wl_surface_damage(self.surface, 0, 0, @intCast(d.width), @intCast(d.height));
        c.wl_surface_commit(self.surface);
        _ = c.wl_display_flush(self.display);
        self.presents += 1;
        self.stream_w = d.width;
        self.stream_h = d.height;
        return true;
    }

    /// Non-blocking event pump (buffer releases + input).
    pub fn pump(self: *Presenter) void {
        const fd = c.wl_display_get_fd(self.display);
        _ = c.wl_display_flush(self.display);
        if (c.wl_display_prepare_read(self.display) == 0) {
            var pfd = c.struct_pollfd{ .fd = fd, .events = c.POLLIN, .revents = 0 };
            const r = c.poll(&pfd, 1, 0);
            if (r > 0) {
                _ = c.wl_display_read_events(self.display);
            } else {
                c.wl_display_cancel_read(self.display);
            }
        }
        _ = c.wl_display_dispatch_pending(self.display);
    }

    pub fn blockingRoundtrip(self: *Presenter) void {
        _ = c.wl_display_roundtrip(self.display);
    }

    pub fn sendInput(self: *Presenter, evt: u16, code: u16, value: i32) void {
        if (self.input_cb) |cb| {
            self.seq +%= 1;
            cb(self.input_user, .{
                .evt = evt,
                .code = code,
                .value = value,
                .seq = self.seq,
                .ts_us = wire.nowUs(),
            });
            self.sent_events += 1;
        }
    }

    // ------------------------------------------------------------ listeners

    fn onGlobal(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32, iface: ?[*:0]const u8, version: u32) callconv(.c) void {
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        const i: []const u8 = std.mem.span(iface.?);
        if (std.mem.eql(u8, i, "wl_compositor")) {
            self.compositor = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_compositor_interface, @min(version, 4)));
        } else if (std.mem.eql(u8, i, "xdg_wm_base")) {
            self.xdg_wm_base = @ptrCast(c.wl_registry_bind(reg, name, &c.xdg_wm_base_interface, @min(version, 2)));
        } else if (std.mem.eql(u8, i, "zwp_linux_dmabuf_v1")) {
            self.dmabuf = @ptrCast(c.wl_registry_bind(reg, name, &c.zwp_linux_dmabuf_v1_interface, @min(version, 3)));
            _ = c.zwp_linux_dmabuf_v1_add_listener(self.dmabuf, &dmabuf_listener, self);
        } else if (std.mem.eql(u8, i, "wl_seat")) {
            self.seat = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_seat_interface, @min(version, 5)));
            _ = c.wl_seat_add_listener(self.seat, &seat_listener, self);
        }
    }

    fn onGlobalRemove(data: ?*anyopaque, reg: ?*c.struct_wl_registry, name: u32) callconv(.c) void {
        _ = data;
        _ = reg;
        _ = name;
    }

    fn onDmabufFormat(data: ?*anyopaque, dm: ?*c.struct_zwp_linux_dmabuf_v1, format: u32) callconv(.c) void {
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        _ = dm;
        // DRM_FORMAT_NV12 == 'NV12'
        if (format == 0x3231564E) self.int_dmabuf = true;
    }

    fn onDmabufModifier(data: ?*anyopaque, dm: ?*c.struct_zwp_linux_dmabuf_v1, format: u32, mod_hi: u32, mod_lo: u32) callconv(.c) void {
        _ = data;
        _ = dm;
        _ = format;
        _ = mod_hi;
        _ = mod_lo;
    }

    fn onWmBasePing(data: ?*anyopaque, base: ?*c.struct_xdg_wm_base, serial: u32) callconv(.c) void {
        _ = data;
        c.xdg_wm_base_pong(base, serial);
    }

    fn onXdgConfigure(data: ?*anyopaque, xs: ?*c.struct_xdg_surface, serial: u32) callconv(.c) void {
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        c.xdg_surface_ack_configure(xs, serial);
        self.configured = true;
    }

    fn onToplevelConfigure(data: ?*anyopaque, tl: ?*c.struct_xdg_toplevel, w: i32, h: i32, states: ?*c.struct_wl_array) callconv(.c) void {
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        _ = tl;
        _ = states;
        if (w > 0 and h > 0) {
            self.width = @intCast(w);
            self.height = @intCast(h);
        }
    }

    fn onToplevelClose(data: ?*anyopaque, tl: ?*c.struct_xdg_toplevel) callconv(.c) void {
        _ = data;
        _ = tl;
    }

    fn onBufferRelease(data: ?*anyopaque, buf: ?*c.struct_wl_buffer) callconv(.c) void {
        const slot: *Slot = @ptrCast(@alignCast(data.?));
        c.wl_buffer_destroy(buf);
        slot.buffer = null;
        slot.busy = false;
        if (slot.tag) |t| {
            if (Presenter.tagRelease) |cb| cb(t);
        }
        slot.tag = null;
    }

    fn onSeatCaps(data: ?*anyopaque, seat: ?*c.struct_wl_seat, caps: u32) callconv(.c) void {
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        // WL_SEAT_CAPABILITY_POINTER = 1, KEYBOARD = 2
        if ((caps & 1) != 0 and self.pointer == null) {
            self.pointer = c.wl_seat_get_pointer(seat);
            _ = c.wl_pointer_add_listener(self.pointer, &pointer_listener, self);
        }
        if ((caps & 2) != 0 and self.keyboard == null) {
            self.keyboard = c.wl_seat_get_keyboard(seat);
            _ = c.wl_keyboard_add_listener(self.keyboard, &keyboard_listener, self);
        }
    }

    fn onSeatName(data: ?*anyopaque, seat: ?*c.struct_wl_seat, name: ?[*:0]const u8) callconv(.c) void {
        _ = data;
        _ = seat;
        _ = name;
    }

    fn onKeymap(data: ?*anyopaque, kb: ?*c.struct_wl_keyboard, format: u32, fd: c_int, size: u32) callconv(.c) void {
        _ = data;
        _ = kb;
        _ = format;
        _ = size;
        _ = c.close(fd);
    }

    fn onEnterKb(data: ?*anyopaque, kb: ?*c.struct_wl_keyboard, serial: u32, surface: ?*c.struct_wl_surface, keys: ?*c.struct_wl_array) callconv(.c) void {
        _ = data;
        _ = kb;
        _ = serial;
        _ = surface;
        _ = keys;
    }

    fn onLeaveKb(data: ?*anyopaque, kb: ?*c.struct_wl_keyboard, serial: u32, surface: ?*c.struct_wl_surface) callconv(.c) void {
        _ = data;
        _ = kb;
        _ = serial;
        _ = surface;
    }

    fn onKey(data: ?*anyopaque, kb: ?*c.struct_wl_keyboard, serial: u32, time: u32, key: u32, state: u32) callconv(.c) void {
        _ = kb;
        _ = serial;
        _ = time;
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        // wl_keyboard key codes are evdev codes + 8
        if (key < 8) return;
        self.sendInput(wire.Evt.key, @intCast(key - 8), @intCast(state));
    }

    fn onModifiers(data: ?*anyopaque, kb: ?*c.struct_wl_keyboard, serial: u32, dep: u32, lat: u32, lock: u32, group: u32) callconv(.c) void {
        _ = data;
        _ = kb;
        _ = serial;
        _ = dep;
        _ = lat;
        _ = lock;
        _ = group;
    }

    fn onRepeatInfo(data: ?*anyopaque, kb: ?*c.struct_wl_keyboard, rate: i32, delay: i32) callconv(.c) void {
        _ = data;
        _ = kb;
        _ = rate;
        _ = delay;
    }

    fn onPointerEnter(data: ?*anyopaque, p: ?*c.struct_wl_pointer, serial: u32, surface: ?*c.struct_wl_surface, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        _ = p;
        _ = serial;
        _ = surface;
        self.last_x = wlToDouble(sx);
        self.last_y = wlToDouble(sy);
        self.have_last = true;
    }

    fn onPointerLeave(data: ?*anyopaque, p: ?*c.struct_wl_pointer, serial: u32, surface: ?*c.struct_wl_surface) callconv(.c) void {
        _ = data;
        _ = p;
        _ = serial;
        _ = surface;
    }

    fn onPointerMotion(data: ?*anyopaque, p: ?*c.struct_wl_pointer, time: u32, sx: c.wl_fixed_t, sy: c.wl_fixed_t) callconv(.c) void {
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        _ = p;
        _ = time;
        const x = wlToDouble(sx);
        const y = wlToDouble(sy);
        if (self.have_last) {
            const dx = x - self.last_x;
            const dy = y - self.last_y;
            // window pixels -> remote framebuffer pixels
            var scale: f64 = 1.0;
            if (self.width > 0 and self.stream_w > 0) {
                scale = @as(f64, @floatFromInt(self.stream_w)) / @as(f64, @floatFromInt(self.width));
            }
            const ix: i32 = @intFromFloat(dx * scale);
            const iy: i32 = @intFromFloat(dy * scale);
            if (ix != 0) self.sendInput(wire.Evt.rel, 0, ix); // REL_X
            if (iy != 0) self.sendInput(wire.Evt.rel, 1, iy); // REL_Y
        }
        self.last_x = x;
        self.last_y = y;
        self.have_last = true;
    }

    fn onPointerButton(data: ?*anyopaque, p: ?*c.struct_wl_pointer, serial: u32, time: u32, button: u32, state: u32) callconv(.c) void {
        _ = p;
        _ = serial;
        _ = time;
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        self.sendInput(wire.Evt.btn, @intCast(button), @intCast(state));
    }

    fn onPointerAxis(data: ?*anyopaque, p: ?*c.struct_wl_pointer, time: u32, axis: u32, value: c.wl_fixed_t) callconv(.c) void {
        _ = p;
        _ = time;
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        const v = wlToDouble(value);
        var steps: i32 = @intFromFloat(@round(v / 15.0));
        if (steps == 0 and v != 0) steps = if (v > 0) 1 else -1;
        // axis 0 = vertical (REL_WHEEL=8), 1 = horizontal (REL_HWHEEL=6)
        if (axis == 0) {
            self.sendInput(wire.Evt.scroll, 0, steps);
        } else {
            self.sendInput(wire.Evt.scroll, 1, steps);
        }
    }

    fn onPointerFrame(data: ?*anyopaque, p: ?*c.struct_wl_pointer) callconv(.c) void {
        _ = data;
        _ = p;
    }

    fn onPointerAxisSource(data: ?*anyopaque, p: ?*c.struct_wl_pointer, src: u32) callconv(.c) void {
        _ = data;
        _ = p;
        _ = src;
    }

    fn onPointerAxisStop(data: ?*anyopaque, p: ?*c.struct_wl_pointer, time: u32, axis: u32) callconv(.c) void {
        _ = data;
        _ = p;
        _ = time;
        _ = axis;
    }

    fn onPointerAxisDiscrete(data: ?*anyopaque, p: ?*c.struct_wl_pointer, axis: u32, discrete: i32) callconv(.c) void {
        _ = p;
        const self: *Presenter = @ptrCast(@alignCast(data.?));
        if (axis == 0) self.sendInput(wire.Evt.scroll, 0, discrete) else self.sendInput(wire.Evt.scroll, 1, discrete);
    }
};


fn wlToDouble(v: c.wl_fixed_t) f64 {
    return @as(f64, @floatFromInt(v)) / 256.0;
}

// Wayland stores raw pointers to listener structs -> they must have static lifetime.
const registry_listener: c.struct_wl_registry_listener = .{
    .global = Presenter.onGlobal,
    .global_remove = Presenter.onGlobalRemove,
};
const xdg_surface_listener: c.struct_xdg_surface_listener = .{ .configure = Presenter.onXdgConfigure };
const toplevel_listener: c.struct_xdg_toplevel_listener = .{
    .configure = Presenter.onToplevelConfigure,
    .close = Presenter.onToplevelClose,
};
const buffer_listener: c.struct_wl_buffer_listener = .{ .release = Presenter.onBufferRelease };
const dmabuf_listener: c.struct_zwp_linux_dmabuf_v1_listener = .{
    .format = Presenter.onDmabufFormat,
    .modifier = Presenter.onDmabufModifier,
};
const seat_listener: c.struct_wl_seat_listener = .{
    .capabilities = Presenter.onSeatCaps,
    .name = Presenter.onSeatName,
};
const keyboard_listener: c.struct_wl_keyboard_listener = .{
    .keymap = Presenter.onKeymap,
    .enter = Presenter.onEnterKb,
    .leave = Presenter.onLeaveKb,
    .key = Presenter.onKey,
    .modifiers = Presenter.onModifiers,
    .repeat_info = Presenter.onRepeatInfo,
};
const pointer_listener: c.struct_wl_pointer_listener = .{
    .enter = Presenter.onPointerEnter,
    .leave = Presenter.onPointerLeave,
    .motion = Presenter.onPointerMotion,
    .button = Presenter.onPointerButton,
    .axis = Presenter.onPointerAxis,
    .frame = Presenter.onPointerFrame,
    .axis_source = Presenter.onPointerAxisSource,
    .axis_stop = Presenter.onPointerAxisStop,
    .axis_discrete = Presenter.onPointerAxisDiscrete,
};
