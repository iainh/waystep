//! The compositor: wlroots backend, scene graph with Window Maker's stacking
//! levels, outputs, xdg-shell, seat and input, Window Maker's click handling
//! (window.c and framewin.c), headless captures and the control socket.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const wl = @import("wl.zig");
const view_mod = @import("view.zig");
const View = view_mod.View;
const frame_mod = @import("frame.zig");
const placement = @import("wm/placement.zig");
const moveres = @import("wm/moveres.zig");
const xinerama = @import("wm/xinerama.zig");
const tiling = @import("wm/tiling.zig");
const buffer_mod = @import("render/buffer.zig");
const ipc_mod = @import("ipc.zig");
const xwayland_mod = @import("xwayland.zig");
const focus = @import("focus.zig");
const pointer_mod = @import("pointer.zig");
const cursors = @import("cursors.zig");
const shortcuts_mod = @import("shortcuts.zig");
const Protocols = @import("protocols.zig").Protocols;
const Notches = @import("notches.zig").Notches;
const toplevelicon = @import("toplevelicon.zig");
const dockitems = @import("dockitems.zig");
const textinput = @import("textinput.zig");
const bell_mod = @import("bell.zig");
const Interact = @import("interact.zig").Interact;
const Workspaces = @import("workspaces.zig").Workspaces;
const Pager = @import("pager.zig").Pager;
const Overview = @import("overview.zig").Overview;
const icons_mod = @import("icons.zig");
const font = @import("wstk").font;
const wm_theme = @import("wstk").theme;
const dock = @import("dock.zig");
const dock_mod = @import("docks.zig");
const config = @import("wstk").defaults;
const settings_mod = @import("settings.zig");
const keybind = @import("keybind.zig");
const Ui = @import("ui/ui.zig").Ui;
const wm_session = @import("session.zig");
const Menus = @import("menus.zig").Menus;
const anim_mod = @import("anim.zig");
const morph = @import("morph.zig");
const outputscale = @import("wstk").outputscale;
const outputlayout = @import("wm/outputlayout.zig");
const cursortheme = @import("cursortheme.zig");
const input = @import("input.zig");
const Notifications = @import("notify.zig").Notifications;
const Idle = @import("idle.zig").Idle;
const MediaKeys = @import("mediakeys.zig").MediaKeys;
const PixelBuffer = @import("render/buffer.zig").PixelBuffer;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.server);

/// Window Maker's stacking levels (WindowMaker.h), bottom to top, each a
/// scene tree.
pub const Level = enum(u8) {
    desktop, // WMDesktopLevel -1000: workspace background
    sunken, // -1
    normal, // 0
    floating, // 3
    dock, // 5
    submenu, // 15
    main_menu, // 20
    status, // 21
    fullscreen, // 50
    modal, // 100
    popup, // 101
    screensaver, // 1000
    overlay, // drag outlines, geometry display, cursor-attached feedback
};
const level_count = std.enums.values(Level).len;

/// A scale output management set, by outputId.
const RememberedScale = struct { id: []u8, scale: f32 };

/// An output in the layout, who it is and where it was (Server.laid_out).
const LaidOut = struct { output: *c.struct_wlr_output, id: OutputId, rect: xinerama.Rect };

/// Who an output is (outputId), kept once it is gone.
const OutputId = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    fn of(o: *c.struct_wlr_output) OutputId {
        var id: OutputId = .{};
        const s = Server.outputId(o, &id.buf);
        id.len = @min(s.len, id.buf.len);
        // A connector's name is not written into `buf`.
        if (s.ptr != &id.buf) @memcpy(id.buf[0..id.len], s[0..id.len]);
        return id;
    }

    fn slice(id: *const OutputId) []const u8 {
        return id.buf[0..id.len];
    }
};

/// Where a window was on an output that went away, relative to that
/// output's corner, to go back to when it returns (Server.returnWindows).
pub const Home = struct {
    output: OutputId,
    /// The frame's corner and the client's size.
    place: xinerama.Rect,
    /// Where unmaximizing and leaving fullscreen put it.
    old_geometry: @import("wm/maximize.zig").Geometry,
    bfs: xinerama.Rect,
    /// Where it was put instead: it goes back only while it is still
    /// there as it was put.
    at: Placed,

    pub const Placed = struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        maximized: u32,
        fullscreen: bool,

        pub fn of(v: *const View) Placed {
            return .{ .x = v.frame_x, .y = v.frame_y, .w = v.client_w, .h = v.client_h, .maximized = v.max.maximized, .fullscreen = v.fullscreen };
        }
    };
};

/// Server.lid_off.
const LidOff = struct { panel: *c.struct_wlr_output, places: [xinerama.max_heads]LaidOut, n: usize };

/// A laptop's own panel: eDP, or LVDS or DSI on older and smaller ones.
fn isBuiltin(o: *c.struct_wlr_output) bool {
    const name = std.mem.span(o.name);
    for ([_][]const u8{ "eDP-", "LVDS-", "DSI-" }) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

/// One headless output: its mode and scale.
pub const HeadlessOutput = struct { w: u32, h: u32, scale: f32 = 1 };

pub const Options = struct {
    /// Headless outputs, left to right; empty for a real backend.
    headless: []const HeadlessOutput = &.{},
    capture_file: ?[:0]const u8 = null,
    capture_delay_ms: u32 = 500,
    startup_cmds: []const [:0]const u8 = &.{},
    /// Run X clients through XWayland.
    xwayland: bool = true,
    /// Ignore the user's fontconfig files, as a fresh HOME does.
    system_fontconfig: bool = false,
    /// Start with the session locked, for a display manager's greeter.
    locked: bool = false,
    io: std.Io,
    env: *const std.process.Environ.Map,
};

// X modifier masks. wlroots' WLR_MODIFIER_* bits are the same values.
const ShiftMask: u32 = 1 << 0;
const LockMask: u32 = 1 << 1;
const ControlMask: u32 = 1 << 2;
const Mod1Mask: u32 = 1 << 3;
const Mod4Mask: u32 = 1 << 6;
/// w_global.shortcut.modifiers_mask after startup.c.
const modifiers_mask: u32 = 0xff & ~LockMask;

/// The X root window's own background, under what wmsetbg draws
/// (workspaces.zig): Xwayland's is black.
const background_colour = [4]f32{ 0, 0, 0, 1 };

const CursorMode = enum { passthrough, button, clip };

/// X button number for an evdev button code (0 for others).
fn xButton(code: u32) u32 {
    return switch (code) {
        c.BTN_LEFT => 1,
        c.BTN_MIDDLE => 2,
        c.BTN_RIGHT => 3,
        c.BTN_SIDE => 8,
        c.BTN_EXTRA => 9,
        else => 0,
    };
}

fn nowMs() u32 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    const ms = @as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000_000;
    return @truncate(ms);
}

fn devicePixels(v: u32, scale: f32) c_uint {
    return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale));
}

fn nonNull(p: anytype) !switch (@typeInfo(@TypeOf(p))) {
    .optional => |o| o.child,
    else => @TypeOf(p),
} {
    if (p == null) return error.WlrootsFailed;
    return if (@typeInfo(@TypeOf(p)) == .optional) p.? else p;
}

pub const Output = struct {
    server: *Server,
    wlr_output: *c.struct_wlr_output,
    scene_output: *scene.Output,
    /// The command line's scale for a headless output, which stands in for
    /// the automatic choice.
    headless_scale: ?f32,
    /// The output's OutputScales entry when its scale was last set from
    /// the defaults (null: none, or Auto).
    configured: ?f32,
    /// Where the move and resize outline was last drawn on it.
    xor_drawn: Interact.Drawn = .{},
    /// OutputLayout's AdaptiveSync, or what output management last set.
    adaptive_sync: outputlayout.AdaptiveSync = .fullscreen,
    /// OutputLayout's AllowTearing.
    allow_tearing: bool = true,
    /// The adaptive sync state the display last refused, so that it is
    /// not asked for again every frame.
    refused_adaptive_sync: ?bool = null,
    /// A fullscreen window was on top of it at the last syncStacking.
    fullscreen: bool = false,
    /// The built-in panel, which closing the lid turns off.
    builtin: bool = false,
    /// OutputLayout's Primary: the primary head while it is on.
    primary: bool = false,
    /// OutputLayout turns it off, but it was the only display when it
    /// came: it goes off once another one is on (settleOutputs).
    left_on: bool = false,
    /// The capture under way still needs a frame of it.
    capture_pending: bool = false,
    frame: c.struct_wl_listener = .{},
    request_state: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    fn onFrame(o: *Output, _: ?*anyopaque) void {
        const s = o.server;
        s.updateShadowSides();
        if (@import("shadow.zig").shaderDraws()) s.updateShadowDepth();
        if (s.capture_path != null) {
            s.captureFrame(o);
        } else if (s.interact.overlayActive()) {
            s.interact.commitFrame(o.wlr_output, o.scene_output, &o.xor_drawn);
        } else {
            o.commitFrame();
        }
        // The scene may have changed under the pointer.
        pointer_mod.crossing(s);
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        o.scene_output.sendFrameDone(&ts);
        // Last: what a waiting client sent next may remove this output.
        s.finishCapture();
    }

    /// Commits the scene's frame, with adaptive sync turned on or off for
    /// AdaptiveSync, and as a tearing flip while the fullscreen window on
    /// top asks for one (tearing-control-v1) and AllowTearing lets it.
    fn commitFrame(o: *Output) void {
        const s = o.server;
        const out = o.wlr_output;
        const top = s.fullscreenOn(out);
        var opts: scene.Output.CommitOptions = .{};
        if (out.adaptive_sync_supported) {
            const want = switch (o.adaptive_sync) {
                .off => false,
                .always => true,
                .fullscreen => top != null,
            };
            const on = out.adaptive_sync_status == c.WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED;
            if (want != on and o.refused_adaptive_sync != want) opts.adaptive_sync = want;
        }
        if (o.allow_tearing) if (top) |v| if (v.surface()) |surf| {
            opts.tearing = c.wlr_tearing_control_manager_v1_surface_hint_from_surface(s.protocols.tearing, surf) == c.WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC;
        };
        if (!o.scene_output.commit(opts)) return;
        const want = opts.adaptive_sync orelse return;
        if ((out.adaptive_sync_status == c.WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED) == want) {
            o.refused_adaptive_sync = null;
            log.info("{s}: adaptive sync {s}", .{ std.mem.span(out.name), if (want) "on" else "off" });
        } else {
            o.refused_adaptive_sync = want;
            log.info("{s} refused to turn adaptive sync {s}", .{ std.mem.span(out.name), if (want) "on" else "off" });
        }
    }

    /// Takes AdaptiveSync and AllowTearing from the display's OutputLayout
    /// entry.
    fn applyLayoutEntry(o: *Output, e: ?outputlayout.Entry) void {
        const entry = e orelse outputlayout.Entry{};
        o.adaptive_sync = entry.adaptive_sync;
        o.allow_tearing = entry.allow_tearing;
        o.primary = entry.primary;
        o.refused_adaptive_sync = null;
        c.wlr_output_schedule_frame(o.wlr_output);
    }

    fn onRequestState(o: *Output, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_output_event_request_state = @ptrCast(@alignCast(data));
        _ = c.wlr_output_commit_state(o.wlr_output, ev.state);
    }

    fn onDestroy(o: *Output, _: ?*anyopaque) void {
        wl.disconnect(&o.frame);
        wl.disconnect(&o.request_state);
        wl.disconnect(&o.destroy);
        o.server.protocols.outputDestroyed(o.wlr_output);
        o.server.idle.outputDestroyed(o.wlr_output);
        o.xor_drawn.deinit();
        const list = &o.server.outputs;
        for (list.items, 0..) |x, i| if (x == o) {
            _ = list.orderedRemove(i);
            break;
        };
        gpa.destroy(o);
    }
};

pub const Keyboard = struct {
    server: *Server,
    wlr_keyboard: *c.struct_wlr_keyboard,
    modifiers: c.struct_wl_listener = .{},
    key: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    fn init(kb: *Keyboard, server: *Server, wlr_keyboard: *c.struct_wlr_keyboard) !void {
        kb.* = .{ .server = server, .wlr_keyboard = wlr_keyboard };
        try input.configureKeyboard(wlr_keyboard, &server.settings.defaults);
        wl.connect(&wlr_keyboard.events.modifiers, Keyboard, "modifiers", kb, onModifiers);
        wl.connect(&wlr_keyboard.events.key, Keyboard, "key", kb, onKey);
        wl.connect(&wlr_keyboard.base.events.destroy, Keyboard, "destroy", kb, onDestroy);
        c.wlr_seat_set_keyboard(server.seat, wlr_keyboard);
    }

    fn deinit(kb: *Keyboard) void {
        wl.disconnect(&kb.modifiers);
        wl.disconnect(&kb.key);
        wl.disconnect(&kb.destroy);
    }

    fn onModifiers(kb: *Keyboard, _: ?*anyopaque) void {
        c.wlr_seat_set_keyboard(kb.server.seat, kb.wlr_keyboard);
        if (!kb.server.text_input.forwardModifiers(kb.wlr_keyboard))
            c.wlr_seat_keyboard_notify_modifiers(kb.server.seat, &kb.wlr_keyboard.modifiers);
        kb.server.ui.modifiersChanged();
        kb.server.interact.modifiersChanged();
    }

    fn onKey(kb: *Keyboard, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_keyboard_key_event = @ptrCast(@alignCast(data));
        // A virtual keyboard can send any keycode; xkb's is 8 more, and
        // keymaps end at 255.
        if (ev.keycode > 0xffff) return;
        c.wlr_seat_set_keyboard(kb.server.seat, kb.wlr_keyboard);
        // The volume and brightness keys and the power button, also while
        // the screen is locked.
        if (kb.server.media_keys.handleKey(kb.wlr_keyboard, ev.keycode, ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED) or
            kb.server.idle.handleKey(kb.wlr_keyboard, ev.keycode, ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED))
        {
            kb.server.protocols.activity();
            return;
        }
        // VT switching, and the session lock's surface takes every key.
        if (kb.server.protocols.handleKey(kb.wlr_keyboard, ev.keycode, ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED, ev.time_msec)) return;
        // The pager and move or resize sessions grab the keyboard, as
        // XGrabKeyboard does.
        if (kb.server.pager.handleKey(kb.wlr_keyboard, ev.keycode, ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED)) return;
        if (kb.server.overview.handleKey(kb.wlr_keyboard, ev.keycode, ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED)) return;
        if (kb.server.menus.keyEvent(kb.wlr_keyboard, ev.keycode, ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED)) return;
        if (kb.server.interact.keyEvent(kb.wlr_keyboard, ev.keycode, ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED, ev.time_msec)) return;
        if (kb.server.ui.handleKey(kb.wlr_keyboard, ev)) return;
        if (keybind.handleKey(kb.server, kb.wlr_keyboard, ev)) return;
        if (kb.server.text_input.forwardKey(kb.wlr_keyboard, ev)) return;
        c.wlr_seat_keyboard_notify_key(kb.server.seat, ev.time_msec, ev.keycode, ev.state);
    }

    fn onDestroy(kb: *Keyboard, _: ?*anyopaque) void {
        kb.deinit();
        const list = &kb.server.keyboards;
        for (list.items, 0..) |x, i| if (x == kb) {
            _ = list.orderedRemove(i);
            break;
        };
        gpa.destroy(kb);
    }
};

/// An xdg popup: kept on its parent's output, and given the keyboard
/// while it grabs on a dock item, which never has the keyboard itself.
const Popup = struct {
    server: *Server,
    xdg_popup: *c.struct_wlr_xdg_popup,
    commit: c.struct_wl_listener = .{},
    reposition: c.struct_wl_listener = .{},
    map: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    fn onCommit(p: *Popup, _: ?*anyopaque) void {
        if (!p.xdg_popup.base.*.initial_commit) return;
        p.unconstrain();
        _ = c.wlr_xdg_surface_schedule_configure(p.xdg_popup.base);
    }

    /// xdg_popup.reposition: wlroots configures the new place, which is
    /// unconstrained first.
    fn onReposition(p: *Popup, _: ?*anyopaque) void {
        p.unconstrain();
    }

    /// The xdg toplevel the popup (or the popup it is on) belongs to.
    fn rootToplevel(p: *const Popup) ?*c.struct_wlr_xdg_surface {
        var parent = p.xdg_popup.parent;
        while (parent) |surf| {
            const xs: *c.struct_wlr_xdg_surface = c.wlr_xdg_surface_try_from_wlr_surface(surf) orelse return null;
            if (xs.role == c.WLR_XDG_SURFACE_ROLE_TOPLEVEL) return xs;
            if (xs.role != c.WLR_XDG_SURFACE_ROLE_POPUP) return null;
            parent = xs.unnamed_0.popup.*.parent;
        }
        return null;
    }

    /// Slides and flips the popup, as its positioner allows, onto the
    /// output that holds most of its toplevel. Popups of layer surfaces
    /// are placed as their positioner says.
    fn unconstrain(p: *Popup) void {
        const s = p.server;
        const root = p.rootToplevel() orelse return;
        const tree: *scene.Tree = @ptrCast(@alignCast(root.data orelse return));
        // The surface tree's origin is the toplevel's window geometry.
        var lx: c_int = 0;
        var ly: c_int = 0;
        _ = tree.node().coords(&lx, &ly);
        // The client's window geometry, held as the surface tree's place is.
        const geo: c.struct_wlr_box = .{
            .x = scene.clientCoord(root.geometry.x),
            .y = scene.clientCoord(root.geometry.y),
            .width = scene.clientCoord(root.geometry.width),
            .height = scene.clientCoord(root.geometry.height),
        };
        const cx: f64 = @floatFromInt(lx + @divTrunc(geo.width, 2));
        const cy: f64 = @floatFromInt(ly + @divTrunc(geo.height, 2));
        var out = c.wlr_output_layout_output_at(s.output_layout, cx, cy);
        if (out == null) {
            var x: f64 = 0;
            var y: f64 = 0;
            c.wlr_output_layout_closest_point(s.output_layout, null, cx, cy, &x, &y);
            out = c.wlr_output_layout_output_at(s.output_layout, x, y);
        }
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, out, &box);
        if (box.width <= 0 or box.height <= 0) return;
        // In the toplevel surface's coordinates.
        box.x -= lx - geo.x;
        box.y -= ly - geo.y;
        c.wlr_xdg_popup_unconstrain_from_box(p.xdg_popup, &box);
    }

    /// A popup that grabs on a dock item gets the keyboard, so its
    /// program sees Escape and the arrow keys. wlroots' grab ignores
    /// focus changes, so the keyboard enters directly.
    fn onMap(p: *Popup, _: ?*anyopaque) void {
        const s = p.server;
        if (p.xdg_popup.seat == null) return;
        const root = p.rootToplevel() orelse return;
        if (s.dock_items.forSurface(root.surface) == null) return;
        const surface = p.xdg_popup.base.*.surface;
        if (!s.protocols.allowKeyboard(surface)) return;
        s.popup_keyboard.append(gpa, p) catch return;
        s.keyboardEnterDirect(surface);
    }

    fn onDestroy(p: *Popup, _: ?*anyopaque) void {
        inline for (.{ "commit", "reposition", "map", "destroy" }) |f| wl.disconnect(&@field(p, f));
        const s = p.server;
        const list = &s.popup_keyboard;
        if (std.mem.indexOfScalar(*Popup, list.items, p)) |i| {
            const top = i == list.items.len - 1;
            _ = list.orderedRemove(i);
            // The keyboard goes to the popup below, else back to the
            // focused window.
            if (top) {
                if (list.items.len > 0) {
                    s.keyboardEnterDirect(list.items[list.items.len - 1].xdg_popup.base.*.surface);
                } else if (s.focused) |v| {
                    if (v.surface()) |surf| s.keyboardEnterDirect(surf) else s.clearKeyboard();
                } else s.clearKeyboard();
            }
        }
        gpa.destroy(p);
    }
};

/// A KDE server decoration (GTK 3 uses it instead of xdg-decoration): the
/// window's frame follows the mode its client asks for.
const KdeDecoration = struct {
    deco: *c.struct_wlr_server_decoration,
    mode: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    fn onMode(d: *KdeDecoration, _: ?*anyopaque) void {
        const t = c.wlr_xdg_toplevel_try_from_wlr_surface(d.deco.surface) orelse return;
        if (View.fromToplevel(t)) |v| v.decorationModeChanged();
    }

    fn onDestroy(d: *KdeDecoration, _: ?*anyopaque) void {
        wl.disconnect(&d.mode);
        wl.disconnect(&d.destroy);
        gpa.destroy(d);
    }
};

/// What a point on the screen is.
const Hit = struct {
    tag: ?*frame_mod.NodeTag = null,
    surface: ?*c.struct_wlr_surface = null,
    sx: f64 = 0,
    sy: f64 = 0,
};

pub const Server = struct {
    opts: Options,
    display: *c.struct_wl_display,
    loop: *c.struct_wl_event_loop,
    backend: *c.struct_wlr_backend,
    renderer: *c.struct_wlr_renderer,
    allocator: *c.struct_wlr_allocator,
    scene: *scene.Scene,
    scene_layout: *scene.OutputLayout,
    output_layout: *c.struct_wlr_output_layout,
    levels: [level_count]*scene.Tree,
    background: *scene.Rect,
    xdg_shell: *c.struct_wlr_xdg_shell,
    xdg_deco: *c.struct_wlr_xdg_decoration_manager_v1,
    kde_deco: *c.struct_wlr_server_decoration_manager,
    cursor: *c.struct_wlr_cursor,
    /// Null in a headless session, whose captures have no cursor.
    cursor_mgr: ?*c.struct_wlr_xcursor_manager = null,
    /// The xcursor theme passed to clients through XCURSOR_THEME.
    cursor_theme: ?[:0]u8 = null,
    seat: *c.struct_wlr_seat,
    /// Touchpad swipes, pinches and holds that clients get.
    gestures: *c.struct_wlr_pointer_gestures_v1,
    socket_name: [:0]const u8 = "",

    outputs: std.ArrayList(*Output) = .empty,
    keyboards: std.ArrayList(*Keyboard) = .empty,
    /// Pointer devices, configured from the defaults (input.zig).
    pointers: std.ArrayList(*input.Pointer) = .empty,
    /// A keyboard without a device: clients always get wl_keyboard, and the
    /// control socket's `key` command types on it.
    vkbd: c.struct_wlr_keyboard = .{},
    vkbd_handler: Keyboard = undefined,

    /// The WindowMaker and WMWindowAttributes domains.
    settings: *settings_mod.Settings = undefined,
    theme: wm_theme.Theme = undefined,
    fonts: font.Library = undefined,
    style: frame_mod.Style = undefined,
    clip_font: *font.WMFont = undefined,
    tiles: ?dock.Tiles = null,
    xwayland: ?*xwayland_mod.XWayland = null,
    /// The logind or seatd session on a DRM backend, for VT switching.
    session: ?*c.struct_wlr_session = null,
    protocols: Protocols = undefined,
    /// The strips beside camera notches.
    notches: Notches = undefined,
    /// text-input-v3 and input-method-v2.
    text_input: textinput.Relay = undefined,
    /// xdg-system-bell-v1.
    bell: bell_mod.Bell = undefined,
    notifications: Notifications = undefined,
    idle: Idle = undefined,
    media_keys: MediaKeys = undefined,
    /// xdg-toplevel-icon-v1 and desktop entry icons.
    toplevel_icons: toplevelicon.Manager = undefined,
    /// waystep-dock-v1: Wayland programs on Dock tiles.
    dock_items: dockitems.Manager = undefined,
    /// Interactive move, resize, placement and selection.
    interact: Interact = undefined,
    /// The animation running, if any.
    anim: anim_mod.Animator = undefined,
    /// The root, window list, window and workspace menus.
    menus: Menus = undefined,
    keys: keybind.State = .{},
    workspaces: Workspaces = undefined,
    pager: Pager = undefined,
    overview: Overview = undefined,
    /// The switch panel, balloons and dialogs.
    ui: *Ui = undefined,
    /// Miniwindows, application icons, the Dock and Clips.
    icons: icons_mod.Icons = undefined,
    /// Mapped views in focus order: the last one was focused last.
    views: std.ArrayList(*View) = .empty,
    focused: ?*View = null,
    cascade_index: i32 = 0,
    /// Headless outputs are being created: the screen is not ready.
    adding_outputs: bool = false,
    /// Several outputs are being placed at once: the layout is moved back
    /// to (0,0) once they all are (normalizeLayout).
    placing_outputs: bool = false,
    /// The layout's outputs and where they were after the last change, so
    /// that what is on an output moves with it (followLayout).
    laid_out: [xinerama.max_heads]LaidOut = undefined,
    laid_out_n: usize = 0,
    /// The lid is closed: a lid switch said so, or the control socket.
    lid_closed: bool = false,
    /// The built-in panel closing the lid turned off, and where the
    /// outputs were before, to put back when it opens.
    lid_off: ?LidOff = null,
    /// settleOutputs runs once the current event is handled.
    settle_source: ?*c.struct_wl_event_source = null,
    /// The scales output management set in this session, by output, so an
    /// output that comes back gets the scale it had.
    scale_memory: std.ArrayList(RememberedScale) = .empty,
    /// The rectangles `heads` returns.
    head_rects: [xinerama.max_heads]xinerama.Rect = undefined,

    // Shadow geometry is shared by all outputs. The shader's animated
    // levels and depths live on the shadows themselves.
    tile_owners: [tiling.max_windows]*View = undefined,
    tile_rects: [tiling.max_windows + 8 * xinerama.max_heads]tiling.Rect = undefined,
    tile_count: usize = 0,
    tile_total: usize = 0,
    sheets: [tiling.max_windows]Sheet = undefined,
    sheet_count: usize = 0,

    cursor_mode: CursorMode = .passthrough,
    grab_view: ?*View = null,
    grab_tag: ?*frame_mod.NodeTag = null,
    /// The evdev button that ends the grab (0: any).
    grab_button: u32 = 0,
    /// Buttons whose press the window manager kept from the client, so their
    /// release is kept too (bit per X button number).
    consumed_buttons: u32 = 0,
    /// Buttons held down (bit per X button number): X's implicit grab.
    held_buttons: u32 = 0,
    /// Sloppy focus, auto-raise and hot corners.
    pointer: pointer_mod.State = .{},
    /// The cursor Window Maker shows.
    cursors: cursors.State = .{},
    /// scr->shortcutWindows.
    shortcuts: shortcuts_mod.State = .{},

    // IsDoubleClick state (WScreen).
    last_click_time: u32 = 0,
    last_click_button: u32 = 0,
    last_click_window: ?*const anyopaque = null,
    next_click_is_not_double: bool = false,

    ipc: ipc_mod.Ipc = undefined,
    /// Modifiers set with the control socket's `mods` command.
    ipc_mods: u32 = 0,
    /// Room for replies longer than a literal.
    reply_buf: [4000]u8 = undefined,
    capture_path: ?[:0]u8 = null,
    capture_waiters: std.ArrayList(*ipc_mod.Client) = .empty,
    /// Grabbing popups on dock items that took the keyboard, the last
    /// one having it.
    popup_keyboard: std.ArrayList(*Popup) = .empty,
    /// The image the outputs are captured into.
    capture_pixels: [][3]u8 = &.{},
    capture_w: i32 = 0,
    capture_h: i32 = 0,
    exit_after_capture: bool = false,
    capture_timer: ?*c.struct_wl_event_source = null,

    new_output: c.struct_wl_listener = .{},
    new_input: c.struct_wl_listener = .{},
    new_surface: c.struct_wl_listener = .{},
    new_xdg_toplevel: c.struct_wl_listener = .{},
    new_xdg_popup: c.struct_wl_listener = .{},
    new_decoration: c.struct_wl_listener = .{},
    new_kde_decoration: c.struct_wl_listener = .{},
    cursor_motion: c.struct_wl_listener = .{},
    cursor_motion_absolute: c.struct_wl_listener = .{},
    cursor_button: c.struct_wl_listener = .{},
    cursor_axis: c.struct_wl_listener = .{},
    cursor_frame: c.struct_wl_listener = .{},
    swipe_begin: c.struct_wl_listener = .{},
    swipe_update: c.struct_wl_listener = .{},
    swipe_end: c.struct_wl_listener = .{},
    pinch_begin: c.struct_wl_listener = .{},
    pinch_update: c.struct_wl_listener = .{},
    pinch_end: c.struct_wl_listener = .{},
    hold_begin: c.struct_wl_listener = .{},
    hold_end: c.struct_wl_listener = .{},
    request_cursor: c.struct_wl_listener = .{},
    request_set_selection: c.struct_wl_listener = .{},
    request_set_primary_selection: c.struct_wl_listener = .{},
    request_start_drag: c.struct_wl_listener = .{},
    start_drag: c.struct_wl_listener = .{},
    drag_destroy: c.struct_wl_listener = .{},
    /// Above everything: the icon of a drag and drop.
    drag_tree: ?*scene.Tree = null,
    /// X's implicit grab: the surface a forwarded press went to keeps the
    /// pointer until every button is up, at (cursor + offset). wlroots
    /// forgets held buttons when the focus moves, so a release over
    /// another surface would otherwise be lost.
    implicit: ?struct { surface: *c.struct_wlr_surface, dx: f64, dy: f64 } = null,

    pub fn create(opts: Options) !*Server {
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);

        const display = c.wl_display_create() orelse return error.DisplayFailed;
        const loop = c.wl_display_get_event_loop(display) orelse return error.DisplayFailed;
        var session: ?*c.struct_wlr_session = null;
        const backend = if (opts.headless.len > 0) blk: {
            _ = c.setenv("WLR_RENDERER", "pixman", 1);
            break :blk try nonNull(c.wlr_headless_backend_create(loop));
        } else try nonNull(c.wlr_backend_autocreate(loop, @ptrCast(&session)));
        const renderer = try nonNull(c.wlr_renderer_autocreate(backend));
        buffer_mod.argb_alpha = !c.wlr_renderer_is_gles2(renderer) and !c.wlr_renderer_is_pixman(renderer);
        // Split wlroots' display initialization so the scene can send feedback
        // through the same linux-dmabuf global that clients bind.
        if (!c.wlr_renderer_init_wl_shm(renderer, display)) return error.WlrootsFailed;
        const drm_fd = c.wlr_renderer_get_drm_fd(renderer);
        const dmabuf = if (drm_fd >= 0 and c.wlr_renderer_get_texture_formats(renderer, c.WLR_BUFFER_CAP_DMABUF) != null)
            try nonNull(c.wlr_linux_dmabuf_v1_create_with_renderer(display, 4, renderer))
        else
            null;
        const allocator = try nonNull(c.wlr_allocator_autocreate(backend, renderer));

        const compositor = try nonNull(c.wlr_compositor_create(display, 6, renderer));
        _ = try nonNull(c.wlr_subcompositor_create(display));
        _ = try nonNull(c.wlr_data_device_manager_create(display));
        _ = try nonNull(c.wlr_primary_selection_v1_device_manager_create(display));
        _ = try nonNull(c.wlr_viewporter_create(display));
        _ = try nonNull(c.wlr_single_pixel_buffer_manager_v1_create(display));
        _ = try nonNull(c.wlr_fractional_scale_manager_v1_create(display, 1));
        // Whole-surface fades, which the scene applies: the login
        // screen's transitions.
        _ = try nonNull(c.wlr_alpha_modifier_v1_create(display));
        _ = try nonNull(c.wlr_screencopy_manager_v1_create(display));
        _ = try nonNull(c.wlr_data_control_manager_v1_create(display));
        _ = try nonNull(c.wlr_presentation_create(display, backend, 2));
        // Explicit sync, which the scene honours, where the renderer and
        // the backend both handle DRM syncobj timelines. Xwayland and
        // NVIDIA's driver need it.
        if (drm_fd >= 0 and renderer.*.features.timeline and backend.*.features.timeline) {
            if (c.wlr_linux_drm_syncobj_manager_v1_create(display, 1, drm_fd) == null) log.err("cannot offer explicit sync", .{});
        }
        const output_layout = try nonNull(c.wlr_output_layout_create(display));
        _ = try nonNull(c.wlr_xdg_output_manager_v1_create(display, output_layout));

        const scn = try nonNull(scene.Scene.create());
        scn.dmabuf = dmabuf;
        const scene_layout = scn.attachOutputLayout(output_layout) orelse return error.WlrootsFailed;
        var levels: [level_count]*scene.Tree = undefined;
        for (&levels) |*l| l.* = try nonNull(scene.Tree.create(scn.tree()));
        const background = try nonNull(scene.Rect.create(levels[@backingInt(Level.desktop)], 0, 0, &background_colour));

        const ssd = try nonNull(c.wlr_server_decoration_manager_create(display));
        c.wlr_server_decoration_manager_set_default_mode(ssd, c.WLR_SERVER_DECORATION_MANAGER_MODE_SERVER);

        const cursor = try nonNull(c.wlr_cursor_create());
        c.wlr_cursor_attach_output_layout(cursor, output_layout);

        s.* = .{
            .opts = opts,
            .display = display,
            .loop = loop,
            .backend = backend,
            .renderer = renderer,
            .allocator = allocator,
            .scene = scn,
            .scene_layout = scene_layout,
            .output_layout = output_layout,
            .levels = levels,
            .background = background,
            .xdg_shell = try nonNull(c.wlr_xdg_shell_create(display, 6)),
            .xdg_deco = try nonNull(c.wlr_xdg_decoration_manager_v1_create(display)),
            .kde_deco = ssd,
            .cursor = cursor,
            .seat = try nonNull(c.wlr_seat_create(display, "seat0")),
            .gestures = try nonNull(c.wlr_pointer_gestures_v1_create(display)),
            .session = session,
        };

        try s.loadLook();
        s.loadCursorTheme();
        s.notches.init(s);
        s.ui = try Ui.create(s);
        s.interact = try Interact.init(s);
        s.anim.init(s);
        @import("shadow.zig").setup(s);
        try s.workspaces.init(s);
        s.pager.init(s);
        s.overview.init(s);
        try s.protocols.init(s);
        if (opts.locked) try s.protocols.engage();
        try s.text_input.init(s);
        try s.bell.init(s);
        s.notifications.init(s);
        s.idle.init(s);
        s.media_keys.init(s);
        try s.toplevel_icons.init(s);
        try s.dock_items.init(s);
        try s.menus.init(s);
        try s.icons.init(s);

        wl.connect(&backend.*.events.new_output, Server, "new_output", s, onNewOutput);
        wl.connect(&backend.*.events.new_input, Server, "new_input", s, onNewInput);
        wl.connect(&compositor.*.events.new_surface, Server, "new_surface", s, onNewSurface);
        wl.connect(&s.xdg_shell.events.new_toplevel, Server, "new_xdg_toplevel", s, onNewToplevel);
        wl.connect(&s.xdg_shell.events.new_popup, Server, "new_xdg_popup", s, onNewPopup);
        wl.connect(&s.xdg_deco.events.new_toplevel_decoration, Server, "new_decoration", s, onNewDecoration);
        wl.connect(&ssd.*.events.new_decoration, Server, "new_kde_decoration", s, onNewKdeDecoration);
        wl.connect(&cursor.*.events.motion, Server, "cursor_motion", s, onCursorMotion);
        wl.connect(&cursor.*.events.motion_absolute, Server, "cursor_motion_absolute", s, onCursorMotionAbsolute);
        wl.connect(&cursor.*.events.button, Server, "cursor_button", s, onCursorButton);
        wl.connect(&cursor.*.events.axis, Server, "cursor_axis", s, onCursorAxis);
        wl.connect(&cursor.*.events.frame, Server, "cursor_frame", s, onCursorFrame);
        wl.connect(&cursor.*.events.swipe_begin, Server, "swipe_begin", s, onSwipeBegin);
        wl.connect(&cursor.*.events.swipe_update, Server, "swipe_update", s, onSwipeUpdate);
        wl.connect(&cursor.*.events.swipe_end, Server, "swipe_end", s, onSwipeEnd);
        wl.connect(&cursor.*.events.pinch_begin, Server, "pinch_begin", s, onPinchBegin);
        wl.connect(&cursor.*.events.pinch_update, Server, "pinch_update", s, onPinchUpdate);
        wl.connect(&cursor.*.events.pinch_end, Server, "pinch_end", s, onPinchEnd);
        wl.connect(&cursor.*.events.hold_begin, Server, "hold_begin", s, onHoldBegin);
        wl.connect(&cursor.*.events.hold_end, Server, "hold_end", s, onHoldEnd);
        wl.connect(&s.seat.events.request_set_cursor, Server, "request_cursor", s, onRequestCursor);
        wl.connect(&s.seat.events.request_set_selection, Server, "request_set_selection", s, onRequestSetSelection);
        wl.connect(&s.seat.events.request_set_primary_selection, Server, "request_set_primary_selection", s, onRequestSetPrimarySelection);
        wl.connect(&s.seat.events.request_start_drag, Server, "request_start_drag", s, onRequestStartDrag);
        wl.connect(&s.seat.events.start_drag, Server, "start_drag", s, onStartDrag);
        s.drag_tree = try nonNull(scene.Tree.create(scn.tree()));
        // The drag icon under the pointer is not what it points at.
        s.drag_tree.?.node().no_input = true;

        const vkbd_impl = struct {
            const impl: c.struct_wlr_keyboard_impl = .{ .name = "waystep-virtual-keyboard" };
        };
        c.wlr_keyboard_init(&s.vkbd, &vkbd_impl.impl, "waystep-virtual-keyboard");
        try s.vkbd_handler.init(s, &s.vkbd);

        // Clients get a pointer and a keyboard even with no input device:
        // the control socket drives both.
        c.wlr_seat_set_capabilities(s.seat, c.WL_SEAT_CAPABILITY_POINTER | c.WL_SEAT_CAPABILITY_KEYBOARD);

        const socket = c.wl_display_add_socket_auto(display);
        if (socket == null) return error.SocketFailed;
        s.socket_name = std.mem.span(socket);
        if (!c.wlr_backend_start(backend)) return error.BackendFailed;
        // Every headless output exists before the Dock and Clip are placed,
        // as every Xinerama head does when Window Maker starts.
        s.adding_outputs = true;
        // WxH is the logical size: a 1024x768@2 output has 2048x1536 pixels.
        for (opts.headless) |h| _ = try nonNull(c.wlr_headless_add_output(backend, devicePixels(h.w, h.scale), devicePixels(h.h, h.scale)));
        s.adding_outputs = false;
        s.screenReady();
        _ = c.setenv("WAYLAND_DISPLAY", socket, 1);
        // The desktop name clients and the root menu's XDG_MENU match
        // desktop entries' OnlyShowIn and NotShowIn against.
        _ = c.setenv("XDG_CURRENT_DESKTOP", "waystep", 0);
        _ = c.setenv("XDG_SESSION_TYPE", "wayland", 1);

        const runtime = c.getenv("XDG_RUNTIME_DIR");
        if (runtime == null) return error.NoRuntimeDir;
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/waystep-{s}.sock", .{ std.mem.span(runtime), s.socket_name }, 0);
        defer gpa.free(path);
        try s.ipc.init(s, loop, path);
        _ = c.setenv("WAYSTEP_SOCKET", path.ptr, 1);

        if (opts.capture_file) |file| {
            s.exit_after_capture = true;
            s.capture_timer = c.wl_event_loop_add_timer(loop, onCaptureTimer, s);
            _ = c.wl_event_source_timer_update(s.capture_timer, @intCast(@max(opts.capture_delay_ms, 1)));
            _ = file;
        }
        s.settings.watch(s);
        cursors.set(s, .root);
        // X clients among the startup commands wait for XWayland.
        if (opts.xwayland) s.xwayland = xwayland_mod.XWayland.create(s, compositor) catch blk: {
            log.err("XWayland is not available", .{});
            break :blk null;
        };
        if (s.xwayland == null) s.runStartup();
        return s;
    }

    pub fn runStartup(s: *Server) void {
        s.importActivationEnvironment();
        wm_session.startup(s);
        for (s.opts.startup_cmds) |cmd| _ = @import("child.zig").shell(cmd, .detach);
    }

    /// The defaults domains, the theme they describe and its fonts.
    fn loadLook(s: *Server) !void {
        s.settings = try settings_mod.Settings.create(s.opts.io, s.opts.env);
        errdefer s.settings.destroy();
        s.theme = try wm_theme.Theme.fromDefaults(gpa, &s.settings.defaults, s.settings.imageLoader());
        errdefer s.theme.deinit();
        s.fonts = try font.Library.init(gpa, .{ .system_config_only = s.opts.system_fontconfig });
        errdefer s.fonts.deinit();
        s.style = .{ .theme = &s.theme, .title_font = try s.fonts.getFont(s.theme.window_title_font) };
        s.clip_font = try s.fonts.getFont(s.theme.clip_title_font);
    }

    /// Draws the Dock and Clip tiles again, for a new look or icons.
    pub fn redrawDock(s: *Server) void {
        // The first output draws them. Once drawn they are drawn again
        // even with no output left: the Clip's icon shows its tile, and
        // lookChanged below points it at the new one.
        if (s.tiles == null and s.outputs.items.len == 0) return;
        const redraw = s.tiles != null;
        if (s.tiles) |*t| t.deinit();
        s.tiles = null;
        var box: c.struct_wlr_box = undefined;
        c.wlr_output_layout_get_box(s.output_layout, null, &box);
        s.tiles = dock.Tiles.create(s.level(.dock), &s.theme, s.clip_font, s.settings.iconSource(), box.x, box.y, box.width) catch blk: {
            log.err("cannot draw the Dock and Clip", .{});
            break :blk null;
        };
        // A redraw shows the current workspace (wClipIconPaint); the first
        // draw shows workspace 1 even when WMState renamed it.
        if (redraw) {
            s.workspaces.paintClip();
        } else if (s.tiles) |*t| {
            if (!s.settings.defaults.boolean("ShowClipTitle")) t.paintClip(.{ .show_title = false });
        }
        // --no-dock, --no-clip and the Disable options.
        if (s.tiles) |t| {
            const f = s.settings.defaults.flags;
            if (t.dock) |n| n.node().setEnabled(!f.nodock);
            if (t.clip) |n| n.node().setEnabled(!f.noclip);
        }
        s.icons.lookChanged();
    }

    pub fn level(s: *Server, l: Level) *scene.Tree {
        return s.levels[@backingInt(l)];
    }

    pub fn run(s: *Server) void {
        log.info("Running on WAYLAND_DISPLAY={s}", .{s.socket_name});
        c.wl_display_run(s.display);
    }

    pub fn destroy(s: *Server) void {
        // The backend destroys the keyboards last, after what their key
        // handlers use, and a keyboard releases the keys still held as it
        // goes: the Return that answered the exit panel, for one.
        for (s.keyboards.items) |kb| {
            wl.disconnect(&kb.key);
            wl.disconnect(&kb.modifiers);
        }
        s.stopSessionTarget();
        if (s.capture_path) |p| gpa.free(p);
        s.capture_path = null;
        gpa.free(s.capture_pixels);
        s.capture_pixels = &.{};
        // Saved while the docked applications still run, also when the
        // display stopped without Shutdown (quit, captures).
        s.anim.finishNow();
        if (s.settle_source) |src| _ = c.wl_event_source_remove(src);
        wm_session.saveState(s);
        if (s.xwayland) |x| {
            s.xwayland = null;
            x.destroy();
        }
        c.wl_display_destroy_clients(s.display);
        // After the clients: their windows fade out as they unmap.
        s.anim.deinit();
        s.icons.closeMenus();
        s.menus.deinit();
        s.protocols.deinit();
        s.text_input.deinit();
        s.bell.deinit();
        s.media_keys.deinit();
        s.idle.deinit();
        s.notifications.deinit();
        s.toplevel_icons.deinit();
        s.dock_items.deinit();
        s.icons.deinit();
        s.notches.deinit();
        s.interact.deinit();
        s.overview.deinit();
        s.pager.deinit();
        s.workspaces.deinit();
        s.ipc.deinit();
        s.ui.destroy();
        s.pointer.deinit();
        s.shortcuts.deinit();
        if (s.capture_timer) |t| _ = c.wl_event_source_remove(t);
        wl.disconnect(&s.new_surface);
        inline for (.{ "new_output", "new_input", "new_xdg_toplevel", "new_xdg_popup", "new_decoration", "new_kde_decoration", "cursor_motion", "cursor_motion_absolute", "cursor_button", "cursor_axis", "cursor_frame", "swipe_begin", "swipe_update", "swipe_end", "pinch_begin", "pinch_update", "pinch_end", "hold_begin", "hold_end", "request_cursor", "request_set_selection", "request_set_primary_selection", "request_start_drag", "start_drag" }) |f|
            wl.disconnect(&@field(s, f));
        s.vkbd_handler.deinit();
        c.wlr_keyboard_finish(&s.vkbd);
        if (s.tiles) |*t| t.deinit();
        s.scene.tree().node().destroy();
        @import("shadow.zig").deinit();
        s.fonts.deinit();
        s.theme.deinit();
        s.settings.destroy();
        if (s.cursor_mgr) |m| c.wlr_xcursor_manager_destroy(m);
        if (s.cursor_theme) |t| gpa.free(t);
        for (s.scale_memory.items) |r| gpa.free(r.id);
        s.scale_memory.deinit(gpa);
        c.wlr_cursor_destroy(s.cursor);
        c.wlr_backend_destroy(s.backend);
        c.wlr_allocator_destroy(s.allocator);
        c.wlr_renderer_destroy(s.renderer);
        c.wl_display_destroy(s.display);
        s.views.deinit(gpa);
        s.outputs.deinit(gpa);
        s.keyboards.deinit(gpa);
        input.Pointer.removeAll(&s.pointers);
        s.capture_waiters.deinit(gpa);
        s.popup_keyboard.deinit(gpa);
        wm_session.deinit();
        gpa.destroy(s);
    }

    // ---- outputs ----

    /// Call after setting the mode and scale, before attaching a buffer.
    /// A reconnect can leave XRGB advertised but unusable until firmware
    /// has displayed a frame with alpha. Test the actual activation state.
    pub fn setRenderFormat(out: *c.struct_wlr_output, state: *c.struct_wlr_output_state) void {
        const allocator = out.allocator orelse return;
        const formats = c.wlr_output_get_primary_formats(out, allocator.*.buffer_caps) orelse return;
        if (c.wlr_drm_format_set_get(formats, c.DRM_FORMAT_ARGB8888) == null) return;
        if (c.wlr_drm_format_set_get(formats, c.DRM_FORMAT_XRGB8888) != null) {
            if (out.enabled or out.render_format != c.DRM_FORMAT_XRGB8888 or c.wlr_output_test_state(out, state)) return;
            log.info("{s}: XRGB activation failed, trying ARGB", .{std.mem.span(out.name)});
        }
        c.wlr_output_state_set_render_format(state, c.DRM_FORMAT_ARGB8888);
    }

    fn onNewOutput(s: *Server, data: ?*anyopaque) void {
        const wlr_output: *c.struct_wlr_output = @ptrCast(@alignCast(data));
        _ = c.wlr_output_init_render(wlr_output, s.allocator, s.renderer);
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        c.wlr_output_state_set_enabled(&state, true);
        // OutputLayout's mode for the display, else its preferred one.
        const entry = s.layoutEntry(wlr_output);
        const mode = (if (entry) |e| if (e.mode) |m| layoutMode(wlr_output, m) else null else null) orelse
            c.wlr_output_preferred_mode(wlr_output);
        if (mode != null) c.wlr_output_state_set_mode(&state, mode);
        const headless_scale: ?f32 = if (s.outputs.items.len < s.opts.headless.len)
            s.opts.headless[s.outputs.items.len].scale
        else if (c.wlr_output_is_headless(wlr_output)) 1 else null;
        const configured = s.configuredScale(wlr_output);
        const w = if (mode != null) mode.*.width else wlr_output.width;
        const h = if (mode != null) mode.*.height else wlr_output.height;
        const scale = s.rememberedScale(wlr_output) orelse configured orelse
            headless_scale orelse s.automaticScale(wlr_output, w, h);
        c.wlr_output_state_set_scale(&state, scale);
        setRenderFormat(wlr_output, &state);
        // A display that already has the size it is about to get, such as
        // one still showing the login screen, is lit with the scene's
        // first frame, so it goes from that picture straight to the
        // desktop. Lit without a picture, wlroots shows black until the
        // next frame. The layout, the background and the Dock size
        // themselves from the scale, which wlroots sets only on the
        // commit, so it is set here first; the commit finds it unchanged.
        const early = w > 0 and h > 0 and w == wlr_output.width and h == wlr_output.height;
        if (early) wlr_output.scale = scale else _ = c.wlr_output_commit_state(wlr_output, &state);
        // Lit on the way out, with the first frame when there is one.
        var unlit = early;
        defer if (unlit) {
            _ = c.wlr_output_commit_state(wlr_output, &state);
        };

        s.outputs.ensureUnusedCapacity(gpa, 1) catch |e| return log.err("cannot add an output: {t}", .{e});
        const o = gpa.create(Output) catch |e| return log.err("cannot add an output: {t}", .{e});
        const position = if (entry) |e| if (e.position) |p| s.layoutPosition(p) else null else null;
        const l_output = if (position) |p|
            c.wlr_output_layout_add(s.output_layout, wlr_output, p[0], p[1])
        else
            c.wlr_output_layout_add_auto(s.output_layout, wlr_output);
        const scene_output = scene.Output.create(s.scene, wlr_output);
        if (l_output == null or scene_output == null) {
            gpa.destroy(o);
            return log.err("cannot add an output to the layout", .{});
        }
        o.* = .{ .server = s, .wlr_output = wlr_output, .scene_output = scene_output.?, .headless_scale = headless_scale, .configured = configured, .builtin = isBuiltin(wlr_output) };
        o.applyLayoutEntry(entry);
        log.info("{s}: adaptive sync {s}", .{ std.mem.span(wlr_output.name), if (wlr_output.adaptive_sync_supported) "supported" else "not supported" });
        s.scene_layout.addOutput(l_output, scene_output.?);
        wl.connect(&wlr_output.events.frame, Output, "frame", o, Output.onFrame);
        wl.connect(&wlr_output.events.request_state, Output, "request_state", o, Output.onRequestState);
        wl.connect(&wlr_output.events.destroy, Output, "destroy", o, Output.onDestroy);
        s.outputs.appendAssumeCapacity(o);
        s.workspaces.outputAdded(wlr_output);
        // OutputLayout turns the display off, taking it out of the layout
        // as output management does; the only one stays on until another
        // comes.
        if (entry) |e| if (!e.enabled) {
            if (c.wl_list_length(&s.output_layout.outputs) > 1) {
                unlit = false;
                s.disableOutput(wlr_output);
            } else o.left_on = true;
        };

        var box: c.struct_wlr_box = undefined;
        c.wlr_output_layout_get_box(s.output_layout, null, &box);
        s.background.node().setPosition(box.x, box.y);
        s.background.setSize(box.width, box.height);

        if (!s.adding_outputs) s.screenReady();
        if (unlit and !scene_output.?.buildState(&state))
            log.warn("{s}: no first frame to light it with", .{std.mem.span(wlr_output.name)});
    }

    /// The screen's size follows the layout; the Dock and Clip come with
    /// the first screen.
    fn screenReady(s: *Server) void {
        if (s.outputs.items.len == 0) return;
        const sc = s.chromeScale();
        _ = s.updateGrid();
        if (sc != buffer_mod.chrome_scale) {
            buffer_mod.chrome_scale = sc;
            cursors.forget(s);
            // Drawn when the output came, before its scale counted.
            s.workspaces.redrawBack();
        }
        var box: c.struct_wlr_box = undefined;
        c.wlr_output_layout_get_box(s.output_layout, null, &box);
        s.icons.scr_width = box.width;
        s.icons.scr_height = box.height;
        if (s.tiles == null) {
            s.redrawDock();
            s.icons.screenReady(box.width, box.height);
            s.notches.rebuild();
        }
    }

    /// The usable area of the head under the pointer: what layer-shell
    /// panels left of it.
    pub fn usableArea(s: *Server) placement.Area {
        const a = s.headUsable(s.heads().forPointer()).icons;
        return .{ .x1 = a.x1, .y1 = a.y1, .x2 = a.x2, .y2 = a.y2 };
    }

    // ---- heads (xinerama.c) ----

    /// The heads: the layout's enabled outputs in layout order, with the
    /// screen size and the pointer. The primary head is the first output
    /// OutputLayout makes Primary, else the first. The rectangles stay
    /// valid until the next call.
    pub fn heads(s: *Server) xinerama.Heads {
        var n: usize = 0;
        var primary: ?usize = null;
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| {
            if (n == xinerama.max_heads) break;
            var box: c.struct_wlr_box = .{};
            c.wlr_output_layout_get_box(s.output_layout, lo.output, &box);
            if (box.width <= 0 or box.height <= 0) continue;
            s.head_rects[n] = .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
            if (primary == null) if (s.findOutput(lo.output)) |o| if (o.primary) {
                primary = n;
            };
            n += 1;
        }
        var all: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, null, &all);
        return .{
            .rects = s.head_rects[0..n],
            .scr_w = all.width,
            .scr_h = all.height,
            .pointer = .{ .x = @intFromFloat(@floor(s.cursor.x)), .y = @intFromFloat(@floor(s.cursor.y)) },
            .primary = primary orelse 0,
        };
    }

    /// The output showing the primary head.
    pub fn primaryOutput(s: *Server) ?*c.struct_wlr_output {
        const h = s.heads();
        if (h.rects.len == 0) return null;
        return s.headOutput(h.rectFor(h.primary));
    }

    /// The output that shows the head at `r`, if one does.
    fn headOutput(s: *Server, r: xinerama.Rect) ?*c.struct_wlr_output {
        return c.wlr_output_layout_output_at(s.output_layout, @floatFromInt(r.x), @floatFromInt(r.y));
    }

    pub fn usablePrefs(s: *Server) xinerama.UsablePrefs {
        const d = &s.settings.defaults;
        return .{
            .no_window_over_icons = d.boolean("NoWindowOverIcons"),
            .no_window_over_dock = d.boolean("NoWindowOverDock"),
            .icon_yard = d.enumeration("IconPosition", config.IconPosition),
            .icon_size = s.icons.iconSize(),
            .border_size = d.int("WorkspaceBorderSize"),
            .border = d.enumeration("WorkspaceBorder", config.WorkspaceBorder),
        };
    }

    /// Squares the corners of maximized windows. Drops the shadow from the
    /// sides of each tiled window that other
    /// tiled windows, or the edges of its head or the usable area, are
    /// against, and gives tiled windows the unfocused shadow, so windows
    /// tiled side by side cast one even shadow around them all. Other
    /// windows keep their whole shadow, as does a window while it shades
    /// or unshades: its frame then is not the height tiling sees.
    fn updateShadowSides(s: *Server) void {
        const rects = &s.tile_rects;
        const owners = &s.tile_owners;
        var changed = false;
        var n: usize = 0;
        for (s.views.items) |v| {
            const tiled = v.isTiled() and s.anim.shade_view != v;
            v.frame.setShadowTiled(tiled);
            const m = v.max.maximized;
            v.frame.setSquare(m & view_mod.MAX_MAXIMUS != 0 or m & (view_mod.MAX_VERTICAL | view_mod.MAX_HORIZONTAL) == view_mod.MAX_VERTICAL | view_mod.MAX_HORIZONTAL);
            if (!tiled) v.frame.setShadowSides(.{});
            if (!tiled or n == owners.len) continue;
            const bw = v.frame.borderWidth();
            const rect: tiling.Rect = .{ .x = v.frame_x, .y = v.frame_y, .w = v.frame.width + 2 * bw, .h = v.frame.height + 2 * bw };
            if (n >= s.tile_count or owners[n] != v or !std.meta.eql(rects[n], rect)) changed = true;
            rects[n] = rect;
            owners[n] = v;
            n += 1;
        }
        if (n != s.tile_count) changed = true;
        s.tile_count = n;
        if (n == 0) return;
        var total = n;
        const hs = s.heads();
        for (0..hs.count()) |h| {
            const r = hs.rectFor(h);
            const areas = [2]tiling.Area{ .{ .x1 = r.x, .y1 = r.y, .x2 = r.x + r.w, .y2 = r.y + r.h }, s.usableForRect(r).windows };
            for (areas) |a| {
                if (total + 4 > rects.len) break;
                const walls = tiling.walls(a);
                if (!changed and (total + 4 > s.tile_total or !std.meta.eql(rects[total..][0..4].*, walls))) changed = true;
                rects[total..][0..4].* = walls;
                total += 4;
            }
        }
        if (!changed and total == s.tile_total) return;
        s.tile_total = total;
        for (owners[0..n], 0..) |v, i| {
            // Every rect but its own.
            const self_rect = rects[i];
            rects[i] = .{ .x = std.math.minInt(i32) / 2, .y = std.math.minInt(i32) / 2 };
            v.frame.setShadowSides(tiling.coveredSides(self_rect, rects[0..total]));
            rects[i] = self_rect;
        }
    }

    const Sheet = struct { id: usize, x: i32, y: i32, w: i32, h: i32, height: u32 };

    /// Tells each window's shadow which windows below it falls on, and
    /// how far down each is. Windows lie like sheets of paper: each rests
    /// one step above the highest window below it that its shadow
    /// reaches. A shadow falls on a window one step down at
    /// `depth_step` of its size, tighter, and on one three steps down or
    /// on the desktop at its whole size.
    fn updateShadowDepth(s: *Server) void {
        const Shadow = @import("shadow.zig").Shadow;
        const depth_step = 0.35;
        // Past the frame, as far as the lifted shadow reaches.
        const reach = 96;
        const sheets = &s.sheets;
        var n: usize = 0;
        levels: for (s.levels) |tree| {
            var next = tree.bottom();
            while (next) |node| : (next = node.above()) {
                if (n == sheets.len) break :levels;
                if (node.kind() != .tree) continue;
                const v = View.fromFrame(node.asTree().frame orelse continue);
                if (!v.isVisible()) continue;
                const bw = v.frame.borderWidth();
                var me: Sheet = .{ .id = @intFromPtr(v), .x = v.frame_x, .y = v.frame_y, .w = v.frame.width + 2 * bw, .h = v.frame.height + 2 * bw, .height = 1 };
                // Only the sheets below affect this one. Keep the unchanged
                // bottom of the stack, including its computed heights.
                if (n < s.sheet_count) {
                    const old = sheets[n];
                    if (old.id == me.id and old.x == me.x and old.y == me.y and old.w == me.w and old.h == me.h) {
                        n += 1;
                        continue;
                    }
                    s.sheet_count = n;
                }
                const near = struct {
                    fn f(a: Sheet, b: Sheet) bool {
                        return b.x < a.x + a.w + reach and a.x - reach < b.x + b.w and b.y < a.y + a.h + reach and a.y - reach < b.y + b.h;
                    }
                }.f;
                for (sheets[0..n]) |b| if (near(me, b)) {
                    me.height = @max(me.height, b.height + 1);
                };
                var under: [@import("render/gles.zig").Shadow.max_under]Shadow.Under = undefined;
                var un: usize = 0;
                var i = n;
                while (i > 0 and un < under.len) {
                    i -= 1;
                    const b = sheets[i];
                    if (!near(me, b)) continue;
                    const steps: f32 = @floatFromInt(me.height - b.height);
                    under[un] = .{ .id = b.id, .x = b.x - me.x, .y = b.y - me.y, .w = b.w, .h = b.h, .depth = @min(1, depth_step * steps) };
                    un += 1;
                }
                v.frame.shadow.setUnder(under[0..un]);
                sheets[n] = me;
                n += 1;
            }
        }
        s.sheet_count = n;
    }

    /// scr->totalUsableArea[head] and scr->usableArea[head]
    /// (wScreenUpdateUsableArea), with layer-shell panels and the strip
    /// beside a camera notch as the struts.
    pub fn headUsable(s: *Server, head: usize) xinerama.Usable {
        return s.usableForRect(s.heads().rectFor(head));
    }

    fn usableForRect(s: *Server, r: xinerama.Rect) xinerama.Usable {
        var strut: ?xinerama.Area = null;
        if (s.headOutput(r)) |out| {
            if (s.protocols.usableArea(out)) |u| {
                strut = .{ .x1 = u.x, .y1 = u.y, .x2 = u.x + u.width, .y2 = u.y + u.height };
            }
            // A panel in the strip shares it rather than adding to it.
            if (s.notches.stripOf(out)) |h| {
                var a = strut orelse xinerama.Area{ .x1 = r.x, .y1 = r.y, .x2 = r.x + r.w, .y2 = r.y + r.h };
                a.y1 = @max(a.y1, r.y + h);
                strut = a;
            }
        }
        return xinerama.usableArea(r, strut, s.usablePrefs());
    }

    /// wGetUsableAreaForHead(scr, head, NULL, True): where windows go on
    /// the head.
    pub fn windowArea(s: *Server, head: usize) placement.Area {
        const p = s.usablePrefs();
        var dk: ?xinerama.Dock = null;
        if (s.icons.dock) |d| {
            const size = s.icons.iconSize();
            dk = .{ .on_right_side = d.on_right_side, .touches_head = s.heads().touches(.{ .x = d.x_pos, .y = d.y_pos, .w = size, .h = size }, head) };
        }
        const a = xinerama.windowArea(s.headUsable(head), dk, p);
        return .{ .x1 = a.x1, .y1 = a.y1, .x2 = a.x2, .y2 = a.y2 };
    }

    /// wGetHeadForWindow: the head that holds most of the window's frame.
    pub fn viewHead(s: *Server, v: *const View) usize {
        return s.heads().forRect(.{ .x = v.frame_x, .y = v.frame_y, .w = v.frame.width, .h = v.frame.height });
    }

    /// The usable areas of every head, for _NET_WORKAREA.
    pub fn allUsable(s: *Server, buf: *[xinerama.max_heads]xinerama.Usable) []xinerama.Usable {
        const n = s.heads().count();
        for (0..n) |i| buf[i] = s.headUsable(i);
        return buf[0..n];
    }

    // ---- input ----

    /// Applies changed keyboard and pointer options to every device.
    pub fn applyInputSettings(s: *Server, ch: config.Changes) void {
        const d = &s.settings.defaults;
        if (input.anyChanged(ch, &input.keyboard_options)) {
            for (s.keyboards.items) |kb| input.configureKeyboard(kb.wlr_keyboard, d) catch |e| log.err("cannot set the keyboard layout: {t}", .{e});
            input.configureKeyboard(&s.vkbd, d) catch |e| log.err("cannot set the keyboard layout: {t}", .{e});
            // A new keymap changes the modifiers without an event, so
            // clients would keep the old locks.
            if (c.wlr_seat_get_keyboard(s.seat)) |kb| c.wlr_seat_keyboard_notify_modifiers(s.seat, &kb.*.modifiers);
        }
        if (input.anyChanged(ch, &input.pointer_options)) for (s.pointers.items) |p| input.configurePointer(p.dev, d);
    }

    pub fn onNewInput(s: *Server, data: ?*anyopaque) void {
        const dev: *c.struct_wlr_input_device = @ptrCast(@alignCast(data));
        switch (dev.type) {
            c.WLR_INPUT_DEVICE_KEYBOARD => {
                s.keyboards.ensureUnusedCapacity(gpa, 1) catch |e| return log.err("cannot add a keyboard: {t}", .{e});
                const kb = gpa.create(Keyboard) catch |e| return log.err("cannot add a keyboard: {t}", .{e});
                kb.init(s, c.wlr_keyboard_from_input_device(dev)) catch |e| {
                    gpa.destroy(kb);
                    return log.err("cannot add a keyboard: {t}", .{e});
                };
                s.keyboards.appendAssumeCapacity(kb);
            },
            c.WLR_INPUT_DEVICE_POINTER => {
                input.Pointer.add(&s.pointers, dev, &s.settings.defaults);
                c.wlr_cursor_attach_input_device(s.cursor, dev);
            },
            c.WLR_INPUT_DEVICE_SWITCH => s.idle.addSwitch(dev),
            else => {},
        }
    }

    fn onRequestCursor(s: *Server, data: ?*anyopaque) void {
        if (s.cursor_mgr == null) return;
        const ev: *c.struct_wlr_seat_pointer_request_set_cursor_event = @ptrCast(@alignCast(data));
        if (s.seat.pointer_state.focused_client == ev.seat_client) {
            c.wlr_cursor_set_surface(s.cursor, ev.surface, ev.hotspot_x, ev.hotspot_y);
            cursors.clientSet(s);
        }
    }

    fn onRequestSetSelection(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_seat_request_set_selection_event = @ptrCast(@alignCast(data));
        c.wlr_seat_set_selection(s.seat, ev.source, ev.serial);
    }

    fn onRequestSetPrimarySelection(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_seat_request_set_primary_selection_event = @ptrCast(@alignCast(data));
        c.wlr_seat_set_primary_selection(s.seat, ev.source, ev.serial);
    }

    /// A client asks to drag from a press it was given: allowed when the
    /// press is the one the pointer holds, as wlroots checks it.
    fn onRequestStartDrag(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_seat_request_start_drag_event = @ptrCast(@alignCast(data));
        if (c.wlr_seat_validate_pointer_grab_serial(s.seat, ev.origin, ev.serial)) {
            c.wlr_seat_start_pointer_drag(s.seat, ev.drag, ev.serial);
        } else c.wlr_data_source_destroy(ev.drag.*.source);
    }

    /// A drag began: its icon follows the pointer above everything, and
    /// the surfaces under the pointer are told of it through the drag's
    /// grab (processMotion's notify calls go to the grab).
    fn onStartDrag(s: *Server, data: ?*anyopaque) void {
        const drag: *c.struct_wlr_drag = @ptrCast(@alignCast(data));
        s.implicit = null;
        if (s.drag_tree) |t| {
            t.node().raiseToTop();
            t.node().setPosition(@intFromFloat(s.cursor.*.x), @intFromFloat(s.cursor.*.y));
            if (drag.icon != null) _ = scene.dragIcon(t, drag.icon);
        }
        wl.connect(&drag.events.destroy, Server, "drag_destroy", s, onDragDestroy);
    }

    /// The drag ended (dropped or cancelled): the surface under the
    /// pointer gets it back. The icon's scene node goes with the icon.
    fn onDragDestroy(s: *Server, _: ?*anyopaque) void {
        wl.disconnect(&s.drag_destroy);
        s.processMotion(nowMs());
    }

    fn onCursorMotion(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_motion_event = @ptrCast(@alignCast(data));
        const d = s.protocols.pointerMotion(ev);
        c.wlr_cursor_move(s.cursor, &ev.pointer.*.base, d[0], d[1]);
        s.processMotion(ev.time_msec);
        s.protocols.updateConstraint();
    }

    fn onCursorMotionAbsolute(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_motion_absolute_event = @ptrCast(@alignCast(data));
        c.wlr_cursor_warp_absolute(s.cursor, &ev.pointer.*.base, ev.x, ev.y);
        s.processMotion(ev.time_msec);
        s.protocols.updateConstraint();
    }

    fn onCursorButton(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_button_event = @ptrCast(@alignCast(data));
        s.handleButton(ev.time_msec, ev.button, ev.state == c.WL_POINTER_BUTTON_STATE_PRESSED);
    }

    fn onCursorAxis(s: *Server, data: ?*anyopaque) void {
        s.handleAxis(@ptrCast(@alignCast(data)));
    }

    fn handleAxis(s: *Server, ev: *c.struct_wlr_pointer_axis_event) void {
        if (s.pager.handleAxis(ev) or s.overview.handleAxis()) return;
        if (s.cursor_mode == .passthrough and !s.interact.active() and s.workspaces.clipAxis(ev)) return;
        const xb = pointer_mod.wheelButton(ev);
        if (xb != 0 and !s.pointerGrabbed() and s.wheel(ev.time_msec, xb)) return;
        // MouseScrollSpeed and TouchpadScrollSpeed scale what clients get.
        const f = input.scrollFactor(if (ev.pointer) |p| &p.*.base else null, &s.settings.defaults);
        // A virtual pointer can send any discrete step.
        const discrete: i32 = @intFromFloat(std.math.clamp(@round(@as(f64, @floatFromInt(ev.delta_discrete)) * f), std.math.minInt(i32), std.math.maxInt(i32)));
        c.wlr_seat_pointer_notify_axis(s.seat, ev.time_msec, ev.orientation, ev.delta * f, discrete, ev.source, ev.relative_direction);
    }

    fn onCursorFrame(s: *Server, _: ?*anyopaque) void {
        c.wlr_seat_pointer_notify_frame(s.seat);
    }

    fn onSwipeBegin(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_swipe_begin_event = @ptrCast(@alignCast(data));
        pointer_mod.swipeBegin(s, ev.time_msec, ev.fingers);
    }

    fn onSwipeUpdate(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_swipe_update_event = @ptrCast(@alignCast(data));
        pointer_mod.swipeUpdate(s, ev.time_msec, ev.dx, ev.dy);
    }

    fn onSwipeEnd(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_swipe_end_event = @ptrCast(@alignCast(data));
        pointer_mod.swipeEnd(s, ev.time_msec, ev.cancelled);
    }

    fn onPinchBegin(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_pinch_begin_event = @ptrCast(@alignCast(data));
        c.wlr_pointer_gestures_v1_send_pinch_begin(s.gestures, s.seat, ev.time_msec, ev.fingers);
    }

    fn onPinchUpdate(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_pinch_update_event = @ptrCast(@alignCast(data));
        c.wlr_pointer_gestures_v1_send_pinch_update(s.gestures, s.seat, ev.time_msec, ev.dx, ev.dy, ev.scale, ev.rotation);
    }

    fn onPinchEnd(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_pinch_end_event = @ptrCast(@alignCast(data));
        c.wlr_pointer_gestures_v1_send_pinch_end(s.gestures, s.seat, ev.time_msec, ev.cancelled);
    }

    fn onHoldBegin(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_hold_begin_event = @ptrCast(@alignCast(data));
        c.wlr_pointer_gestures_v1_send_hold_begin(s.gestures, s.seat, ev.time_msec, ev.fingers);
    }

    fn onHoldEnd(s: *Server, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_pointer_hold_end_event = @ptrCast(@alignCast(data));
        c.wlr_pointer_gestures_v1_send_hold_end(s.gestures, s.seat, ev.time_msec, ev.cancelled);
    }

    /// The modifiers pointer bindings see: the seat keyboard's and the
    /// control socket's.
    pub fn modifiers(s: *Server) u32 {
        var m = s.ipc_mods;
        const kb = c.wlr_seat_get_keyboard(s.seat);
        if (kb != null) m |= c.wlr_keyboard_get_modifiers(kb);
        return m;
    }

    pub fn hitTest(s: *Server, lx: f64, ly: f64) Hit {
        var hit: Hit = .{};
        const node = s.scene.tree().node().at(lx, ly, &hit.sx, &hit.sy);
        var n: *scene.Node = node orelse return hit;
        if (n.kind() == .buffer) hit.surface = n.asBuffer().surface();
        while (true) {
            if (n.tag()) |t| {
                hit.tag = t;
                break;
            }
            n = (n.parent() orelse break).node();
        }
        return hit;
    }

    /// Whether the window manager or a held button has the pointer, so
    /// crossings and root motion are not reported.
    pub fn pointerGrabbed(s: *Server) bool {
        return s.cursor_mode != .passthrough or s.held_buttons != 0 or s.interact.active() or
            s.icons.grabbing() or s.pager.phase != .idle or s.overview.active() or s.ui.select_cb != null;
    }

    pub fn processMotion(s: *Server, time: u32) void {
        // The pointer, the panels, the icons and the windows each look
        // at what is under the pointer.
        const held = s.scene.holdHits();
        defer s.scene.releaseHits(held);
        if (s.seat.*.drag != null) if (s.drag_tree) |t| {
            t.node().setPosition(@intFromFloat(s.cursor.*.x), @intFromFloat(s.cursor.*.y));
        };
        if (!s.pointerGrabbed()) {
            pointer_mod.crossing(s);
            pointer_mod.motion(s);
        }
        if (s.pager.handleMotion() or s.overview.handleMotion()) return;
        if (s.interact.motion(time)) return;
        if (s.menus.motion()) return;
        if (s.ui.pointerMotion()) return;
        if (s.icons.motion()) return;
        switch (s.cursor_mode) {
            .button => {
                // buttonMouseDown: the button looks pushed while the pointer
                // is over it.
                const hit = s.hitTest(s.cursor.x, s.cursor.y);
                const v = s.grab_view.?;
                v.frame.setPushed(if (hit.tag == s.grab_tag) s.grab_tag.?.part else null);
                return;
            },
            .clip => return s.workspaces.clipMotion(),
            .passthrough => {},
        }
        if (s.implicit) |g| if (s.held_buttons != 0 and s.seat.*.pointer_state.focused_surface == g.surface) {
            c.wlr_seat_pointer_notify_motion(s.seat, time, s.cursor.*.x + g.dx, s.cursor.*.y + g.dy);
            return;
        };
        const hit = s.hitTest(s.cursor.x, s.cursor.y);
        if (hit.surface) |surf| {
            c.wlr_seat_pointer_notify_enter(s.seat, surf, hit.sx, hit.sy);
            c.wlr_seat_pointer_notify_motion(s.seat, time, hit.sx, hit.sy);
        } else if (s.seat.*.drag != null) {
            // Through the drag's grab: the drop target leaves.
            c.wlr_seat_pointer_notify_clear_focus(s.seat);
        } else {
            c.wlr_seat_pointer_clear_focus(s.seat);
            // A window's edge shows which way it resizes.
            const edge = if (hit.tag) |t| (if (t.part == .edge) cursors.forResize(s.edgeDirections(View.fromFrame(t.frame))) else null) else null;
            cursors.set(s, edge orelse .root);
        }
    }

    pub fn endGrab(s: *Server) void {
        s.cursor_mode = .passthrough;
        s.grab_view = null;
        s.grab_tag = null;
        s.grab_button = 0;
    }

    // ---- clicks (event.c handleButtonPress, window.c, framewin.c) ----

    /// ModifierKey (MOD_MASK).
    pub fn modMask(s: *Server) u32 {
        return s.settings.defaults.modMask("ModifierKey");
    }

    /// IsDoubleClick.
    pub fn isDoubleClick(s: *Server, time: u32, xb: u32, window: *const anyopaque) bool {
        const dblclick_time: u32 = @intCast(s.settings.defaults.int("DoubleClickTime"));
        if (s.last_click_time > 0 and time -% s.last_click_time <= dblclick_time and
            xb == s.last_click_button and window == s.last_click_window)
        {
            s.next_click_is_not_double = true;
            s.last_click_time = 0;
            s.last_click_window = window;
            return true;
        }
        return false;
    }

    fn saveClick(s: *Server, time: u32, xb: u32, window: *const anyopaque) void {
        if (s.next_click_is_not_double) {
            s.next_click_is_not_double = false;
        } else {
            s.last_click_time = time;
            s.last_click_button = xb;
            s.last_click_window = window;
        }
    }

    fn handleButton(s: *Server, time: u32, button: u32, pressed: bool) void {
        const xb = xButton(button);
        const bit: u32 = if (xb != 0) @as(u32, 1) << @intCast(xb) else 0;
        if (pressed) s.held_buttons |= bit else s.held_buttons &= ~bit;
        // Ending the implicit grab reports the window now under the pointer.
        defer if (!pressed) pointer_mod.crossing(s);
        // A client's popup grab (a pop-up menu) keeps the pointer focus on
        // that client's surfaces and clears it elsewhere. A press elsewhere
        // dismisses the popups, even when the press goes to a frame, the
        // Dock or the root window and so never reaches the seat.
        const pointer_state = &s.seat.*.pointer_state;
        if (pressed and s.seat.*.drag == null and pointer_state.grab != pointer_state.default_grab and pointer_state.focused_surface == null)
            c.wlr_seat_pointer_end_grab(s.seat);
        if (s.pager.handleButton(button, pressed) or s.overview.handleButton(button, pressed)) return;
        // Open menus take their clicks before the panels do, and end their
        // grabs; nothing opens while the session is locked.
        if (s.cursor_mode == .passthrough and !s.interact.active() and (!pressed or !s.protocols.locked) and
            s.menus.button(time, xb, s.modifiers() & modifiers_mask, pressed))
        {
            if (pressed) s.consumed_buttons |= bit else s.consumed_buttons &= ~bit;
            return;
        }
        // Notifications lie over everything but the lock screen.
        if (s.cursor_mode == .passthrough and (!pressed or !s.protocols.locked) and s.notifications.button(xb, pressed)) {
            if (pressed) s.consumed_buttons |= bit else s.consumed_buttons &= ~bit;
            return;
        }
        if (s.cursor_mode == .passthrough and s.ui.pointerButton(time, xb, pressed)) {
            if (pressed) s.consumed_buttons |= bit else s.consumed_buttons &= ~bit;
            return;
        }
        if (!pressed) {
            switch (s.cursor_mode) {
                .button => if (button == s.grab_button) s.buttonRelease(xb),
                .clip => if (button == s.grab_button) {
                    s.endGrab();
                    s.workspaces.clipRelease();
                },
                .passthrough => {},
            }
            if (s.interact.buttonEvent(button, false) or s.icons.release(button)) s.processMotion(time);
            if (s.consumed_buttons & bit != 0) {
                s.consumed_buttons &= ~bit;
            } else {
                _ = c.wlr_seat_pointer_notify_button(s.seat, time, button, c.WL_POINTER_BUTTON_STATE_RELEASED);
            }
            if (s.held_buttons == 0 and s.implicit != null) {
                // The implicit grab ends: the surface under the pointer
                // gets it.
                s.implicit = null;
                s.processMotion(time);
            }
            return;
        }

        if (s.cursor_mode != .passthrough or s.icons.grabbing() or s.interact.buttonEvent(button, true)) {
            // Presses during a grab belong to the grab.
            s.consumed_buttons |= bit;
            return;
        }
        const hit = s.hitTest(s.cursor.x, s.cursor.y);
        const mods = s.modifiers() & modifiers_mask;
        var forward = true;
        if (hit.tag) |tag| {
            const v = View.fromFrame(tag.frame);
            switch (tag.part) {
                .client => {
                    if (s.clientGrabs(v, xb, mods)) {
                        s.frameMouseDown(v, xb, mods, button);
                        forward = s.replayClick(mods);
                        s.saveClick(time, xb, tag);
                    }
                },
                .titlebar => {
                    forward = false;
                    s.titlebarMouseDown(v, tag, time, xb, mods, button);
                    s.saveClick(time, xb, tag);
                },
                .left_button, .right_button => {
                    forward = false;
                    s.buttonMouseDown(v, tag, time, xb, button);
                    s.saveClick(time, xb, tag);
                },
                .resizebar => {
                    forward = false;
                    s.resizebarMouseDown(v, xb, mods, button);
                    s.saveClick(time, xb, tag);
                },
                .edge => {
                    forward = false;
                    s.edgeMouseDown(v, tag, time, xb, mods, button);
                    s.saveClick(time, xb, tag);
                },
            }
        } else if (hit.surface != null and !s.icons.takesSurfacePress(hit.surface.?, xb, mods)) {
            // A surface without a frame: a layer-shell surface, a lock
            // surface, an override-redirect window, or a dockapp's icon
            // window or a dock item that gets the press itself.
            s.protocols.surfaceClicked(hit.surface.?);
        } else if (s.protocols.locked) {
            // The lock covers the Clip and the root window.
        } else if (s.workspaces.clipPress(button, mods)) {
            // handleClipChangeWorkspace until the release.
            forward = false;
            s.cursor_mode = .clip;
            s.grab_button = button;
            s.saveClick(time, xb, &s.workspaces);
        } else if (s.icons.press(time, xb, mods, button)) |icon_window| {
            forward = false;
            s.saveClick(time, xb, icon_window);
        } else {
            // The root window (executeButtonAction), unless
            // DisableWSMouseActions.
            if (s.settings.defaults.boolean("DisableWSMouseActions")) {} else if (s.menus.rootPress(xb, mods) or pointer_mod.rootButton(s, xb)) {
                forward = false;
            } else if (xb == 1 and s.settings.defaults.enumeration("MouseLeftButtonAction", config.MouseAction) == .select_windows)
                s.interact.beginSelect(button);
            s.saveClick(time, xb, s);
        }
        if (forward) {
            _ = c.wlr_seat_pointer_notify_button(s.seat, time, button, c.WL_POINTER_BUTTON_STATE_PRESSED);
            const ps = &s.seat.*.pointer_state;
            if (s.implicit == null) if (ps.focused_surface) |surf| {
                s.implicit = .{ .surface = surf, .dx = ps.sx - s.cursor.*.x, .dy = ps.sy - s.cursor.*.y };
            };
        } else {
            s.consumed_buttons |= bit;
        }
    }

    /// The passive grabs of wWindowResetMouseGrabs: any button on an
    /// unfocused window, Mod+any button, and with a ResizeIncrement,
    /// Ctrl+wheel and Mod+Ctrl+wheel.
    fn clientGrabs(s: *Server, v: *View, xb: u32, mods: u32) bool {
        if (!v.focused and !v.flags.no_focusable) return true;
        if (v.attributes.contains(.no_bind_mouse)) return false;
        if (mods & s.modMask() != 0) return true;
        return mods & ControlMask != 0 and (xb == 4 or xb == 5) and
            s.settings.defaults.int("ResizeIncrement") > 0;
    }

    /// Whether a grabbed click in the client area goes on to the client
    /// (ReplayPointer): not with a modifier, nor with IgnoreFocusClick.
    fn replayClick(s: *Server, mods: u32) bool {
        return mods & (s.modMask() | ControlMask) == 0 and !s.settings.defaults.boolean("IgnoreFocusClick");
    }

    /// FocusMode Manual (or ClickToFocus).
    pub fn clickToFocus(s: *Server) bool {
        return pointer_mod.focusMode(s) != .sloppy;
    }

    /// frameMouseDown's wheel: Ctrl changes the width and Mod the height by
    /// ResizeIncrement (or the client's size increments).
    fn wheelResize(s: *Server, v: *View, xb: u32, mods: u32) void {
        const ri = s.settings.defaults.int("ResizeIncrement");
        const hints = v.sizeHints();
        var winc = ri;
        var hinc = ri;
        if (v.shell == .xwayland and hints.w_inc > 0 and hints.h_inc > 0) {
            winc = hints.w_inc * @divTrunc(ri + hints.w_inc - 1, hints.w_inc);
            hinc = hints.h_inc * @divTrunc(ri + hints.h_inc - 1, hints.h_inc);
            if (winc <= 1 and hinc <= 1) {
                winc = ri;
                hinc = ri;
            }
        }
        var area: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, null, &area);
        const scr: moveres.ScreenSize = .{ .w = area.width, .h = area.height, .icon_size = s.settings.defaults.int("IconSize") };
        const sign: i32 = if (xb == 4) -1 else 1;
        if (mods & ControlMask != 0) {
            var w = v.client_w + sign * winc;
            var h = v.client_h;
            moveres.constrainSize(hints, v.max.maximized != 0, scr, &w, &h);
            v.configure(v.frame_x, v.frame_y, w, v.client_h);
        }
        if (mods & s.modMask() != 0) {
            var w = v.client_w;
            var h = v.client_h + sign * hinc;
            moveres.constrainSize(hints, v.max.maximized != 0, scr, &w, &h);
            v.configure(v.frame_x, v.frame_y, v.client_w, h);
        }
    }

    /// One wheel step as X button 4 to 7 (handleButtonPress for a wheel
    /// "click"). True when the window manager took it from the client.
    fn wheel(s: *Server, time: u32, xb: u32) bool {
        const hit = s.hitTest(s.cursor.x, s.cursor.y);
        const mods = s.modifiers() & modifiers_mask;
        if (hit.tag) |tag| {
            const v = View.fromFrame(tag.frame);
            switch (tag.part) {
                .client => {
                    if (!s.clientGrabs(v, xb, mods)) return false;
                    s.frameMouseDown(v, xb, mods, 0);
                    s.saveClick(time, xb, tag);
                    return !s.replayClick(mods);
                },
                .titlebar => {
                    if (s.isDoubleClick(time, xb, tag)) {
                        s.titlebarDblClick(v, xb, mods);
                    } else if (s.clickToFocus() and mods & ControlMask == 0) s.focusView(v);
                },
                // A resize that ends with the wheel's release.
                .resizebar => if (s.clickToFocus() and mods & ControlMask == 0) s.focusView(v),
                // Pushed and released: only buttons 1 to 3 act.
                .left_button, .right_button => {},
                .edge => {},
            }
            s.saveClick(time, xb, tag);
            return true;
        }
        if (hit.surface != null or s.protocols.locked) return false;
        if (pointer_mod.over(s) != .root) return false;
        _ = pointer_mod.rootButton(s, xb);
        s.saveClick(time, xb, s);
        return true;
    }

    /// frameMouseDown (window.c), for clicks in the client area.
    fn frameMouseDown(s: *Server, v: *View, xb: u32, mods: u32, button: u32) void {
        const MOD_MASK = s.modMask();
        if (mods & ControlMask == 0) s.focusView(v);
        if (xb == 1) v.raise();
        if (xb == 4 or xb == 5) return s.wheelResize(v, xb, mods);
        if (mods & MOD_MASK != 0) {
            if (xb == 3) {
                s.interact.beginResize(v, button, false, mods & ShiftMask != 0);
            } else if (xb == 1 or xb == 2) {
                s.interact.beginMove(v, button);
            }
        }
    }

    /// framewin.c titlebarMouseDown, then window.c titlebarMouseDown or
    /// titlebarDblClick.
    fn titlebarMouseDown(s: *Server, v: *View, tag: *frame_mod.NodeTag, time: u32, xb: u32, mods: u32, button: u32) void {
        const MOD_MASK = s.modMask();
        if (s.isDoubleClick(time, xb, tag)) return s.titlebarDblClick(v, xb, mods);
        if (s.clickToFocus() and mods & ControlMask == 0) s.focusView(v);
        if (xb == 1 or xb == 2) {
            if (xb == 1) {
                if (mods & MOD_MASK != 0) v.lower() else v.raise();
            }
            if (mods & ShiftMask != 0 and mods & ControlMask == 0) return s.interact.toggleSelect(v);
            s.interact.beginMove(v, button);
        }
        if (xb == 3 and mods == 0) s.menus.titlebarMenu(v, mods);
    }

    /// titlebarDblClick (window.c) with DoubleClickFullscreen = NO.
    fn titlebarDblClick(s: *Server, v: *View, xb: u32, mods: u32) void {
        if (xb == 2) return s.interact.toggleSelect(v);
        // The wheel shades up and unshades down.
        if (xb == 4) return v.shade();
        if (xb == 5) return v.unshade();
        if (xb != 1) return; // Button3 with Mod hides others.
        if (mods == 0) {
            if (v.shaded) v.unshade() else v.shade();
        }
        var dir: u32 = 0;
        if (mods & ControlMask != 0) dir |= view_mod.MAX_VERTICAL;
        if (mods & ShiftMask != 0) {
            dir |= view_mod.MAX_HORIZONTAL;
            if (mods & ControlMask == 0) s.interact.toggleSelect(v);
        }
        if (dir != 0 and v.isResizable()) v.toggleMaximize(dir);
    }

    /// buttonMouseDown (framewin.c): the button draws pushed while it is
    /// held and fires on release over it.
    fn buttonMouseDown(s: *Server, v: *View, tag: *frame_mod.NodeTag, time: u32, xb: u32, button: u32) void {
        if (s.isDoubleClick(time, xb, tag)) {
            // windowCloseDblClick: the close button closes on a double click.
            if (tag.part == .right_button and xb >= 1 and xb <= 3) v.closeDblClick();
            return;
        }
        v.frame.setPushed(tag.part);
        s.cursor_mode = .button;
        s.grab_view = v;
        s.grab_tag = tag;
        s.grab_button = button;
        c.wlr_seat_pointer_clear_focus(s.seat);
    }

    fn buttonRelease(s: *Server, xb: u32) void {
        const v = s.grab_view.?;
        const part = s.grab_tag.?.part;
        const execute = v.frame.pushed != null;
        v.frame.setPushed(null);
        s.endGrab();
        if (!execute or xb < 1 or xb > 3) return;
        const mods = s.modifiers() & modifiers_mask;
        if (part == .left_button) {
            // windowIconifyClick. Ctrl or Button3 hides the application,
            // which needs application icons.
            if (mods & ControlMask != 0 or xb == 3) return;
            if (mods == 0) v.iconify();
        } else {
            // windowCloseClick: Ctrl kills the client.
            if (mods & ControlMask != 0) v.kill() else if (mods == 0) v.close();
        }
    }

    /// The edges a press at the pointer on `v`'s edge strips resizes.
    fn edgeDirections(s: *Server, v: *const View) u32 {
        const bw = v.frame.borderWidth();
        const x: i32 = @intFromFloat(@floor(s.cursor.x));
        const y: i32 = @intFromFloat(@floor(s.cursor.y));
        return moveres.edgeDirection(v.frame.width + 2 * bw, v.frame.height + 2 * bw, x - v.frame_x, y - v.frame_y, frame_mod.RESIZEBAR_CORNER_WIDTH);
    }

    /// A press on a window's edge: Button1 resizes it from that edge, a
    /// double-click maximizes it along the edge's axis.
    fn edgeMouseDown(s: *Server, v: *View, tag: *frame_mod.NodeTag, time: u32, xb: u32, mods: u32, button: u32) void {
        if (s.clickToFocus() and mods & ControlMask == 0) s.focusView(v);
        if (xb != 1) return;
        const dirs = s.edgeDirections(v);
        if (s.isDoubleClick(time, xb, tag)) {
            var max: u32 = 0;
            if (dirs & (moveres.Dir.left | moveres.Dir.right) != 0) max |= view_mod.MAX_HORIZONTAL;
            if (dirs & (moveres.Dir.up | moveres.Dir.down) != 0) max |= view_mod.MAX_VERTICAL;
            if (max != 0 and v.isResizable()) v.toggleMaximize(max);
            return;
        }
        v.raise();
        s.interact.beginEdgeResize(v, button, dirs);
    }

    /// resizebarMouseDown (window.c).
    fn resizebarMouseDown(s: *Server, v: *View, xb: u32, mods: u32, button: u32) void {
        const MOD_MASK = s.modMask();
        if (s.clickToFocus() and mods & ControlMask == 0) s.focusView(v);
        if (xb == 1) v.raise();
        if (mods & MOD_MASK != 0) return s.interact.beginMove(v, button);
        s.interact.beginResize(v, button, true, mods & ShiftMask != 0);
    }

    // ---- views and focus ----

    // Vulkan can ask for feedback before the surface has a role or app ID.
    fn onNewSurface(s: *Server, data: ?*anyopaque) void {
        if (s.scene.dmabuf == null or !s.settings.has_linear_xr24) return;
        const surf: *c.struct_wlr_surface = @ptrCast(@alignCast(data.?));
        var pid: c.pid_t = 0;
        c.wl_client_get_credentials(c.wl_resource_get_client(surf.resource), &pid, null, null);
        if (pid <= 0) return;
        var buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "/proc/{d}/comm", .{pid}, 0) catch return;
        const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return;
        defer _ = c.close(fd);
        const n = c.read(fd, &buf, buf.len);
        if (n <= 1 or n >= buf.len) return;
        const name = std.mem.cutSuffix(u8, buf[0..@intCast(n)], "\n") orelse return;
        if (s.settings.linearXR24(name)) s.scene.linearXR24(surf, s.renderer);
    }

    fn onNewToplevel(s: *Server, data: ?*anyopaque) void {
        const toplevel: *c.struct_wlr_xdg_toplevel = @ptrCast(@alignCast(data));
        _ = View.create(s, toplevel) catch return;
    }

    fn onNewPopup(s: *Server, data: ?*anyopaque) void {
        const xdg_popup: *c.struct_wlr_xdg_popup = @ptrCast(@alignCast(data));
        // Layer-shell popups get their parent later (Protocols adds them).
        if (xdg_popup.parent == null) return;
        const parent = c.wlr_xdg_surface_try_from_wlr_surface(xdg_popup.parent);
        if (parent == null or parent.*.data == null) return;
        s.addPopup(xdg_popup, @ptrCast(@alignCast(parent.*.data)));
    }

    /// Shows `xdg_popup` in `parent_tree`.
    pub fn addPopup(s: *Server, xdg_popup: *c.struct_wlr_xdg_popup, parent_tree: *scene.Tree) void {
        const p = gpa.create(Popup) catch return;
        p.* = .{ .server = s, .xdg_popup = xdg_popup };
        xdg_popup.base.*.data = scene.xdgSurfaceTree(parent_tree, xdg_popup.base);
        wl.connect(&xdg_popup.base.*.surface.*.events.commit, Popup, "commit", p, Popup.onCommit);
        wl.connect(&xdg_popup.base.*.surface.*.events.map, Popup, "map", p, Popup.onMap);
        wl.connect(&xdg_popup.events.reposition, Popup, "reposition", p, Popup.onReposition);
        wl.connect(&xdg_popup.events.destroy, Popup, "destroy", p, Popup.onDestroy);
    }

    fn onNewDecoration(s: *Server, data: ?*anyopaque) void {
        _ = s;
        const deco: *c.struct_wlr_xdg_toplevel_decoration_v1 = @ptrCast(@alignCast(data));
        if (View.fromToplevel(deco.toplevel)) |v| v.setDecoration(deco);
    }

    fn onNewKdeDecoration(_: *Server, data: ?*anyopaque) void {
        const deco: *c.struct_wlr_server_decoration = @ptrCast(@alignCast(data));
        const d = gpa.create(KdeDecoration) catch return;
        d.* = .{ .deco = deco };
        wl.connect(&deco.events.mode, KdeDecoration, "mode", d, KdeDecoration.onMode);
        wl.connect(&deco.events.destroy, KdeDecoration, "destroy", d, KdeDecoration.onDestroy);
    }

    /// The mode `surface`'s KDE server decoration asks for, or null when
    /// it has none.
    pub fn kdeDecorationMode(s: *const Server, surface: *c.struct_wlr_surface) ?u32 {
        var link = s.kde_deco.decorations.next;
        while (link != &s.kde_deco.decorations) : (link = link.*.next) {
            const d: *c.struct_wlr_server_decoration = @fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(link)));
            if (d.surface == surface) return d.mode;
        }
        return null;
    }

    /// wManageWindow's place for a transient of the mapped `owner`: offset
    /// over it, inside the head that holds most of the owner.
    pub fn transientPosition(s: *Server, owner: *const View, width: i32, height: i32) placement.Point {
        const o = owner;
        const head = s.heads().rectFor(s.viewHead(o));
        const pt = @import("wm/client.zig").transientPosition(
            .{ .x = o.frame_x, .y = o.frame_y, .width = o.frame.width, .height = o.frame.height },
            o.frame.top_width,
            .{ .x = head.x, .y = head.y, .width = head.w, .height = head.h },
            width,
            height,
        );
        return .{ .x = pt.x, .y = pt.y };
    }

    /// PlaceWindow for a new window of the given client size.
    pub fn placeWindow(s: *Server, v: *View, width: i32, height: i32) placement.Point {
        var others: std.ArrayList(placement.Other) = .empty;
        defer others.deinit(gpa);
        for (s.views.items) |o| {
            if (o != v) others.append(gpa, o.placementInfo()) catch {};
        }
        const d = &s.settings.defaults;
        const origin = d.coord("WindowPlaceOrigin");
        const deco = v.frame.decorations;
        return placement.place(.{
            .mode = switch (d.enumeration("WindowPlacement", config.Placement)) {
                .manual => .manual,
                .cascade => .cascade,
                .smart => .smart,
                .random => .random,
                .center => .center,
                else => .auto,
            },
            .origin_x = origin[0],
            .origin_y = origin[1],
            .area = s.windowArea(s.heads().forPointer()),
            .border_width = s.style.borderWidth(),
            .title_height = s.style.titleHeight(),
            .cascade_index = &s.cascade_index,
        }, others.items, .{ .has_titlebar = deco.titlebar, .has_resizebar = deco.resizebar, .has_border = deco.border }, width, height);
    }

    fn removeFromFocusList(s: *Server, v: *View) void {
        for (s.views.items, 0..) |x, i| if (x == v) {
            _ = s.views.orderedRemove(i);
            break;
        };
    }

    /// wSetFocusTo. A window with a modal dialog open passes the focus on
    /// to it.
    pub fn focusView(s: *Server, view: *View) void {
        var v = view;
        while (s.modalDialog(v)) |d| v = d;
        // Windows that take no input lose the keyboard and keep their look.
        if (v.flags.no_focusable) return s.clearKeyboard();
        const old = s.focused;
        if (old != v) {
            s.removeFromFocusList(v);
            s.views.append(gpa, v) catch {};
            s.focused = v;
            s.icons.focusChanged(v);
        }
        // An xdg-activation request has been answered.
        if (v.urgent and v.shell == .xdg) {
            v.urgent = false;
            s.icons.urgencyChanged(v);
        }
        focus.windowFocus(v, old);
        if (v.surface()) |surface| s.keyboardEnter(surface);
        s.protocols.focusChanged();
        s.syncStacking();
    }

    /// Puts each fullscreen window above or among the others for where
    /// the focus is (View.syncStacking), and holds notifications back
    /// while one is above the others on the primary head, whose corner
    /// they show in.
    pub fn syncStacking(s: *Server) void {
        var quiet = false;
        const top = s.level(.fullscreen);
        for (s.views.items) |v| {
            v.syncStacking();
            if (v.isVisible() and v.tree.node().parent() == top and s.viewHead(v) == 0) quiet = true;
        }
        s.notifications.setQuiet(quiet);
        // A display's next frame turns adaptive sync on or off for it.
        for (s.outputs.items) |o| {
            const full = s.fullscreenOn(o.wlr_output) != null;
            if (full == o.fullscreen) continue;
            o.fullscreen = full;
            c.wlr_output_schedule_frame(o.wlr_output);
        }
    }

    /// Sets when `out` runs at a variable refresh rate, as output
    /// management asks.
    pub fn setAdaptiveSync(s: *Server, out: *c.struct_wlr_output, mode: outputlayout.AdaptiveSync) void {
        for (s.outputs.items) |o| if (o.wlr_output == out) {
            o.adaptive_sync = mode;
            o.refused_adaptive_sync = null;
        };
    }

    /// The fullscreen window on top of `out`: on the fullscreen level,
    /// not a dialog, and centred on the display.
    pub fn fullscreenOn(s: *Server, out: *c.struct_wlr_output) ?*View {
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, out, &box);
        if (c.wlr_box_empty(&box)) return null;
        const top = s.level(.fullscreen);
        var i = s.views.items.len;
        while (i > 0) {
            i -= 1;
            const v = s.views.items[i];
            if (!v.isVisible() or v.tree.node().parent() != top or v.transientOwner() != null) continue;
            if (c.wlr_box_contains_point(&box, @floatFromInt(v.frame_x + @divTrunc(v.frame.width, 2)), @floatFromInt(v.frame_y + @divTrunc(v.frame.height, 2)))) return v;
        }
        return null;
    }

    /// The shown transient of `owner` that xdg-dialog-v1 marks modal.
    fn modalDialog(s: *Server, owner: *View) ?*View {
        for (s.views.items) |d| {
            if (d == owner or !d.isVisible() or d.transientOwner() != owner) continue;
            const t = switch (d.shell) {
                .xdg => |t| t,
                .xwayland => continue,
            };
            const dialog = c.wlr_xdg_dialog_v1_try_from_wlr_xdg_toplevel(t) orelse continue;
            if (dialog.*.modal) return d;
        }
        return null;
    }

    /// Gives `surface` the keyboard.
    pub fn keyboardEnter(s: *Server, surface: *c.struct_wlr_surface) void {
        if (!s.protocols.allowKeyboard(surface)) return;
        const kb = c.wlr_seat_get_keyboard(s.seat);
        if (kb != null) {
            c.wlr_seat_keyboard_notify_enter(s.seat, surface, &kb.*.keycodes, kb.*.num_keycodes, &kb.*.modifiers);
        } else {
            c.wlr_seat_keyboard_notify_enter(s.seat, surface, null, 0, null);
        }
    }

    /// Gives `surface` the keyboard past a popup grab, which ignores
    /// keyboardEnter.
    fn keyboardEnterDirect(s: *Server, surface: *c.struct_wlr_surface) void {
        if (!s.protocols.allowKeyboard(surface)) return;
        const kb = c.wlr_seat_get_keyboard(s.seat);
        if (kb != null) {
            c.wlr_seat_keyboard_enter(s.seat, surface, &kb.*.keycodes, kb.*.num_keycodes, &kb.*.modifiers);
        } else {
            c.wlr_seat_keyboard_enter(s.seat, surface, null, 0, null);
        }
    }

    /// wSetFocusTo, which takes NULL to focus no window. Does not raise.
    pub fn setFocus(s: *Server, view: ?*View) void {
        if (view) |v| return s.focusView(v);
        if (s.focused) |old| focus.windowUnfocus(old);
        s.focused = null;
        s.icons.focusChanged(null);
        s.clearKeyboard();
        s.protocols.focusChanged();
        s.syncStacking();
    }

    /// Takes the keyboard from the windows. The session lock or a layer
    /// surface that holds it exclusively keeps it.
    pub fn clearKeyboard(s: *Server) void {
        if (!s.protocols.holdsKeyboard()) c.wlr_seat_keyboard_clear_focus(s.seat);
    }

    /// Gives the keyboard back to the focused window after a surface that
    /// took it (an override-redirect window) went away.
    pub fn restoreKeyboard(s: *Server) void {
        if (s.focused) |v| if (v.focused) if (v.surface()) |surface| return s.keyboardEnter(surface);
        s.clearKeyboard();
    }

    /// Focuses the most recently focused visible window, or nothing.
    fn focusNext(s: *Server) void {
        s.focused = null;
        var i = s.views.items.len;
        while (i > 0) {
            i -= 1;
            const v = s.views.items[i];
            if (v.isVisible()) return s.focusView(v);
        }
        s.icons.focusChanged(null);
        s.clearKeyboard();
    }

    pub fn viewMapped(s: *Server, v: *View) void {
        // Added at the start of the focus list, then raised, and focused
        // with AutoFocus or when its owner has the focus.
        s.removeFromFocusList(v);
        s.views.insert(gpa, 0, v) catch {};
        // Taskbars list windows on every workspace.
        s.protocols.viewMapped(v);
        // A window out of sight, as on another workspace, has its
        // application and icon too.
        if (!v.isVisible()) return s.icons.viewMapped(v);
        // A launch slide runs before the window maps (wManageWindow).
        v.tree.node().setEnabled(false);
        s.icons.viewMapped(v);
        // Above the application icon wApplicationCreate made.
        v.raise();
        if (s.anim.running()) return s.anim.then(viewMappedRest, v);
        viewMappedRest(v);
    }

    fn viewMappedRest(ctx: ?*anyopaque) void {
        const v: *View = @ptrCast(@alignCast(ctx));
        const s = v.server;
        v.tree.node().setEnabled(v.isVisible());
        const owner_focused = if (v.transientOwner()) |o| o.focused else false;
        if ((owner_focused or s.settings.defaults.boolean("AutoFocus")) and !v.flags.no_focusable) s.focusView(v);
        s.menus.viewMapped(v);
        // Fades in as it will look, focused or not.
        morph.open(v);
        s.processMotion(nowMs());
    }

    fn forgetView(s: *Server, v: *View) void {
        if (s.grab_view == v) s.endGrab();
        s.ui.viewGone(v);
        s.overview.viewGone(v);
        s.interact.viewGone(v);
        s.pointer.viewGone(v);
        s.shortcuts.viewGone(v);
        s.bell.viewGone(v);
        // The view's frame parts may be the last clicked window.
        if (s.last_click_window) |w| {
            const addr = @intFromPtr(w);
            if (addr >= @intFromPtr(v) and addr < @intFromPtr(v) + @sizeOf(View)) {
                s.last_click_time = 0;
                s.last_click_window = null;
            }
        }
    }

    pub fn viewUnmapped(s: *Server, v: *View) void {
        s.protocols.viewGone(v);
        s.menus.viewUnmapped(v);
        s.forgetView(v);
        s.icons.viewUnmanaged(v);
        s.removeFromFocusList(v);
        if (s.focused == v) {
            v.focused = false;
            // With click to focus, a transient's owner, else the next
            // window; with sloppy focus, the window under the pointer or
            // none.
            const owner = v.transientOwner();
            if (s.clickToFocus() and owner != null and owner.?.isVisible() and !owner.?.flags.no_focusable) {
                s.focused = null;
                s.focusView(owner.?);
            } else if (s.clickToFocus()) s.focusNext() else {
                s.focused = null;
                s.setFocus(pointer_mod.viewUnderPointer(s, v));
            }
        }
        s.syncStacking();
    }

    /// A window unmapped by a workspace change: grabs on it end; focus is
    /// the workspace change's business.
    pub fn viewLeftWorkspace(s: *Server, v: *View) void {
        if (s.grab_view == v) s.endGrab();
        s.interact.viewGone(v);
    }

    pub fn viewHidden(s: *Server, v: *View) void {
        if (s.grab_view == v) s.endGrab();
        s.interact.viewGone(v);
        if (s.focused == v) {
            v.setFocused(false);
            // wIconifyWindow and wHideApplication focus nothing with
            // sloppy focus.
            if (s.clickToFocus()) s.focusNext() else s.setFocus(null);
        }
        s.protocols.syncView(v);
        s.syncStacking();
    }

    pub fn viewDestroyed(s: *Server, v: *View) void {
        // A new view may reuse this address before the next frame.
        s.tile_count = 0;
        s.sheet_count = 0;
        s.viewUnmapped(v);
    }

    // ---- captures ----

    fn onCaptureTimer(data: ?*anyopaque) callconv(.c) c_int {
        const s: *Server = @ptrCast(@alignCast(data));
        s.requestCapture(s.opts.capture_file.?, null) catch {
            log.err("capture failed", .{});
            c.wl_display_terminate(s.display);
        };
        return 0;
    }

    /// Writes the next frame of every output to `path`, each at its place
    /// in the layout in device pixels, then replies to `waiter` if there
    /// is one.
    pub fn requestCapture(s: *Server, path: []const u8, waiter: ?*ipc_mod.Client) !void {
        if (s.outputs.items.len == 0) return error.NoOutput;
        const copy = try gpa.dupeSentinel(u8, path, 0);
        errdefer gpa.free(copy);
        if (waiter) |w| try s.capture_waiters.append(gpa, w);
        if (s.capture_path) |old| gpa.free(old);
        s.capture_path = copy;
        for (s.outputs.items) |o| o.capture_pending = true;
        // Damage the whole screen so the next frame renders everything.
        s.background.node().setEnabled(false);
        s.background.node().setEnabled(true);
        for (s.outputs.items) |o| c.wlr_output_schedule_frame(o.wlr_output);
    }

    /// Renders every output now, outlines included, commits the frames
    /// and writes them to `path`. Null when nothing could be rendered yet.
    pub fn captureNow(s: *Server, path: [:0]const u8) ?bool {
        if (s.outputs.items.len == 0) return null;
        for (s.outputs.items) |o| {
            if (c.wlr_output_layout_get(s.output_layout, o.wlr_output) == null) continue;
            s.renderInto(o) orelse {
                gpa.free(s.capture_pixels);
                s.capture_pixels = &.{};
                return null;
            };
        }
        return s.writeCapture(path);
    }

    /// What the output at (x, y) shows now in the w x h area there, as a
    /// PixelBuffer at its device pixels (null if nothing could be
    /// rendered), drawn off screen.
    pub fn snapshot(s: *Server, x: i32, y: i32, w: i32, h: i32) ?*PixelBuffer {
        if (s.outputs.items.len == 0 or w <= 0 or h <= 0) return null;
        const at = c.wlr_output_layout_output_at(s.output_layout, @floatFromInt(x), @floatFromInt(y));
        const o = for (s.outputs.items) |o| {
            if (o.wlr_output == at) break o;
        } else s.outputs.items[0];
        // At a scale the copy is in device pixels, shown at w x h.
        const sc = o.wlr_output.scale;
        const dw: i32 = if (sc == 1) w else @intFromFloat(@round(@as(f32, @floatFromInt(w)) * sc));
        const dh: i32 = if (sc == 1) h else @intFromFloat(@round(@as(f32, @floatFromInt(h)) * sc));
        const pb = PixelBuffer.create(@intCast(dw), @intCast(dh)) catch return null;
        if (sc != 1) {
            pb.logical_w = @intCast(w);
            pb.logical_h = @intCast(h);
        }
        const ox: i32 = if (sc == 1) x - o.scene_output.pos().x else @intFromFloat(@round(@as(f32, @floatFromInt(x - o.scene_output.pos().x)) * sc));
        const oy: i32 = if (sc == 1) y - o.scene_output.pos().y else @intFromFloat(@round(@as(f32, @floatFromInt(y - o.scene_output.pos().y)) * sc));
        // Only the part on the output; the rest stays black.
        var ow: c_int = o.wlr_output.width;
        var oh: c_int = o.wlr_output.height;
        c.wlr_output_transform_coords(o.wlr_output.transform, &ow, &oh);
        const x0 = @max(0, ox);
        const y0 = @max(0, oy);
        const x1 = @min(ow, ox + dw);
        const y1 = @min(oh, oy + dh);
        if (x1 <= x0 or y1 <= y0) return pb;
        const box: c.struct_wlr_box = .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
        const px = gpa.alloc(u32, @intCast(box.width * box.height)) catch return pb;
        defer gpa.free(px);
        if (!s.renderArea(o.scene_output, box, px)) {
            pb.drop();
            return null;
        }
        for (0..@intCast(box.height)) |row| {
            const dst_row: usize = @intCast(y0 - oy + @as(i32, @intCast(row)));
            for (0..@intCast(box.width)) |col| {
                const p = px[row * @as(usize, @intCast(box.width)) + col];
                const i = dst_row * @as(usize, @intCast(dw)) + @as(usize, @intCast(x0 - ox)) + col;
                pb.pixels[i * 4 ..][0..4].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), 0xff };
            }
        }
        return pb;
    }

    /// Renders output `o`, outlines included, into the capture at its
    /// place in the layout, and commits the frame. Null when nothing could
    /// be rendered yet.
    fn renderInto(s: *Server, o: *Output) ?void {
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        // Render everything: earlier buffers may hold outlines.
        o.scene_output.damageWhole();
        if (!buildRendered(o.wlr_output, o.scene_output, &state)) return null;
        s.interact.renderOverlay(o.scene_output, &state, o.wlr_output.scale);
        var layout: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, null, &layout);
        // The capture is at the highest output scale; outputs at a lower
        // scale are enlarged into it.
        const scale = s.chromeScale();
        const f = scale / o.wlr_output.scale;
        if (s.capture_pixels.len == 0) {
            s.capture_w = @intFromFloat(@ceil(@as(f32, @floatFromInt(layout.width)) * scale));
            s.capture_h = @intFromFloat(@ceil(@as(f32, @floatFromInt(layout.height)) * scale));
            s.capture_pixels = gpa.alloc([3]u8, @as(usize, @intCast(s.capture_w)) * @as(usize, @intCast(s.capture_h))) catch &.{};
            @memset(s.capture_pixels, .{ 0, 0, 0 });
        }
        if (s.capture_pixels.len > 0) {
            const bw = state.buffer.*.width;
            const bh = state.buffer.*.height;
            const src: []u32 = gpa.alloc(u32, @intCast(bw * bh)) catch &.{};
            defer gpa.free(src);
            if (src.len > 0 and s.readRendered(state.buffer, .{ .x = 0, .y = 0, .width = bw, .height = bh }, src)) {
                const ox: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(o.scene_output.pos().x - layout.x)) * scale));
                const oy: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(o.scene_output.pos().y - layout.y)) * scale));
                const dw: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(bw)) * f));
                const dh: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(bh)) * f));
                var y: i32 = 0;
                while (y < dh) : (y += 1) {
                    const dy = oy + y;
                    if (dy < 0 or dy >= s.capture_h) continue;
                    const sy = @min(bh - 1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(y)) / f)));
                    const row = src[@as(usize, @intCast(sy * bw))..];
                    var x: i32 = 0;
                    while (x < dw) : (x += 1) {
                        const dx = ox + x;
                        if (dx < 0 or dx >= s.capture_w) continue;
                        const sx = @min(bw - 1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(x)) / f)));
                        const pixel = row[@intCast(sx)];
                        s.capture_pixels[@as(usize, @intCast(dy)) * @as(usize, @intCast(s.capture_w)) + @as(usize, @intCast(dx))] = .{
                            @truncate(pixel >> 16), @truncate(pixel >> 8), @truncate(pixel),
                        };
                    }
                }
            }
        }
        _ = c.wlr_output_commit_state(o.wlr_output, &state);
    }

    /// scene.Output.buildState with a rendered buffer: a direct
    /// scanout buffer may be larger than the output (a source box picks
    /// its part), so reading or drawing on it goes wrong.
    pub fn buildRendered(output: *c.struct_wlr_output, so: *scene.Output, state: *c.struct_wlr_output_state) bool {
        c.wlr_output_lock_attach_render(output, true);
        defer c.wlr_output_lock_attach_render(output, false);
        return so.buildState(state) and state.buffer != null;
    }

    /// Copies the `box` part of rendered buffer `buf`, in its pixels, into
    /// `dst` as XRGB8888 rows of box.width pixels; false when it cannot be
    /// read. A buffer drawn in memory is read as it is, one on the GPU
    /// through a texture.
    pub fn readRendered(s: *Server, buf: *c.struct_wlr_buffer, box: c.struct_wlr_box, dst: []u32) bool {
        std.debug.assert(box.x >= 0 and box.y >= 0 and box.x + box.width <= buf.width and box.y + box.height <= buf.height);
        std.debug.assert(dst.len == @as(usize, @intCast(box.width)) * @as(usize, @intCast(box.height)));
        var ptr: ?*anyopaque = null;
        var format: u32 = 0;
        var stride: usize = 0;
        if (c.wlr_buffer_begin_data_ptr_access(buf, c.WLR_BUFFER_DATA_PTR_ACCESS_READ, &ptr, &format, &stride)) {
            defer c.wlr_buffer_end_data_ptr_access(buf);
            if (format != c.DRM_FORMAT_XRGB8888 and format != c.DRM_FORMAT_ARGB8888) return false;
            const base: [*]const u8 = @ptrCast(ptr.?);
            const w: usize = @intCast(box.width);
            for (0..@intCast(box.height)) |row| {
                const line: [*]align(1) const u32 = @ptrCast(base + (@as(usize, @intCast(box.y)) + row) * stride + @as(usize, @intCast(box.x)) * 4);
                @memcpy(dst[row * w ..][0..w], line[0..w]);
            }
            return true;
        }
        const tex = c.wlr_texture_from_buffer(s.renderer, buf) orelse return false;
        defer c.wlr_texture_destroy(tex);
        var opts = std.mem.zeroes(c.struct_wlr_texture_read_pixels_options);
        opts.data = dst.ptr;
        opts.format = c.DRM_FORMAT_XRGB8888;
        opts.stride = @intCast(box.width * 4);
        opts.src_box = box;
        return c.wlr_texture_read_pixels(tex, &opts);
    }

    /// Draws the `box` part of what `so` shows, in its pixels, off screen
    /// and copies it into `dst` as XRGB8888; false when it cannot.
    pub fn renderArea(s: *Server, so: *scene.Output, box: c.struct_wlr_box, dst: []u32) bool {
        const out = so.wlr_output;
        const sc = out.swapchain orelse return false;
        const buf = c.wlr_allocator_create_buffer(out.allocator, box.width, box.height, &sc.*.format) orelse return false;
        defer c.wlr_buffer_drop(buf);
        if (!so.renderRegion(box.x, box.y, buf)) return false;
        return s.readRendered(buf, .{ .x = 0, .y = 0, .width = box.width, .height = box.height }, dst);
    }

    /// Writes the capture to `path` and frees it.
    fn writeCapture(s: *Server, path: [:0]const u8) bool {
        if (s.capture_pixels.len == 0) return false;
        defer {
            gpa.free(s.capture_pixels);
            s.capture_pixels = &.{};
        }
        var image: c.png_image = .{
            .version = c.PNG_IMAGE_VERSION,
            .width = @intCast(s.capture_w),
            .height = @intCast(s.capture_h),
            .format = c.PNG_FORMAT_RGB,
        };
        return c.png_image_write_to_file(&image, path.ptr, 0, s.capture_pixels.ptr, 0, null) != 0;
    }

    fn captureFrame(s: *Server, o: *Output) void {
        if (o.capture_pending) {
            // Nothing rendered yet: try the next frame.
            s.renderInto(o) orelse {
                c.wlr_output_schedule_frame(o.wlr_output);
                return;
            };
            o.capture_pending = false;
        } else _ = o.scene_output.commit(.{});
    }

    /// Writes the capture and replies once no output is left to draw.
    fn finishCapture(s: *Server) void {
        const path = s.capture_path orelse return;
        // One unplugged or turned off since the request has no more frames.
        for (s.outputs.items) |x| {
            if (x.capture_pending and c.wlr_output_layout_get(s.output_layout, x.wlr_output) != null) return;
        }

        const ok = s.writeCapture(path);
        gpa.free(path);
        s.capture_path = null;
        // A reply runs the lines its client sent meanwhile, and another
        // capture among them adds a waiter.
        var waiters = s.capture_waiters;
        s.capture_waiters = .empty;
        defer waiters.deinit(gpa);
        for (waiters.items) |w| w.reply(if (ok) "ok" else "error: capture failed");
        if (s.exit_after_capture) {
            if (!ok) log.err("capture failed", .{});
            c.wl_display_terminate(s.display);
        }
    }

    // ---- control socket ----

    fn presentationCommand(s: *Server, it: *std.mem.TokenIterator(u8, .any)) []const u8 {
        const which = it.next();
        if (it.next() != null) return "error: usage: presentation [output]";
        var w: std.Io.Writer = .fixed(&s.reply_buf);
        for (s.outputs.items, 0..) |o, i| {
            const out = o.wlr_output;
            const name = std.mem.span(out.name);
            if (which) |arg| {
                if (!std.mem.eql(u8, arg, name) and (std.fmt.parseInt(usize, arg, 10) catch null) != i) continue;
            }
            if (w.end != 0) w.writeAll("; ") catch return "error: select one output";
            const so = o.scene_output;
            const f = so.last;
            const path: []const u8 = if (!out.enabled) "off" else switch (f.reason) {
                .no_frame => "unknown",
                .direct => "direct",
                else => "composited",
            };
            w.print("{s} {d}x{d}", .{ name, out.width, out.height }) catch return "error: select one output";
            if (out.refresh > 0) w.print("@{d:.2}Hz", .{@as(f64, @floatFromInt(out.refresh)) / 1000}) catch return "error: select one output";
            w.print(" path={s} reason={s} entries={d} direct={d}/{d} feedback={s}", .{
                path, @tagName(f.reason), f.entries, so.direct, so.commits, @tagName(so.feedback),
            }) catch return "error: select one output";
            if (!out.enabled) continue;
            if (s.fullscreenOn(out)) |v| {
                const app: []const u8 = switch (v.shell) {
                    .xdg => |t| if (t.app_id) |id| std.mem.span(id) else "unknown",
                    .xwayland => |x| x.class orelse "unknown",
                };
                w.print(" fullscreen={s}:", .{if (v.shell == .xdg) "wayland" else "xwayland"}) catch return "error: select one output";
                for (app[0..@min(app.len, 96)]) |ch| w.writeByte(if (ch <= ' ' or ch == ';') '_' else ch) catch return "error: select one output";
            }
            if (f.width > 0) {
                w.print(" buffer={d}x{d} explicit_sync={s}", .{ f.width, f.height, if (f.explicit_sync) "yes" else "no" }) catch return "error: select one output";
                if (f.format != 0) {
                    var fourcc: [4]u8 = undefined;
                    std.mem.writeInt(u32, &fourcc, f.format & 0x7fffffff, .little);
                    w.print(" format={s} modifier=0x{x}", .{ fourcc, f.modifier }) catch return "error: select one output";
                }
            }
            // Sort a copy only on request, never on the frame path.
            var now: c.struct_timespec = undefined;
            _ = c.clock_gettime(c.CLOCK_MONOTONIC, &now);
            const age = now.tv_sec * std.time.ns_per_s + now.tv_nsec - so.last_present_ns;
            if (so.interval_count != 0 and age < std.time.ns_per_s) {
                var samples = so.intervals;
                const times = samples[0..so.interval_count];
                std.mem.sort(u32, times, {}, std.sort.asc(u32));
                var sum: u64 = 0;
                for (times) |t| sum += t;
                const fps = @as(f64, @floatFromInt(times.len * std.time.ns_per_s)) / @as(f64, @floatFromInt(sum));
                const p99 = times[(times.len * 99 - 1) / 100];
                w.print(" fps={d:.1} p99_ms={d:.2}", .{ fps, @as(f64, @floatFromInt(p99)) / std.time.ns_per_ms }) catch return "error: select one output";
            }
        }
        return if (w.end == 0) "error: no such output" else w.buffered();
    }

    /// `output`: each output (name, layout box, scale, then "off" and
    /// "primary" when they apply) separated by "; ", or
    /// `output N scale S` to set output N's scale (N counts from 0, or is
    /// the output's name).
    fn outputCommand(s: *Server, it: *std.mem.TokenIterator(u8, .any)) []const u8 {
        const which = it.next() orelse {
            var w: std.Io.Writer = .fixed(&s.reply_buf);
            const primary = s.primaryOutput();
            for (s.outputs.items) |o| {
                var box: c.struct_wlr_box = .{};
                c.wlr_output_layout_get_box(s.output_layout, o.wlr_output, &box);
                w.print("{s} {d},{d} {d}x{d} {d}{s}{s}; ", .{ std.mem.span(o.wlr_output.name), box.x, box.y, box.width, box.height, o.wlr_output.scale, if (o.wlr_output.enabled) "" else " off", if (primary == o.wlr_output) " primary" else "" }) catch break;
            }
            const out = w.buffered();
            return if (out.len > 0) out[0 .. out.len - 2] else "error: no output";
        };
        if (std.mem.eql(u8, which, "add")) {
            // Hotplug for tests: another headless output.
            if (!c.wlr_backend_is_headless(s.backend)) return "error: only a headless session can add outputs";
            const size = parseSize(it.next() orelse return "error: usage: output add WxH") orelse return "error: bad size";
            if (c.wlr_headless_add_output(s.backend, size[0], size[1]) == null) return "error: cannot add an output";
            return "ok";
        }
        if (std.mem.eql(u8, which, "lid")) {
            // A lid switch, for tests.
            const v = it.next() orelse return "error: usage: output lid close|open";
            if (!std.mem.eql(u8, v, "close") and !std.mem.eql(u8, v, "open")) return "error: usage: output lid close|open";
            s.setLid(std.mem.eql(u8, v, "close"));
            return "ok";
        }
        const o = for (s.outputs.items, 0..) |o, i| {
            if (std.mem.eql(u8, which, std.mem.span(o.wlr_output.name))) break o;
            if (std.fmt.parseInt(usize, which, 10) catch null) |n| if (n == i) break o;
        } else return "error: no such output";
        const what = it.next() orelse return "error: usage: output N scale S|remove";
        if (std.mem.eql(u8, what, "remove")) {
            // Unplugging, for tests.
            if (!c.wlr_output_is_headless(o.wlr_output)) return "error: only headless outputs can be removed";
            c.wlr_output_destroy(o.wlr_output);
            return "ok";
        }
        if (std.mem.eql(u8, what, "builtin")) {
            // Headless outputs standing in for a laptop's panel, for tests.
            o.builtin = true;
            return "ok";
        }
        if (!std.mem.eql(u8, what, "scale")) return "error: usage: output N scale S|remove|builtin";
        const v = it.next() orelse return "error: usage: output N scale S";
        const scale = std.fmt.parseFloat(f32, v) catch return "error: bad scale";
        if (!(scale >= 0.25 and scale <= 8)) return "error: bad scale";
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        c.wlr_output_state_set_scale(&state, scale);
        if (!c.wlr_output_commit_state(o.wlr_output, &state)) return "error: the output refused the scale";
        return "ok";
    }

    fn parseSize(v: []const u8) ?[2]c_uint {
        const x = std.mem.indexOfScalar(u8, v, 'x') orelse return null;
        const w = std.fmt.parseInt(c_uint, v[0..x], 10) catch return null;
        const h = std.fmt.parseInt(c_uint, v[x + 1 ..], 10) catch return null;
        if (w == 0 or h == 0 or w > 16384 or h > 16384) return null;
        return .{ w, h };
    }

    // ---- output scales ----

    /// KWin's choice from the EDID's physical size and the mode.
    fn automaticScale(s: *Server, o: *c.struct_wlr_output, mode_w: i32, mode_h: i32) f32 {
        _ = s;
        const name = std.mem.span(o.name);
        const scale = outputscale.choose(o.phys_width, o.phys_height, mode_w, mode_h, outputscale.isInternal(name));
        log.info("{s}: {d}x{d} mm at {d}x{d}, automatic scale {d}", .{ name, o.phys_width, o.phys_height, mode_w, mode_h, scale });
        return scale;
    }

    /// The output's scale from OutputLayout, else its OutputScales entry,
    /// if either has one other than Auto.
    fn configuredScale(s: *Server, o: *c.struct_wlr_output) ?f32 {
        if (s.layoutEntry(o)) |e| if (e.scale) |scale| return scale;
        return outputscale.lookup(s.settings.defaults.get("OutputScales").proplist, std.mem.span(o.name), config.logWarning);
    }

    // ---- output layout ----

    /// The output's OutputLayout entry: under make|model|serial, else
    /// under its connector's name.
    pub fn layoutEntry(s: *Server, o: *c.struct_wlr_output) ?outputlayout.Entry {
        var buf: [256]u8 = undefined;
        return outputlayout.lookup(s.settings.defaults.get("OutputLayout").proplist, outputId(o, &buf), std.mem.span(o.name), config.logWarning);
    }

    /// The output's mode closest to `want`; null when it has none of that
    /// size.
    fn layoutMode(o: *c.struct_wlr_output, want: outputlayout.Mode) ?*c.struct_wlr_output_mode {
        var modes: [256]outputlayout.Mode = undefined;
        var ptrs: [256]*c.struct_wlr_output_mode = undefined;
        var n: usize = 0;
        var it = wl.ListIter(c.struct_wlr_output_mode, "link").init(&o.modes);
        while (it.next()) |m| {
            if (n == modes.len) break;
            modes[n] = .{ .width = m.width, .height = m.height, .refresh = m.refresh };
            ptrs[n] = m;
            n += 1;
        }
        // Headless and nested outputs list no modes: they have one size.
        if (n == 0) return null;
        const i = outputlayout.pickMode(modes[0..n], want) orelse {
            log.warn("OutputLayout: {s} has no {d}x{d} mode; using its preferred mode", .{ std.mem.span(o.name), want.width, want.height });
            return null;
        };
        return ptrs[i];
    }

    /// Where OutputLayout's Position `p` is in the layout now. Its positions
    /// place displays relative to each other, but the layout moves to start
    /// at (0,0) (normalizeLayout), so `p` moves as far as a display already
    /// at its own Position has.
    fn layoutPosition(s: *Server, p: [2]i32) [2]i32 {
        for (s.outputs.items) |o| {
            const e = s.layoutEntry(o.wlr_output) orelse continue;
            const at = e.position orelse continue;
            var box: c.struct_wlr_box = .{};
            c.wlr_output_layout_get_box(s.output_layout, o.wlr_output, &box);
            if (c.wlr_box_empty(&box)) continue;
            return .{ p[0] + box.x - at[0], p[1] + box.y - at[1] };
        }
        return p;
    }

    /// Puts the output in the layout at (x, y), or to the right of the
    /// others when null, and keeps its scene output following it: taking
    /// an output out of the layout unlinks the two, so one put back must be
    /// linked again.
    pub fn layoutAdd(s: *Server, out: *c.struct_wlr_output, pos: ?[2]i32) void {
        const lo = if (pos) |p| c.wlr_output_layout_add(s.output_layout, out, p[0], p[1]) else c.wlr_output_layout_add_auto(s.output_layout, out);
        if (lo == null) return log.err("cannot add {s} to the layout", .{std.mem.span(out.name)});
        for (s.outputs.items) |o| if (o.wlr_output == out) s.scene_layout.addOutput(lo, o.scene_output);
    }

    /// Turns the output on, at OutputLayout's mode, and puts it in the
    /// layout at `pos`, or to the right of the others when null.
    fn enableOutput(s: *Server, out: *c.struct_wlr_output, pos: ?[2]i32) void {
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        c.wlr_output_state_set_enabled(&state, true);
        const entry = s.layoutEntry(out);
        const mode = (if (entry) |e| if (e.mode) |m| layoutMode(out, m) else null else null) orelse
            if (out.current_mode == null) c.wlr_output_preferred_mode(out) else null;
        if (mode) |m| c.wlr_output_state_set_mode(&state, m);
        setRenderFormat(out, &state);
        if (!c.wlr_output_commit_state(out, &state)) return log.err("{s} could not be turned on", .{std.mem.span(out.name)});
        s.layoutAdd(out, pos);
    }

    /// The lid closed or opened: from a lid switch, or the control socket.
    pub fn setLid(s: *Server, closed: bool) void {
        s.lid_closed = closed;
        s.settleLater();
    }

    /// Runs settleOutputs once the current event is handled, so that it
    /// changes the layout outside a change already under way.
    pub fn settleLater(s: *Server) void {
        if (s.settle_source == null) s.settle_source = c.wl_event_loop_add_idle(s.loop, onSettle, s);
    }

    fn onSettle(data: ?*anyopaque) callconv(.c) void {
        const s: *Server = @ptrCast(@alignCast(data));
        s.settle_source = null;
        s.settleOutputs();
        s.returnWindows();
    }

    /// Windows followView moved off an output that went away go back to
    /// where they were on it once it is in the layout again, as GNOME
    /// does, unless they were moved, resized, maximized or made
    /// fullscreen since. Runs once outputs have settled, so that an output
    /// placed in several steps is where it ends up.
    fn returnWindows(s: *Server) void {
        for (s.views.items) |v| {
            const h = v.home orelse continue;
            if (!std.meta.eql(h.at, Home.Placed.of(v))) {
                v.home = null;
                continue;
            }
            const to = for (s.laid_out[0..s.laid_out_n]) |l| {
                if (std.mem.eql(u8, l.id.slice(), h.output.slice())) break l.rect;
            } else continue;
            v.home = null;
            const og = h.old_geometry;
            v.max.old_geometry = .{ .x = to.x + og.x, .y = to.y + og.y, .width = og.width, .height = og.height };
            v.bfs = .{ .x = to.x + h.bfs.x, .y = to.y + h.bfs.y, .w = h.bfs.w, .h = h.bfs.h };
            const x = to.x + h.place.x;
            const y = to.y + h.place.y;
            if (v.fullscreen) {
                v.moveTo(x, y);
                v.fitFullscreen();
            } else if (v.max.maximized != 0 and !v.shaded) {
                // Maximized on that output again, keeping old_geometry.
                v.configure(x, y, h.place.w, h.place.h);
                v.maximizeTo(v.max.maximized | moveres.Max.keyboard);
            } else v.configure(x, y, h.place.w, h.place.h);
        }
    }

    /// Which outputs are on, after the layout or the lid changed. With
    /// another display on, the built-in panel goes off while the lid is
    /// closed, as do outputs OutputLayout turns off that were left on as
    /// the only display. When the lid opens, the panel comes back where
    /// it was. When no output is left on, the panel, else the first output,
    /// comes back on, and with the lid closed LidCloseAction follows.
    fn settleOutputs(s: *Server) void {
        if (s.lid_off) |l| if (s.findOutput(l.panel) == null) {
            s.lid_off = null;
        };
        var others: usize = 0;
        for (s.outputs.items) |o| if (o.wlr_output.enabled and s.inLayout(o.wlr_output) and !o.left_on and !(o.builtin and s.lid_closed)) {
            others += 1;
        };
        if (others > 0) for (s.outputs.items) |o| if (s.inLayout(o.wlr_output)) {
            if (o.left_on) {
                o.left_on = false;
                s.disableOutput(o.wlr_output);
            } else if (o.builtin and s.lid_closed) {
                if (s.lid_off == null) s.lid_off = .{ .panel = o.wlr_output, .places = s.laid_out, .n = s.laid_out_n };
                s.disableOutput(o.wlr_output);
            }
        };
        if (!s.lid_closed) if (s.lid_off) |l| {
            s.lid_off = null;
            s.restorePanel(l);
        };
        if (c.wl_list_empty(&s.output_layout.outputs) == 0 or s.outputs.items.len == 0) return;
        const o = for (s.outputs.items) |o| {
            if (o.builtin) break o;
        } else s.outputs.items[0];
        if (s.lid_off) |l| if (l.panel == o.wlr_output) {
            s.lid_off = null;
        };
        log.info("{s}: on, as no other display is", .{std.mem.span(o.wlr_output.name)});
        s.enableOutput(o.wlr_output, null);
        if (o.builtin and s.lid_closed) s.idle.lidClosedAlone();
    }

    /// The lid opened: the panel comes back, and the other outputs go back
    /// where they were beside it, when they are the ones on before.
    fn restorePanel(s: *Server, l: LidOff) void {
        if (s.inLayout(l.panel)) return;
        var same = c.wl_list_length(&s.output_layout.outputs) + 1 == l.n;
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| {
            const known = for (l.places[0..l.n]) |p| {
                if (p.output == lo.output) break true;
            } else false;
            if (!known) same = false;
        }
        if (!same) return s.enableOutput(l.panel, null);
        s.placing_outputs = true;
        for (l.places[0..l.n]) |p| {
            const pos: [2]i32 = .{ p.rect.x, p.rect.y };
            if (p.output == l.panel) s.enableOutput(p.output, pos) else s.layoutAdd(p.output, pos);
        }
        s.placing_outputs = false;
        _ = s.normalizeLayout();
    }

    fn inLayout(s: *Server, out: *c.struct_wlr_output) bool {
        return c.wlr_output_layout_get(s.output_layout, out) != null;
    }

    /// The output, compared rather than looked up, as `out` may be freed.
    fn findOutput(s: *Server, out: *c.struct_wlr_output) ?*Output {
        for (s.outputs.items) |o| if (o.wlr_output == out) return o;
        return null;
    }

    fn disableOutput(s: *Server, o: *c.struct_wlr_output) void {
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        c.wlr_output_state_set_enabled(&state, false);
        if (!c.wlr_output_commit_state(o, &state)) return log.err("{s} could not be turned off", .{std.mem.span(o.name)});
        c.wlr_output_layout_remove(s.output_layout, o);
    }

    /// OutputLayout changed: each output with an entry takes its mode,
    /// position and on or off state, then OutputScales and the layout's
    /// scales apply. The last output in use stays on.
    pub fn applyOutputLayout(s: *Server) void {
        s.placing_outputs = true;
        defer {
            s.placing_outputs = false;
            _ = s.normalizeLayout();
        }
        for (s.outputs.items) |o| {
            const out = o.wlr_output;
            const entry = s.layoutEntry(out);
            o.applyLayoutEntry(entry);
            const e = entry orelse continue;
            const in_layout = c.wlr_output_layout_get(s.output_layout, out) != null;
            if (!e.enabled) {
                if (in_layout and c.wl_list_length(&s.output_layout.outputs) > 1) s.disableOutput(out);
                continue;
            }
            var state: c.struct_wlr_output_state = undefined;
            c.wlr_output_state_init(&state);
            defer c.wlr_output_state_finish(&state);
            var commit = !out.enabled;
            c.wlr_output_state_set_enabled(&state, true);
            const mode = if (e.mode) |m| layoutMode(out, m) else if (!out.enabled) c.wlr_output_preferred_mode(out) else null;
            if (mode) |m| if (m != out.current_mode) {
                c.wlr_output_state_set_mode(&state, m);
                commit = true;
            };
            if (commit) setRenderFormat(out, &state);
            if (commit and !c.wlr_output_commit_state(out, &state)) {
                log.err("{s} refused its OutputLayout mode", .{std.mem.span(out.name)});
                continue;
            }
            if (e.position != null or !in_layout) s.layoutAdd(out, e.position);
        }
        s.applyOutputScales();
        // Primary can change with nothing else.
        s.placeDock();
        if (s.xwayland) |x| x.syncPrimary();
    }

    /// Who the output is, for remembering its scale: make, model and
    /// serial when the EDID has a serial (a monitor keeps them on another
    /// connector), else the connector's name.
    fn outputId(o: *c.struct_wlr_output, buf: []u8) []const u8 {
        const str = struct {
            fn get(p: [*c]u8) []const u8 {
                return if (p != null) std.mem.span(p) else "";
            }
        }.get;
        const serial = str(o.serial);
        if (serial.len > 0) return std.fmt.bufPrint(buf, "{s}|{s}|{s}", .{ str(o.make), str(o.model), serial }) catch std.mem.span(o.name);
        return std.mem.span(o.name);
    }

    fn rememberedScale(s: *Server, o: *c.struct_wlr_output) ?f32 {
        var buf: [256]u8 = undefined;
        const id = outputId(o, &buf);
        for (s.scale_memory.items) |r| if (std.mem.eql(u8, r.id, id)) return r.scale;
        return null;
    }

    /// Output management set the output's scale: it keeps it if it is
    /// unplugged and comes back in this session.
    pub fn rememberScale(s: *Server, o: *c.struct_wlr_output) void {
        var buf: [256]u8 = undefined;
        const id = outputId(o, &buf);
        for (s.scale_memory.items) |*r| if (std.mem.eql(u8, r.id, id)) {
            r.scale = o.scale;
            return;
        };
        const copy = gpa.dupe(u8, id) catch return;
        s.scale_memory.append(gpa, .{ .id = copy, .scale = o.scale }) catch gpa.free(copy);
    }

    fn forgetScale(s: *Server, o: *c.struct_wlr_output) void {
        var buf: [256]u8 = undefined;
        const id = outputId(o, &buf);
        for (s.scale_memory.items, 0..) |r, i| if (std.mem.eql(u8, r.id, id)) {
            gpa.free(r.id);
            _ = s.scale_memory.swapRemove(i);
            return;
        };
    }

    /// OutputScales changed: each output whose entry changed takes it, or
    /// goes back to its automatic scale when the entry went away. This
    /// replaces a scale output management set.
    pub fn applyOutputScales(s: *Server) void {
        for (s.outputs.items) |o| {
            const configured = s.configuredScale(o.wlr_output);
            if (configured == o.configured) continue;
            o.configured = configured;
            s.forgetScale(o.wlr_output);
            const scale = configured orelse o.headless_scale orelse s.automaticScale(o.wlr_output, o.wlr_output.width, o.wlr_output.height);
            if (scale == o.wlr_output.scale) continue;
            var state: c.struct_wlr_output_state = undefined;
            c.wlr_output_state_init(&state);
            defer c.wlr_output_state_finish(&state);
            c.wlr_output_state_set_scale(&state, scale);
            if (!c.wlr_output_commit_state(o.wlr_output, &state)) log.err("{s} refused scale {d}", .{ std.mem.span(o.wlr_output.name), scale });
        }
    }

    // ---- cursor theme ----

    /// Chooses the xcursor theme and size (cursortheme.zig), loads them
    /// for the pointer and exports them to clients. wlr_cursor loads each
    /// output's scale of the theme as the pointer reaches it.
    pub fn loadCursorTheme(s: *Server) void {
        const d = &s.settings.defaults;
        const env = s.opts.env;
        const size_default = d.int("CursorSize");
        var dconf_theme: [256]u8 = undefined;
        var dconf_size: [64]u8 = undefined;
        var index: [4096]u8 = undefined;
        // The environment waystep started with, not what it exported.
        const ch = cursortheme.choose(&.{
            .{
                .theme = cursortheme.themeName(if (d.get("CursorTheme").proplist) |p| p.getString() else null),
                .size = if (size_default >= 1 and size_default <= 512) @intCast(size_default) else null,
            },
            .{ .theme = cursortheme.themeName(env.get("XCURSOR_THEME")), .size = cursortheme.sizeValue(env.get("XCURSOR_SIZE")) },
            .{
                .theme = cursortheme.themeName(cursortheme.dconfValue(runOutput("dconf read /org/gnome/desktop/interface/cursor-theme 2>/dev/null", &dconf_theme))),
                .size = cursortheme.sizeValue(cursortheme.dconfValue(runOutput("dconf read /org/gnome/desktop/interface/cursor-size 2>/dev/null", &dconf_size))),
            },
            .{ .theme = defaultThemeInherits(env.get("HOME"), &index) },
        });
        const theme = gpa.dupeSentinel(u8, ch.theme, 0) catch return;
        if (s.cursor_theme) |t| gpa.free(t);
        s.cursor_theme = theme;
        var size_buf: [16]u8 = undefined;
        const size_z = std.fmt.bufPrintSentinel(&size_buf, "{d}", .{ch.size}, 0) catch unreachable;
        _ = c.setenv("XCURSOR_THEME", theme.ptr, 1);
        _ = c.setenv("XCURSOR_SIZE", size_z.ptr, 1);
        log.info("cursor theme {s} at {d} pixels", .{ theme, ch.size });
        // Headless captures must match XGetImage, which has no cursor.
        if (s.opts.headless.len > 0) return;
        const mgr = c.wlr_xcursor_manager_create(theme.ptr, ch.size) orelse return log.err("cannot load the cursor theme {s}", .{theme});
        const old = s.cursor_mgr;
        s.cursor_mgr = mgr;
        if (old) |m| {
            // Nothing may show the old theme's images once it is gone.
            c.wlr_cursor_unset_image(s.cursor);
            c.wlr_xcursor_manager_destroy(m);
            cursors.forget(s);
            cursors.set(s, .root);
        }
        if (s.xwayland) |x| x.setDefaultCursor();
    }

    /// Gives D-Bus and the systemd user manager this session's display, so
    /// services they start on demand, such as xdg-desktop-portal, reach
    /// WayStep and pick its portals.conf. Only a DRM session owns the user's
    /// session: a headless or nested WayStep would overwrite the real one's.
    /// It runs before the startup programs, which would otherwise race the
    /// portal, and gives up after 5 seconds if the bus does not answer.
    fn importActivationEnvironment(s: *Server) void {
        if (s.session == null) return;
        const cmd = "command -v dbus-update-activation-environment >/dev/null && " ++
            "timeout 5 dbus-update-activation-environment --systemd " ++
            "WAYLAND_DISPLAY DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_TYPE XCURSOR_THEME XCURSOR_SIZE";
        if (c.system(cmd) != 0) log.info("could not pass the session environment to D-Bus and systemd", .{});
        // waystep-session.target binds graphical-session.target, which the
        // portals are PartOf. A target left active by a session that crashed
        // is stopped first, so its portals do not outlive their display.
        const start = "command -v systemctl >/dev/null && " ++
            "{ timeout 5 systemctl --user stop waystep-session.target; " ++
            "timeout 5 systemctl --user start waystep-session.target; }";
        if (c.system(start) != 0) log.info("could not start waystep-session.target", .{});
    }

    /// Stops the portals while their display still exists. A portal backend
    /// that outlives WayStep dies with it and cannot restart without a
    /// display, and the next session's GTK programs then wait minutes for
    /// their settings and fall back to stale ones.
    fn stopSessionTarget(s: *Server) void {
        if (s.session == null) return;
        _ = c.system("command -v systemctl >/dev/null && timeout 5 systemctl --user stop waystep-session.target");
    }

    /// The first line `cmd` prints (empty when it fails).
    fn runOutput(cmd: [:0]const u8, buf: []u8) []const u8 {
        const f = c.popen(cmd.ptr, "r") orelse return "";
        defer _ = c.pclose(f);
        const n = c.fread(buf.ptr, 1, buf.len, f);
        const out = buf[0..n];
        return out[0 .. std.mem.indexOfScalar(u8, out, '\n') orelse out.len];
    }

    /// The theme the default cursor theme inherits, as libXcursor finds it.
    fn defaultThemeInherits(home: ?[]const u8, buf: []u8) ?[]const u8 {
        var path_buf: [4096]u8 = undefined;
        const dirs = [_][2][]const u8{ .{ home orelse "", "/.icons" }, .{ home orelse "", "/.local/share/icons" }, .{ "", "/usr/share/icons" } };
        for (dirs, 0..) |p, i| {
            if (i < 2 and home == null) continue;
            const path = std.fmt.bufPrintSentinel(&path_buf, "{s}{s}/default/index.theme", .{ p[0], p[1] }, 0) catch continue;
            const fd = c.open(path.ptr, c.O_RDONLY);
            if (fd < 0) continue;
            defer _ = c.close(fd);
            const n = c.read(fd, buf.ptr, buf.len);
            if (n <= 0) continue;
            if (cursortheme.inherits(buf[0..@intCast(n)])) |t| return t;
        }
        return null;
    }

    /// The highest output scale, for captures and shared assets.
    pub fn chromeScale(s: *Server) f32 {
        var m: f32 = 0;
        for (s.outputs.items) |o| {
            if (c.wlr_output_layout_get(s.output_layout, o.wlr_output) != null) m = @max(m, o.wlr_output.scale);
        }
        return if (m > 0) m else 1;
    }

    fn updateGrid(s: *Server) bool {
        var grids: [xinerama.max_heads]buffer_mod.Grid = undefined;
        var n: usize = 0;
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| {
            if (n == grids.len) break;
            var box: c.struct_wlr_box = .{};
            c.wlr_output_layout_get_box(s.output_layout, lo.output, &box);
            if (c.wlr_box_empty(&box)) continue;
            grids[n] = .{ .rect = .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height }, .scale = lo.output.*.scale };
            n += 1;
        }
        return buffer_mod.setGrids(grids[0..n]);
    }

    /// Moves the outputs so that the layout starts at (0,0), as an X
    /// screen does: Window Maker's code takes the screen to run from (0,0)
    /// to its width and height, and the layout keeps the other outputs
    /// where they were when the top left one goes. Only outputs placed at a
    /// position move; wlroots puts the others after them. Returns whether
    /// it moved them, in which case the layout change it caused has run.
    pub fn normalizeLayout(s: *Server) bool {
        if (s.placing_outputs) return false;
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, null, &box);
        if (box.x == 0 and box.y == 0) return false;
        var first: ?*c.struct_wlr_output_layout_output = null;
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| if (!lo.auto_configured) {
            lo.x -= box.x;
            lo.y -= box.y;
            if (first == null) first = lo;
        };
        const lo = first orelse return false;
        // The pointer stays on the same spot of its output.
        c.wlr_cursor_warp_closest(s.cursor, null, s.cursor.x - @as(f64, @floatFromInt(box.x)), s.cursor.y - @as(f64, @floatFromInt(box.y)));
        // Places the other outputs again and reports the change.
        _ = c.wlr_output_layout_add(s.output_layout, lo.output, lo.x, lo.y);
        return true;
    }

    /// Windows, icons and the Dock, Clip and drawers move with the output
    /// they were on when it moves. What was on an output that is gone goes
    /// to the output that was nearest it, at the same place in proportion:
    /// maximized, tiled and fullscreen windows fill the same part of it,
    /// and others larger than it shrink to fit.
    fn followLayout(s: *Server) void {
        var old: [xinerama.max_heads]xinerama.Rect = undefined;
        var now: [xinerama.max_heads]?xinerama.Rect = undefined;
        const n = s.laid_out_n;
        var any = false;
        for (s.laid_out[0..n], 0..) |l, i| {
            old[i] = l.rect;
            now[i] = null;
            // Compared, not looked up: an output that is gone is freed.
            var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
            while (it.next()) |lo| if (lo.output == l.output) {
                var box: c.struct_wlr_box = .{};
                c.wlr_output_layout_get_box(s.output_layout, lo.output, &box);
                now[i] = .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
            };
            if (now[i] == null or now[i].?.x != l.rect.x or now[i].?.y != l.rect.y) any = true;
        }
        const before = s.laid_out;
        s.laid_out_n = 0;
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| {
            if (s.laid_out_n == s.laid_out.len) break;
            var box: c.struct_wlr_box = .{};
            c.wlr_output_layout_get_box(s.output_layout, lo.output, &box);
            s.laid_out[s.laid_out_n] = .{ .output = lo.output, .id = .of(lo.output), .rect = .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height } };
            s.laid_out_n += 1;
        }
        // Nowhere to go without an output; they stay until one comes.
        if (!any or s.laid_out_n == 0) return;
        var rects: [xinerama.max_heads]xinerama.Rect = undefined;
        for (s.laid_out[0..s.laid_out_n], 0..) |l, i| rects[i] = l.rect;
        const f: xinerama.Follow = .{ .old = old[0..n], .now = now[0..n], .heads = rects[0..s.laid_out_n] };
        // The Dock first: where it is decides the area windows maximize to.
        s.icons.followHeads(f);
        s.placeDock();
        for (s.views.items) |v| followView(v, f, before[0..n]);
    }

    /// `before`: the outputs `f.old` are.
    fn followView(v: *View, f: xinerama.Follow, before: []const LaidOut) void {
        const bw = v.frame.borderWidth();
        const frame: xinerama.Rect = .{ .x = v.frame_x, .y = v.frame_y, .w = v.frame.width + 2 * bw, .h = v.frame.height + 2 * bw };
        const m = f.move(frame);
        if (m.x == v.frame_x and m.y == v.frame_y and m.rescued == null) return;
        // Moved since it left its output: it no longer goes back.
        if (v.home) |h| if (!std.meta.eql(h.at, Home.Placed.of(v))) {
            v.home = null;
        };
        if (m.rescued != null and v.home == null) {
            const from = f.old[m.from];
            const g = v.max.old_geometry;
            v.home = .{
                .output = before[m.from].id,
                .place = .{ .x = v.frame_x - from.x, .y = v.frame_y - from.y, .w = v.client_w, .h = v.client_h },
                .old_geometry = .{ .x = g.x - from.x, .y = g.y - from.y, .width = g.width, .height = g.height },
                .bfs = .{ .x = v.bfs.x - from.x, .y = v.bfs.y - from.y, .w = v.bfs.w, .h = v.bfs.h },
                .at = undefined,
            };
        }
        defer if (v.home) |*h| {
            h.at = .of(v);
        };
        // Where unmaximizing and leaving fullscreen put it back, which may
        // be on another output.
        const og = &v.max.old_geometry;
        const om = f.move(.{ .x = og.x, .y = og.y, .w = og.width, .h = og.height });
        og.x = om.x;
        og.y = om.y;
        const bm = f.move(v.bfs);
        v.bfs.x = bm.x;
        v.bfs.y = bm.y;
        v.moveTo(m.x, m.y);
        const to = m.rescued orelse return;
        if (v.fullscreen) {
            v.fitFullscreen();
        } else if (v.max.maximized != 0 and !v.shaded) {
            // On the head it is on now, not the pointer's.
            v.maximizeTo(v.max.maximized | moveres.Max.keyboard);
        } else if (frame.w > to.w or frame.h > to.h) {
            v.configure(m.x, m.y, v.client_w - @max(0, frame.w - to.w), v.client_h - @max(0, frame.h - to.h));
        }
    }

    /// The layout changed (an output came, went, moved or changed its
    /// scale): what is on the outputs moves with them, and the screen size,
    /// the backdrop and the Dock's side follow.
    pub fn layoutChanged(s: *Server) void {
        // Its thumbnails are laid out for the old heads.
        s.overview.closeNow();
        // A capture may have waited for an output that just went.
        if (s.capture_path != null) for (s.outputs.items) |o| c.wlr_output_schedule_frame(o.wlr_output);
        const changed = s.updateGrid();
        s.followLayout();
        if (s.xwayland) |x| x.syncPrimary();
        if (s.adding_outputs or s.tiles == null) return;
        defer s.notches.rebuild();
        defer s.notifications.redraw();
        if (changed) {
            const sc = s.chromeScale();
            if (sc != buffer_mod.chrome_scale) {
                buffer_mod.chrome_scale = sc;
                cursors.forget(s);
            }
            for (s.views.items) |v| if (v.placed) v.alignFrame();
            s.menus.sync();
            s.ui.chromeChanged();
            s.redrawDock();
        }
        var box: c.struct_wlr_box = undefined;
        c.wlr_output_layout_get_box(s.output_layout, null, &box);
        s.background.node().setPosition(box.x, box.y);
        s.background.setSize(box.width, box.height);
        s.workspaces.redrawBack();
        s.placeDock();
    }

    /// The screen takes the layout's size, and the Dock goes back to the
    /// screen's side, which moves when the screen's width or the outputs'
    /// order changes.
    fn placeDock(s: *Server) void {
        if (s.adding_outputs or s.tiles == null) return;
        var box: c.struct_wlr_box = undefined;
        c.wlr_output_layout_get_box(s.output_layout, null, &box);
        s.icons.scr_width = box.width;
        s.icons.scr_height = box.height;
        if (s.icons.dock) |d| dock_mod.swap(&s.icons, d);
    }

    /// Runs one control socket command. Returns the reply, or null when the
    /// reply comes later through `client.reply`.
    pub fn runCommand(s: *Server, line: []const u8, client: *ipc_mod.Client) ?[]const u8 {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const cmd = it.next() orelse return "error: empty command";
        if (std.mem.eql(u8, cmd, "motion")) {
            const x = std.fmt.parseFloat(f64, it.next() orelse return "error: usage: motion X Y") catch return "error: bad X";
            const y = std.fmt.parseFloat(f64, it.next() orelse return "error: usage: motion X Y") catch return "error: bad Y";
            // wlroots asserts on NaN.
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return "error: X and Y must be finite";
            c.wlr_cursor_warp_closest(s.cursor, null, x, y);
            s.processMotion(nowMs());
            c.wlr_seat_pointer_notify_frame(s.seat);
            return "ok";
        } else if (std.mem.eql(u8, cmd, "swipe")) {
            const usage = "error: usage: swipe FINGERS DX DY [cancel]";
            const fingers = std.fmt.parseInt(u32, it.next() orelse return usage, 10) catch return "error: bad FINGERS";
            const dx = std.fmt.parseFloat(f64, it.next() orelse return usage) catch return "error: bad DX";
            const dy = std.fmt.parseFloat(f64, it.next() orelse return usage) catch return "error: bad DY";
            if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return "error: DX and DY must be finite";
            const cancel = if (it.next()) |w| (if (std.mem.eql(u8, w, "cancel")) true else return usage) else false;
            const t = nowMs();
            pointer_mod.swipeBegin(s, t, fingers);
            pointer_mod.swipeUpdate(s, t, dx, dy);
            pointer_mod.swipeEnd(s, t, cancel);
            return "ok";
        } else if (std.mem.eql(u8, cmd, "button")) {
            const n = std.fmt.parseInt(u32, it.next() orelse return "error: usage: button N press|release|click", 10) catch return "error: bad button";
            const code: u32 = switch (n) {
                1 => c.BTN_LEFT,
                2 => c.BTN_MIDDLE,
                3 => c.BTN_RIGHT,
                4...7 => 0,
                8 => c.BTN_SIDE,
                9 => c.BTN_EXTRA,
                else => return "error: button must be 1 to 9",
            };
            const action = it.next() orelse "click";
            const press = std.mem.eql(u8, action, "press") or std.mem.eql(u8, action, "click");
            const release = std.mem.eql(u8, action, "release") or std.mem.eql(u8, action, "click");
            if (!press and !release) return "error: action must be press, release or click";
            if (code == 0) {
                // Buttons 4 to 7 are one wheel step each, on press.
                if (press) {
                    var ev: c.struct_wlr_pointer_axis_event = .{
                        .time_msec = nowMs(),
                        .source = c.WL_POINTER_AXIS_SOURCE_WHEEL,
                        .orientation = if (n < 6) c.WL_POINTER_AXIS_VERTICAL_SCROLL else c.WL_POINTER_AXIS_HORIZONTAL_SCROLL,
                        .relative_direction = c.WL_POINTER_AXIS_RELATIVE_DIRECTION_IDENTICAL,
                        .delta = if (n == 4 or n == 6) -15 else 15,
                        .delta_discrete = if (n == 4 or n == 6) -120 else 120,
                    };
                    s.handleAxis(&ev);
                    c.wlr_seat_pointer_notify_frame(s.seat);
                }
                return "ok";
            }
            if (press) {
                s.handleButton(nowMs(), code, true);
                c.wlr_seat_pointer_notify_frame(s.seat);
            }
            if (release) {
                s.handleButton(nowMs(), code, false);
                c.wlr_seat_pointer_notify_frame(s.seat);
            }
            return "ok";
        } else if (std.mem.eql(u8, cmd, "mods")) {
            var m: u32 = 0;
            while (it.next()) |name| {
                if (std.mem.eql(u8, name, "shift")) m |= ShiftMask else if (std.mem.eql(u8, name, "ctrl")) m |= ControlMask else if (std.mem.eql(u8, name, "alt")) m |= Mod1Mask else if (std.mem.eql(u8, name, "logo")) m |= Mod4Mask else if (!std.mem.eql(u8, name, "none")) return "error: modifiers are shift, ctrl, alt, logo or none";
            }
            s.ipc_mods = m;
            s.setVirtualMods(m);
            return "ok";
        } else if (std.mem.eql(u8, cmd, "key")) {
            const name = it.next() orelse return "error: usage: key KEYSYM [press|release|click]";
            const action = it.next() orelse "click";
            const press = std.mem.eql(u8, action, "press") or std.mem.eql(u8, action, "click");
            const release = std.mem.eql(u8, action, "release") or std.mem.eql(u8, action, "click");
            if (!press and !release) return "error: action must be press, release or click";
            s.keys.outcome = .none;
            const r = s.typeKey(name, press, release);
            return if (std.mem.eql(u8, r, "ok")) s.keys.outcome.reply() else r;
        } else if (std.mem.eql(u8, cmd, "cursor")) {
            return s.cursors.name;
        } else if (std.mem.eql(u8, cmd, "capture")) {
            const path = it.next() orelse return "error: usage: capture FILE";
            s.requestCapture(path, client) catch return "error: capture failed";
            return null;
        } else if (std.mem.eql(u8, cmd, "workspace")) {
            return s.workspaces.command(&it, &s.reply_buf);
        } else if (std.mem.eql(u8, cmd, "anim")) {
            return s.anim.command(&it);
        } else if (std.mem.eql(u8, cmd, "overview")) {
            return s.overview.runCommand(&it);
        } else if (std.mem.eql(u8, cmd, "wm")) {
            return s.interact.runCommand(&it);
        } else if (std.mem.eql(u8, cmd, "icons")) {
            return icons_mod.runCommand(&s.icons, &it);
        } else if (std.mem.eql(u8, cmd, "presentation")) {
            return s.presentationCommand(&it);
        } else if (std.mem.eql(u8, cmd, "output")) {
            return s.outputCommand(&it);
        } else if (s.ui.runCommand(cmd, &it, line)) |r| {
            return r;
        } else if (std.mem.eql(u8, cmd, "quit")) {
            c.wl_display_terminate(s.display);
            return "ok";
        }
        return "error: unknown command";
    }

    /// Sets the virtual keyboard's depressed modifiers (WLR_MODIFIER_* bits).
    fn setVirtualMods(s: *Server, mods: u32) void {
        var mask: u32 = 0;
        for (0..8) |i| {
            if (mods & (@as(u32, 1) << @intCast(i)) != 0) {
                const idx = s.vkbd.mod_indexes[i];
                if (idx < 32) mask |= @as(u32, 1) << @intCast(idx);
            }
        }
        c.wlr_keyboard_notify_modifiers(&s.vkbd, mask, 0, 0, 0);
    }

    /// Presses and releases the key that produces `name` on the virtual
    /// keyboard, with Shift when the keysym needs it. A key only pressed
    /// stays down, and repeats, until it is released.
    fn typeKey(s: *Server, name_: []const u8, press: bool, release: bool) []const u8 {
        var buf: [64]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{name_}, 0) catch return "error: keysym too long";
        var sym = c.xkb_keysym_from_name(name.ptr, c.XKB_KEYSYM_NO_FLAGS);
        if (sym == 0) sym = c.xkb_keysym_from_name(name.ptr, c.XKB_KEYSYM_CASE_INSENSITIVE);
        if (sym == 0) return "error: unknown keysym";
        const keymap = s.vkbd.keymap;
        var kc = c.xkb_keymap_min_keycode(keymap);
        const max = c.xkb_keymap_max_keycode(keymap);
        while (kc <= max) : (kc += 1) {
            for (0..2) |lvl| {
                var syms: [*c]const c.xkb_keysym_t = null;
                const n = c.xkb_keymap_key_get_syms_by_level(keymap, kc, 0, @intCast(lvl), &syms);
                if (n < 1) continue;
                for (syms[0..@intCast(n)]) |x| if (x == sym) {
                    const shift: u32 = if (lvl == 1) ShiftMask else 0;
                    s.setVirtualMods(s.ipc_mods | shift);
                    var ev: c.struct_wlr_keyboard_key_event = .{ .time_msec = nowMs(), .keycode = kc - 8, .update_state = false, .state = c.WL_KEYBOARD_KEY_STATE_PRESSED };
                    if (press) c.wlr_keyboard_notify_key(&s.vkbd, &ev);
                    ev.time_msec = nowMs();
                    ev.state = c.WL_KEYBOARD_KEY_STATE_RELEASED;
                    if (release) c.wlr_keyboard_notify_key(&s.vkbd, &ev);
                    s.setVirtualMods(s.ipc_mods);
                    return "ok";
                };
            }
        }
        return "error: no key produces that keysym";
    }
};
