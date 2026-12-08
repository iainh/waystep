//! waystep: a Wayland compositor that reimplements Window Maker 0.96.0.

const std = @import("std");
const c = @import("c");
const Server = @import("server.zig").Server;
const Options = @import("server.zig").Options;

const usage =
    \\usage: waystep [options]
    \\  --headless WxH        run without a display, with one WxH output
    \\  --capture FILE        write the screen to FILE (PNG) and exit
    \\  --capture-delay MS    wait MS milliseconds before capturing (500)
    \\  -s, --startup CMD     run CMD with /bin/sh once started (repeatable)
    \\  --system-fontconfig   ignore the user's fontconfig files
    \\  --no-xwayland         do not start XWayland for X clients
    \\  -d, --debug           verbose logging
    \\
;

fn fail(comptime msg: []const u8, args: anytype) u8 {
    std.debug.print("waystep: " ++ msg ++ "\n" ++ usage, args);
    return 2;
}

pub fn main(init: std.process.Init) u8 {
    var opts: Options = .{ .io = init.io, .env = init.environ_map };
    var cmds: std.ArrayList([:0]const u8) = .empty;
    defer cmds.deinit(std.heap.c_allocator);
    var debug = false;

    var it = init.minimal.args.iterate();
    _ = it.skip();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--headless")) {
            const v = it.next() orelse return fail("--headless needs WxH", .{});
            const x = std.mem.indexOfScalar(u8, v, 'x') orelse return fail("bad size {s}", .{v});
            const w = std.fmt.parseInt(u32, v[0..x], 10) catch return fail("bad size {s}", .{v});
            const h = std.fmt.parseInt(u32, v[x + 1 ..], 10) catch return fail("bad size {s}", .{v});
            if (w == 0 or h == 0) return fail("bad size {s}", .{v});
            opts.headless = .{ .w = w, .h = h };
        } else if (std.mem.eql(u8, arg, "--capture")) {
            opts.capture_file = it.next() orelse return fail("--capture needs a file", .{});
        } else if (std.mem.eql(u8, arg, "--capture-delay")) {
            const v = it.next() orelse return fail("--capture-delay needs milliseconds", .{});
            opts.capture_delay_ms = std.fmt.parseInt(u32, v, 10) catch return fail("bad delay {s}", .{v});
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--startup")) {
            const v = it.next() orelse return fail("{s} needs a command", .{arg});
            cmds.append(std.heap.c_allocator, v) catch return 1;
        } else if (std.mem.eql(u8, arg, "--system-fontconfig")) {
            opts.system_fontconfig = true;
        } else if (std.mem.eql(u8, arg, "--no-xwayland")) {
            opts.xwayland = false;
        } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--debug")) {
            debug = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return 0;
        } else {
            return fail("unknown option {s}", .{arg});
        }
    }
    opts.startup_cmds = cmds.items;

    c.ws_log_init(if (debug) c.WLR_DEBUG else c.WLR_INFO);
    c.ws_reap_children();
    const server = Server.create(opts) catch |err| {
        std.debug.print("waystep: cannot start: {s}\n", .{@errorName(err)});
        return 1;
    };
    server.run();
    server.destroy();
    return 0;
}
