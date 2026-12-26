//! waystep: a Wayland compositor with a NeXT-style desktop.

const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");
const Server = @import("server.zig").Server;
const Options = @import("server.zig").Options;
const HeadlessOutput = @import("server.zig").HeadlessOutput;
const session = @import("session.zig");
const wmaker_inst = @import("wmaker_inst.zig");
const xdg_paths = @import("wstk").xdg_paths;
const gnustep_paths = @import("wstk").gnustep_paths;

const alloc = @import("alloc.zig");
const gpa = alloc.gpa;

pub const std_options: std.Options = .{
    // wlroots' verbosity (--debug) decides what is shown.
    .log_level = .debug,
    .logFn = logToWlroots,
};

/// std.log through wlroots' logger, so every message shares its format,
/// timestamps and verbosity.
fn logToWlroots(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    // wlroots has no warning level.
    const importance = switch (level) {
        .err => c.WLR_ERROR,
        .warn, .info => c.WLR_INFO,
        .debug => c.WLR_DEBUG,
    };
    const prefix = (if (scope == .default) "" else @tagName(scope) ++ ": ") ++ (if (level == .warn) "warning: " else "");
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, prefix ++ format, args, 0) catch blk: {
        // Too long: the start of it.
        buf[buf.len - 1] = 0;
        break :blk buf[0 .. buf.len - 1 :0];
    };
    c._wlr_log(importance, "%s", msg.ptr);
}

/// print_help, with waystep's own options after Window Maker's.
const help = "WayStep, a Wayland compositor\n\n" ++
    " --no-dock\t\tdo not open the application Dock\n" ++
    " --no-clip\t\tdo not open the workspace Clip\n" ++
    " --no-autolaunch\tdo not autolaunch applications\n" ++
    " --no-drawer\t\tdisable drawers in the dock\n" ++
    " --dont-restore\t\tdo not restore saved session\n" ++
    " --locale locale\tlocale to use\n" ++
    " --static\t\tdo not update or save configurations\n" ++
    " --global_defaults_path\tprint the path for default config and exit\n" ++
    " --version\t\tprint version and exit\n" ++
    " --help\t\t\tshow this message\n\n" ++
    "Compositor options:\n" ++
    " --headless WxH[@S],...\trun without a display, with WxH outputs\n\t\t\tleft to right, WxH logical pixels\n\t\t\tat scale S (1)\n" ++
    " --capture FILE\t\twrite the screen to FILE (PNG) and exit\n" ++
    " --capture-delay MS\twait MS milliseconds before capturing (500)\n" ++
    " -s, --startup CMD\trun CMD with /bin/sh once started (repeatable)\n" ++
    " --system-fontconfig\tignore the user's fontconfig files\n" ++
    " --no-xwayland\t\tdo not start XWayland for X clients\n" ++
    " --locked\t\tstart locked: black until a locker draws\n" ++
    " -d, --debug\t\tverbose logging\n";

fn out(text: []const u8) void {
    var rest = text;
    while (rest.len > 0) {
        const n = c.write(1, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

fn printOut(comptime fmt: []const u8, args: anytype) void {
    var buf: [4096]u8 = undefined;
    out(std.fmt.bufPrint(&buf, fmt, args) catch return);
}

fn fail(comptime msg: []const u8, args: anytype) u8 {
    std.debug.print("waystep: " ++ msg ++ "\n", args);
    return 2;
}

/// WxH or WxH@SCALE, such as 1024x768@1.5.
fn parseOutput(v: []const u8) ?HeadlessOutput {
    const at = std.mem.indexOfScalar(u8, v, '@');
    const size = v[0 .. at orelse v.len];
    const x = std.mem.indexOfScalar(u8, size, 'x') orelse return null;
    const w = std.fmt.parseInt(u32, size[0..x], 10) catch return null;
    const h = std.fmt.parseInt(u32, size[x + 1 ..], 10) catch return null;
    if (w == 0 or h == 0) return null;
    var scale: f32 = 1;
    if (at) |i| scale = std.fmt.parseFloat(f32, v[i + 1 ..]) catch return null;
    if (!(scale >= 0.25 and scale <= 8)) return null;
    // The largest output `waystepctl output add` takes, in device pixels.
    for ([_]u32{ w, h }) |n| if (@as(f32, @floatFromInt(n)) * scale > 16384) return null;
    return .{ .w = w, .h = h, .scale = scale };
}

fn is(arg: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, arg, n)) return true;
    return false;
}

pub fn main(init: std.process.Init) u8 {
    var opts: Options = .{ .io = init.io, .env = init.environ_map };
    var cmds: std.ArrayList([:0]const u8) = .empty;
    var all: std.ArrayList([:0]const u8) = .empty;
    var debug = false;

    var it = init.minimal.args.iterate();
    const prog = it.next() orelse "waystep";
    all.append(gpa, prog) catch return 1;
    while (it.next()) |arg| {
        all.append(gpa, arg) catch return 1;
        if (is(arg, &.{"--headless"})) {
            const v = it.next() orelse return fail("--headless needs WxH", .{});
            all.append(gpa, v) catch return 1;
            var outs: std.ArrayList(HeadlessOutput) = .empty;
            var parts = std.mem.splitScalar(u8, v, ',');
            while (parts.next()) |part| {
                const o = parseOutput(part) orelse return fail("bad size {s}", .{part});
                outs.append(gpa, o) catch return 1;
            }
            gpa.free(opts.headless);
            opts.headless = outs.toOwnedSlice(gpa) catch return 1;
        } else if (is(arg, &.{"--capture"})) {
            opts.capture_file = it.next() orelse return fail("--capture needs a file", .{});
            all.append(gpa, opts.capture_file.?) catch return 1;
        } else if (is(arg, &.{"--capture-delay"})) {
            const v = it.next() orelse return fail("--capture-delay needs milliseconds", .{});
            all.append(gpa, v) catch return 1;
            // A timer takes at most maxInt(c_int) milliseconds.
            opts.capture_delay_ms = std.fmt.parseInt(u31, v, 10) catch return fail("bad delay {s}", .{v});
        } else if (is(arg, &.{ "-s", "--startup" })) {
            const v = it.next() orelse return fail("{s} needs a command", .{arg});
            all.append(gpa, v) catch return 1;
            cmds.append(gpa, v) catch return 1;
        } else if (is(arg, &.{"--system-fontconfig"})) {
            opts.system_fontconfig = true;
        } else if (is(arg, &.{"--no-xwayland"})) {
            opts.xwayland = false;
        } else if (is(arg, &.{"--locked"})) {
            opts.locked = true;
        } else if (is(arg, &.{ "-d", "--debug" })) {
            debug = true;
        } else if (is(arg, &.{ "-nocpp", "--no-cpp" })) {
            std.log.warn("option \"{s}\" is deprecated, please remove it from your script", .{arg});
        } else if (is(arg, &.{"--for-real"})) {
            session.flags.restarting = 0;
        } else if (is(arg, &.{"--for-real="})) {
            session.flags.restarting = 1;
        } else if (is(arg, &.{"--for-real-"})) {
            session.flags.restarting = 2;
        } else if (is(arg, &.{ "-no-autolaunch", "--no-autolaunch" })) {
            session.flags.no_autolaunch = true;
        } else if (is(arg, &.{ "-dont-restore", "--dont-restore" })) {
            session.flags.dont_restore = true;
        } else if (is(arg, &.{ "-nodock", "--no-dock" })) {
            session.flags.no_dock = true;
            session.flags.no_drawer = true;
        } else if (is(arg, &.{ "-noclip", "--no-clip" })) {
            session.flags.no_clip = true;
        } else if (is(arg, &.{ "-nodrawer", "--no-drawer" })) {
            session.flags.no_drawer = true;
        } else if (is(arg, &.{ "-version", "--version" })) {
            out("WayStep " ++ build_options.version ++ "\n");
            return 0;
        } else if (is(arg, &.{"--global_defaults_path"})) {
            printOut("{s}\n", .{session.pkgconfdir(init.environ_map)});
            return 0;
        } else if (is(arg, &.{ "-locale", "--locale", "-display", "--display", "-visualid", "--visual-id" })) {
            // There is no display to choose; the locale comes from the
            // environment.
            const v = it.next() orelse {
                std.log.warn("too few arguments for {s}", .{arg});
                return 0;
            };
            all.append(gpa, v) catch return 1;
            if (is(arg, &.{ "-locale", "--locale" })) {
                const z = gpa.dupeSentinel(u8, v, 0) catch return 1;
                _ = c.setenv("LANG", z.ptr, 1);
            }
        } else if (is(arg, &.{ "-static", "--static" })) {
            session.flags.no_updates = true;
        } else if (is(arg, &.{"--no-polling"})) {
            std.log.info("WayStep watches the defaults with inotify, so \"--no-polling\" has no effect", .{});
        } else if (is(arg, &.{ "-h", "--help" })) {
            printOut("Usage: {s} [options]\n", .{std.fs.path.basename(prog)});
            out(help);
            return 0;
        } else {
            printOut("{s}: invalid argument '{s}'\n", .{ prog, arg });
            printOut("Try '{s} --help' for more information\n", .{prog});
            return 1;
        }
    }
    opts.startup_cmds = cmds.items;
    session.arguments = all.items;

    c.wlr_log_init(if (debug) c.WLR_DEBUG else c.WLR_INFO, null);
    alloc.init();
    xdg_paths.renameOldDomains(gpa, init.environ_map, gnustep_paths.homeDir(init.environ_map));
    if (!session.flags.no_updates) wmaker_inst.checkDefaults(init.environ_map);
    @import("child.zig").installReaper();
    const server = Server.create(opts) catch |err| {
        std.debug.print("waystep: cannot start: {s}\n", .{@errorName(err)});
        return 1;
    };
    server.run();
    server.destroy();
    cmds.deinit(gpa);
    all.deinit(gpa);
    gpa.free(opts.headless);
    if (!alloc.checkLeaks()) std.log.err("memory leaked; the allocations are listed above", .{});
    return 0;
}
