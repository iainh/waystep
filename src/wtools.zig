//! main for WayStep's configuration tools. build.zig builds this once per
//! tool, choosing it with the `tool` option, and installs each as
//! waystep-NAME: setstyle, getstyle, seticons, geticonset, wdwrite, wdread
//! and setbg (Window Maker's wmsetbg), and WayStep's own: default, which
//! runs the user's default terminal, browser, file manager or mail client,
//! and volume and brightness, which the media keys run.

const std = @import("std");
const build_options = @import("build_options");
const tool = @import("tool_options").tool;
const common = @import("wstk").tools.common;

const run = if (std.mem.eql(u8, tool, "setstyle"))
    @import("wstk").tools.setstyle.run
else if (std.mem.eql(u8, tool, "getstyle"))
    @import("wstk").tools.getstyle.run
else if (std.mem.eql(u8, tool, "seticons"))
    @import("tools/iconsets.zig").seticons
else if (std.mem.eql(u8, tool, "geticonset"))
    @import("tools/iconsets.zig").geticonset
else if (std.mem.eql(u8, tool, "wdwrite"))
    @import("wstk").tools.wdefaults.wdwrite
else if (std.mem.eql(u8, tool, "wdread"))
    @import("wstk").tools.wdefaults.wdread
else if (std.mem.eql(u8, tool, "setbg"))
    @import("wstk").tools.setbg.run
else if (std.mem.eql(u8, tool, "default"))
    @import("wstk").tools.default.run
else if (std.mem.eql(u8, tool, "volume"))
    @import("tools/volume.zig").run
else if (std.mem.eql(u8, tool, "brightness"))
    @import("tools/brightness.zig").run
else
    @compileError("unknown tool " ++ tool);

pub fn main(init: std.process.Init) u8 {
    // -Dleak-check: init.gpa reports leaks at exit in Debug builds.
    const gpa = if (build_options.leak_check) init.gpa else init.arena.allocator();
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    var out_buf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &out_buf);
    // Unbuffered, as C's stderr, so errors come before what stdout prints
    // after them.
    var err = std.Io.File.stderr().writer(init.io, &.{});
    var ctx: common.Ctx = .{
        .gpa = gpa,
        .io = init.io,
        .env = init.environ_map,
        .prog = if (args.len > 0) args[0] else "waystep-" ++ tool,
        .out = &out.interface,
        .err = &err.interface,
        .pkgconfdir = init.environ_map.get("WAYSTEP_PKGCONFDIR") orelse build_options.pkgconfdir,
        .version = build_options.version,
    };
    common.xdg_paths.renameOldDomains(gpa, ctx.env, ctx.home());
    const code = run(&ctx, if (args.len > 0) args[1..] else &.{}) catch |e| blk: {
        ctx.warn("{t}", .{e});
        break :blk 1;
    };
    out.interface.flush() catch {};
    err.interface.flush() catch {};
    return code;
}
