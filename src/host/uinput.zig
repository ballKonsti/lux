//! /dev/uinput virtual keyboard + mouse injection (host side).
const std = @import("std");
const wire = @import("wire");

pub const ui = wire.c;

pub const Injector = struct {
    fd: c_int = -1,
    abs_ok: bool = false,

    pub fn init(screen_w: u32, screen_h: u32) !*Injector {
        const self = try std.heap.c_allocator.create(Injector);
        self.* = .{};

        const fd = wire.c.open("/dev/uinput", wire.c.O_WRONLY | wire.c.O_NONBLOCK);
        if (fd < 0) {
            wire.log("uinput: cannot open /dev/uinput ({s}). Fix: sudo usermod -aG input $USER", .{wire.errnoStr()});
            return error.UinputOpenFailed;
        }
        self.fd = fd;

        _ = ui.ioctl(fd, ui.UI_SET_EVBIT, @as(c_ulong, ui.EV_KEY));
        _ = ui.ioctl(fd, ui.UI_SET_EVBIT, @as(c_ulong, ui.EV_REL));
        _ = ui.ioctl(fd, ui.UI_SET_EVBIT, @as(c_ulong, ui.EV_ABS));
        _ = ui.ioctl(fd, ui.UI_SET_EVBIT, @as(c_ulong, ui.EV_SYN));

        var k: c_ulong = 1;
        while (k <= ui.KEY_MAX) : (k += 1) {
            _ = ui.ioctl(fd, ui.UI_SET_KEYBIT, k);
        }
        _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_X));
        _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_Y));
        _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_WHEEL));
        _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_HWHEEL));
        _ = ui.ioctl(fd, ui.UI_SET_ABSBIT, @as(c_ulong, ui.ABS_X));
        _ = ui.ioctl(fd, ui.UI_SET_ABSBIT, @as(c_ulong, ui.ABS_Y));

        var absx = std.mem.zeroes(ui.struct_uinput_abs_setup);
        absx.code = ui.ABS_X;
        absx.absinfo.minimum = 0;
        absx.absinfo.maximum = if (screen_w > 0) @intCast(screen_w) else 32767;
        _ = ui.ioctl(fd, ui.UI_ABS_SETUP, &absx);
        var absy = std.mem.zeroes(ui.struct_uinput_abs_setup);
        absy.code = ui.ABS_Y;
        absy.absinfo.minimum = 0;
        absy.absinfo.maximum = if (screen_h > 0) @intCast(screen_h) else 32767;
        _ = ui.ioctl(fd, ui.UI_ABS_SETUP, &absy);

        var setup = std.mem.zeroes(ui.struct_uinput_setup);
        const name = "lux-virtual-device";
        @memcpy(setup.name[0..name.len], name);
        setup.id.bustype = ui.BUS_USB;
        setup.id.vendor = 0x4C55;
        setup.id.product = 0x5831;
        setup.id.version = 1;
        if (ui.ioctl(fd, ui.UI_DEV_SETUP, &setup) < 0) {
            wire.log("uinput: UI_DEV_SETUP failed: {s}", .{wire.errnoStr()});
            return error.UinputSetupFailed;
        }
        if (ui.ioctl(fd, ui.UI_DEV_CREATE) < 0) {
            wire.log("uinput: UI_DEV_CREATE failed: {s}", .{wire.errnoStr()});
            return error.UinputCreateFailed;
        }
        _ = ui.ioctl(fd, ui.UI_SET_ABSBIT, @as(c_ulong, ui.ABS_X));
        wire.log("uinput: virtual device created ({d}x{d})", .{ screen_w, screen_h });
        return self;
    }

    pub fn emit(self: *Injector, ev_type: u16, code: u16, value: i32) void {
        var ev = std.mem.zeroes(ui.struct_input_event);
        ev.type = ev_type;
        ev.code = code;
        ev.value = value;
        _ = wire.c.write(self.fd, &ev, @sizeOf(ui.struct_input_event));
    }

    pub fn syn(self: *Injector) void {
        self.emit(ui.EV_SYN, ui.SYN_REPORT, 0);
    }

    /// Applies one wire input event.
    pub fn apply(self: *Injector, h: wire.InputHdr) void {
        switch (h.evt) {
            wire.Evt.key => self.emit(ui.EV_KEY, h.code, h.value),
            wire.Evt.rel => self.emit(ui.EV_REL, h.code, h.value),
            wire.Evt.btn => self.emit(ui.EV_KEY, h.code, h.value),
            wire.Evt.scroll => {
                if (h.code == 1) self.emit(ui.EV_REL, ui.REL_HWHEEL, h.value) else self.emit(ui.EV_REL, ui.REL_WHEEL, h.value);
            },
            wire.Evt.abs => self.emit(ui.EV_ABS, h.code, h.value),
            else => {},
        }
        self.syn();
    }

    pub fn deinit(self: *Injector) void {
        if (self.fd >= 0) {
            _ = ui.ioctl(self.fd, ui.UI_DEV_DESTROY, 0);
            _ = wire.c.close(self.fd);
        }
    }
};
