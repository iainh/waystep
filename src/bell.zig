//! The system bell (xdg-system-bell-v1). Xwayland rings it for X clients
//! too. BellMode in the WindowMaker domain picks what a ring does:
//! Visual (the default) flashes the title bar of the window that rang,
//! or of the focused window when the ring names none, or the whole
//! screen when there is no such window with a visible title bar; Sound
//! plays the sound theme's bell with canberra-gtk-play; None does nothing.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const config = @import("config/defaults.zig");
const docks = @import("docks.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const View = @import("view.zig").View;

const log = std.log.scoped(.bell);

/// How long a flash shows, in milliseconds.
const flash_ms = 150;
/// Rings closer together than this make one sound.
const sound_gap_ms = 100;
/// The screen flash: white at a quarter, premultiplied.
const screen_colour = [4]f32{ 0.25, 0.25, 0.25, 0.25 };

pub const Bell = struct {
    server: *Server,
    mgr: *c.struct_wlr_xdg_system_bell_v1,
    timer: ?*c.struct_wl_event_source = null,
    /// What is flashing now.
    view: ?*View = null,
    screen: ?*c.struct_wlr_scene_rect = null,
    last_sound: i64 = 0,
    ring: c.struct_wl_listener = .{},

    pub fn init(b: *Bell, s: *Server) !void {
        b.* = .{
            .server = s,
            .mgr = c.wlr_xdg_system_bell_v1_create(s.display, 1) orelse return error.WlrootsFailed,
        };
        b.timer = c.wl_event_loop_add_timer(s.loop, onTimer, b) orelse return error.WlrootsFailed;
        wl.connect(&b.mgr.events.ring, Bell, "ring", b, onRing);
    }

    pub fn deinit(b: *Bell) void {
        wl.disconnect(&b.ring);
        b.stop();
        if (b.timer) |t| _ = c.wl_event_source_remove(t);
        b.timer = null;
    }

    fn onRing(b: *Bell, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xdg_system_bell_v1_ring_event = @ptrCast(@alignCast(data));
        const s = b.server;
        switch (s.settings.defaults.enumeration("BellMode", config.BellMode)) {
            .visual => b.flash(b.target(ev.surface)),
            .sound => b.sound(),
            else => {},
        }
    }

    /// The window that rang, else the focused one; null for the screen.
    fn target(b: *Bell, surface: ?*c.struct_wlr_surface) ?*View {
        const s = b.server;
        var v: ?*View = s.focused;
        if (surface) |surf| {
            const root = c.wlr_surface_get_root_surface(surf);
            for (s.views.items) |x| if (x.surface() == root) {
                v = x;
                break;
            };
        }
        const w = v orelse return null;
        if (!w.isVisible() or !w.frame.decorations.titlebar or w.frame.title_rect.w <= 0) return null;
        return w;
    }

    pub fn flash(b: *Bell, v: ?*View) void {
        b.stop();
        if (v) |w| {
            w.frame.setFlash(true);
            b.view = w;
        } else {
            var box: c.struct_wlr_box = .{};
            c.wlr_output_layout_get_box(b.server.output_layout, null, &box);
            const r = c.wlr_scene_rect_create(b.server.level(.overlay), box.width, box.height, &screen_colour) orelse return;
            c.wlr_scene_node_set_position(&r.*.node, box.x, box.y);
            b.screen = r;
        }
        _ = c.wl_event_source_timer_update(b.timer, flash_ms);
    }

    /// Ends the flash showing now, if any.
    fn stop(b: *Bell) void {
        if (b.view) |w| w.frame.setFlash(false);
        b.view = null;
        if (b.screen) |r| c.wlr_scene_node_destroy(&r.*.node);
        b.screen = null;
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const b: *Bell = @ptrCast(@alignCast(data));
        b.stop();
        return 0;
    }

    pub fn viewGone(b: *Bell, v: *View) void {
        if (b.view == v) b.stop();
    }

    fn sound(b: *Bell) void {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        const now = @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
        if (now - b.last_sound < sound_gap_ms) return;
        b.last_sound = now;
        if (docks.execCommand("canberra-gtk-play -i bell -d waystep", null) == 0)
            log.warn("cannot run canberra-gtk-play for the bell", .{});
    }
};
