//! The volume and brightness keys, as GNOME and KDE take them: whichever
//! window has the focus, and while the screen is locked, a key runs
//! waystep-volume or waystep-brightness, which change the level and show
//! it in a popup. Held down, the volume and brightness steps repeat at
//! the keyboard's repeat rate (at most ten times a second); the mute keys
//! do not. Neither the press nor the release reaches the client.

const std = @import("std");
const c = @import("c");
const docks = @import("docks.zig");
const Server = @import("server.zig").Server;

const log = std.log.scoped(.mediakeys);

/// The fastest a held key repeats, in milliseconds.
const min_interval = 100;

const Key = struct { sym: u32, command: []const u8, repeats: bool };

const keys = [_]Key{
    .{ .sym = c.XKB_KEY_XF86AudioRaiseVolume, .command = "waystep-volume up", .repeats = true },
    .{ .sym = c.XKB_KEY_XF86AudioLowerVolume, .command = "waystep-volume down", .repeats = true },
    .{ .sym = c.XKB_KEY_XF86AudioMute, .command = "waystep-volume mute", .repeats = false },
    .{ .sym = c.XKB_KEY_XF86AudioMicMute, .command = "waystep-volume mic-mute", .repeats = false },
    .{ .sym = c.XKB_KEY_XF86MonBrightnessUp, .command = "waystep-brightness up", .repeats = true },
    .{ .sym = c.XKB_KEY_XF86MonBrightnessDown, .command = "waystep-brightness down", .repeats = true },
};

pub const MediaKeys = struct {
    server: *Server,
    timer: ?*c.struct_wl_event_source = null,
    /// The media key down, and how often it repeats (0: it does not).
    held: ?struct { keycode: u32, key: *const Key, interval: i32 } = null,

    pub fn init(m: *MediaKeys, s: *Server) void {
        m.* = .{ .server = s };
        m.timer = c.wl_event_loop_add_timer(s.loop, onTimer, m);
    }

    pub fn deinit(m: *MediaKeys) void {
        if (m.timer) |t| _ = c.wl_event_source_remove(t);
    }

    /// Runs a media key's command. Returns whether the key was one, or
    /// the release of one.
    pub fn handleKey(m: *MediaKeys, kb: *c.struct_wlr_keyboard, keycode: u32, pressed: bool) bool {
        if (!pressed) {
            const h = m.held orelse return false;
            if (h.keycode != keycode) return false;
            m.stop();
            return true;
        }
        var syms: [*c]const c.xkb_keysym_t = null;
        const n = c.xkb_state_key_get_syms(kb.xkb_state, keycode + 8, &syms);
        if (n <= 0) return false;
        const key = find(syms[0..@intCast(n)]) orelse return false;
        run(key);
        m.stop();
        const rate = kb.repeat_info.rate;
        const interval: i32 = if (key.repeats and rate > 0) @max(min_interval, @divTrunc(1000, rate)) else 0;
        m.held = .{ .keycode = keycode, .key = key, .interval = interval };
        if (interval > 0) if (m.timer) |t| {
            _ = c.wl_event_source_timer_update(t, @max(1, kb.repeat_info.delay));
        };
        return true;
    }

    fn stop(m: *MediaKeys) void {
        m.held = null;
        if (m.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const m: *MediaKeys = @ptrCast(@alignCast(data));
        const h = m.held orelse return 0;
        run(h.key);
        if (m.timer) |t| _ = c.wl_event_source_timer_update(t, h.interval);
        return 0;
    }
};

fn find(syms: []const c.xkb_keysym_t) ?*const Key {
    for (syms) |sym| for (&keys) |*k| if (k.sym == sym) return k;
    return null;
}

fn run(key: *const Key) void {
    if (docks.execCommand(key.command, null) == 0) log.err("cannot run \"{s}\"", .{key.command});
}
