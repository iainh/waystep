//! waystep-brightness: changes the screen's backlight and shows the new
//! level in a popup. WayStep runs it for the brightness keys.
//!
//!   waystep-brightness [-q] up|down [PERCENT]   brighter or dimmer, by 5%
//!   waystep-brightness [-q] set PERCENT
//!   waystep-brightness get                      prints the brightness
//!
//! The backlight is the one in /sys/class/backlight that GNOME and
//! systemd would choose: a firmware one before a platform one before a
//! raw one. The brightness goes no lower than 1%, so that the screen
//! stays readable. Without permission to write it, as for most users,
//! the tool asks logind to set it for the session, as brightnessctl
//! does. -q shows no popup.

const std = @import("std");
const Io = std.Io;
const c = @import("c");
const common = @import("wstk").tools.common;
const Ctx = common.Ctx;
const osd = @import("osd.zig");

const class_dir = "/sys/class/backlight";

const usage =
    \\Usage: {s} [-q] up|down [PERCENT] | set PERCENT | get
    \\
    \\Changes the screen's brightness (by 5% unless PERCENT is given) and
    \\shows the new level.
    \\
;

const Command = enum { up, down, set, get };

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    var quiet = false;
    var rest = args;
    while (rest.len > 0 and rest[0].len > 1 and rest[0][0] == '-') : (rest = rest[1..]) {
        const a = rest[0];
        if (std.mem.eql(u8, a, "-q")) {
            quiet = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            return ctx.printVersion();
        } else {
            ctx.print(usage, .{ctx.prog});
            return if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) 0 else 1;
        }
    }
    const cmd = if (rest.len > 0) std.meta.stringToEnum(Command, rest[0]) else null;
    const amount: ?u32 = if (rest.len > 1) std.fmt.parseInt(u32, std.mem.trimEnd(u8, rest[1], "%"), 10) catch null else null;
    if (cmd == null or rest.len > 2 or (rest.len > 1 and amount == null) or (cmd.? == .set and amount == null)) {
        ctx.err.print(usage, .{ctx.prog}) catch {};
        return 1;
    }

    var name_buf: [256]u8 = undefined;
    const bl = find(ctx.io, class_dir, &name_buf) orelse {
        ctx.warn("no backlight to change", .{});
        return 1;
    };
    if (cmd.? == .get) {
        ctx.print("{d}%\n", .{percent(bl.brightness, bl.max)});
        return 0;
    }
    const value = target(bl.brightness, bl.max, cmd.?, amount orelse 5);
    write(ctx.io, class_dir, bl.name, value) catch |e| {
        ctx.warn("cannot set the brightness of {s}: {t}", .{ bl.name, e });
        return 1;
    };
    if (!quiet) _ = osd.show(ctx.env, "waystep-brightness", "Brightness", @intCast(percent(value, bl.max)));
    return 0;
}

pub const Backlight = struct { name: []const u8, brightness: u32, max: u32 };

/// The backlight to change in `dir`: the first firmware one, else the
/// first platform one, else the first raw one, by name.
pub fn find(io: Io, dir: []const u8, name_buf: *[256]u8) ?Backlight {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?Backlight = null;
    var best_rank: usize = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |de| {
        if (de.name.len == 0 or de.name[0] == '.' or de.name.len > name_buf.len) continue;
        var tb: [16]u8 = undefined;
        const kind = readValue(io, d, de.name, "type", &tb) orelse continue;
        const rank: usize = for ([_][]const u8{ "firmware", "platform", "raw" }, 0..) |t, i| {
            if (std.mem.eql(u8, kind, t)) break i;
        } else continue;
        const max = readNumber(io, d, de.name, "max_brightness") orelse continue;
        const now = readNumber(io, d, de.name, "brightness") orelse continue;
        if (max == 0) continue;
        if (best) |b| if (rank > best_rank or (rank == best_rank and std.mem.order(u8, de.name, b.name) != .lt)) continue;
        @memcpy(name_buf[0..de.name.len], de.name);
        best = .{ .name = name_buf[0..de.name.len], .brightness = now, .max = max };
        best_rank = rank;
    }
    return best;
}

fn readValue(io: Io, d: Io.Dir, name: []const u8, file: []const u8, buf: []u8) ?[]const u8 {
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ name, file }) catch return null;
    const f = d.openFile(io, p, .{}) catch return null;
    defer f.close(io);
    const n = f.readStreaming(io, &.{buf}) catch return null;
    return std.mem.trim(u8, buf[0..n], " \n");
}

pub fn readNumber(io: Io, d: Io.Dir, name: []const u8, file: []const u8) ?u32 {
    var buf: [16]u8 = undefined;
    return std.fmt.parseInt(u32, readValue(io, d, name, file, &buf) orelse return null, 10) catch null;
}

/// `brightness` of `max` in whole percent.
pub fn percent(brightness: u32, max: u32) u32 {
    return @intCast((@as(u64, brightness) * 100 + max / 2) / max);
}

/// The brightness `cmd` asks for: whole percents, from the brightness's
/// own, so that steps land on round numbers, and no lower than 1%.
pub fn target(brightness: u32, max: u32, cmd: Command, amount: u32) u32 {
    const now = percent(brightness, max);
    const want: u32 = switch (cmd) {
        .up => @min(now + amount, 100),
        .down => now -| amount,
        .set => @min(amount, 100),
        .get => now,
    };
    const value: u32 = @intCast((@as(u64, want) * max + 50) / 100);
    return std.math.clamp(value, @max(1, max / 100), max);
}

/// Sets the backlight: in sysfs when it may, else through logind.
fn write(io: Io, dir: []const u8, name: []const u8, value: u32) !void {
    var pb: [512]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "{s}/{s}/brightness", .{ dir, name });
    var vb: [16]u8 = undefined;
    const v = try std.fmt.bufPrint(&vb, "{d}\n", .{value});
    const f = Io.Dir.cwd().openFile(io, p, .{ .mode = .write_only }) catch |e| switch (e) {
        error.AccessDenied, error.PermissionDenied => return logind(name, value),
        else => return e,
    };
    defer f.close(io);
    try f.writeStreamingAll(io, v);
}

/// logind's SetBrightness for this session's seat.
fn logind(name: []const u8, value: u32) !void {
    const conn = c.dbus_bus_get_private(c.DBUS_BUS_SYSTEM, null) orelse return error.NoSystemBus;
    defer {
        c.dbus_connection_close(conn);
        c.dbus_connection_unref(conn);
    }
    const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1/session/auto", "org.freedesktop.login1.Session", "SetBrightness") orelse return error.OutOfMemory;
    defer c.dbus_message_unref(m);
    var nb: [257]u8 = undefined;
    const z = try std.fmt.bufPrintSentinel(&nb, "{s}", .{name}, 0);
    var subsystem: [*:0]const u8 = "backlight";
    var dev: [*:0]const u8 = z.ptr;
    var v = value;
    _ = c.dbus_message_append_args(m, c.DBUS_TYPE_STRING, &subsystem, c.DBUS_TYPE_STRING, &dev, c.DBUS_TYPE_UINT32, &v, c.DBUS_TYPE_INVALID);
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, 2000, null) orelse return error.LogindRefused;
    c.dbus_message_unref(reply);
}

const testing = std.testing;

test "the brightness keys step in whole percents and keep the screen lit" {
    // 121 of 600 is 20%.
    try testing.expectEqual(@as(u32, 150), target(121, 600, .up, 5));
    try testing.expectEqual(@as(u32, 90), target(121, 600, .down, 5));
    try testing.expectEqual(@as(u32, 600), target(590, 600, .up, 5));
    // Never below 1%, nor 0 on a coarse backlight.
    try testing.expectEqual(@as(u32, 6), target(20, 600, .down, 5));
    try testing.expectEqual(@as(u32, 1), target(1, 15, .set, 0));
    // A coarse backlight still moves: 7 of 15 is 47%, 52% is 8.
    try testing.expectEqual(@as(u32, 8), target(7, 15, .up, 5));
}

test "a firmware backlight is chosen over a raw one, and is written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    inline for (.{ .{ "intel_backlight", "raw", "1000", "500" }, .{ "acpi_video0", "firmware", "15", "7" }, .{ "ddcci", "bogus", "100", "1" } }) |b| {
        try tmp.dir.createDirPath(io, b[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = b[0] ++ "/type", .data = b[1] ++ "\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = b[0] ++ "/max_brightness", .data = b[2] ++ "\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = b[0] ++ "/brightness", .data = b[3] ++ "\n" });
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var name_buf: [256]u8 = undefined;
    const bl = find(io, root, &name_buf).?;
    try testing.expectEqualStrings("acpi_video0", bl.name);
    try testing.expectEqual(@as(u32, 15), bl.max);
    try write(io, root, bl.name, 9);
    const got = try tmp.dir.readFileAlloc(io, "acpi_video0/brightness", testing.allocator, .unlimited);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("9\n", got);
}
