//! /dev/uinput virtual keyboard + mouse injection (host side).
const std = @import("std");
const wire = @import("wire");

pub const ui = wire.c;

pub const Injector = struct {
    fd_ptr: c_int = -1,
    fd_kbd: c_int = -1,

    fn openDev(name: []const u8, is_pointer: bool) !c_int {
        const fd = wire.c.open("/dev/uinput", wire.c.O_WRONLY | wire.c.O_NONBLOCK);
        if (fd < 0) return error.UinputOpenFailed;

        _ = ui.ioctl(fd, ui.UI_SET_EVBIT, @as(c_ulong, ui.EV_SYN));
        _ = ui.ioctl(fd, ui.UI_SET_EVBIT, @as(c_ulong, ui.EV_KEY));

        if (is_pointer) {
            _ = ui.ioctl(fd, ui.UI_SET_EVBIT, @as(c_ulong, ui.EV_REL));
            _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_X));
            _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_Y));
            _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_WHEEL));
            _ = ui.ioctl(fd, ui.UI_SET_RELBIT, @as(c_ulong, ui.REL_HWHEEL));
            _ = ui.ioctl(fd, ui.UI_SET_KEYBIT, @as(c_ulong, ui.BTN_LEFT));
            _ = ui.ioctl(fd, ui.UI_SET_KEYBIT, @as(c_ulong, ui.BTN_RIGHT));
            _ = ui.ioctl(fd, ui.UI_SET_KEYBIT, @as(c_ulong, ui.BTN_MIDDLE));
            _ = ui.ioctl(fd, ui.UI_SET_KEYBIT, @as(c_ulong, ui.BTN_SIDE));
            _ = ui.ioctl(fd, ui.UI_SET_KEYBIT, @as(c_ulong, ui.BTN_EXTRA));
        } else {
            var k: c_ulong = 1;
            while (k <= ui.KEY_MAX) : (k += 1) {
                _ = ui.ioctl(fd, ui.UI_SET_KEYBIT, k);
            }
        }

        var setup = std.mem.zeroes(ui.struct_uinput_setup);
        const n = @min(name.len, setup.name.len - 1);
        @memcpy(setup.name[0..n], name[0..n]);
        setup.id.bustype = ui.BUS_VIRTUAL;
        setup.id.vendor = 0x4C55;
        setup.id.product = if (is_pointer) 0x0001 else 0x0002;
        setup.id.version = 1;
        if (ui.ioctl(fd, ui.UI_DEV_SETUP, &setup) < 0) return error.UinputSetupFailed;
        if (ui.ioctl(fd, ui.UI_DEV_CREATE) < 0) return error.UinputCreateFailed;
        return fd;
    }

    pub fn init(screen_w: u32, screen_h: u32) !*Injector {
        const self = try std.heap.c_allocator.create(Injector);
        self.* = .{};

        self.fd_ptr = openDev("lux-pointer", true) catch |e| {
            wire.log("uinput: pointer device failed ({s}). Fix: sudo usermod -aG input $USER", .{@errorName(e)});
            return error.UinputOpenFailed;
        };
        self.fd_kbd = openDev("lux-keyboard", false) catch |e| {
            wire.log("uinput: keyboard device failed ({s}) - keys disabled", .{@errorName(e)});
            return error.UinputOpenFailed;
        };
        wire.log("uinput: lux-pointer + lux-keyboard created ({d}x{d})", .{ screen_w, screen_h });
        return self;
    }

    fn emitFd(fd: c_int, ev_type: u16, code: u16, value: i32) void {
        if (fd < 0) return;
        var ev = std.mem.zeroes(ui.struct_input_event);
        ev.type = ev_type;
        ev.code = code;
        ev.value = value;
        _ = wire.c.write(fd, &ev, @sizeOf(ui.struct_input_event));
    }

    pub fn emit(self: *Injector, ev_type: u16, code: u16, value: i32) void {
        if (ev_type == ui.EV_KEY and code < 0x100) {
            emitFd(self.fd_kbd, ev_type, code, value);
        } else if (ev_type == ui.EV_KEY) {
            emitFd(self.fd_ptr, ev_type, code, value);
        } else {
            emitFd(self.fd_ptr, ev_type, code, value);
        }
    }

    pub fn syn(self: *Injector) void {
        emitFd(self.fd_ptr, ui.EV_SYN, ui.SYN_REPORT, 0);
        emitFd(self.fd_kbd, ui.EV_SYN, ui.SYN_REPORT, 0);
    }

    /// Applies one wire input event.
    pub fn apply(self: *Injector, h: wire.InputHdr) void {
        switch (h.evt) {
            wire.Evt.key => {
                emitFd(self.fd_kbd, ui.EV_KEY, h.code, h.value);
                emitFd(self.fd_kbd, ui.EV_SYN, ui.SYN_REPORT, 0);
                return;
            },
            wire.Evt.rel => emitFd(self.fd_ptr, ui.EV_REL, h.code, h.value),
            wire.Evt.btn => emitFd(self.fd_ptr, ui.EV_KEY, h.code, h.value),
            wire.Evt.scroll => {
                if (h.code == 1)
                    emitFd(self.fd_ptr, ui.EV_REL, ui.REL_HWHEEL, h.value)
                else
                    emitFd(self.fd_ptr, ui.EV_REL, ui.REL_WHEEL, h.value);
            },
            wire.Evt.abs => emitFd(self.fd_ptr, ui.EV_ABS, h.code, h.value),
            else => {},
        }
        emitFd(self.fd_ptr, ui.EV_SYN, ui.SYN_REPORT, 0);
    }
};
