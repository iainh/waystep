const std = @import("std");

/// Libraries both the compositor and the unit tests use (resolved with
/// pkg-config). wlroots is linked separately from its private prefix.
const system_libs = [_][]const u8{
    "wayland-server",
    "xkbcommon",
    "pixman-1",
    "libdrm",
    "freetype2",
    "fontconfig",
    "libpng",
    "libjpeg",
    "xcb",
    "xcb-icccm",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const wlr_prefix = b.option([]const u8, "wlroots-prefix", "Install prefix of wlroots 0.20") orelse
        (b.root.joinString(b.allocator, "deps/prefix") catch @panic("OOM"));

    const wlr_include = b.pathJoin(&.{ wlr_prefix, "include", "wlroots-0.20" });
    const wlr_lib = b.pathJoin(&.{ wlr_prefix, "lib" });

    // Server-side protocol headers that wlroots' public headers include.
    const proto_dir = b.addWriteFiles();
    inline for (.{
        .{ "protocol/xdg-shell.xml", "xdg-shell-protocol.h" },
        .{ "protocol/wlr-layer-shell-unstable-v1.xml", "wlr-layer-shell-unstable-v1-protocol.h" },
    }) |p| {
        const scanner = b.addSystemCommand(&.{ "wayland-scanner", "server-header" });
        scanner.addFileArg(b.path(p[0]));
        const out = scanner.addOutputFileArg(p[1]);
        _ = proto_dir.addCopyFile(out, p[1]);
    }

    // Zig 0.17 has no @cImport: C headers are translated once here and
    // imported as @import("c").
    const tc = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    tc.addIncludePath(.{ .cwd_relative = wlr_include });
    tc.addIncludePath(proto_dir.getDirectory());
    tc.addIncludePath(b.path("src"));
    tc.defineCMacro("WLR_USE_UNSTABLE", null);
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    const c_mod = tc.createModule();

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    });
    exe_mod.addIncludePath(.{ .cwd_relative = wlr_include });
    exe_mod.addIncludePath(proto_dir.getDirectory());
    exe_mod.addLibraryPath(.{ .cwd_relative = wlr_lib });
    exe_mod.addRPath(.{ .cwd_relative = wlr_lib });
    exe_mod.linkSystemLibrary("wlroots-0.20", .{ .use_pkg_config = .no });
    for (system_libs) |lib| exe_mod.linkSystemLibrary(lib, .{});
    exe_mod.addCSourceFile(.{ .file = b.path("src/shim.c"), .flags = &.{"-DWLR_USE_UNSTABLE"} });
    exe_mod.addCSourceFile(.{ .file = b.path("src/render/raster/codec.c") });

    // Where Window Maker's data (Icons, Pixmaps) and global defaults are.
    const wm_prefix = b.option([]const u8, "wmaker-prefix", "Install prefix of Window Maker 0.96.0's data") orelse
        (b.root.joinString(b.allocator, "deps/wmaker-prefix") catch @panic("OOM"));
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "pkgdatadir", b.pathJoin(&.{ wm_prefix, "share", "WindowMaker" }));
    build_options.addOption([]const u8, "pixmapdir", b.pathJoin(&.{ wm_prefix, "share", "pixmaps" }));
    build_options.addOption([]const u8, "pkgconfdir", b.pathJoin(&.{ wm_prefix, "etc", "WindowMaker" }));
    exe_mod.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{ .name = "waystep", .root_module = exe_mod });
    b.installArtifact(exe);

    const ctl = b.addExecutable(.{ .name = "waystepctl", .root_module = b.createModule(.{
        .root_source_file = b.path("src/ctl.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    }) });
    b.installArtifact(ctl);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the compositor").dependOn(&run_cmd.step);

    // Unit tests have their own root (src/tests.zig) and do not link
    // wlroots, so they paint into plain canvases.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    });
    for (system_libs) |lib| test_mod.linkSystemLibrary(lib, .{});
    test_mod.addOptions("build_options", build_options);
    test_mod.addCSourceFile(.{ .file = b.path("src/render/raster/codec.c") });
    const tests = b.addTest(.{ .root_module = test_mod });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);
}
