//! The popup waystep-volume and waystep-brightness show after a change: a
//! desktop notification with the `value` hint, the level from 0 to 100,
//! which WayStep's notification server draws as a bar (dunst and mako
//! do too). Every one has the same stack tag, so each replaces the last,
//! whichever tool sent it. The icons are WayStep's, in its Icons
//! directory.

const std = @import("std");
const c = @import("c");
const build_options = @import("build_options");
const common = @import("wstk").tools.common;

/// How long the popup stays, in milliseconds.
const timeout_ms = 1500;

const tag = "waystep-level";

/// Consume leading options, returning an exit status if no command should run.
pub fn options(ctx: *common.Ctx, comptime usage: []const u8, rest: *[]const []const u8, quiet: *bool) ?u8 {
    while (rest.len > 0) {
        const a = rest.*[0];
        if (a.len < 2 or a[0] != '-') break;
        if (std.mem.eql(u8, a, "-q")) {
            quiet.* = true;
            rest.* = rest.*[1..];
            continue;
        }
        if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) return ctx.printVersion();
        ctx.print(usage, .{ctx.prog});
        return if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) 0 else 1;
    }
    return null;
}

/// Shows `summary` and the icon `icon` (WayStep's Icons/ICON.png) with a
/// bar at `value`. Whether a notification server took it.
pub fn show(env: *const common.Env, icon: []const u8, summary: [:0]const u8, value: i32) bool {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const dir = env.get("WAYSTEP_PKGDATADIR") orelse build_options.pkgdatadir;
    const icon_path = std.fmt.bufPrintSentinel(&pb, "{s}/Icons/{s}.png", .{ dir, icon }, 0) catch return false;
    const conn = c.dbus_bus_get_private(c.DBUS_BUS_SESSION, null) orelse return false;
    defer {
        c.dbus_connection_close(conn);
        c.dbus_connection_unref(conn);
    }
    const m = c.dbus_message_new_method_call("org.freedesktop.Notifications", "/org/freedesktop/Notifications", "org.freedesktop.Notifications", "Notify") orelse return false;
    defer c.dbus_message_unref(m);
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(m, &it);
    appendString(&it, "WayStep");
    var replaces: u32 = 0;
    _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_UINT32, @ptrCast(&replaces));
    appendString(&it, icon_path);
    appendString(&it, summary);
    appendString(&it, "");
    var actions: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "s", &actions);
    _ = c.dbus_message_iter_close_container(&it, &actions);
    var hints: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &hints);
    var v = std.math.clamp(value, 0, 100);
    hint(&hints, "value", c.DBUS_TYPE_INT32, "i", @ptrCast(&v));
    var t: [*:0]const u8 = tag;
    hint(&hints, "x-canonical-private-synchronous", c.DBUS_TYPE_STRING, "s", @ptrCast(&t));
    hint(&hints, "x-dunst-stack-tag", c.DBUS_TYPE_STRING, "s", @ptrCast(&t));
    var transient: c.dbus_bool_t = 1;
    hint(&hints, "transient", c.DBUS_TYPE_BOOLEAN, "b", @ptrCast(&transient));
    _ = c.dbus_message_iter_close_container(&it, &hints);
    var expire: i32 = timeout_ms;
    _ = c.dbus_message_iter_append_basic(&it, c.DBUS_TYPE_INT32, @ptrCast(&expire));
    const reply = c.dbus_connection_send_with_reply_and_block(conn, m, 1000, null) orelse return false;
    c.dbus_message_unref(reply);
    return true;
}

fn appendString(it: *c.DBusMessageIter, s: [*:0]const u8) void {
    var p = s;
    _ = c.dbus_message_iter_append_basic(it, c.DBUS_TYPE_STRING, @ptrCast(&p));
}

fn hint(dict: *c.DBusMessageIter, key: [*:0]const u8, t: c_int, sig: [*:0]const u8, value: *const anyopaque) void {
    var entry: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(dict, c.DBUS_TYPE_DICT_ENTRY, null, &entry);
    appendString(&entry, key);
    var v: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&entry, c.DBUS_TYPE_VARIANT, sig, &v);
    _ = c.dbus_message_iter_append_basic(&v, t, value);
    _ = c.dbus_message_iter_close_container(&entry, &v);
    _ = c.dbus_message_iter_close_container(dict, &entry);
}
