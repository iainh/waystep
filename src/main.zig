//! waystep: a Wayland compositor that reimplements Window Maker 0.96.0.

const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");
const Server = @import("server.zig").Server;
const Options = @import("server.zig").Options;
const session = @import("session.zig");
const wmaker_inst = @import("wmaker_inst.zig");

const gpa = std.heap.c_allocator;

/// print_help, with waystep's own options after Window Maker's.
const help = "The Window Maker window manager for the X window system\n\n" ++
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
    "waystep options:\n" ++
    " --headless WxH\t\trun without a display, with one WxH output\n" ++
    " --capture FILE\t\twrite the screen to FILE (PNG) and exit\n" ++
    " --capture-delay MS\twait MS milliseconds before capturing (500)\n" ++
    " -s, --startup CMD\trun CMD with /bin/sh once started (repeatable)\n" ++
    " --system-fontconfig\tignore the user's fontconfig files\n" ++
    " --no-xwayland\t\tdo not start XWayland for X clients\n" ++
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
            const x = std.mem.indexOfScalar(u8, v, 'x') orelse return fail("bad size {s}", .{v});
            const w = std.fmt.parseInt(u32, v[0..x], 10) catch return fail("bad size {s}", .{v});
            const h = std.fmt.parseInt(u32, v[x + 1 ..], 10) catch return fail("bad size {s}", .{v});
            if (w == 0 or h == 0) return fail("bad size {s}", .{v});
            opts.headless = .{ .w = w, .h = h };
        } else if (is(arg, &.{"--capture"})) {
            opts.capture_file = it.next() orelse return fail("--capture needs a file", .{});
            all.append(gpa, opts.capture_file.?) catch return 1;
        } else if (is(arg, &.{"--capture-delay"})) {
            const v = it.next() orelse return fail("--capture-delay needs milliseconds", .{});
            all.append(gpa, v) catch return 1;
            opts.capture_delay_ms = std.fmt.parseInt(u32, v, 10) catch return fail("bad delay {s}", .{v});
        } else if (is(arg, &.{ "-s", "--startup" })) {
            const v = it.next() orelse return fail("{s} needs a command", .{arg});
            all.append(gpa, v) catch return 1;
            cmds.append(gpa, v) catch return 1;
        } else if (is(arg, &.{"--system-fontconfig"})) {
            opts.system_fontconfig = true;
        } else if (is(arg, &.{"--no-xwayland"})) {
            opts.xwayland = false;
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
            out("Window Maker 0.96.0\n");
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
            std.log.info("your version of Window Maker was compiled with INotify support, so \"--no-polling\" has no effect", .{});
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

    c.ws_log_init(if (debug) c.WLR_DEBUG else c.WLR_INFO);
    if (!session.flags.no_updates) wmaker_inst.checkDefaults(init.environ_map);
    c.ws_reap_children();
    const server = Server.create(opts) catch |err| {
        std.debug.print("waystep: cannot start: {s}\n", .{@errorName(err)});
        return 1;
    };
    server.run();
    const restart = server.menus.restart;
    server.destroy();
    if (restart) |words| restartAs(words, init.minimal.args.vector);
    return 0;
}

/// Restart (main.c): runs the given window manager in this process, or
/// waystep again with the same arguments when none is given or it fails.
fn restartAs(words: []const [:0]const u8, argv: []const [*:0]const u8) void {
    const gpa = std.heap.c_allocator;
    if (words.len > 0) {
        const args = gpa.allocSentinel(?[*:0]const u8, words.len, null) catch return;
        for (words, 0..) |w, i| args[i] = w.ptr;
        _ = c.execvp(words[0].ptr, @ptrCast(args.ptr));
        std.debug.print("waystep: cannot run {s}\n", .{words[0]});
    }
    const args = gpa.allocSentinel(?[*:0]const u8, argv.len, null) catch return;
    for (argv, 0..) |a, i| args[i] = a;
    _ = c.execv("/proc/self/exe", @ptrCast(args.ptr));
    std.debug.print("waystep: cannot restart\n", .{});
}
