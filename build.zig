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
    "xcb-randr",
    "libinput",
    "dbus-1",
    "glesv2",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // wstk, the WayStep Toolkit: the widgets, text, raster images,
    // defaults domains and themes, built from its source tree.
    const wstk = b.dependency("wstk", .{ .target = target, .optimize = optimize, .jpeg = true, .tiff = true, .webp = true, .svg = true });
    const wlr = findWlroots(b);
    const wlr_include = b.pathJoin(&.{ wlr.includedir, "wlroots-0.20" });

    // Window Maker's data (Icons, Pixmaps, Styles, Themes, menus) and
    // global defaults install under the prefix, as PKGDATADIR and
    // PKGCONFDIR do for wmaker, in "waystep" directories so they do not
    // clash with an installed Window Maker.
    const datadir = b.option([]const u8, "datadir", "Data directory, relative to the prefix (default: share)") orelse "share";
    const sysconfdir = b.option([]const u8, "sysconfdir", "Configuration directory, relative to the prefix (default: etc)") orelse "etc";
    const pkgdatadir = b.pathJoin(&.{ datadir, "waystep" });
    const pkgconfdir = b.pathJoin(&.{ sysconfdir, "waystep" });
    const pixmapdir = b.pathJoin(&.{ datadir, "pixmaps" });
    installData(b, wstk, pkgdatadir, pkgconfdir, pixmapdir, datadir);

    // Server-side protocol headers that wlroots' public headers include,
    // and WayStep's own protocol, which wstk holds with its client side.
    const dock_xml = wstk.path("protocol/waystep-dock-v1.xml");
    const proto_dir = b.addWriteFiles();
    inline for (.{
        .{ b.path("protocol/xdg-shell.xml"), "xdg-shell-protocol.h" },
        .{ b.path("protocol/wlr-layer-shell-unstable-v1.xml"), "wlr-layer-shell-unstable-v1-protocol.h" },
        .{ b.path("protocol/wlr-output-power-management-unstable-v1.xml"), "wlr-output-power-management-unstable-v1-protocol.h" },
        .{ dock_xml, "waystep-dock-v1-protocol.h" },
    }) |p| {
        const scanner = b.addSystemCommand(&.{ "wayland-scanner", "server-header" });
        scanner.addFileArg(p[0]);
        const out = scanner.addOutputFileArg(p[1]);
        _ = proto_dir.addCopyFile(out, p[1]);
    }
    // The interfaces of the protocol WayStep implements itself. The
    // xdg_toplevel_interface it refers to comes from wstk's protocol
    // library (wlroots keeps its own private).
    const dock_code = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    dock_code.addFileArg(dock_xml);
    const dock_glue = dock_code.addOutputFileArg("waystep-dock-v1-protocol.c");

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
    // wstk.h's own, with the include paths of the libraries it names.
    @import("wstk").addIncludes(wstk, tc);
    tc.defineCMacro("WLR_USE_UNSTABLE", null);
    for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
    // libpulse's headers, for waystep-volume and the toolkit's sound.zig;
    // only waystep-volume links the library.
    tc.linkSystemLibrary("libpulse", .{});
    const c_mod = tc.createModule();

    // The toolkit, with the same "c" module so that both see the same C
    // types.
    const wstk_mod = wstk.module("wstk");
    wstk_mod.addImport("c", c_mod);

    // The compiled-in paths are where the files are deployed (the prefix
    // without DESTDIR), made absolute, and known only when the build runs.
    const leak_check = b.option(bool, "leak-check", "Check for memory leaks at exit and report them (slow)") orelse false;
    const build_options = subst(b, b.path("src/build_options.zig.in"), "build_options.zig", &.{
        .{ "@version@", .{ .text = zon.version } },
        .{ "@leak_check@", .{ .text = if (leak_check) "true" else "false" } },
        .{ "@pkgdatadir@", deployed(b, pkgdatadir) },
        .{ "@pixmapdir@", deployed(b, pixmapdir) },
        .{ "@pkgconfdir@", deployed(b, pkgconfdir) },
    });
    const build_options_mod = b.createModule(.{ .root_source_file = build_options });

    const exe_mod = appModule(b, wstk_mod, "src/main.zig", target, optimize, c_mod, build_options_mod);
    exe_mod.addIncludePath(.{ .cwd_relative = wlr_include });
    exe_mod.addIncludePath(proto_dir.getDirectory());
    exe_mod.addLibraryPath(.{ .cwd_relative = wlr.libdir });
    if (wlr.private) exe_mod.addRPath(.{ .cwd_relative = wlr.libdir });
    exe_mod.linkSystemLibrary("wlroots-0.20", .{ .use_pkg_config = .no });
    exe_mod.addCSourceFile(.{ .file = b.path("src/shim.c"), .flags = &.{"-DWLR_USE_UNSTABLE"} });
    exe_mod.addCSourceFile(.{ .file = dock_glue });
    const exe = b.addExecutable(.{ .name = "waystep", .root_module = exe_mod });
    // Only a private wlroots needs a RUNPATH, added above.
    exe.each_lib_rpath = false;
    b.installArtifact(exe);

    const ctl = b.addExecutable(.{ .name = "waystepctl", .root_module = b.createModule(.{
        .root_source_file = b.path("src/ctl.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c_mod }},
    }) });
    b.installArtifact(ctl);

    // Window Maker's configuration tools (util/), writing the XDG
    // directories: waystep-setstyle and the rest, and waystep-default.
    // They do not link wlroots.
    for (tools) |name| {
        const opts = b.addOptions();
        opts.addOption([]const u8, "tool", name);
        const tool = b.addExecutable(.{ .name = b.fmt("waystep-{s}", .{name}), .root_module = b.createModule(.{
            .root_source_file = b.path("src/wtools.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "build_options", .module = build_options_mod },
                .{ .name = "tool_options", .module = opts.createModule() },
                // waystep-default reads desktop entries with wstk's xdgmenu.zig.
                .{ .name = "c", .module = c_mod },
                .{ .name = "wstk", .module = wstk_mod },
            },
        }) });
        // waystep-volume and waystep-brightness talk to the sound server
        // and the session bus.
        for (tool_libs) |tl| if (std.mem.eql(u8, tl[0], name)) for (tl[1]) |lib| tool.root_module.linkSystemLibrary(lib, .{});
        b.installArtifact(tool);
    }

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the compositor").dependOn(&run_cmd.step);

    // The unit tests have their own root (src/tests.zig) and do not link
    // wlroots, so they paint into plain canvases.
    const tests = b.addTest(.{ .root_module = appModule(b, wstk_mod, "src/tests.zig", target, optimize, c_mod, build_options_mod) });
    b.step("test", "Run unit tests").dependOn(&b.addRunArtifact(tests).step);
}

/// The configuration tools, installed as waystep-NAME (src/wtools.zig).
const tools = [_][]const u8{ "setstyle", "getstyle", "seticons", "geticonset", "wdwrite", "wdread", "setbg", "default", "volume", "brightness" };

/// Libraries a tool links besides libc.
const tool_libs = [_]struct { []const u8, []const []const u8 }{
    .{ "volume", &.{ "libpulse", "dbus-1" } },
    .{ "brightness", &.{"dbus-1"} },
};

/// A module of the compositor or of its unit tests, with what both link.
fn appModule(b: *std.Build, wstk_mod: *std.Build.Module, root: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, c_mod: *std.Build.Module, build_options: *std.Build.Module) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "build_options", .module = build_options },
            .{ .name = "wstk", .module = wstk_mod },
        },
    });
    for (system_libs) |lib| mod.linkSystemLibrary(lib, .{});
    return mod;
}

const zon = @import("build.zig.zon");

/// Where wlroots 0.20's headers and library are, from its pkg-config file.
/// A private prefix (-Dwlroots-prefix, or deps/prefix in the source tree
/// when it exists) is linked with an rpath; otherwise pkg-config finds the
/// system's wlroots, wherever its libdir is.
const Wlroots = struct { includedir: []const u8, libdir: []const u8, private: bool };

fn findWlroots(b: *std.Build) Wlroots {
    const option = b.option([]const u8, "wlroots-prefix", "Install prefix of a private wlroots 0.20 (default: deps/prefix if present, else pkg-config)");
    const deps_prefix = b.root.joinString(b.allocator, "deps/prefix") catch @panic("OOM");
    const prefix = option orelse if (exists(b, deps_prefix)) deps_prefix else null;
    // pkg-config takes a .pc file's path in place of a package name.
    var pkg: []const u8 = "wlroots-0.20";
    if (prefix) |p| {
        pkg = for ([_][]const u8{ "lib", "lib64" }) |lib| {
            const pc = b.pathJoin(&.{ p, lib, "pkgconfig", "wlroots-0.20.pc" });
            if (exists(b, pc)) break pc;
        } else std.debug.panic("no lib/pkgconfig/wlroots-0.20.pc or lib64/pkgconfig/wlroots-0.20.pc under {s}", .{p});
    }
    return .{
        .includedir = pkgConfigVariable(b, pkg, "includedir"),
        .libdir = pkgConfigVariable(b, pkg, "libdir"),
        .private = prefix != null,
    };
}

fn pkgConfigVariable(b: *std.Build, pkg: []const u8, name: []const u8) []const u8 {
    const out = b.run(&.{ "pkg-config", b.fmt("--variable={s}", .{name}), pkg });
    return std.mem.trimEnd(u8, out, "\n");
}

fn exists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

/// A replacement for `subst`: fixed text, or a path under the deployed
/// prefix.
const Value = union(enum) { text: []const u8, path: std.Build.LazyPath };
const Replacement = struct { []const u8, Value };

fn deployed(b: *std.Build, sub_path: []const u8) Value {
    return .{ .path = b.graph.path(.deployed_prefix, sub_path) };
}

/// `sed -e s:PLACEHOLDER:VALUE:` over `source`, as Window Maker's
/// Makefiles fill in its .in files: the first match on each line. A path
/// has its "DIR/../" parts removed on the lines it lands on, so
/// -Dsysconfdir=../etc gives /etc rather than /usr/../etc.
fn subst(b: *std.Build, source: std.Build.LazyPath, basename: []const u8, replacements: []const Replacement) std.Build.LazyPath {
    const sed = b.addSystemCommand(&.{"sed"});
    for (replacements, 0..) |r, i| switch (r[1]) {
        .text => |text| sed.addArgs(&.{ "-e", b.fmt("s|{s}|{s}|", .{ r[0], text }) }),
        .path => |path| {
            sed.addArg("-e");
            sed.addDirectoryArg2(path, .{
                .prefix = b.fmt("/{s}/{{s|{s}|", .{ r[0], r[0] }),
                .suffix = b.fmt("|;:p{d};s|/[^/][^/]*/\\.\\./|/|;tp{d};}}", .{ i, i }),
                .make_absolute = true,
            });
        },
    };
    sed.addFileArg(source);
    return sed.captureStdOut(.{ .basename = basename });
}

/// Window Maker's menus with #wprefs# or #wmdatadir# (GENERATED_MENUS in
/// WindowMaker/Makefile.am); data/WindowMaker has them as NAME.in.
const generated_menus = [_][]const u8{
    "appearance.menu", "appearance.menu.fy", "appearance.menu.nl", "menu",
    "menu.bg",         "menu.fi",            "menu.fy",            "menu.hu",
    "menu.ko",         "menu.nl",            "menu.ro",            "menu.sk",
    "menu.zh_TW",      "plmenu",             "plmenu.bg",          "plmenu.es",
    "plmenu.fi",       "plmenu.fy",          "plmenu.ja",          "plmenu.ko",
    "plmenu.nl",       "plmenu.pl",          "plmenu.ro",          "plmenu.sk",
    "plmenu.zh_CN",    "plmenu.zh_TW",       "wmmacros",
};

/// What `make install` puts in Window Maker's PKGDATADIR and PKGCONFDIR,
/// and the wayland-sessions entry.
fn installData(b: *std.Build, wstk: *std.Build.Dependency, pkgdatadir: []const u8, pkgconfdir: []const u8, pixmapdir: []const u8, datadir: []const u8) void {
    const replacements: []const Replacement = &.{
        .{ "#pkgdatadir#", deployed(b, pkgdatadir) },
        .{ "#wmdatadir#", deployed(b, pkgdatadir) },
        .{ "#pixmapdir#", deployed(b, pixmapdir) },
        // waystep has no WPrefs; Window Maker's runs under Xwayland when it
        // is on PATH.
        .{ "#wprefs#", .{ .text = "WPrefs" } },
        // configure's ICONEXT: WayStep's own icons are PNG (the raster
        // port does not read Window Maker's TIFF icons).
        .{ "#extension#", .{ .text = "png" } },
    };
    const install = b.getInstallStep();

    b.installDirectory(.{
        .source_dir = b.path("data/WindowMaker"),
        .install_dir = .{ .custom = pkgdatadir },
        .install_subdir = "",
        .exclude_extensions = &.{".in"},
    });
    for (generated_menus) |name| {
        const out = subst(b, b.path(b.fmt("data/WindowMaker/{s}.in", .{name})), name, replacements);
        install.dependOn(&b.addInstallFileWithDir(out, .{ .custom = pkgdatadir }, name).step);
        if (std.mem.eql(u8, name, "plmenu"))
            install.dependOn(&b.addInstallFileWithDir(out, .{ .custom = pkgconfdir }, "RootMenu").step);
    }

    // wstk has the defaults it builds in (Settings and WindowAttributes);
    // State is WayStep's own.
    for ([_]std.Build.LazyPath{ wstk.path("src/config/defaults/Settings.in"), wstk.path("src/config/defaults/WindowAttributes.in"), b.path("src/config/defaults/State.in") }, [_][]const u8{ "Settings", "WindowAttributes", "State" }) |in, name| {
        const out = subst(b, in, name, replacements);
        install.dependOn(&b.addInstallFileWithDir(out, .{ .custom = pkgconfdir }, name).step);
        if (std.mem.eql(u8, name, "WindowAttributes")) {
            // IconSets/Makefile.am: the Icon lines of WindowAttributes.
            const iconset = b.addSystemCommand(&.{ "sh", "-c", "echo '{' && grep Icon \"$1\" && echo '}'", "sh" });
            iconset.addFileArg(out);
            const set = iconset.captureStdOut(.{ .basename = "Default.iconset" });
            install.dependOn(&b.addInstallFileWithDir(set, .{ .custom = pkgdatadir }, "IconSets/Default.iconset").step);
        }
    }
    install.dependOn(&b.addInstallFileWithDir(b.path("src/config/defaults/Global"), .{ .custom = pkgconfdir }, "Global").step);

    install.dependOn(&b.addInstallFileWithDir(b.path("data/waystep.desktop"), .{ .custom = datadir }, "wayland-sessions/waystep.desktop").step);
    install.dependOn(&b.addInstallFileWithDir(b.path("data/waystep-portals.conf"), .{ .custom = datadir }, "xdg-desktop-portal/waystep-portals.conf").step);
    install.dependOn(&b.addInstallFileWithDir(b.path("data/waystep-session.target"), .{ .custom = datadir }, "systemd/user/waystep-session.target").step);
}
