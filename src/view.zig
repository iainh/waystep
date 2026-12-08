//! A managed xdg toplevel (Window Maker's WWindow): its frame, geometry and
//! window state (shade, maximize), and the actions on it.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const Server = @import("server.zig").Server;
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;
const placement = @import("wm/placement.zig");
const maximize_mod = @import("wm/maximize.zig");
const moveres = @import("wm/moveres.zig");
const wattr = @import("config/defaults.zig").window_attributes;
const Level = @import("server.zig").Level;

const Max = maximize_mod.Max;
pub const MAX_HORIZONTAL = Max.horizontal;
pub const MAX_VERTICAL = Max.vertical;
pub const MAX_LEFTHALF = Max.lefthalf;
pub const MAX_RIGHTHALF = Max.righthalf;
pub const MAX_TOPHALF = Max.tophalf;
pub const MAX_BOTTOMHALF = Max.bottomhalf;
pub const MAX_MAXIMUS = Max.maximus;
pub const MAX_CENTRAL = Max.central;
pub const MAX_KEYBOARD = Max.keyboard;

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
    /// flags.maximized, old_geometry and the rest of the maximize state.
    max: maximize_mod.State = .{},
    fullscreen: bool = false,
    /// bfs_geometry: the frame position and client size before fullscreen.
    bfs: moveres.Rect = .{},
    /// The stacking level (ChangeStackingLevel).
    level: Level = .normal,
    /// flags.selected.
    selected: bool = false,
    /// frame->workspace (0-based).
    workspace: u32 = 0,
    /// Unmapped because its workspace is not the current one.
    ws_hidden: bool = false,
    /// The serial of the last size asked for; commits before the client
    /// acknowledges it still have the old size.
    pending_serial: ?u32 = null,
    /// flags.omnipresent: shown on every workspace.
    omnipresent: bool = false,
    /// The WMWindowAttributes the window got when first mapped
    /// (WFLAGP: Wayland clients have no hints that override them).
    attributes: wattr.Set = .empty,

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
        try v.frame.init(tree, &server.style);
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
        return v.frame.borderWidth();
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
        if (v.pending_serial) |ps| {
            if (@as(i32, @bitCast(base.*.current.configure_serial -% ps)) < 0) {
                v.positionSurface();
                return;
            }
            v.pending_serial = null;
        }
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
        if (!v.placed) v.applyAttributes();
        v.mapped = true;
        v.layoutFrame();
        if (!v.placed) {
            v.placed = true;
            // wManageWindow puts new windows on the current workspace.
            v.server.workspaces.adoptView(v);
            // Manual placement shows the window once the user placed it.
            if (v.server.interact.beginPlace(v)) return;
            const pt = v.server.placeWindow(v, v.client_w, v.client_h);
            v.frame_x = pt.x;
            v.frame_y = pt.y;
        }
        v.show();
    }

    /// Shows a mapped window at its frame position.
    pub fn show(v: *View) void {
        v.ws_hidden = v.workspace != v.server.workspaces.current and !v.omnipresent;
        c.wlr_scene_node_set_position(&v.tree.node, v.frame_x, v.frame_y);
        c.wlr_scene_node_set_enabled(&v.tree.node, v.isVisible());
        v.server.viewMapped(v);
    }

    /// Mapped, on the current workspace (or omnipresent) and not iconified:
    /// what Window Maker's flags.mapped means.
    pub fn isVisible(v: *const View) bool {
        return v.mapped and !v.ws_hidden and !v.hidden;
    }

    /// wWindowUnmap and wWindowMap for workspace changes. Focus is left to
    /// the caller, as wWorkspaceForceChange ignores focus events meanwhile.
    pub fn setWorkspaceHidden(v: *View, hidden: bool) void {
        v.ws_hidden = hidden;
        c.wlr_scene_node_set_enabled(&v.tree.node, v.isVisible());
        if (hidden) v.server.viewLeftWorkspace(v);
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
        if (v.mapped) v.server.interact.clientMove(v);
    }

    fn onRequestResize(v: *View, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xdg_toplevel_resize_event = @ptrCast(@alignCast(data));
        if (v.mapped) v.server.interact.clientResize(v, ev.edges);
    }

    fn onRequestMaximize(v: *View, _: ?*anyopaque) void {
        if (!v.toplevel.base.*.initialized) return;
        // Like _NET_WM_STATE maximize requests: both directions.
        if (v.mapped and v.isResizable()) {
            if (v.toplevel.requested.maximized) {
                if (v.max.maximized == 0) v.maximizeTo(MAX_VERTICAL | MAX_HORIZONTAL);
            } else v.unmaximize();
        }
        _ = c.wlr_xdg_surface_schedule_configure(v.toplevel.base);
    }

    fn onRequestFullscreen(v: *View, _: ?*anyopaque) void {
        if (!v.toplevel.base.*.initialized) return;
        if (v.mapped) v.setFullscreen(v.toplevel.requested.fullscreen);
        _ = c.wlr_xdg_surface_schedule_configure(v.toplevel.base);
    }

    // ---- WMWindowAttributes ----

    /// The attributes wManageWindow applies: the frame's decorations and
    /// hidden buttons, the stacking level and omnipresence. The xdg app_id
    /// stands for both parts of WM_CLASS.
    fn applyAttributes(v: *View) void {
        const app_id: ?[]const u8 = if (v.toplevel.app_id) |a| std.mem.span(a) else null;
        const a = v.server.settings.windowAttributes(app_id, app_id);
        v.attributes = a;
        v.frame.setDecorations(v.decorations());
        if (a.contains(.floating)) v.changeLevel(.floating) else if (a.contains(.sunken)) v.changeLevel(.sunken);
        v.omnipresent = a.contains(.omnipresent);
    }

    /// The frame parts the window has (HAS_TITLEBAR, HAS_RESIZEBAR,
    /// HAS_BORDER and the hidden buttons): what its attributes allow,
    /// none when fullscreen, and no resizebar when it cannot be resized.
    fn decorations(v: *const View) frame_mod.Decorations {
        const a = v.attributes;
        const deco = !v.fullscreen;
        return .{
            .titlebar = deco and !a.contains(.no_titlebar),
            .resizebar = deco and !a.contains(.no_resizebar) and v.isResizable(),
            .border = deco and !a.contains(.no_border),
            .hide_left_button = a.contains(.no_miniaturize_button),
            .hide_right_button = a.contains(.no_close_button),
        };
    }

    /// The window's appearanceObserver for a new look: frames with
    /// neither titlebar nor resizebar are left alone, others get
    /// wWindowConfigureBorders and a repaint.
    pub fn retheme(v: *View) void {
        const d = v.frame.decorations;
        if (!d.titlebar and !d.resizebar) return;
        if (v.mapped) v.configureBorders() else v.frame.setDecorations(v.decorations());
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
            if (v.shaded) v.max.old_geometry.height = height;
            // The frame takes the new size now, as wFrameWindowConfigure
            // does; the client follows when it commits.
            v.client_w = width;
            v.client_h = height;
            v.pending_serial = c.wlr_xdg_toplevel_set_size(v.toplevel, width, height);
            v.layoutFrame();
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

    // ---- size hints and capabilities ----

    /// The client's size hints: xdg-shell's minimum and maximum sizes.
    pub fn sizeHints(v: *const View) moveres.Hints {
        const cur = v.toplevel.current;
        var h: moveres.Hints = .{};
        if (cur.min_width > 0 or cur.min_height > 0) {
            h.min_w = @max(cur.min_width, 1);
            h.min_h = @max(cur.min_height, 1);
        }
        if (cur.max_width > 0) h.max_w = cur.max_width;
        if (cur.max_height > 0) h.max_h = cur.max_height;
        return h;
    }

    /// IS_RESIZABLE: a client whose minimum and maximum sizes are equal
    /// cannot be resized (and has no resizebar).
    pub fn isResizable(v: *const View) bool {
        if (v.fullscreen) return false;
        const h = v.sizeHints();
        return !(h.max_w > 0 and h.max_h > 0 and h.min_w == h.max_w and h.min_h == h.max_h);
    }

    /// IS_MOVABLE.
    pub fn isMovable(v: *const View) bool {
        return !v.max.no_movable and !v.fullscreen;
    }

    /// The frame core height when unshaded.
    pub fn coreHeight(v: *const View) i32 {
        return v.frame.top_width + v.client_h + v.frame.bottom_width;
    }

    // ---- maximization (actions.c, through wm/maximize.zig) ----

    fn maxWin(v: *const View) maximize_mod.Win {
        return .{
            .frame_x = v.frame_x,
            .frame_y = v.frame_y,
            .client_w = v.client_w,
            .client_h = v.client_h,
            .top_width = v.frame.top_width,
            .bottom_width = v.frame.bottom_width,
            .has_titlebar = v.frame.top_width > 0,
            .has_resizebar = v.frame.bottom_width > 0,
            .has_border = v.frame.decorations.border,
            .resizable = v.isResizable(),
            .shaded = v.shaded,
            .hints = v.sizeHints(),
            .st = v.max,
        };
    }

    /// Windows Maximus stops at: the visible ones focused before this one.
    fn maximusOthers(v: *const View, buf: []moveres.Rect) []moveres.Rect {
        const views = v.server.views.items;
        const idx = std.mem.indexOfScalar(*View, views, @constCast(v)) orelse views.len;
        var n: usize = 0;
        var i = idx;
        while (i > 0 and n < buf.len) {
            i -= 1;
            const o = views[i];
            if (!o.isVisible()) continue;
            buf[n] = .{ .x = o.frame_x, .y = o.frame_y, .w = o.frame.width, .h = o.frame.height };
            n += 1;
        }
        return buf[0..n];
    }

    const MaxOp = enum { handle, toggle, maximize, unmaximize };

    fn runMaximize(v: *View, op: MaxOp, dirs: u32) void {
        var w = v.maxWin();
        const env = v.server.interact.maxEnv();
        var buf: [64]moveres.Rect = undefined;
        const others = v.maximusOthers(&buf);
        switch (op) {
            .handle => maximize_mod.handle(&w, env, others, dirs),
            .toggle => maximize_mod.toggle(&w, env, others, dirs),
            .maximize => maximize_mod.maximize(&w, env, others, dirs),
            .unmaximize => maximize_mod.unmaximize(&w, env),
        }
        if (v.shaded and !w.shaded) v.unshade();
        v.max = w.st;
        if (w.configured) v.configure(w.frame_x, w.frame_y, w.client_w, w.client_h);
        const full = Max.horizontal | Max.vertical;
        _ = c.wlr_xdg_toplevel_set_maximized(v.toplevel, v.max.maximized & full == full);
    }

    /// handleMaximize: the maximize keys and window menu entries.
    pub fn handleMaximize(v: *View, dirs: u32) void {
        v.runMaximize(.handle, dirs);
    }

    /// The titlebar double-click toggle: `dir ^ maximized`.
    pub fn toggleMaximize(v: *View, dir: u32) void {
        v.runMaximize(.toggle, dir);
    }

    /// wMaximizeWindow.
    pub fn maximizeTo(v: *View, dirs: u32) void {
        v.runMaximize(.maximize, dirs);
    }

    /// wUnmaximizeWindow.
    pub fn unmaximize(v: *View) void {
        v.runMaximize(.unmaximize, 0);
    }

    /// update_saved_geometry, after a move.
    pub fn updateSavedGeometry(v: *View) void {
        var w = v.maxWin();
        maximize_mod.updateSavedGeometry(&w);
        v.max = w.st;
    }

    // ---- fullscreen, stacking and selection ----

    /// wWindowConfigureBorders: fullscreen windows have no titlebar,
    /// resizebar or border. The client keeps its place on the screen.
    fn configureBorders(v: *View) void {
        const oldh = v.frame.top_width;
        v.frame.setDecorations(v.decorations());
        v.layoutFrame();
        v.moveTo(v.frame_x, v.frame_y + oldh - v.frame.top_width);
    }

    /// wFullscreenWindow and wUnfullscreenWindow.
    pub fn setFullscreen(v: *View, on: bool) void {
        if (v.fullscreen == on) return;
        const s = v.server;
        v.fullscreen = on;
        _ = c.wlr_xdg_toplevel_set_fullscreen(v.toplevel, on);
        v.configureBorders();
        if (on) {
            v.changeLevel(.fullscreen);
            v.bfs = .{ .x = v.frame_x, .y = v.frame_y, .w = v.client_w, .h = v.coreHeight() };
            const head = s.interact.headRect();
            v.configure(head.x, head.y, head.w, head.h);
            s.interact.bfs_focused = s.focused;
            s.focusView(v);
        } else {
            if (v.level == .fullscreen) v.changeLevel(.normal);
            v.configure(v.bfs.x, v.bfs.y, v.bfs.w, v.bfs.h);
            v.configureBorders();
            if (s.interact.bfs_focused) |f| {
                s.interact.bfs_focused = null;
                if (f.isVisible()) s.focusView(f);
            }
        }
    }

    /// ChangeStackingLevel.
    pub fn changeLevel(v: *View, l: Level) void {
        v.level = l;
        c.wlr_scene_node_reparent(&v.tree.node, v.server.level(l));
        v.raise();
    }

    /// wSelectWindow's flag and border.
    pub fn setSelected(v: *View, on: bool) void {
        v.selected = on;
        v.frame.setSelected(on);
    }

    /// The window as other windows' placement sees it.
    pub fn placementInfo(v: *const View) placement.Other {
        return .{
            .x = v.frame_x,
            .y = v.frame_y,
            .width = v.frame.width,
            .height = v.frame.height,
            .visible = ((v.mapped and !v.shaded and !v.hidden) or (v.shaded and !v.hidden)) and !v.ws_hidden,
        };
    }
};
