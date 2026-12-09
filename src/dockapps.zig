//! X dockapps: windows that map withdrawn (WM_HINTS initial_state
//! WithdrawnState, or the class "DockApp"). wManageWindow gives them an
//! application whose icon shows their WM_HINTS icon window
//! (set_dockapp_in_icon), on the tile in the icon yard or in the Dock,
//! Clip or a drawer.
//!
//! Rootless XWayland draws only top-level windows, so the icon window
//! cannot be reparented into the tile: it stays a child of the root, is
//! moved in X to where the tile shows it, and its surface is drawn just
//! above the tile, clipped to it. Wayland clients have no equivalent.

const std = @import("std");
const c = @import("c");
const xwayland = @import("xwayland.zig");
const XWayland = xwayland.XWayland;
const XView = xwayland.XView;
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const Application = icons_mod.Application;
const iconyard = @import("wm/iconyard.zig");

const gpa = std.heap.c_allocator;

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
    /// The icon window's position in X, as last configured.
    x_root: i32 = std.math.minInt(i32),
    y_root: i32 = std.math.minInt(i32),
    /// wHackedGrabButton(Button1, MOD_MASK): the icon window takes button
    /// presses, so the tile grabs Mod+Button1.
    grab: bool = false,
    /// The icon window's XView and surface tree, while it is mapped.
    xv: ?*XView = null,
    tree: ?*c.struct_wlr_scene_tree = null,

    fn icons(d: *const DockApp) *Icons {
        return &d.xw.server.icons;
    }

    /// set_dockapp_in_icon: centres the icon window in the tile, without
    /// a border, and maps it.
    pub fn setIcon(d: *DockApp, ai: *AppIcon) void {
        if (d.icon_window == 0) return;
        const xc = d.xw.conn() orelse return;
        d.ai = ai;
        ai.icon.dockapp = d;
        var w: u32 = 0;
        var h: u32 = 0;
        if (c.xcb_get_geometry_reply(xc, c.xcb_get_geometry(xc, d.icon_window), null)) |g| {
            defer c.free(g);
            w = g.*.width;
            h = g.*.height;
        }
        const size: u32 = @intCast(d.icons().iconSize());
        d.dx = centre(size, w);
        d.dy = centre(size, h);
        const bw = [_]u32{0};
        _ = c.xcb_configure_window(xc, d.icon_window, c.XCB_CONFIG_WINDOW_BORDER_WIDTH, &bw);
        d.x_root = std.math.minInt(i32);
        d.sync();
        _ = c.xcb_map_window(xc, d.icon_window);
        d.grab = selectsButtonPress(xc, d.icon_window);
        _ = c.xcb_flush(xc);
    }

    /// The tile lost the icon window (icon_win = None): stop drawing it;
    /// an undocked tile goes away and unmaps it, as wIconDestroy does.
    pub fn releaseIcon(d: *DockApp) void {
        const ai = d.ai orelse return;
        d.ai = null;
        ai.icon.dockapp = null;
        d.dropTree();
        if (!ai.docked) if (d.xw.conn()) |xc| {
            _ = c.xcb_unmap_window(xc, d.icon_window);
            _ = c.xcb_flush(xc);
        };
    }

    fn dropTree(d: *DockApp) void {
        const t = d.tree orelse return;
        d.tree = null;
        c.wlr_scene_node_destroy(&t.*.node);
    }

    /// Keeps the icon window's drawing just above its tile and its X
    /// position where the tile shows it.
    pub fn sync(d: *DockApp) void {
        const ai = d.ai orelse return;
        const tile = &ai.icon.buf.node;
        const x = ai.icon.x + d.dx;
        const y = ai.icon.y + d.dy;
        if (d.tree) |t| {
            const n = &t.*.node;
            if (n.parent != tile.parent) c.wlr_scene_node_reparent(n, tile.parent);
            c.wlr_scene_node_set_position(n, x, y);
            c.wlr_scene_node_place_above(n, tile);
            c.wlr_scene_node_set_enabled(n, ai.icon.mapped);
        }
        if (x == d.x_root and y == d.y_root) return;
        d.x_root = x;
        d.y_root = y;
        const xc = d.xw.conn() orelse return;
        const v = [_]u32{ @bitCast(clamp16(x)), @bitCast(clamp16(y)) };
        _ = c.xcb_configure_window(xc, d.icon_window, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y, &v);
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
    pub fn owns(d: *const DockApp, node: *c.struct_wlr_scene_node) bool {
        const t = d.tree orelse return false;
        var n: ?*c.struct_wlr_scene_node = node;
        while (n) |x| {
            if (x == &t.*.node) return true;
            n = if (x.parent) |p| &p.*.node else null;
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
    xw.server.icons.dockAppStarted(d, instance, class);
    // The icon window may already have a surface.
    for (xw.xviews.items) |xv| if (xv.xs.window_id == d.icon_window and xv.surface_mapped) {
        _ = surfaceMapped(xv);
    };
}

/// The icon window's surface was mapped: draw it on the tile. Returns
/// whether the window is an icon window.
pub fn surfaceMapped(xv: *XView) bool {
    const d = forIconWindow(xv.xw, xv.xs.window_id) orelse return false;
    d.xv = xv;
    if (d.tree != null) return true;
    const ai = d.ai orelse return true;
    const surf = xv.xs.surface orelse return true;
    const tree = c.wlr_scene_subsurface_tree_create(ai.icon.buf.node.parent, surf) orelse return true;
    d.tree = tree;
    const size = d.icons().iconSize();
    // The tile clips its child window.
    var clip: c.struct_wlr_box = .{ .x = -d.dx, .y = -d.dy, .width = size, .height = size };
    c.wlr_scene_subsurface_tree_set_clip(&tree.*.node, &clip);
    d.sync();
    return true;
}

/// The icon window's surface went away. Returns whether it is an icon
/// window.
pub fn surfaceUnmapped(xv: *XView) bool {
    const d = forIconWindow(xv.xw, xv.xs.window_id) orelse return false;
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
    if (forIconWindow(xw, w)) |d| {
        if (d.xv == xv) d.xv = null;
        d.dropTree();
    }
    const d = find(xw, w) orelse return;
    if (d.app) |a| {
        a.refcount = 0;
        xw.server.icons.destroyApplication(a);
    }
    d.releaseIcon();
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
