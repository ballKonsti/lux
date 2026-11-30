const std = @import("std");

const Proto = struct {
    xml: std.Build.LazyPath,
    hdr: []const u8,
    src: []const u8,
};

const Generated = struct {
    hdr: std.Build.LazyPath,
    src: std.Build.LazyPath,
    hstep: *std.Build.Step.Run,
    cstep: *std.Build.Step.Run,
};

/// Wayland protocol glue is ALWAYS produced by wayland-scanner at build time.
fn genProto(b: *std.Build, p: Proto) Generated {
    const h = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
    h.addFileArg(p.xml);
    const hdr = h.addOutputFileArg(p.hdr);

    const cc = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    cc.addFileArg(p.xml);
    const src = cc.addOutputFileArg(p.src);

    return .{ .hdr = hdr, .src = src, .hstep = h, .cstep = cc };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const xdg = genProto(b, .{
        .xml = .{ .cwd_relative = "/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml" },
        .hdr = "xdg-shell.h",
        .src = "xdg-shell-protocol.c",
    });
    const dmabuf = genProto(b, .{
        .xml = .{ .cwd_relative = "/usr/share/wayland-protocols/stable/linux-dmabuf/linux-dmabuf-v1.xml" },
        .hdr = "linux-dmabuf-v1.h",
        .src = "linux-dmabuf-v1-protocol.c",
    });
    const pcon = genProto(b, .{
        .xml = .{ .cwd_relative = "/usr/share/wayland-protocols/unstable/pointer-constraints/pointer-constraints-unstable-v1.xml" },
        .hdr = "pointer-constraints-v1.h",
        .src = "pointer-constraints-v1-protocol.c",
    });
    const screencopy = genProto(b, .{
        .xml = b.path("proto/wlr-screencopy-unstable-v1.xml"),
        .hdr = "wlr-screencopy-v1.h",
        .src = "wlr-screencopy-v1-protocol.c",
    });

    // ------------------------------------------------------------- lux-host
    const host_mod = b.createModule(.{
        .root_source_file = b.path("src/host/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const host_tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c_host.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    host_tc.addIncludePath(screencopy.hdr.dirname());
    host_tc.addIncludePath(b.path("proto"));
    host_tc.step.dependOn(&screencopy.hstep.step);
    host_tc.step.dependOn(&screencopy.cstep.step);
    host_mod.addCSourceFile(.{ .file = screencopy.src, .flags = &.{} });
    host_mod.addCSourceFiles(.{ .files = &.{"src/host/nvenc_shim.c"}, .flags = &.{} });
    host_mod.addIncludePath(screencopy.hdr.dirname());
    host_mod.addIncludePath(b.path("proto"));
    const host_c = host_tc.createModule();
    host_mod.addImport("c", host_c);
    const host_wire = b.createModule(.{
        .root_source_file = b.path("src/wire.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    host_wire.addImport("c", host_c);
    host_mod.addImport("wire", host_wire);
    host_mod.linkSystemLibrary("avcodec", .{});
    host_mod.linkSystemLibrary("avutil", .{});
    host_mod.linkSystemLibrary("swscale", .{});
    host_mod.linkSystemLibrary("cuda", .{});
    host_mod.linkSystemLibrary("wayland-client", .{});

    const host_exe = b.addExecutable(.{ .name = "lux-host", .root_module = host_mod });
    b.installArtifact(host_exe);

    // ----------------------------------------------------------- lux-client
    const client_mod = b.createModule(.{
        .root_source_file = b.path("src/client/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const client_tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c_client.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    inline for (.{ xdg, dmabuf, pcon }) |g| {
        client_tc.addIncludePath(g.hdr.dirname());
        client_tc.step.dependOn(&g.hstep.step);
        client_tc.step.dependOn(&g.cstep.step);
        client_mod.addCSourceFile(.{ .file = g.src, .flags = &.{} });
        client_mod.addIncludePath(g.hdr.dirname());
    }
    const client_c = client_tc.createModule();
    client_mod.addImport("c", client_c);
    const client_wire = b.createModule(.{
        .root_source_file = b.path("src/wire.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    client_wire.addImport("c", client_c);
    client_mod.addImport("wire", client_wire);
    client_mod.linkSystemLibrary("avcodec", .{});
    client_mod.linkSystemLibrary("avutil", .{});
    client_mod.linkSystemLibrary("wayland-client", .{});
    client_mod.linkSystemLibrary("va", .{});
    client_mod.linkSystemLibrary("va-drm", .{});
    client_mod.linkSystemLibrary("drm", .{});

    const client_exe = b.addExecutable(.{ .name = "lux-client", .root_module = client_mod });
    b.installArtifact(client_exe);
}
