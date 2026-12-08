//! A managed xdg toplevel (Window Maker's WWindow): its frame, geometry and
//! window state (shade, maximize), and the actions on it.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const Server = @import("server.zig").Server;
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;
const placement = @import("wm/placement.zig");

pub const MAX_HORIZONTAL = 1 << 0;
pub const MAX_VERTICAL = 1 << 1;
pub const MAX_LEFTHALF = 1 << 2;
pub const MAX_RIGHTHALF = 1 << 3;
pub const MAX_TOPHALF = 1 << 4;
pub const MAX_BOTTOMHALF = 1 << 5;
const MAX_DIRECTIONS = MAX_HORIZONTAL | MAX_VERTICAL | MAX_LEFTHALF | MAX_RIGHTHALF | MAX_TOPHALF | MAX_BOTTOMHALF;

/// MIN_WINDOW_SIZE in wconfig.h.
const MIN_WINDOW_SIZE = 5;

pub const View = struct {
    server: *Server,
    toplevel: *c.struct_wlr_xdg_toplevel,
    /// Positioned at the frame's outer corner (frame_x, frame_y), on the
    /// normal level.
    tree: *c.struct_wlr_scene_tree,
    surface_tree: *c.struct_wlr_scene_tree,
    frame: Frame = undefined,
    client_tag: frame_mod.NodeTag = undefined,
    decoration: ?*c.struct_wlr_xdg_toplevel_decoration_v1 = null,

    frame_x: i32 = 0,
    frame_y: i32 = 0,
    /// wwin->client.width and height: the client size Window Maker manages.
    client_w: i32 = 0,
    client_h: i32 = 0,

    mapped: bool = false,
    /// Ever mapped (placement runs once).
    placed: bool = false,
    focused: bool = false,
    shaded: bool = false,
    /// Placeholder for miniaturize until icons exist: the window is hidden.
    hidden: bool = false,
    maximized: u32 = 0,
    old_geometry: struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 } = .{},

    map: c.struct_wl_listener = .{},
    unmap: c.struct_wl_listener = .{},
    commit: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},
    request_move: c.struct_wl_listener = .{},
    request_resize: c.struct_wl_listener = .{},
    request_maximize: c.struct_wl_listener = .{},
    request_fullscreen: c.struct_wl_listener = .{},
    set_title: c.struct_wl_listener = .{},
    deco_request_mode: c.struct_wl_listener = .{},
    deco_destroy: c.struct_wl_listener = .{},

    pub fn create(server: *Server, toplevel: *c.struct_wlr_xdg_toplevel) !*View {
        const v = try std.heap.c_allocator.create(View);
        errdefer std.heap.c_allocator.destroy(v);
        const tree: *c.struct_wlr_scene_tree = c.wlr_scene_tree_create(server.level(.normal)) orelse return error.OutOfMemory;
        v.* = .{
            .server = server,
            .toplevel = toplevel,
            .tree = tree,
            .surface_tree = undefined,
        };
        try v.frame.init(tree, server.frame_theme);
        v.surface_tree = c.wlr_scene_xdg_surface_create(tree, toplevel.base) orelse return error.OutOfMemory;
        v.client_tag = .{ .frame = &v.frame, .part = .client };
        v.surface_tree.node.data = &v.client_tag;
        toplevel.base.*.data = v.surface_tree;
        c.wlr_scene_node_set_enabled(&tree.node, false);

        const base = toplevel.base;
        const surface = base.*.surface;
        wl.connect(&surface.*.events.map, View, "map", v, onMap);
        wl.connect(&surface.*.events.unmap, View, "unmap", v, onUnmap);
        wl.connect(&surface.*.events.commit, View, "commit", v, onCommit);
        wl.connect(&toplevel.events.destroy, View, "destroy", v, onDestroy);
        wl.connect(&toplevel.events.request_move, View, "request_move", v, onRequestMove);
        wl.connect(&toplevel.events.request_resize, View, "request_resize", v, onRequestResize);
        wl.connect(&toplevel.events.request_maximize, View, "request_maximize", v, onRequestMaximize);
        wl.connect(&toplevel.events.request_fullscreen, View, "request_fullscreen", v, onRequestFullscreen);
        wl.connect(&toplevel.events.set_title, View, "set_title", v, onSetTitle);
        return v;
    }

    pub fn fromFrame(f: *Frame) *View {
        return @fieldParentPtr("frame", f);
    }

    fn bw(v: *const View) i32 {
        return v.server.frame_theme.border_width;
    }

    // ---- xdg-decoration: always server side ----

    pub fn setDecoration(v: *View, deco: *c.struct_wlr_xdg_toplevel_decoration_v1) void {
        v.decoration = deco;
        wl.connect(&deco.events.request_mode, View, "deco_request_mode", v, onDecoRequestMode);
        wl.connect(&deco.events.destroy, View, "deco_destroy", v, onDecoDestroy);
        v.applyDecorationMode();
    }

    fn applyDecorationMode(v: *View) void {
        const deco = v.decoration orelse return;
        if (v.toplevel.base.*.initialized)
            _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(deco, c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    }

    fn onDecoRequestMode(v: *View, _: ?*anyopaque) void {
        v.applyDecorationMode();
    }

    fn onDecoDestroy(v: *View, _: ?*anyopaque) void {
        wl.disconnect(&v.deco_request_mode);
        wl.disconnect(&v.deco_destroy);
        v.decoration = null;
    }

    // ---- surface lifecycle ----

    fn geometry(v: *const View) c.struct_wlr_box {
        return v.toplevel.base.*.geometry;
    }

    fn onCommit(v: *View, _: ?*anyopaque) void {
        const base = v.toplevel.base;
        if (base.*.initial_commit) {
            // Let the client choose its size; force server-side decorations.
            _ = c.wlr_xdg_toplevel_set_size(v.toplevel, 0, 0);
            v.applyDecorationMode();
            return;
        }
        if (!v.mapped) return;
        const geo = v.geometry();
        if (geo.width != v.client_w or geo.height != v.client_h) {
            // The client resized itself, or acknowledged a size we asked for.
            v.client_w = geo.width;
            v.client_h = geo.height;
            v.layoutFrame();
        }
        v.positionSurface();
    }

    fn onMap(v: *View, _: ?*anyopaque) void {
        // map fires before the commit listener sees the size: read it here.
        const geo = v.geometry();
        v.client_w = geo.width;
        v.client_h = geo.height;
        v.frame.setTitle(v.toplevel.title);
        if (!v.placed) {
            const pt = v.server.placeWindow(v, v.client_w, v.client_h);
            v.frame_x = pt.x;
            v.frame_y = pt.y;
            v.placed = true;
        }
        v.mapped = true;
        v.layoutFrame();
        c.wlr_scene_node_set_position(&v.tree.node, v.frame_x, v.frame_y);
        c.wlr_scene_node_set_enabled(&v.tree.node, true);
        v.server.viewMapped(v);
    }

    fn onUnmap(v: *View, _: ?*anyopaque) void {
        v.mapped = false;
        c.wlr_scene_node_set_enabled(&v.tree.node, false);
        v.server.viewUnmapped(v);
    }

    fn onDestroy(v: *View, _: ?*anyopaque) void {
        v.server.viewDestroyed(v);
        inline for (.{ "map", "unmap", "commit", "destroy", "request_move", "request_resize", "request_maximize", "request_fullscreen", "set_title", "deco_request_mode", "deco_destroy" }) |f|
            wl.disconnect(&@field(v, f));
        v.frame.deinit();
        c.wlr_scene_node_destroy(&v.tree.node);
        std.heap.c_allocator.destroy(v);
    }

    fn onSetTitle(v: *View, _: ?*anyopaque) void {
        v.frame.setTitle(v.toplevel.title);
    }

    fn onRequestMove(v: *View, _: ?*anyopaque) void {
        // The grab ends on any button release.
        v.server.beginMove(v, 0);
    }

    fn onRequestResize(v: *View, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xdg_toplevel_resize_event = @ptrCast(@alignCast(data));
        v.server.beginResize(v, ev.edges, 0);
    }

    fn onRequestMaximize(v: *View, _: ?*anyopaque) void {
        if (!v.toplevel.base.*.initialized) return;
        // Like _NET_WM_STATE maximize requests: both directions.
        if (v.toplevel.requested.maximized) {
            if (v.maximized == 0) v.maximize(MAX_VERTICAL | MAX_HORIZONTAL);
        } else v.unmaximize();
        _ = c.wlr_xdg_surface_schedule_configure(v.toplevel.base);
    }

    fn onRequestFullscreen(v: *View, _: ?*anyopaque) void {
        if (v.toplevel.base.*.initialized) _ = c.wlr_xdg_surface_schedule_configure(v.toplevel.base);
    }

    // ---- geometry ----

    /// Sizes the frame core for the client (or the shaded titlebar) and puts
    /// the client surface below the titlebar.
    fn layoutFrame(v: *View) void {
        const f = &v.frame;
        const h = if (v.shaded) f.top_width - 1 else f.top_width + v.client_h + f.bottom_width;
        f.configure(v.client_w, h);
        c.wlr_scene_node_set_enabled(&v.surface_tree.node, !v.shaded);
        v.positionSurface();
    }

    fn positionSurface(v: *View) void {
        const geo = v.geometry();
        c.wlr_scene_node_set_position(&v.surface_tree.node, v.bw() - geo.x, v.bw() + v.frame.top_width - geo.y);
    }

    /// The whole frame, border included, in layout coordinates.
    pub fn frameBox(v: *const View) c.struct_wlr_box {
        return .{
            .x = v.frame_x,
            .y = v.frame_y,
            .width = v.frame.width + 2 * v.bw(),
            .height = v.frame.height + 2 * v.bw(),
        };
    }

    pub fn moveTo(v: *View, x: i32, y: i32) void {
        v.frame_x = x;
        v.frame_y = y;
        c.wlr_scene_node_set_position(&v.tree.node, x, y);
    }

    /// wWindowConfigure: moves the frame to (x, y) and asks the client for
    /// width x height. The frame follows the size the client commits.
    pub fn configure(v: *View, x: i32, y: i32, width_: i32, height_: i32) void {
        var width = width_;
        var height = height_;
        const resize = width != v.client_w or height != v.client_h;
        if (resize) {
            if (width < MIN_WINDOW_SIZE) width = MIN_WINDOW_SIZE;
            if (height < MIN_WINDOW_SIZE) height = MIN_WINDOW_SIZE;
            if (v.shaded) {
                v.old_geometry.height = height;
            }
            _ = c.wlr_xdg_toplevel_set_size(v.toplevel, width, height);
        }
        v.moveTo(x, y);
    }

    // ---- actions (actions.c) ----

    pub fn setFocused(v: *View, focused: bool) void {
        v.focused = focused;
        v.frame.setState(if (focused) .focused else .unfocused);
        _ = c.wlr_xdg_toplevel_set_activated(v.toplevel, focused);
    }

    pub fn raise(v: *View) void {
        c.wlr_scene_node_raise_to_top(&v.tree.node);
    }

    pub fn lower(v: *View) void {
        c.wlr_scene_node_lower_to_bottom(&v.tree.node);
    }

    /// WM_DELETE_WINDOW.
    pub fn close(v: *View) void {
        c.wlr_xdg_toplevel_send_close(v.toplevel);
    }

    /// wClientKill: disconnects the client.
    pub fn kill(v: *View) void {
        c.wl_client_destroy(c.wl_resource_get_client(v.toplevel.resource));
    }

    /// wIconifyWindow, until miniwindows exist: hides the window.
    pub fn iconify(v: *View) void {
        if (v.hidden) return;
        v.hidden = true;
        c.wlr_scene_node_set_enabled(&v.tree.node, false);
        v.server.viewHidden(v);
    }

    /// wShadeWindow.
    pub fn shade(v: *View) void {
        if (v.shaded) return;
        v.shaded = true;
        v.layoutFrame();
    }

    /// wUnshadeWindow.
    pub fn unshade(v: *View) void {
        if (!v.shaded) return;
        v.shaded = false;
        v.layoutFrame();
        if (v.focused) v.server.focusView(v);
    }

    fn saveOldGeometry(v: *View) void {
        v.old_geometry = .{ .x = v.frame_x, .y = v.frame_y, .width = v.client_w, .height = v.client_h };
    }

    /// wMaximizeWindow for the direction flags this port supports
    /// (horizontal, vertical and the halves).
    pub fn maximize(v: *View, directions_: u32) void {
        const area = v.server.usableArea();
        const adj: i32 = 2 * v.bw();
        if (v.maximized == 0) v.saveOldGeometry();
        const directions = directions_ & MAX_DIRECTIONS;
        const half_w = @divTrunc(area.x2 - area.x1, 2);
        const half_h = @divTrunc(area.y2 - area.y1, 2);

        if (v.shaded) v.unshade();

        const og = v.old_geometry;
        var new_w: i32 = 0;
        var new_h: i32 = 0;
        var new_x: i32 = 0;
        var new_y: i32 = 0;
        // Core height, as wMaximizeWindow reads frame->core->height.
        const core_h = v.frame.top_width + v.client_h + v.frame.bottom_width;
        if (directions & (MAX_HORIZONTAL | MAX_LEFTHALF | MAX_RIGHTHALF) == 0) {
            new_w = if (og.width != 0) og.width else v.frame.width;
            new_x = if (og.x != 0) og.x else v.frame_x;
        }
        if (directions & (MAX_VERTICAL | MAX_TOPHALF | MAX_BOTTOMHALF) == 0) {
            new_h = if (og.height != 0) og.height else core_h;
            new_y = if (og.y != 0) og.y else v.frame_y;
        }
        if (directions & MAX_LEFTHALF != 0) {
            new_w = half_w - adj;
            new_x = area.x1;
        } else if (directions & MAX_RIGHTHALF != 0) {
            new_w = half_w - adj;
            new_x = area.x1 + half_w;
        }
        if (directions & MAX_TOPHALF != 0) {
            new_h = half_h - adj;
            new_y = area.y1;
        } else if (directions & MAX_BOTTOMHALF != 0) {
            new_h = half_h - adj;
            new_y = area.y1 + half_h;
        }
        if (directions & MAX_HORIZONTAL != 0) {
            new_w = area.x2 - area.x1 - adj;
            new_x = area.x1;
        }
        if (directions & MAX_VERTICAL != 0) {
            new_h = area.y2 - area.y1 - adj;
            new_y = area.y1;
        }
        if (directions != MAX_HORIZONTAL)
            new_h -= v.frame.top_width + v.frame.bottom_width;

        v.maximized = directions;
        // wWindowCropSize without size hints.
        new_w = @min(new_w, area.x2 - area.x1);
        new_h = @min(new_h, area.y2 - area.y1);
        _ = c.wlr_xdg_toplevel_set_maximized(v.toplevel, directions & (MAX_HORIZONTAL | MAX_VERTICAL) == MAX_HORIZONTAL | MAX_VERTICAL);
        v.configure(new_x, new_y, new_w, new_h);
    }

    /// wUnmaximizeWindow.
    pub fn unmaximize(v: *View) void {
        if (v.maximized == 0) return;
        if (v.shaded) v.unshade();
        const og = v.old_geometry;
        const x = if (og.x != 0 or og.width != 0) og.x else v.frame_x;
        const y = if (og.y != 0 or og.height != 0) og.y else v.frame_y;
        const w = if (og.width != 0) og.width else v.client_w;
        const h = if (og.height != 0) og.height else v.client_h;
        v.maximized = 0;
        _ = c.wlr_xdg_toplevel_set_maximized(v.toplevel, false);
        v.configure(x, y, w, h);
    }

    /// The titlebar double-click and maximize-key toggle:
    /// `ndir = dir ^ maximized`, then maximize or unmaximize.
    pub fn toggleMaximize(v: *View, dir: u32) void {
        const ndir = dir ^ v.maximized;
        if (ndir != 0) v.maximize(ndir) else v.unmaximize();
    }

    /// The window as other windows' placement sees it.
    pub fn placementInfo(v: *const View) placement.Other {
        return .{
            .x = v.frame_x,
            .y = v.frame_y,
            .width = v.frame.width,
            .height = v.frame.height,
            .visible = (v.mapped and !v.shaded and !v.hidden) or (v.shaded and !v.hidden),
        };
    }
};
