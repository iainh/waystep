//! X dockapps: windows that map withdrawn (WM_HINTS initial_state
//! WithdrawnState, or the class "DockApp"). wManageWindow gives them an
//! application whose icon shows their WM_HINTS icon window
//! (set_dockapp_in_icon), on the tile in the icon yard or in the Dock,
//! Clip or a drawer.
//!
//! As in Window Maker, the icon window is reparented into an X window
//! the size of the tile (the icon's core window), so the X window tree
//! matches. Rootless XWayland draws only top-level windows, so that tile
//! window is an override-redirect window of waystep's own, moved in X to
//! where the tile is; its surface is drawn just above the tile, showing
//! only the icon window (waystep draws the tile itself). Wayland clients
//! have no equivalent.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const xwayland = @import("xwayland.zig");
const XWayland = xwayland.XWayland;
const XView = xwayland.XView;
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const Application = icons_mod.Application;
const iconyard = @import("wm/iconyard.zig");

const gpa = @import("alloc.zig").gpa;

const ButtonPressMask: u32 = 1 << 2;

pub const DockApp = struct {
    xw: *XWayland,
    /// The application's main window (the window group, else
    /// WM_CLIENT_LEADER).
    main_window: c.xcb_window_t,
    /// WM_HINTS icon_window, 0 without IconWindowHint.
    icon_window: c.xcb_window_t = 0,
    app: ?*Application = null,
    /// The tile showing the icon window, after setIcon.
    ai: ?*AppIcon = null,
    /// The icon window's offset in the tile.
    dx: i32 = 0,
    dy: i32 = 0,
    /// The icon window's size.
    w: u32 = 0,
    h: u32 = 0,
    /// The tile's X window (icon->core->window), the icon window's
    /// parent while a tile shows it; 0 before the first setIcon.
    tile_window: c.xcb_window_t = 0,
    /// Whether the tile window is mapped in X (it follows the tile, as
    /// XMapWindow and XUnmapWindow of the icon's core window do).
    tile_mapped: bool = false,
    /// The icon window was unmapped inside the tile (see setIcon), so the
    /// tile shows nothing of it.
    icon_unmapped: bool = false,
    /// The tile window's position in X, as last configured.
    x_root: i32 = std.math.minInt(i32),
    y_root: i32 = std.math.minInt(i32),
    /// wHackedGrabButton(Button1, MOD_MASK): the icon window takes button
    /// presses, so the tile grabs Mod+Button1.
    grab: bool = false,
    /// The icon window's XView.
    xv: ?*XView = null,
    /// The tile window's XView and surface tree, while it is mapped.
    tile_xv: ?*XView = null,
    tree: ?*scene.Tree = null,

    fn icons(d: *const DockApp) *Icons {
        return &d.xw.server.icons;
    }

    /// set_dockapp_in_icon: reparents the icon window into the tile,
    /// centred and without a border, maps it and adds it to the save set.
    pub fn setIcon(d: *DockApp, ai: *AppIcon) void {
        if (d.icon_window == 0) return;
        const xc = d.xw.conn() orelse return;
        d.ai = ai;
        ai.icon.dockapp = d;
        d.w = 0;
        d.h = 0;
        if (c.xcb_get_geometry_reply(xc, c.xcb_get_geometry(xc, d.icon_window), null)) |g| {
            defer c.free(g);
            d.w = g.*.width;
            d.h = g.*.height;
        }
        const size: u32 = @intCast(d.icons().iconSize());
        d.dx = centre(size, d.w);
        d.dy = centre(size, d.h);
        d.x_root = std.math.minInt(i32);
        if (d.tile_window == 0) d.createTileWindow(xc, size);
        d.sync();
        const bw = [_]u32{0};
        _ = c.xcb_configure_window(xc, d.icon_window, c.XCB_CONFIG_WINDOW_BORDER_WIDTH, &bw);
        _ = c.xcb_reparent_window(xc, d.icon_window, d.tile_window, @intCast(d.dx), @intCast(d.dy));
        _ = c.xcb_map_window(xc, d.icon_window);
        _ = c.xcb_change_save_set(xc, c.XCB_SET_MODE_INSERT, d.icon_window);
        d.icon_unmapped = false;
        // An icon window the client mapped before its main window was
        // managed as a window. The reparent unmaps it, and Window Maker
        // unmanages it as a reparented window, which unmaps it again in
        // the tile: the tile stays empty.
        if (d.xv) |xv| if (xv.view != null) {
            xv.unmanage();
            _ = c.xcb_unmap_window(xc, d.icon_window);
            d.icon_unmapped = true;
        };
        d.grab = selectsButtonPress(xc, d.icon_window);
        _ = c.xcb_flush(xc);
        d.setClip();
        Icons.syncDockApp(ai);
    }

    /// The tile's core window: override-redirect, as big as an icon.
    fn createTileWindow(d: *DockApp, xc: *c.xcb_connection_t, size: u32) void {
        const screen = c.xcb_setup_roots_iterator(c.xcb_get_setup(xc)).data;
        d.tile_window = c.xcb_generate_id(xc);
        const values = [_]u32{ screen.*.black_pixel, 1 };
        _ = c.xcb_create_window(xc, c.XCB_COPY_FROM_PARENT, d.tile_window, d.xw.root, 0, 0, @intCast(size), @intCast(size), 0, c.XCB_WINDOW_CLASS_INPUT_OUTPUT, c.XCB_COPY_FROM_PARENT, c.XCB_CW_BACK_PIXEL | c.XCB_CW_OVERRIDE_REDIRECT, &values);
        d.tile_mapped = false;
    }

    /// The tile lost the icon window (icon_win = None): stop drawing it;
    /// an undocked tile goes away, and wIconDestroy unmaps the icon
    /// window and reparents it back to the root.
    pub fn releaseIcon(d: *DockApp) void {
        const ai = d.ai orelse return;
        d.ai = null;
        ai.icon.dockapp = null;
        d.dropTree();
        if (!ai.docked) if (d.xw.conn()) |xc| {
            _ = c.xcb_unmap_window(xc, d.icon_window);
            _ = c.xcb_reparent_window(xc, d.icon_window, d.xw.root, 0, 0);
            _ = c.xcb_flush(xc);
        };
        Icons.syncDockApp(ai);
    }

    /// The application ended: the tile window goes, without taking an
    /// icon window that still exists with it.
    fn destroyTileWindow(d: *DockApp) void {
        if (d.tile_window == 0) return;
        const xc = d.xw.conn() orelse return;
        if (c.xcb_query_tree_reply(xc, c.xcb_query_tree(xc, d.icon_window), null)) |t| {
            defer c.free(t);
            if (t.*.parent == d.tile_window) _ = c.xcb_reparent_window(xc, d.icon_window, d.xw.root, 0, 0);
        }
        _ = c.xcb_destroy_window(xc, d.tile_window);
        _ = c.xcb_flush(xc);
        d.tile_window = 0;
    }

    /// The tile window shows only the icon window: X clips that to the
    /// tile, waystep draws the rest of the tile.
    fn setClip(d: *DockApp) void {
        const t = d.tree orelse return;
        const size = d.icons().iconSize();
        const x0 = std.math.clamp(d.dx, 0, size);
        const y0 = std.math.clamp(d.dy, 0, size);
        const x1 = std.math.clamp(d.dx + @as(i32, @intCast(d.w)), 0, size);
        const y1 = std.math.clamp(d.dy + @as(i32, @intCast(d.h)), 0, size);
        var clip: c.struct_wlr_box = .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
        t.node().setSurfaceClip(&clip);
    }

    fn dropTree(d: *DockApp) void {
        const t = d.tree orelse return;
        d.tree = null;
        t.node().destroy();
    }

    /// Keeps the tile window's drawing just above the tile and its X
    /// position where the tile is.
    pub fn sync(d: *DockApp) void {
        const ai = d.ai orelse return;
        const tile = ai.icon.buf.node();
        const x = ai.icon.x;
        const y = ai.icon.y;
        if (d.tree) |t| {
            const n = t.node();
            if (n.parent() != tile.parent()) n.reparent(tile.parent().?);
            n.setPosition(x, y);
            n.placeAbove(tile);
            n.setEnabled(ai.icon.mapped and !d.icon_unmapped);
        }
        const xc = d.xw.conn() orelse return;
        if (x != d.x_root or y != d.y_root) {
            d.x_root = x;
            d.y_root = y;
            const v = [_]u32{ @bitCast(clamp16(x)), @bitCast(clamp16(y)) };
            _ = c.xcb_configure_window(xc, d.tile_window, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y, &v);
        }
        if (d.tile_mapped != ai.icon.mapped) {
            d.tile_mapped = ai.icon.mapped;
            _ = if (d.tile_mapped) c.xcb_map_window(xc, d.tile_window) else c.xcb_unmap_window(xc, d.tile_window);
        }
        _ = c.xcb_flush(xc);
    }

    /// Whether Window Maker gets a press on the icon window: Mod+Button1
    /// through its grab, or any press the icon window does not select,
    /// which X propagates to the tile.
    pub fn wmTakesPress(d: *DockApp, xb: u32, mods: u32, mod_mask: u32) bool {
        if (d.grab and xb == 1 and mods == mod_mask) return true;
        const xc = d.xw.conn() orelse return true;
        return !selectsButtonPress(xc, d.icon_window);
    }

    /// GetCommandForWindow: WM_COMMAND, joined as wtokenjoin does.
    pub fn command(d: *const DockApp) ?[]u8 {
        return windowCommand(d.xw, d.main_window);
    }

    /// GetCommandForWindow for any X window.
    pub fn windowCommand(xw: *XWayland, window: c.xcb_window_t) ?[]u8 {
        const xc = xw.conn() orelse return null;
        const ck = c.xcb_get_property(xc, 0, window, c.XCB_ATOM_WM_COMMAND, c.XCB_ATOM_STRING, 0, 16384);
        const r = c.xcb_get_property_reply(xc, ck, null) orelse return null;
        defer c.free(r);
        if (r.*.format != 8 or r.*.type == 0) return null;
        const n: usize = @intCast(c.xcb_get_property_value_length(r));
        const p: [*]const u8 = @ptrCast(c.xcb_get_property_value(r));
        return joinCommand(p[0..n]);
    }

    /// wClientKill.
    pub fn kill(d: *const DockApp) void {
        const xc = d.xw.conn() orelse return;
        _ = c.xcb_kill_client(xc, d.main_window);
        _ = c.xcb_flush(xc);
    }

    /// Whether a scene node is part of the icon window's drawing.
    pub fn owns(d: *const DockApp, node: *scene.Node) bool {
        const t = d.tree orelse return false;
        var n: ?*scene.Node = node;
        while (n) |x| {
            if (x == t.node()) return true;
            n = if (x.parent()) |p| p.node() else null;
        }
        return false;
    }
};

/// (icon_size - w) / 2 in unsigned arithmetic, as XReparentWindow's
/// INT16 gets it.
fn centre(size: u32, w: u32) i32 {
    const v: u32 = (size -% w) / 2;
    return @as(i16, @truncate(@as(i32, @bitCast(v))));
}

fn clamp16(n: i32) i32 {
    return std.math.clamp(n, std.math.minInt(i16), std.math.maxInt(i16));
}

/// XGetWindowAttributes' all_event_masks & ButtonPressMask.
fn selectsButtonPress(xc: *c.xcb_connection_t, w: c.xcb_window_t) bool {
    const r = c.xcb_get_window_attributes_reply(xc, c.xcb_get_window_attributes(xc, w), null) orelse return false;
    defer c.free(r);
    return r.*.all_event_masks & ButtonPressMask != 0;
}

/// XGetCommand's split of WM_COMMAND at its NULs, then wtokenjoin. Null
/// when the command is empty.
fn joinCommand(data: []const u8) ?[]u8 {
    var bytes = data;
    if (bytes.len > 0 and bytes[bytes.len - 1] == 0) bytes = bytes[0 .. bytes.len - 1];
    if (bytes.len == 0) return null;
    var words: std.ArrayList([]const u8) = .empty;
    defer words.deinit(gpa);
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |w| words.append(gpa, w) catch return null;
    const cmd = iconyard.tokenJoin(gpa, words.items) catch return null;
    if (cmd.len == 0) {
        gpa.free(cmd);
        return null;
    }
    return cmd;
}

// ---- lifecycle ----

fn find(xw: *XWayland, main_window: c.xcb_window_t) ?*DockApp {
    for (xw.dockapps.items) |d| if (d.main_window == main_window) return d;
    return null;
}

fn forTileWindow(xw: *XWayland, w: c.xcb_window_t) ?*DockApp {
    if (w == 0) return null;
    for (xw.dockapps.items) |d| if (d.tile_window == w) return d;
    return null;
}

fn forIconWindow(xw: *XWayland, w: c.xcb_window_t) ?*DockApp {
    if (w == 0) return null;
    for (xw.dockapps.items) |d| if (d.icon_window == w) return d;
    return null;
}

/// Whether a window is the icon window of a dockapp.
pub fn isIconWindow(xw: *XWayland, w: c.xcb_window_t) bool {
    return forIconWindow(xw, w) != null;
}

/// The wApplicationCreate a withdrawn window gets in wManageWindow.
pub fn manage(xw: *XWayland, main_window: c.xcb_window_t) void {
    if (main_window == 0 or main_window == xw.root) return;
    const xc = xw.conn() orelse return;
    // Check that the window is valid.
    const g = c.xcb_get_geometry_reply(xc, c.xcb_get_geometry(xc, main_window), null) orelse return;
    c.free(g);
    if (find(xw, main_window)) |d| {
        if (d.app) |a| a.refcount += 1;
        return;
    }
    if (xw.server.icons.appForWindow(main_window)) |a| {
        a.refcount += 1;
        return;
    }
    // makeMainWindow: its WM_HINTS and WM_CLASS.
    const d = gpa.create(DockApp) catch return;
    d.* = .{ .xw = xw, .main_window = main_window };
    xw.dockapps.append(gpa, d) catch {
        gpa.destroy(d);
        return;
    };
    const wh_ck = c.xcb_icccm_get_wm_hints(xc, main_window);
    const class_ck = c.xcb_icccm_get_wm_class(xc, main_window);
    var wh: c.xcb_icccm_wm_hints_t = undefined;
    if (c.xcb_icccm_get_wm_hints_reply(xc, wh_ck, &wh, null) != 0 and wh.flags & c.XCB_ICCCM_WM_HINT_ICON_WINDOW != 0)
        d.icon_window = wh.icon_window;
    var instance: ?[]const u8 = null;
    var class: ?[]const u8 = null;
    var cr: c.xcb_icccm_get_wm_class_reply_t = undefined;
    const have_class = c.xcb_icccm_get_wm_class_reply(xc, class_ck, &cr, null) != 0;
    defer if (have_class) c.xcb_icccm_get_wm_class_reply_wipe(&cr);
    if (have_class) {
        instance = std.mem.span(cr.instance_name);
        class = std.mem.span(cr.class_name);
    }
    for (xw.xviews.items) |xv| if (xv.xs.window_id == d.icon_window) {
        d.xv = xv;
    };
    xw.server.icons.dockAppStarted(d, instance, class);
}

/// A surface was mapped: the tile window's is drawn on the tile; an icon
/// window's (before it is reparented) is not drawn. Returns whether the
/// window is one of a dockapp's.
pub fn surfaceMapped(xv: *XView) bool {
    if (forIconWindow(xv.xw, xv.xs.window_id)) |d| {
        d.xv = xv;
        return true;
    }
    const d = forTileWindow(xv.xw, xv.xs.window_id) orelse return false;
    d.tile_xv = xv;
    if (d.tree != null) return true;
    const ai = d.ai orelse return true;
    const surf = xv.xs.surface orelse return true;
    d.tree = scene.subsurfaceTree(ai.icon.buf.node().parent().?, surf) orelse return true;
    d.setClip();
    d.sync();
    return true;
}

/// A surface went away. Returns whether the window is one of a
/// dockapp's.
pub fn surfaceUnmapped(xv: *XView) bool {
    if (forIconWindow(xv.xw, xv.xs.window_id) != null) return true;
    const d = forTileWindow(xv.xw, xv.xs.window_id) orelse return false;
    d.dropTree();
    return true;
}

/// The icon window asked to be configured: it keeps its place on the
/// tile. Returns whether it is an icon window.
pub fn configureRequest(xv: *XView, w: u16, h: u16) bool {
    const d = forIconWindow(xv.xw, xv.xs.window_id) orelse return false;
    c.wlr_xwayland_surface_configure(xv.xs, @intCast(clamp16(d.x_root)), @intCast(clamp16(d.y_root)), w, h);
    return true;
}

/// handleDestroyNotify: a destroyed main window ends its application; a
/// destroyed icon window stops being drawn.
pub fn destroyed(xv: *XView) void {
    const xw = xv.xw;
    const w = xv.xs.window_id;
    // Several dockapps may name the same icon window: none keeps it.
    for (xw.dockapps.items) |d| {
        if (d.xv == xv) d.xv = null;
        if (d.tile_xv == xv) d.tile_xv = null;
    }
    if (forTileWindow(xw, w)) |d| d.dropTree();
    const d = find(xw, w) orelse return;
    if (d.app) |a| {
        d.app = null;
        a.dockapp = null;
        // The dockapp's references go, however many windows it withdrew.
        // An ordinary window of its group, such as its preferences
        // window, keeps the application.
        var held: u32 = 0;
        for (xw.server.views.items) |v| {
            if (v.iconic.app == a) held += 1;
        }
        a.refcount = held;
        if (held == 0) xw.server.icons.destroyApplication(a);
    }
    d.releaseIcon();
    d.destroyTileWindow();
    for (xw.dockapps.items, 0..) |x, i| if (x == d) {
        _ = xw.dockapps.swapRemove(i);
        break;
    };
    gpa.destroy(d);
}

/// Frees what is left at shutdown, after XWayland went away.
pub fn deinit(xw: *XWayland) void {
    for (xw.dockapps.items) |d| {
        if (d.ai) |ai| ai.icon.dockapp = null;
        if (d.app) |a| a.dockapp = null;
        gpa.destroy(d);
    }
    xw.dockapps.deinit(gpa);
}

test "centre keeps Window Maker's unsigned arithmetic" {
    try std.testing.expectEqual(@as(i32, 0), centre(64, 64));
    try std.testing.expectEqual(@as(i32, 8), centre(64, 48));
    try std.testing.expectEqual(@as(i32, 3), centre(64, 57));
    try std.testing.expectEqual(@as(i32, -8), centre(64, 80));
}

test "joinCommand splits WM_COMMAND and quotes words with spaces" {
    const cmd = joinCommand("xdockapp\x00-c\x00ff0000\x00a b\x00").?;
    defer gpa.free(cmd);
    try std.testing.expectEqualStrings("xdockapp -c ff0000 \"a b\"", cmd);
    try std.testing.expect(joinCommand("\x00") == null);
}
