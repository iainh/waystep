//! A managed window (Window Maker's WWindow), an xdg toplevel or an X
//! window: its frame, geometry and window state (shade, maximize), and the
//! actions on it. The client's kind is behind `shell`; X windows are
//! managed by xwayland.zig.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const buffer = @import("render/buffer.zig");
const gpa = @import("alloc.zig").gpa;
const wl = @import("wl.zig");
const Server = @import("server.zig").Server;
const frame_mod = @import("frame.zig");
const Frame = frame_mod.Frame;
const placement = @import("wm/placement.zig");
const maximize_mod = @import("wm/maximize.zig");
const morph = @import("morph.zig");
const moveres = @import("wm/moveres.zig");
const wattr = @import("wstk").defaults.window_attributes;
const Level = @import("server.zig").Level;
const client = @import("wm/client.zig");
const XView = @import("xwayland.zig").XView;

pub const Shell = union(enum) {
    xdg: *c.struct_wlr_xdg_toplevel,
    xwayland: *XView,
};
const session = @import("session.zig");
const icons_mod = @import("icons.zig");
const anim = @import("anim.zig");

const Max = maximize_mod.Max;
pub const MAX_HORIZONTAL = Max.horizontal;
pub const MAX_VERTICAL = Max.vertical;
pub const MAX_LEFTHALF = Max.lefthalf;
pub const MAX_RIGHTHALF = Max.righthalf;
pub const MAX_TOPHALF = Max.tophalf;
pub const MAX_BOTTOMHALF = Max.bottomhalf;
pub const MAX_MAXIMUS = Max.maximus;
pub const MAX_CENTRAL = Max.central;

/// MIN_WINDOW_SIZE in wconfig.h.
const MIN_WINDOW_SIZE = 5;
/// The largest window geometry taken from a client, in logical pixels.
const max_client_size = 1 << 15;

pub const View = struct {
    server: *Server,
    shell: Shell,
    /// Positioned at the frame's outer corner (frame_x, frame_y), on the
    /// window's level.
    tree: *scene.Tree,
    /// The client's surfaces. An X window's surface tree is added to it
    /// when the surface maps.
    surface_tree: *scene.Tree,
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
    onepassword_prompt: bool = false,
    focused: bool = false,
    /// The owner of the focused transient: drawn PFOCUSED.
    semi_focused: bool = false,
    /// The client_flags its hints set (X windows only so far).
    flags: client.ClientFlags = .{},
    shaded: bool = false,
    /// Not shown: miniaturized or hidden with its application (icons.zig).
    hidden: bool = false,
    /// flags.maximized, old_geometry and the rest of the maximize state.
    max: maximize_mod.State = .{},
    fullscreen: bool = false,
    /// Its handle for taskbars (foreign-toplevel).
    foreign: ?*@import("protocols.zig").Foreign = null,
    /// bfs_geometry: the frame position and client size before fullscreen.
    bfs: moveres.Rect = .{},
    /// Moved off an output that went away: where to go back to when it
    /// returns.
    home: ?@import("server.zig").Home = null,
    /// The stacking level (ChangeStackingLevel).
    level: Level = .normal,
    /// flags.selected.
    selected: bool = false,
    /// frame->workspace (0-based).
    workspace: u32 = 0,
    /// Unmapped because its workspace is not the current one.
    ws_hidden: bool = false,
    /// Miniwindow and application state (icons.zig).
    iconic: icons_mod.WindowState = .{},
    /// The serial of the last size asked for; commits before the client
    /// acknowledges it still have the old size.
    pending_serial: ?u32 = null,
    /// A live resize in progress: the frame follows the sizes the client
    /// commits, placed so the edges not being dragged stay put.
    live_anchor: ?ResizeAnchor = null,
    /// A dock item that became a window again: the window maps once the
    /// client commits after acknowledging this configure.
    remap_serial: ?u32 = null,
    /// The latest size asked for while another was unacknowledged.
    live_next: ?[2]i32 = null,
    /// The size a live resize last sent, which the window shows once it
    /// acknowledges `pending_serial`.
    live_sent: ?[2]i32 = null,
    /// The resize ended: stop anchoring once the client has the last size.
    live_ending: bool = false,
    /// flags.skip_next_animation for shading.
    skip_next_animation: bool = false,
    /// flags.urgent: an X UrgencyHint, or an xdg-activation request made
    /// without user input until the window is focused.
    urgent: bool = false,
    /// flags.omnipresent: shown on every workspace.
    omnipresent: bool = false,
    /// The WMWindowAttributes the window got when first mapped
    /// (WFLAGP: Wayland clients have no hints that override them).
    attributes: wattr.Set = .empty,
    /// user_flags and defined_user_flags: the WMWindowAttributes values
    /// and which of them are defined, as the inspector shows and sets them.
    user: client.UserAttributes = .{},
    /// client_flags: what the client's hints alone set.
    hint_flags: client.ClientFlags = .{},
    /// net_icon_image: the icon the client supplies (_NET_WM_ICON, or
    /// xdg-toplevel-icon or the app_id's desktop icon), owned.
    net_icon: ?*@import("wstk").raster.Image = null,

    map: c.struct_wl_listener = .{},
    unmap: c.struct_wl_listener = .{},
    commit: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},
    request_move: c.struct_wl_listener = .{},
    request_resize: c.struct_wl_listener = .{},
    request_maximize: c.struct_wl_listener = .{},
    request_minimize: c.struct_wl_listener = .{},
    request_fullscreen: c.struct_wl_listener = .{},
    set_title: c.struct_wl_listener = .{},
    deco_request_mode: c.struct_wl_listener = .{},
    deco_destroy: c.struct_wl_listener = .{},

    /// A view with a frame and an empty, disabled tree on the normal level.
    /// `surface_tree` builds the client's surface tree under the view's.
    pub fn init(server: *Server, shell: Shell, comptime surface_tree: fn (*scene.Tree, Shell) ?*scene.Tree) !*View {
        const v = try gpa.create(View);
        errdefer gpa.destroy(v);
        const tree: *scene.Tree = scene.Tree.create(server.level(.normal)) orelse return error.OutOfMemory;
        errdefer tree.node().destroy();
        v.* = .{
            .server = server,
            .shell = shell,
            .tree = tree,
            .surface_tree = undefined,
        };
        try v.frame.init(tree, &server.style);
        v.surface_tree = surface_tree(tree, shell) orelse return error.OutOfMemory;
        tree.frame = &v.frame;
        v.client_tag = .{ .frame = &v.frame, .part = .client };
        v.surface_tree.node().setTag(&v.client_tag);
        tree.node().setEnabled(false);
        return v;
    }

    fn xdgSurfaceTree(tree: *scene.Tree, shell: Shell) ?*scene.Tree {
        return scene.xdgSurfaceTree(tree, shell.xdg.base);
    }

    pub fn create(server: *Server, toplevel: *c.struct_wlr_xdg_toplevel) !*View {
        const v = try init(server, .{ .xdg = toplevel }, xdgSurfaceTree);
        toplevel.base.*.data = v.surface_tree;

        const surf = toplevel.base.*.surface;
        wl.connect(&surf.*.events.map, View, "map", v, onMap);
        wl.connect(&surf.*.events.unmap, View, "unmap", v, onUnmap);
        wl.connect(&surf.*.events.commit, View, "commit", v, onCommit);
        wl.connect(&toplevel.events.destroy, View, "destroy", v, onDestroy);
        wl.connect(&toplevel.events.request_move, View, "request_move", v, onRequestMove);
        wl.connect(&toplevel.events.request_resize, View, "request_resize", v, onRequestResize);
        wl.connect(&toplevel.events.request_maximize, View, "request_maximize", v, onRequestMaximize);
        wl.connect(&toplevel.events.request_minimize, View, "request_minimize", v, onRequestMinimize);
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

    // ---- the client, whatever its kind ----

    /// The client's surface, if it has one yet.
    pub fn surface(v: *const View) ?*c.struct_wlr_surface {
        return switch (v.shell) {
            .xdg => |t| t.base.*.surface,
            .xwayland => |x| x.surface(),
        };
    }

    /// The managed window this one is a transient of: an xdg toplevel's
    /// parent, or an X window's WM_TRANSIENT_FOR.
    pub fn transientOwner(v: *const View) ?*View {
        return switch (v.shell) {
            .xdg => |t| fromToplevel(t.parent),
            .xwayland => |x| x.ownerView(),
        };
    }

    /// The view of an xdg toplevel, through its surface tree's tag.
    pub fn fromToplevel(toplevel: ?*c.struct_wlr_xdg_toplevel) ?*View {
        const t = toplevel orelse return null;
        const tree_ptr = t.base.*.data orelse return null;
        const tree: *scene.Tree = @ptrCast(@alignCast(tree_ptr));
        const tag = tree.node().tag() orelse return null;
        return fromFrame(tag.frame);
    }

    /// The workspace wManageWindow starts the window on: its owner's with
    /// OpenTransientOnOwnerWorkspace, else the current one.
    pub fn startWorkspace(v: *const View) u32 {
        const s = v.server;
        if (s.settings.defaults.boolean("OpenTransientOnOwnerWorkspace")) if (v.transientOwner()) |o| return o.workspace;
        return s.workspaces.current;
    }

    // ---- decorations: server side unless the client draws its own ----

    pub fn setDecoration(v: *View, deco: *c.struct_wlr_xdg_toplevel_decoration_v1) void {
        v.decoration = deco;
        wl.connect(&deco.events.request_mode, View, "deco_request_mode", v, onDecoRequestMode);
        wl.connect(&deco.events.destroy, View, "deco_destroy", v, onDecoDestroy);
        v.applyDecorationMode();
    }

    fn applyDecorationMode(v: *View) void {
        const deco = v.decoration orelse return;
        if (v.shell.xdg.base.*.initialized)
            _ = c.wlr_xdg_toplevel_decoration_v1_set_mode(deco, c.WLR_XDG_TOPLEVEL_DECORATION_V1_MODE_SERVER_SIDE);
    }

    fn onDecoRequestMode(v: *View, _: ?*anyopaque) void {
        v.applyDecorationMode();
    }

    fn onDecoDestroy(v: *View, _: ?*anyopaque) void {
        wl.disconnect(&v.deco_request_mode);
        wl.disconnect(&v.deco_destroy);
        v.decoration = null;
        // The client draws its own decorations from now on.
        v.decorationModeChanged();
    }

    /// The client draws its own decorations: an xdg toplevel without an
    /// xdg-decoration object (which is always set to server side) and
    /// without a KDE server decoration in server mode, such as Firefox and
    /// other GTK windows with a header bar.
    pub fn clientDecorated(v: *const View) bool {
        const t = switch (v.shell) {
            .xdg => |t| t,
            .xwayland => return false,
        };
        if (v.decoration != null) return false;
        return v.server.kdeDecorationMode(t.base.*.surface) != c.WLR_SERVER_DECORATION_MANAGER_MODE_SERVER;
    }

    /// The window gets no frame because its client decorates it, unless
    /// IgnoreDecorationChanges keeps the frame.
    fn ownDecorations(v: *const View) bool {
        return v.clientDecorated() and !v.attributes.contains(.ignore_decoration_changes);
    }

    /// A client switched between its own and server-side decorations.
    pub fn decorationModeChanged(v: *View) void {
        if (v.mapped) v.configureBorders();
    }

    // ---- surface lifecycle ----

    /// The client's window geometry within its surface. An xdg client can claim any size up
    /// to 2^31 - 1 (with a viewport); it is held to max_client_size so
    /// the frame's sums do not overflow, and its place as the scene holds
    /// client places. Subsurfaces far apart wrap
    /// wlroots' extents round to a negative size, which is held to 0.
    pub fn geometry(v: *const View) c.struct_wlr_box {
        return switch (v.shell) {
            .xdg => |t| blk: {
                var g = t.base.*.geometry;
                g.x = scene.clientCoord(g.x);
                g.y = scene.clientCoord(g.y);
                g.width = std.math.clamp(g.width, 0, max_client_size);
                g.height = std.math.clamp(g.height, 0, max_client_size);
                break :blk g;
            },
            .xwayland => .{ .x = 0, .y = 0, .width = v.client_w, .height = v.client_h },
        };
    }

    /// The first configure: the client chooses its size, within the
    /// usable area less the frame (xdg_toplevel.configure_bounds), with
    /// server-side decorations. Returns its serial.
    fn configureInitial(v: *View) u32 {
        _ = c.wlr_xdg_toplevel_set_size(v.shell.xdg, 0, 0);
        const a = v.server.usableArea();
        const st = &v.server.style;
        const border = 2 * st.borderWidth();
        const serial = c.wlr_xdg_toplevel_set_bounds(v.shell.xdg, @max(1, a.x2 - a.x1 - border), @max(1, a.y2 - a.y1 - st.titleHeight() - frame_mod.RESIZEBAR_HEIGHT - border));
        v.applyDecorationMode();
        return serial;
    }

    /// A window for a toplevel that was a dock item (dockitems.zig). Its
    /// surface may still have the item's buffer, so the window maps only
    /// once the client committed after the configure it gets now.
    pub fn createRemapped(server: *Server, toplevel: *c.struct_wlr_xdg_toplevel) !void {
        const v = try create(server, toplevel);
        if (toplevel.base.*.initialized) v.remap_serial = v.configureInitial();
    }

    /// The toplevel is shown as something other than a window (a dock
    /// item): the view goes as if the toplevel were destroyed.
    pub fn release(v: *View) void {
        v.onDestroy(null);
    }

    fn onCommit(v: *View, _: ?*anyopaque) void {
        const base = v.shell.xdg.base;
        if (base.*.initial_commit) {
            _ = v.configureInitial();
            return;
        }
        if (v.remap_serial) |ser| {
            if (base.*.surface.*.mapped and @as(i32, @bitCast(base.*.current.configure_serial -% ser)) >= 0) {
                v.remap_serial = null;
                v.onMap(null);
            }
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
            const grew = geo.width > v.client_w or geo.height > v.client_h;
            // A size the client chose, not the user, keeps a window waiting
            // to go back to its output waiting.
            const Placed = @import("server.zig").Home.Placed;
            const waiting = v.live_anchor == null and if (v.home) |h| std.meta.eql(h.at, Placed.of(v)) else false;
            defer if (waiting) {
                v.home.?.at = .of(v);
            };
            v.client_w = geo.width;
            v.client_h = geo.height;
            v.layoutFrame();
            if (v.live_anchor != null)
                v.placeAnchored()
            else if (v.onepassword_prompt and !v.fullscreen and v.max.maximized == 0)
                v.centrePrompt(v.server.viewHead(v))
            else if (grew and v.max.maximized == 0 and !v.fullscreen) v.keepOnHead();
        }
        if (v.live_anchor != null) {
            v.sendLiveNext();
            // Tiled windows beside it may follow now.
            v.server.interact.tileCommitted();
        }
        v.positionSurface();
    }

    /// Moves the window back onto its head's usable area when it has grown
    /// past it, as far as it fits, such as a program enlarging itself for
    /// a larger font.
    fn keepOnHead(v: *View) void {
        // The border is drawn outside the frame's size.
        const fw: i32 = @as(i32, @intCast(v.frame.width)) + 2 * v.bw();
        const fh: i32 = @as(i32, @intCast(v.frame.height)) + 2 * v.bw();
        const head = v.server.heads().forRect(.{ .x = v.frame_x, .y = v.frame_y, .w = fw, .h = fh });
        const a = v.server.headUsable(head).windows;
        var x = v.frame_x;
        var y = v.frame_y;
        if (x + fw > a.x2) x = @max(a.x1, a.x2 - fw);
        if (y + fh > a.y2) y = @max(a.y1, a.y2 - fh);
        if (x != v.frame_x or y != v.frame_y) v.moveTo(x, y);
    }

    fn centrePrompt(v: *View, head: usize) void {
        const r = v.server.heads().rectFor(head);
        v.moveTo(r.x + @divTrunc(r.w - v.client_w, 2), r.y + @divTrunc(r.h - v.client_h, 2));
    }

    fn onMap(v: *View, _: ?*anyopaque) void {
        v.remap_serial = null;
        // map fires before the commit listener sees the size: read it here.
        const geo = v.geometry();
        v.client_w = geo.width;
        v.client_h = geo.height;
        v.frame.setTitle(v.shell.xdg.title);
        if (!v.placed) {
            v.applyAttributes();
            if (v.net_icon == null) v.net_icon = v.server.toplevel_icons.initialIcon(v);
        }
        v.mapped = true;
        v.layoutFrame();
        if (v.onepassword_prompt) {
            v.placed = true;
            v.workspace = v.startWorkspace();
            v.centrePrompt(v.server.heads().forPointer());
            return v.show();
        }
        if (!v.placed) {
            v.placed = true;
            v.workspace = v.startWorkspace();
            // A window of a restored session goes where it was saved.
            if (session.placeSaved(v)) |st| {
                if (st.w <= 0 or st.h <= 0) {
                    const pt = v.server.placeWindow(v, v.client_w, v.client_h);
                    v.frame_x = pt.x;
                    v.frame_y = pt.y;
                }
                v.show();
                return session.applySaved(v, st);
            }
            // Asked for fullscreen before it mapped, as games do: it goes
            // fullscreen on the head it would be placed on, and back to
            // that place when it leaves fullscreen.
            if (v.shell.xdg.requested.fullscreen) {
                const pt = v.server.placeWindow(v, v.client_w, v.client_h);
                v.frame_x = pt.x;
                v.frame_y = pt.y;
                v.show();
                return v.setFullscreen(true);
            }
            const owner = v.transientOwner();
            const manual = v.server.settings.defaults.enumeration("WindowPlacement", @import("wstk").defaults.Placement) == .manual;
            if (owner) |o| if (o.mapped) {
                // Over its mapped owner, inside the owner's head.
                const pt = v.server.transientPosition(o, v.client_w, v.client_h);
                v.frame_x = pt.x;
                v.frame_y = pt.y;
                return v.show();
            };
            // Transients are not placed by hand: they stay where they are.
            if (owner != null and manual) return v.show();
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
        v.moveTo(v.frame_x, v.frame_y);
        v.tree.node().setEnabled(v.isVisible());
        v.server.viewMapped(v);
    }

    /// Tiled: snapped to a half or quarter of the screen, or put in a cell
    /// of the grid tiling every window makes, and still there.
    pub fn isTiled(v: *const View) bool {
        return v.max.maximized & (Max.lefthalf | Max.righthalf | Max.tophalf | Max.bottomhalf | Max.grid) != 0 and
            v.isVisible() and !v.shaded and !v.fullscreen and v.isResizable();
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
        v.tree.node().setEnabled(v.isVisible());
        if (hidden) v.server.viewLeftWorkspace(v);
    }

    fn onUnmap(v: *View, _: ?*anyopaque) void {
        // Never shown since it was a dock item.
        if (v.remap_serial != null) {
            v.remap_serial = null;
            return;
        }
        v.unmapped();
    }

    pub fn unmapped(v: *View) void {
        morph.close(v);
        v.mapped = false;
        v.tree.node().setEnabled(false);
        v.server.viewUnmapped(v);
    }

    fn onDestroy(v: *View, _: ?*anyopaque) void {
        inline for (.{ "map", "unmap", "commit", "destroy", "request_move", "request_resize", "request_maximize", "request_minimize", "request_fullscreen", "set_title", "deco_request_mode", "deco_destroy" }) |f|
            wl.disconnect(&@field(v, f));
        v.server.toplevel_icons.forget(v.shell.xdg);
        v.destroyView();
    }

    /// Forgets the window and frees it with its frame and scene tree.
    pub fn destroyView(v: *View) void {
        // An animation of the window ends first.
        v.server.anim.finishNow();
        v.server.viewDestroyed(v);
        v.frame.deinit();
        if (v.net_icon) |i| i.release();
        v.tree.node().destroy();
        gpa.destroy(v);
    }

    fn onSetTitle(v: *View, _: ?*anyopaque) void {
        v.frame.setTitle(v.shell.xdg.title);
        v.server.protocols.syncView(v);
        v.server.menus.viewTitleChanged(v);
        v.server.icons.titleChanged(v);
    }

    fn onRequestMove(v: *View, _: ?*anyopaque) void {
        if (v.mapped) v.server.interact.clientMove(v);
    }

    fn onRequestResize(v: *View, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xdg_toplevel_resize_event = @ptrCast(@alignCast(data));
        if (v.mapped) v.server.interact.clientResize(v, ev.edges);
    }

    fn onRequestMaximize(v: *View, _: ?*anyopaque) void {
        if (!v.shell.xdg.base.*.initialized) return;
        // Like _NET_WM_STATE maximize requests: both directions.
        if (v.mapped and v.isResizable()) {
            if (v.shell.xdg.requested.maximized) {
                if (v.max.maximized == 0) v.maximizeTo(MAX_VERTICAL | MAX_HORIZONTAL);
            } else v.unmaximize();
        }
        _ = c.wlr_xdg_surface_schedule_configure(v.shell.xdg.base);
    }

    /// xdg_toplevel.set_minimized, such as a client-side minimize button.
    /// The protocol has no way to ask for the window back.
    fn onRequestMinimize(v: *View, _: ?*anyopaque) void {
        if (v.miniaturizable()) v.iconify();
    }

    /// A client's request to miniaturize may be honoured: not by a
    /// transient or a window with the NoMiniaturizable attribute.
    pub fn miniaturizable(v: *const View) bool {
        return !v.flags.no_miniaturizable and !v.attributes.contains(.no_miniaturizable);
    }

    fn onRequestFullscreen(v: *View, _: ?*anyopaque) void {
        if (!v.shell.xdg.base.*.initialized) return;
        if (v.mapped) v.setFullscreen(v.shell.xdg.requested.fullscreen);
        _ = c.wlr_xdg_surface_schedule_configure(v.shell.xdg.base);
    }

    // ---- WMWindowAttributes ----

    /// The attributes wManageWindow applies: the frame's decorations and
    /// hidden buttons, the stacking level and omnipresence. The xdg app_id
    /// stands for both parts of WM_CLASS.
    fn applyAttributes(v: *View) void {
        const app_id: ?[]const u8 = if (v.shell.xdg.app_id) |a| std.mem.span(a) else null;
        // Electron gives AuthPromptWindow the main window's title and app ID.
        // Match its two widths and height range only on first map. The main
        // window has a minimum width of 640 and Quick Access is 550 wide.
        v.onepassword_prompt = std.mem.eql(u8, app_id orelse "", "com.onepassword.OnePassword") and
            (v.client_w == 400 or v.client_w == 600) and v.client_h >= 370 and v.client_h <= 790;
        const a = v.server.settings.windowAttributes(app_id, app_id);
        v.attributes = a;
        v.user = v.server.settings.userAttributes(app_id, app_id);
        v.frame.setDecorations(v.decorations());
        if (a.contains(.floating)) v.changeLevel(.floating) else if (a.contains(.sunken)) v.changeLevel(.sunken);
        v.omnipresent = a.contains(.omnipresent);
        // Transients cannot be miniaturized, and stay at least at their
        // owner's level (wWindowSetupInitialAttributes).
        if (v.transientOwner()) |o| {
            v.flags.no_miniaturizable = true;
            v.flags.no_miniaturize_button = true;
            v.frame.setDecorations(v.decorations());
            if (@backingInt(o.level) > @backingInt(v.level)) v.changeLevel(o.level);
        }
    }

    /// The frame parts the window has (HAS_TITLEBAR, HAS_RESIZEBAR,
    /// HAS_BORDER and the hidden buttons): what its attributes and an X
    /// client's hints allow, none when fullscreen, and no resizebar when
    /// it cannot be resized. X windows' flags already have the user's
    /// attributes merged in (WFLAGP). Hiding the frame keeps the shadow
    /// unless the client handles its own decorations.
    pub fn decorations(v: *const View) frame_mod.Decorations {
        const a = v.attributes;
        const f = v.flags;
        const managed = !v.fullscreen and !v.ownDecorations();
        const deco = managed and !v.onepassword_prompt;
        return .{
            .shadow = managed and switch (v.shell) {
                .xdg => true,
                .xwayland => |x| switch (x.window_type orelse .normal) {
                    .desktop, .dock, .dnd, .notification => false,
                    else => true,
                },
            },
            .titlebar = deco and !a.contains(.no_titlebar) and !f.no_titlebar,
            .resizebar = deco and !a.contains(.no_resizebar) and !f.no_resizebar and v.isResizable(),
            .border = deco and !a.contains(.no_border) and !f.no_border,
            .hide_left_button = a.contains(.no_miniaturize_button) or f.no_miniaturize_button,
            .hide_right_button = a.contains(.no_close_button) or f.no_close_button,
        };
    }

    /// The window's appearanceObserver for a new look: frames with
    /// neither titlebar nor resizebar are left alone, others get
    /// wWindowConfigureBorders and a repaint. All follow WindowShadows.
    pub fn retheme(v: *View) void {
        v.frame.updateShadow();
        const d = v.frame.decorations;
        if (!d.titlebar and !d.resizebar) return;
        if (v.mapped) v.configureBorders() else v.frame.setDecorations(v.decorations());
    }

    // ---- geometry ----

    /// Sizes the frame core for the client (or the shaded titlebar) and puts
    /// the client surface below the titlebar.
    pub fn layoutFrame(v: *View) void {
        const f = &v.frame;
        // configureBorders unshades a window losing its titlebar; one
        // that lost it unmapped is unshaded here, before its height
        // (the titlebar less a pixel) goes negative.
        if (f.top_width == 0) v.shaded = false;
        const h = if (v.shaded) f.top_width - 1 else f.top_width + v.client_h + f.bottom_width;
        // The edges resize a window that has a frame of ours to grab.
        const d = f.decorations;
        const edges = !v.shaded and v.isResizable() and (d.titlebar or d.resizebar or d.border);
        f.edge_width = if (edges) v.server.interact.prefs.resize_edge_width else 0;
        if (!v.placed) f.chrome = buffer.chromeFor(v.frame_x, v.frame_y, v.client_w + 2 * v.bw(), h + 2 * v.bw());
        f.configure(v.client_w, h);
        if (v.placed) v.alignFrame();
        v.surface_tree.node().setEnabled(!v.shaded);
        v.positionSurface();
    }

    /// Puts the window geometry's corner inside the border, below the
    /// titlebar: the xdg surface tree already offsets the surface by the
    /// geometry's origin. A framed window shows, and takes input, only
    /// inside its geometry; a client that decorates itself keeps the
    /// shadows and resize margins it draws around it.
    fn positionSurface(v: *View) void {
        v.surface_tree.node().setPosition(v.bw(), v.bw() + v.frame.top_width);
        if (v.shell != .xdg) return;
        const geo = v.geometry();
        const n = v.clientTreeNode() orelse return;
        n.setSurfaceClip(if (v.ownDecorations() or geo.width <= 0 or geo.height <= 0) null else &geo);
    }

    /// The client's own surfaces, without its popups: the first child of
    /// an xdg surface tree (popups come after it), or an X window's tree.
    fn clientTreeNode(v: *const View) ?*scene.Node {
        return switch (v.shell) {
            .xdg => v.surface_tree.bottom(),
            .xwayland => |xv| if (xv.client_tree) |t| t.node() else null,
        };
    }

    /// Puts the frame's corner at the nearest device pixel to (x, y), so
    /// its chrome, and a client drawing at the output's scale, show
    /// unresampled at a fractional scale.
    pub fn moveTo(v: *View, x_: i32, y_: i32) void {
        v.placeFrame(x_, y_, true);
    }

    pub fn alignFrame(v: *View) void {
        v.placeFrame(v.frame_x, v.frame_y, false);
    }

    fn placeFrame(v: *View, x_: i32, y_: i32, force_configure: bool) void {
        const chrome = buffer.chromeFor(x_, y_, v.frame.width + 2 * v.bw(), v.frame.height + 2 * v.bw());
        v.frame.setChrome(chrome);
        const x, const y = chrome.snap(.{ v.frame_x, v.frame_y }, x_, y_);
        if (!force_configure and x == v.frame_x and y == v.frame_y) return;
        v.frame_x = x;
        v.frame_y = y;
        v.tree.node().setPosition(x, y);
        // X clients learn their position from a ConfigureNotify.
        if (v.shell == .xwayland) v.shell.xwayland.syncGeometry();
    }

    /// The client's position in layout coordinates: inside the border,
    /// below the titlebar.
    pub fn clientX(v: *const View) i32 {
        return v.frame_x + v.bw();
    }

    pub fn clientY(v: *const View) i32 {
        return v.frame_y + v.bw() + v.frame.top_width;
    }

    /// wWindowConfigure: moves the frame to (x, y) and asks the client for
    /// width x height. The frame follows the size the client commits.
    pub fn configure(v: *View, x: i32, y: i32, width_: i32, height_: i32) void {
        var width = width_;
        var height = height_;
        v.live_anchor = null;
        v.live_next = null;
        v.live_sent = null;
        const resize = width != v.client_w or height != v.client_h;
        if (resize) {
            if (width < MIN_WINDOW_SIZE) width = MIN_WINDOW_SIZE;
            if (height < MIN_WINDOW_SIZE) height = MIN_WINDOW_SIZE;
            if (v.shaded) v.max.old_geometry.height = height;
            // The frame takes the new size now, as wFrameWindowConfigure
            // does; the client follows when it commits.
            v.client_w = width;
            v.client_h = height;
            // X clients take the size at once (moveTo sends it); there is
            // nothing to acknowledge.
            if (v.shell == .xdg) v.pending_serial = c.wlr_xdg_toplevel_set_size(v.shell.xdg, width, height);
            v.layoutFrame();
        }
        v.moveTo(x, y);
        // A window without decorations may now cover its head.
        v.server.syncStacking();
    }

    /// The frame edges a live resize holds still, and the frame box
    /// (border excluded, inclusive) they were in when it began.
    pub const ResizeAnchor = struct {
        axes: [2]moveres.ResizeState.Anchor,
        x1: i32,
        y1: i32,
        x2: i32,
        y2: i32,
    };

    /// A step of a live resize. The frame keeps the size the client last
    /// committed, so it never shows past the client's buffer or moves
    /// its fixed edges while the client redraws; the client gets at most
    /// one size at a time, and the latest one once it acknowledges it.
    pub fn resizeLive(v: *View, x: i32, y: i32, width: i32, height: i32, anchor: ResizeAnchor) void {
        // X clients take the size at once.
        if (v.shell != .xdg) return v.configure(x, y, width, height);
        v.live_anchor = anchor;
        v.live_ending = false;
        v.live_next = .{ @max(width, MIN_WINDOW_SIZE), @max(height, MIN_WINDOW_SIZE) };
        if (v.pending_serial == null) v.sendLiveNext();
    }

    /// Ends a live resize with the size it reached.
    pub fn endLiveResize(v: *View, x: i32, y: i32, width: i32, height: i32, anchor: ResizeAnchor) void {
        v.resizeLive(x, y, width, height, anchor);
        if (v.live_anchor == null) return;
        v.live_ending = true;
        if (v.pending_serial == null and v.live_next == null) v.live_anchor = null;
    }

    /// Asks the client for the size waiting to be sent, unless it has it.
    fn sendLiveNext(v: *View) void {
        if (v.pending_serial != null) return;
        if (v.live_next) |n| {
            v.live_next = null;
            if (n[0] != v.client_w or n[1] != v.client_h) {
                v.pending_serial = c.wlr_xdg_toplevel_set_size(v.shell.xdg, n[0], n[1]);
                v.live_sent = n;
                return;
            }
        }
        if (v.live_ending) {
            v.live_anchor = null;
            v.live_ending = false;
        }
    }

    /// Puts the frame where the live resize's anchor holds it.
    fn placeAnchored(v: *View) void {
        const a = v.live_anchor.?;
        const w: i32 = @intCast(v.frame.width);
        const h: i32 = @intCast(v.frame.height);
        v.moveTo(a.axes[0].place(a.x1, a.x2, w), a.axes[1].place(a.y1, a.y2, h));
    }

    // ---- actions (actions.c) ----

    /// Draws the frame focused, unfocused or (for a semi-focused owner)
    /// PFOCUSED, and tells the client.
    pub fn setFocused(v: *View, focused: bool) void {
        v.focused = focused;
        v.frame.setState(if (focused) .focused else if (v.semi_focused) .pfocused else .unfocused);
        switch (v.shell) {
            .xdg => |t| _ = c.wlr_xdg_toplevel_set_activated(t, focused),
            .xwayland => |xv| xv.activate(focused),
        }
    }

    /// wRaiseFrame: on top of its level, then its transients above it,
    /// keeping their order.
    pub fn raise(v: *View) void {
        v.tree.node().raiseToTop();
        if (v.shell == .xwayland) v.shell.xwayland.restack(true);
        v.raiseTransients(0);
    }

    fn raiseTransients(v: *View, depth: u8) void {
        if (depth > 8) return; // a transient_for cycle
        const parent = v.tree.node().parent().?;
        var transients: [32]*View = undefined;
        var n: usize = 0;
        // Bottom to top, as they are stacked now.
        var next = parent.bottom();
        while (next) |node| : (next = node.above()) {
            if (n == transients.len) break;
            for (v.server.views.items) |o| if (o.tree.node() == node and o != v and o.transientOwner() == v) {
                transients[n] = o;
                n += 1;
            };
        }
        for (transients[0..n]) |t| {
            t.tree.node().raiseToTop();
            if (t.shell == .xwayland) t.shell.xwayland.restack(true);
            t.raiseTransients(depth + 1);
        }
    }

    pub fn lower(v: *View) void {
        v.tree.node().lowerToBottom();
        if (v.shell == .xwayland) v.shell.xwayland.restack(false);
    }

    /// windowCloseClick without modifiers: WM_DELETE_WINDOW, for clients
    /// that support it.
    pub fn close(v: *View) void {
        switch (v.shell) {
            .xdg => |t| c.wlr_xdg_toplevel_send_close(t),
            .xwayland => |xv| if (!v.flags.kill_close) xv.close(),
        }
    }

    /// windowCloseDblClick: WM_DELETE_WINDOW, or kill the client that does
    /// not support it.
    pub fn closeDblClick(v: *View) void {
        if (v.flags.kill_close) v.kill() else v.close();
    }

    /// wClientKill: disconnects the client.
    pub fn kill(v: *View) void {
        switch (v.shell) {
            .xdg => |t| c.wl_client_destroy(c.wl_resource_get_client(t.resource)),
            .xwayland => |xv| xv.kill(),
        }
    }

    /// wIconifyWindow.
    pub fn iconify(v: *View) void {
        v.server.icons.iconify(v);
    }

    /// wShadeWindow. The frame shrinks to the titlebar in steps first
    /// (shade_animate).
    pub fn shade(v: *View) void {
        if (v.server.anim.shade_view == v) v.server.anim.finishNow();
        // Shading leaves only the titlebar, so a window needs one.
        if (v.shaded or !v.frame.decorations.titlebar) {
            v.skip_next_animation = false;
            return;
        }
        anim.shade(v, true, shadeDone);
    }

    fn shadeDone(v: *View) void {
        v.skip_next_animation = false;
        v.shaded = true;
        v.layoutFrame();
    }

    /// wUnshadeWindow, after the frame grew back in steps.
    pub fn unshade(v: *View) void {
        if (v.server.anim.shade_view == v) v.server.anim.finishNow();
        if (!v.shaded) return;
        anim.shade(v, false, unshadeDone);
    }

    fn unshadeDone(v: *View) void {
        v.skip_next_animation = false;
        v.shaded = false;
        v.layoutFrame();
        if (v.focused) v.server.focusView(v);
    }

    /// One step of shade_animate: the core window `h` high (XResizeWindow,
    /// its resizebar left at `bar_y`) over `bg`, what the screen showed
    /// there before (frame windows have no background), and the client
    /// window at `cy` in it, below the titlebar.
    pub fn shadeStep(v: *View, h: i32, cy: i32, bar_y: i32, bg: ?*scene.Buffer) void {
        const f = &v.frame;
        f.animResize(h, bar_y);
        if (bg) |b| {
            b.node().setPosition(v.bw(), v.bw());
            b.node().placeAbove(f.border.node());
        }
        const geo = v.geometry();
        v.surface_tree.node().setPosition(v.bw(), v.bw() + cy);
        const top = @max(f.top_width, cy);
        const bottom = @min(h, cy + v.client_h);
        const node = v.clientTreeNode();
        const shown = bottom > top and node != null;
        v.surface_tree.node().setEnabled(shown);
        if (shown) {
            const clip: c.struct_wlr_box = .{ .x = geo.x, .y = geo.y + top - cy, .width = f.width, .height = bottom - top };
            node.?.setSurfaceClip(&clip);
        }
    }

    /// Ends the steps: the frame is laid out again by the caller, which
    /// clips an xdg window to its geometry again.
    pub fn shadeStepsEnd(v: *View) void {
        v.frame.animEnd();
        if (v.clientTreeNode()) |n| n.setSurfaceClip(null);
    }

    // ---- size hints and capabilities ----

    /// The client's size hints: xdg-shell's minimum and maximum sizes, or
    /// an X window's WM_NORMAL_HINTS. xdg sizes are held to
    /// max_client_size, as the window's own size is.
    pub fn sizeHints(v: *const View) moveres.Hints {
        if (v.shell == .xwayland) return v.shell.xwayland.sizeHints();
        const cur = v.shell.xdg.current;
        var h: moveres.Hints = .{};
        if (cur.min_width > 0 or cur.min_height > 0) {
            h.min_w = std.math.clamp(cur.min_width, 1, max_client_size);
            h.min_h = std.math.clamp(cur.min_height, 1, max_client_size);
        }
        if (cur.max_width > 0) h.max_w = @min(cur.max_width, max_client_size);
        if (cur.max_height > 0) h.max_h = @min(cur.max_height, max_client_size);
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
        var areas: [@import("wm/xinerama.zig").max_heads]moveres.Area = undefined;
        const env = v.server.interact.maxEnv(v, &areas);
        var buf: [64]moveres.Rect = undefined;
        const others = v.maximusOthers(&buf);
        switch (op) {
            .handle => maximize_mod.handle(&w, env, others, dirs),
            .toggle => maximize_mod.toggle(&w, env, others, dirs),
            .maximize => maximize_mod.maximize(&w, env, others, dirs, env.win_head),
            .unmaximize => maximize_mod.unmaximize(&w, env),
        }
        const m = if (w.configured) morph.begin(v) else null;
        v.applyMax(w);
        morph.run(m);
    }

    /// Puts the window's frame in `cell` of the grid tiling every window
    /// makes, or with null back where it was before. Returns the morph to
    /// run once every window moved.
    pub fn tileTo(v: *View, cell: ?moveres.Rect) ?*morph.Morph {
        var w = v.maxWin();
        var areas: [@import("wm/xinerama.zig").max_heads]moveres.Area = undefined;
        const env = v.server.interact.maxEnv(v, &areas);
        if (cell) |r| maximize_mod.tile(&w, env, r) else maximize_mod.unmaximize(&w, env);
        const m = if (w.configured) morph.begin(v) else null;
        v.applyMax(w);
        return m;
    }

    /// Gives the window the geometry and state maximizing left in `w`.
    fn applyMax(v: *View, w: maximize_mod.Win) void {
        if (v.shaded and !w.shaded) {
            v.skip_next_animation = true;
            v.unshade();
        }
        v.max = w.st;
        if (w.configured) v.configure(w.frame_x, w.frame_y, w.client_w, w.client_h);
        const full = Max.horizontal | Max.vertical;
        switch (v.shell) {
            .xdg => |t| _ = c.wlr_xdg_toplevel_set_maximized(t, v.max.maximized & full == full),
            .xwayland => |xv| c.wlr_xwayland_surface_set_maximized(xv.xs, v.max.maximized & Max.horizontal != 0, v.max.maximized & Max.vertical != 0),
        }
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

    /// moveBetweenHeads: to the next head clockwise from 12 o'clock
    /// (direction 0: right, down, left, up) or from 6 o'clock (1: left,
    /// up, right, down), at the same offset in its usable area, kept
    /// inside it, and no longer maximized.
    pub fn moveBetweenHeads(v: *View, direction: u1) void {
        const s = v.server;
        const heads = s.heads();
        const head = s.viewHead(v);
        const order: [2][4]@import("wm/xinerama.zig").Direction = .{ .{ .right, .down, .left, .up }, .{ .left, .up, .right, .down } };
        const dest = for (order[direction]) |d| {
            if (heads.relative(head, d)) |h| break h;
        } else return;
        const old = s.windowArea(head);
        const new = s.windowArea(dest);
        var x = new.x1 + v.frame_x - old.x1;
        var y = new.y1 + v.frame_y - old.y1;
        if (x > new.x2) x = new.x2 - v.client_w;
        if (x < new.x1) x = new.x1;
        if (y > new.y2) y = new.y2 - v.client_h;
        if (y < new.y1) y = new.y1;
        v.max.maximized = 0;
        v.configure(x, y, v.client_w, v.client_h);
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
    pub fn configureBorders(v: *View) void {
        const oldh = v.frame.top_width;
        const d = v.decorations();
        // A shaded window shows only its titlebar: one that loses it, or
        // is losing it while it shades, is unshaded at once.
        if (!d.titlebar and (v.shaded or v.server.anim.shade_view == v)) {
            v.skip_next_animation = true;
            v.unshade();
            v.skip_next_animation = false;
        }
        v.frame.setDecorations(d);
        v.layoutFrame();
        v.moveTo(v.frame_x, v.frame_y + oldh - v.frame.top_width);
    }

    /// wFullscreenWindow and wUnfullscreenWindow.
    pub fn setFullscreen(v: *View, on: bool) void {
        if (v.fullscreen == on) return;
        const s = v.server;
        const m = morph.begin(v);
        defer morph.run(m);
        v.fullscreen = on;
        switch (v.shell) {
            .xdg => |t| _ = c.wlr_xdg_toplevel_set_fullscreen(t, on),
            .xwayland => |xv| c.wlr_xwayland_surface_set_fullscreen(xv.xs, on),
        }
        v.configureBorders();
        if (on) {
            v.changeLevel(.fullscreen);
            v.bfs = .{ .x = v.frame_x, .y = v.frame_y, .w = v.client_w, .h = v.coreHeight() };
            v.fitFullscreen();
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
        s.syncStacking();
    }

    /// Gives a fullscreen window the box it fills: its head, or, for an X
    /// client that set an emulated RandR mode on that head, the mode's
    /// size at the head's corner, which Xwayland scales up to fill the
    /// head (Mutter's adjust_fullscreen_monitor_rect).
    pub fn fitFullscreen(v: *View) void {
        const head = v.server.heads().rectFor(v.server.viewHead(v));
        var w = head.w;
        var h = head.h;
        if (v.shell == .xwayland) if (v.shell.xwayland.emulatedMode(head.x, head.y)) |m| {
            w = m.w;
            h = m.h;
        };
        v.configure(head.x, head.y, w, h);
    }

    /// ChangeStackingLevel.
    pub fn changeLevel(v: *View, l: Level) void {
        v.level = l;
        v.tree.node().reparent(v.server.level(l));
        v.raise();
    }

    /// Whether the window covers its head as a fullscreen window does: it
    /// is fullscreen, a transient on the fullscreen level, or a normal
    /// window without decorations that fills its head exactly, as older
    /// games make their own fullscreen windows.
    fn fullscreenLike(v: *View) bool {
        if (v.level == .fullscreen) return true;
        if (v.level != .normal or v.shaded or v.transientOwner() != null) return false;
        const d = v.frame.decorations;
        if (d.titlebar or d.resizebar or d.border) return false;
        const head = v.server.heads().rectFor(v.server.viewHead(v));
        return v.clientX() == head.x and v.clientY() == head.y and v.client_w == head.w and v.client_h == head.h;
    }

    /// The window whose transient this one is, through every owner.
    fn familyRoot(v: *View) *View {
        var r = v;
        for (0..8) |_| r = r.transientOwner() orelse break;
        return r;
    }

    /// The level the window's tree is in. As in Mutter, a fullscreen-like
    /// window is above the Dock and the other windows only while its
    /// family has the focus, nothing has it, or the focus is on another
    /// head; otherwise it is among the normal windows, so that a window
    /// switched to shows over a fullscreen game.
    fn stackLevel(v: *View) Level {
        if (!v.fullscreenLike()) return v.level;
        const s = v.server;
        const f = s.focused orelse return .fullscreen;
        const root = v.familyRoot();
        if (f.familyRoot() == root or s.viewHead(f) != s.viewHead(root)) return .fullscreen;
        return .normal;
    }

    /// Moves the window's tree to the level stackLevel gives: to the top
    /// of the fullscreen level, or just below the focused window.
    pub fn syncStacking(v: *View) void {
        const s = v.server;
        const want = s.level(v.stackLevel());
        const node = v.tree.node();
        if (node.parent() == want) return;
        node.reparent(want);
        if (want != s.level(.fullscreen)) if (s.focused) |f| if (f.tree.node().parent() == want) {
            node.placeBelow(f.tree.node());
            if (v.shell == .xwayland and f.shell == .xwayland) v.shell.xwayland.restackBelow(f.shell.xwayland);
            return;
        };
        if (v.shell == .xwayland) v.shell.xwayland.restack(true);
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
