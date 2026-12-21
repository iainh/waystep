//! waystep-dock-v1 (wstk's protocol/waystep-dock-v1.xml): Wayland programs that
//! live on tiles in the Dock, as the system tray does.
//!
//! A dock item is an xdg toplevel that is not a window. Like an X
//! dockapp (dockapps.zig) it gets an application whose icon is a tile in
//! the Dock, Clip, a drawer or the icon yard; the toplevel's surface is
//! drawn over that tile and the tiles after it that the program asked
//! for and the Dock had free (docks.grantTiles). The tile is docked, so
//! WMState remembers its slot by the toplevel's app_id, and the user
//! moves it with the modifier held, as a dockapp.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const wl = @import("wl.zig");
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;
const icons_mod = @import("icons.zig");
const AppIcon = icons_mod.AppIcon;
const Application = icons_mod.Application;
const docks = icons_mod.docks;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.dockitems);

const vertical = c.WAYSTEP_DOCK_ITEM_V1_ORIENTATION_VERTICAL;
const horizontal = c.WAYSTEP_DOCK_ITEM_V1_ORIENTATION_HORIZONTAL;

/// The waystep_dock_manager_v1 global and the dock items made with it.
pub const Manager = struct {
    server: *Server,
    global: ?*c.struct_wl_global = null,
    items: std.ArrayList(*DockItem) = .empty,

    pub fn init(m: *Manager, s: *Server) !void {
        m.* = .{ .server = s };
        m.global = c.wl_global_create(s.display, &c.waystep_dock_manager_v1_interface, 1, m, bind) orelse return error.WaylandFailed;
    }

    /// After the clients went: their items went with them. Left empty,
    /// not undefined: the icons, freed later, sync through it.
    pub fn deinit(m: *Manager) void {
        m.items.deinit(gpa);
        m.items = .empty;
    }

    /// Places every item and grants its tiles again, after a tile moved.
    pub fn syncAll(m: *Manager) void {
        for (m.items.items) |d| d.sync();
    }

    /// The item whose toplevel `surface` (or a subsurface of it) belongs
    /// to.
    pub fn forSurface(m: *Manager, surface: *c.struct_wlr_surface) ?*DockItem {
        const root = c.wlr_surface_get_root_surface(surface);
        for (m.items.items) |d| if (d.toplevel) |t| if (t.base.*.surface == root) return d;
        return null;
    }

    fn bind(client: ?*c.struct_wl_client, data: ?*anyopaque, version: u32, id: u32) callconv(.c) void {
        const res = c.wl_resource_create(client, &c.waystep_dock_manager_v1_interface, @intCast(version), id) orelse
            return c.wl_client_post_no_memory(client);
        c.wl_resource_set_implementation(res, &manager_impl, data, null);
    }

    const manager_impl: c.struct_waystep_dock_manager_v1_interface = .{
        .destroy = destroyResource,
        .get_dock_item = getDockItem,
    };

    fn getDockItem(client: ?*c.struct_wl_client, res: ?*c.struct_wl_resource, id: u32, toplevel_res: ?*c.struct_wl_resource) callconv(.c) void {
        const m: *Manager = @ptrCast(@alignCast(c.wl_resource_get_user_data(res)));
        // Null when the toplevel's role object is already gone: the item
        // is inert.
        const toplevel: ?*c.struct_wlr_xdg_toplevel = c.wlr_xdg_toplevel_from_resource(toplevel_res);
        if (toplevel) |t| {
            for (m.items.items) |d| if (d.toplevel == t)
                return c.wl_resource_post_error(res, c.WAYSTEP_DOCK_MANAGER_V1_ERROR_ALREADY_CONSTRUCTED, "the toplevel already has a dock item");
            if (c.wlr_surface_has_buffer(t.base.*.surface))
                return c.wl_resource_post_error(res, c.WAYSTEP_DOCK_MANAGER_V1_ERROR_ALREADY_MAPPED, "the toplevel already has a buffer");
        }
        const item_res = c.wl_resource_create(client, &c.waystep_dock_item_v1_interface, c.wl_resource_get_version(res), id) orelse
            return c.wl_client_post_no_memory(client);
        const t = toplevel orelse return c.wl_resource_set_implementation(item_res, &item_impl, null, null);
        DockItem.create(m, item_res, t) catch {
            c.wl_resource_set_implementation(item_res, &item_impl, null, null);
            c.wl_client_post_no_memory(client);
        };
    }
};

fn destroyResource(_: ?*c.struct_wl_client, res: ?*c.struct_wl_resource) callconv(.c) void {
    c.wl_resource_destroy(res);
}

const item_impl: c.struct_waystep_dock_item_v1_interface = .{
    .destroy = DockItem.onDestroyRequest,
    .set_tile_count = DockItem.onSetTileCount,
};

pub const DockItem = struct {
    m: *Manager,
    resource: *c.struct_wl_resource,
    /// Null once the toplevel was destroyed (defunct).
    toplevel: ?*c.struct_wlr_xdg_toplevel,
    /// Holds the toplevel's surface tree, beside the tile it shows on.
    tree: *scene.Tree,
    surface_tree: *scene.Tree,
    /// Its popups, on the popup level above windows, kept at the
    /// surface's place.
    popups: *scene.Tree,
    /// The tile count set_tile_count asked for since the last commit, and
    /// the one the commits applied.
    pending_tiles: ?u32 = null,
    wanted_tiles: u32 = 1,
    /// The tiles granted and the tile_size and orientation last sent.
    granted: i32 = 1,
    sent_size: i32 = 0,
    sent_orientation: ?u32 = null,
    /// A configure went out since the initial commit.
    configured: bool = false,
    mapped: bool = false,
    app: ?*Application = null,
    /// The tile the surface is drawn over.
    ai: ?*AppIcon = null,

    toplevel_destroy: c.struct_wl_listener = .{},
    request_move: c.struct_wl_listener = .{},
    commit: c.struct_wl_listener = .{},
    map: c.struct_wl_listener = .{},
    unmap: c.struct_wl_listener = .{},

    fn create(m: *Manager, res: *c.struct_wl_resource, toplevel: *c.struct_wlr_xdg_toplevel) !void {
        const s = m.server;
        try m.items.ensureUnusedCapacity(gpa, 1);
        const d = try gpa.create(DockItem);
        errdefer gpa.destroy(d);
        const tree = scene.Tree.create(s.level(.dock)) orelse return error.OutOfMemory;
        errdefer tree.node().destroy();
        tree.node().setEnabled(false);
        const surface_tree = scene.xdgSurfaceTree(tree, toplevel.base) orelse return error.OutOfMemory;
        const popups = scene.Tree.create(s.level(.popup)) orelse return error.OutOfMemory;
        errdefer popups.node().destroy();
        // The window WayStep made for the toplevel goes: the toplevel is
        // shown on tiles instead.
        if (View.fromToplevel(toplevel)) |v| v.release();
        d.* = .{ .m = m, .resource = res, .toplevel = toplevel, .tree = tree, .surface_tree = surface_tree, .popups = popups };
        // Popups find their parent's tree here: menus open over windows,
        // whatever level the Dock is on.
        toplevel.base.*.data = popups;
        m.items.appendAssumeCapacity(d);
        c.wl_resource_set_implementation(res, &item_impl, d, onResourceDestroy);
        const surf = toplevel.base.*.surface;
        wl.connect(&toplevel.events.destroy, DockItem, "toplevel_destroy", d, onToplevelDestroy);
        wl.connect(&toplevel.events.request_move, DockItem, "request_move", d, onRequestMove);
        wl.connect(&surf.*.events.commit, DockItem, "commit", d, onCommit);
        wl.connect(&surf.*.events.map, DockItem, "map", d, onMap);
        wl.connect(&surf.*.events.unmap, DockItem, "unmap", d, onUnmap);
        // After the initial commit (the window's configure went out), the
        // item's comes now; before it, the initial commit sends it.
        d.sync();
    }

    fn icons(d: *const DockItem) *icons_mod.Icons {
        return &d.m.server.icons;
    }

    /// The toplevel's app_id, which the Dock remembers the tile by.
    pub fn appId(d: *const DockItem) ?[]const u8 {
        const t = d.toplevel orelse return null;
        const id = std.mem.span(t.app_id orelse return null);
        return if (id.len == 0) null else id;
    }

    /// The program's command line, which the docked tile launches.
    pub fn command(d: *const DockItem) ?[]u8 {
        var pid: c.pid_t = 0;
        var uid: c.uid_t = 0;
        var gid: c.gid_t = 0;
        c.wl_client_get_credentials(c.wl_resource_get_client(d.resource), &pid, &uid, &gid);
        return icons_mod.Icons.commandForPid(pid);
    }

    /// wClientKill: the program is disconnected.
    pub fn kill(d: *const DockItem) void {
        c.wl_client_destroy(c.wl_resource_get_client(d.resource));
    }

    /// Whether a scene node is part of the item's drawing.
    pub fn owns(d: *const DockItem, node: *scene.Node) bool {
        var n: ?*scene.Node = node;
        while (n) |x| {
            if (x == d.tree.node()) return true;
            n = if (x.parent()) |p| p.node() else null;
        }
        return false;
    }

    /// The tile `ai` shows the item from now on.
    pub fn setIcon(d: *DockItem, ai: *AppIcon) void {
        d.ai = ai;
        ai.icon.dock_item = d;
        d.sync();
    }

    /// The tile stops showing the item.
    pub fn releaseIcon(d: *DockItem) void {
        const ai = d.ai orelse return;
        d.ai = null;
        ai.icon.dock_item = null;
        d.sync();
        icons_mod.Icons.syncDockApp(ai);
    }

    /// Grants the item its tiles, tells the program their size and
    /// keeps its surface over them.
    pub fn sync(d: *DockItem) void {
        const t = d.toplevel orelse return;
        const ic = d.icons();
        const ai = d.ai;
        const in_drawer = if (ai) |x| if (x.dock) |dk| dk.kind == .drawer else false else false;
        const tiles = if (ai) |x| docks.grantTiles(ic, x, @intCast(@min(d.wanted_tiles, 64))) else 1;
        d.configure(t, ic.iconSize(), if (in_drawer) horizontal else vertical, tiles);
        const n = d.tree.node();
        const x = ai orelse {
            n.setEnabled(false);
            return d.popups.node().setEnabled(false);
        };
        const tile = x.icon.buf.node();
        if (n.parent() != tile.parent()) n.reparent(tile.parent().?);
        n.setPosition(x.icon.x, x.icon.y);
        n.placeAbove(tile);
        n.setEnabled(x.icon.mapped and d.mapped);
        var lx: c_int = 0;
        var ly: c_int = 0;
        const shown = n.coords(&lx, &ly);
        d.popups.node().setPosition(lx, ly);
        d.popups.node().setEnabled(shown);
        // Only the granted tiles show, in the surface's own coordinates;
        // popups, in their own tree, are not clipped.
        const size = ic.iconSize();
        const geo = t.base.*.geometry;
        var clip: c.struct_wlr_box = .{ .x = geo.x, .y = geo.y, .width = size, .height = size * d.granted };
        if (d.sent_orientation == horizontal) clip = .{ .x = geo.x, .y = geo.y, .width = size * d.granted, .height = size };
        if (d.surface_tree.bottom()) |st| st.setSurfaceClip(&clip);
    }

    /// tile_size and orientation when they changed, then a configure
    /// with the tiles granted.
    fn configure(d: *DockItem, t: *c.struct_wlr_xdg_toplevel, size: i32, orientation: u32, tiles: i32) void {
        d.granted = tiles;
        if (!t.base.*.initialized) return;
        var changed = !d.configured;
        if (size != d.sent_size) {
            c.waystep_dock_item_v1_send_tile_size(d.resource, @intCast(size));
            d.sent_size = size;
            changed = true;
        }
        if (d.sent_orientation != orientation) {
            c.waystep_dock_item_v1_send_orientation(d.resource, orientation);
            d.sent_orientation = orientation;
            changed = true;
        }
        const along = size * tiles;
        const w = if (orientation == horizontal) along else size;
        const h = if (orientation == horizontal) size else along;
        if (!changed and t.scheduled.width == w and t.scheduled.height == h) return;
        d.configured = true;
        _ = c.wlr_xdg_toplevel_set_size(t, w, h);
    }

    fn onCommit(d: *DockItem, _: ?*anyopaque) void {
        const t = d.toplevel.?;
        // The initial commit wants a configure, and so does a tile count.
        if (t.base.*.initial_commit) d.configured = false;
        if (d.pending_tiles) |n| {
            d.wanted_tiles = n;
            d.pending_tiles = null;
            d.configured = false;
        }
        d.sync();
    }

    fn onMap(d: *DockItem, _: ?*anyopaque) void {
        d.mapped = true;
        d.icons().dockItemStarted(d, d.appId());
        d.sync();
    }

    fn onUnmap(d: *DockItem, _: ?*anyopaque) void {
        d.mapped = false;
        d.end();
    }

    /// The application ends, as when a dockapp's main window goes: its
    /// docked tile stays, showing the program's icon.
    fn end(d: *DockItem) void {
        if (d.app) |a| {
            a.refcount = 0;
            d.icons().destroyApplication(a);
        }
        d.releaseIcon();
        if (d.app) |a| a.dock_item = null;
        d.app = null;
        d.tree.node().setEnabled(false);
    }

    /// xdg_toplevel.move: the tile moves as when the user drags it.
    fn onRequestMove(d: *DockItem, _: ?*anyopaque) void {
        const ai = d.ai orelse return;
        d.icons().clientMove(ai);
    }

    /// Stops showing the toplevel and forgets it.
    fn teardown(d: *DockItem) void {
        const t = d.toplevel orelse return;
        d.mapped = false;
        d.end();
        inline for (.{ "toplevel_destroy", "request_move", "commit", "map", "unmap" }) |f| wl.disconnect(&@field(d, f));
        if (t.base.*.data == @as(?*anyopaque, d.popups)) t.base.*.data = null;
        d.popups.node().destroy();
        d.tree.node().destroy();
        d.toplevel = null;
    }

    fn onToplevelDestroy(d: *DockItem, _: ?*anyopaque) void {
        // An icon it set waits for a window it never became.
        if (d.toplevel) |t| d.m.server.toplevel_icons.forget(t);
        d.teardown();
    }

    fn onDestroyRequest(_: ?*c.struct_wl_client, res: ?*c.struct_wl_resource) callconv(.c) void {
        const ptr = c.wl_resource_get_user_data(res) orelse return c.wl_resource_destroy(res);
        const d: *DockItem = @ptrCast(@alignCast(ptr));
        const t = d.toplevel orelse
            return c.wl_resource_post_error(res, c.WAYSTEP_DOCK_ITEM_V1_ERROR_DEFUNCT_TOPLEVEL, "the toplevel was destroyed before the dock item");
        const s = d.m.server;
        d.teardown();
        c.wl_resource_destroy(res);
        // A window again, shown once the program commits after its
        // configure.
        View.createRemapped(s, t) catch |e| log.err("cannot make the dock item a window: {t}", .{e});
    }

    fn onSetTileCount(_: ?*c.struct_wl_client, res: ?*c.struct_wl_resource, count: u32) callconv(.c) void {
        if (count == 0) return c.wl_resource_post_error(res, c.WAYSTEP_DOCK_ITEM_V1_ERROR_INVALID_TILE_COUNT, "the tile count is 0");
        const ptr = c.wl_resource_get_user_data(res) orelse return;
        const d: *DockItem = @ptrCast(@alignCast(ptr));
        d.pending_tiles = count;
    }

    /// The resource went, with its client or after a destroy request.
    fn onResourceDestroy(res: ?*c.struct_wl_resource) callconv(.c) void {
        const d: *DockItem = @ptrCast(@alignCast(c.wl_resource_get_user_data(res) orelse return));
        d.teardown();
        const list = &d.m.items;
        for (list.items, 0..) |x, i| if (x == d) {
            _ = list.orderedRemove(i);
            break;
        };
        gpa.destroy(d);
    }
};
