//! Workspaces (workspace.c): the list of workspaces, which one is current,
//! which windows belong to which, switching between them with Window
//! Maker's wWorkspaceForceChange semantics, the workspace name display and
//! its fade, the Clip's arrows and wheel, ext-workspace-v1, and the
//! control socket's `workspace` commands. The decisions that do not touch
//! the scene are in wm/workspace.zig.
//!
//! Entry points for other modules, all on `server.workspaces`:
//!   switchTo(i)          wWorkspaceChange
//!   relativeChange(n)    wWorkspaceRelativeChange
//!   forceChange(i)       wWorkspaceForceChange
//!   switchToLast()       the workspace menu's "Last used"
//!   create()             wWorkspaceNew; delete(i) wWorkspaceDelete
//!   rename(i, name)      wWorkspaceRename
//!   moveViewTo(v, i)     wWindowChangeWorkspace
//!   moveViewRelative(v, n)  wWindowChangeWorkspaceRelative
//!   numberFromName(s)    wGetWorkspaceNumber
//!   events.{changed, created, destroyed, renamed}: wl_signals whose data
//!     is a *const u32 workspace index (WMNWorkspace* notifications)
//!   mapUpdate()          wWorkspaceMapUpdate: the current workspace's
//!     miniature for the pager

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const ws = @import("wm/workspace.zig");
const wsback = @import("wm/wsback.zig");
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;
const dock = @import("dock.zig");
const font = @import("render/font.zig");
const raster = @import("render/raster.zig");
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const config = @import("config/defaults.zig");
const gnustep_paths = @import("config/gnustep_paths.zig");
const xdg_paths = @import("config/xdg_paths.zig");
const PropList = @import("config/proplist.zig").PropList;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.workspaces);

pub const Workspace = struct {
    name: []u8,
    handle: ?*c.struct_wlr_ext_workspace_handle_v1 = null,
    /// The pager's miniature (WWorkspace.map).
    map: ?*raster.Image = null,

    fn deinit(w: *Workspace) void {
        gpa.free(w.name);
        if (w.map) |m| m.release();
    }
};

/// WorkspaceNameData.
const NameData = struct {
    count: u32,
    pic: ws.NamePicture,
    /// The screen under the name before it showed, 0xRRGGBB.
    back: []u32,
    timeout: i64,
    x: i32,
    y: i32,

    fn deinit(d: *NameData) void {
        d.pic.deinit();
        gpa.free(d.back);
    }
};

/// What wmsetbg and its helper know: the textures, which one shows, and
/// the screens drawn from them (the helper's BackgroundTexture list).
const Backgrounds = struct {
    default: ?*PropList = null,
    specific: ?*PropList = null,
    /// The helper is running (scr->flags.backimage_helper_launched).
    helper: bool = false,
    smooth: bool = false,
    shown: ?*PropList = null,
    /// The buffers drawn for each texture, which own one reference.
    cache: std.ArrayList(struct { spec: *PropList, buffer: *PixelBuffer }) = .empty,

    fn differ(a: ?*PropList, b: ?*PropList) bool {
        if (a == null or b == null) return a != b;
        return !a.?.isEqual(b.?);
    }

    fn store(slot: *?*PropList, v: ?*PropList) void {
        const new = if (v) |p| p.retain() else null;
        if (slot.*) |old| old.release();
        slot.* = new;
    }

    fn cached(b: *Backgrounds, spec: *const PropList) ?*PixelBuffer {
        for (b.cache.items) |e| if (e.spec.isEqual(spec)) return e.buffer;
        return null;
    }

    fn clearCache(b: *Backgrounds) void {
        for (b.cache.items) |e| {
            e.spec.release();
            e.buffer.drop();
        }
        b.cache.clearRetainingCapacity();
    }

    fn deinit(b: *Backgrounds) void {
        b.clearCache();
        b.cache.deinit(gpa);
        store(&b.default, null);
        store(&b.specific, null);
        store(&b.shown, null);
    }
};

pub const Workspaces = struct {
    server: *Server,
    list: std.ArrayList(Workspace) = .empty,
    current: u32 = 0,
    last: u32 = 0,
    prefs: ws.Prefs = .{},
    events: struct {
        changed: c.struct_wl_signal = undefined,
        created: c.struct_wl_signal = undefined,
        destroyed: c.struct_wl_signal = undefined,
        renamed: c.struct_wl_signal = undefined,
    } = .{},
    /// Set while the pager is open, so changes do not refresh miniatures
    /// (w_global.process_workspacemap_event).
    pager_busy: bool = false,
    /// A window a move carries across workspaces (flags.changing_workspace).
    carrying: ?*View = null,

    // The Clip's arrows (handleClipChangeWorkspace).
    left_pushed: bool = false,
    right_pushed: bool = false,
    clip_direction: ws.ClipButton = .idle,
    clip_ctrl: bool = false,

    // The name display.
    name_node: *c.struct_wlr_scene_buffer = undefined,
    /// A lock on what `name_node` shows, so its buffer stays set for
    /// `nameAcceptsInput`: with only the scene's lock, a GPU renderer
    /// lets it go once it is uploaded and the scene clears it.
    name_buf: ?*c.struct_wlr_buffer = null,
    name_timer: ?*c.struct_wl_event_source = null,
    name_data: ?NameData = null,
    name_font: *font.WMFont = undefined,

    // The background (wmsetbg and its helper).
    back_node: *c.struct_wlr_scene_buffer = undefined,
    back: Backgrounds = .{},

    // ext-workspace-v1.
    ext_manager: ?*c.struct_wlr_ext_workspace_manager_v1 = null,
    ext_group: ?*c.struct_wlr_ext_workspace_group_handle_v1 = null,
    ext_serial: u32 = 0,
    ext_commit: c.struct_wl_listener = .{},

    pub fn init(self: *Workspaces, server: *Server) !void {
        self.* = .{ .server = server };
        inline for (.{ "changed", "created", "destroyed", "renamed" }) |f|
            c.wl_signal_init(&@field(self.events, f));
        self.name_font = try server.fonts.getFont(server.theme.large_display_font);
        self.name_node = c.wlr_scene_buffer_create(server.level(.overlay), null) orelse return error.OutOfMemory;
        c.wlr_scene_node_set_enabled(&self.name_node.node, false);
        self.name_node.point_accepts_input = nameAcceptsInput;
        self.name_timer = c.wl_event_loop_add_timer(server.loop, onNameTimer, self);
        self.back_node = c.wlr_scene_buffer_create(server.level(.desktop), null) orelse return error.OutOfMemory;
        c.wlr_scene_node_place_above(&self.back_node.node, &server.background.node);

        self.ext_manager = c.wlr_ext_workspace_manager_v1_create(server.display, 1);
        if (self.ext_manager) |m| {
            self.ext_group = c.wlr_ext_workspace_group_handle_v1_create(m, c.EXT_WORKSPACE_GROUP_HANDLE_V1_GROUP_CAPABILITIES_CREATE_WORKSPACE);
            wl.connect(&m.events.commit, Workspaces, "ext_commit", self, onExtCommit);
        }

        self.applyDefaults(&server.settings.defaults);
        // The first workspace (wScreenInit makes one), then the names saved
        // in WMState.
        _ = self.create();
        self.restoreStateFromFile();
    }

    /// Runs before the display is destroyed: wlroots asserts that nothing
    /// listens to the ext-workspace manager then, and the timer needs the
    /// event loop.
    pub fn deinit(self: *Workspaces) void {
        wl.disconnect(&self.ext_commit);
        if (self.name_timer) |t| _ = c.wl_event_source_remove(t);
        self.name_timer = null;
        for (self.list.items) |*w| w.deinit();
        self.list.deinit(gpa);
        if (self.name_data) |*d| d.deinit();
        self.name_data = null;
        c.wlr_buffer_unlock(self.name_buf);
        self.name_buf = null;
        self.back.deinit();
    }

    pub fn count(self: *const Workspaces) u32 {
        return @intCast(self.list.items.len);
    }

    pub fn name(self: *const Workspaces, i: u32) []const u8 {
        return self.list.items[i].name;
    }

    fn emit(signal: *c.struct_wl_signal, index: u32) void {
        var i = index;
        c.wl_signal_emit_mutable(signal, &i);
    }

    // ---- the list ----

    /// wWorkspaceNew: appends "Workspace N". Returns its index, or null at
    /// MAX_WORKSPACES.
    pub fn create(self: *Workspaces) ?u32 {
        if (self.count() >= ws.MAX_WORKSPACES) return null;
        var buf: [32]u8 = undefined;
        const n = gpa.dupe(u8, ws.defaultName(&buf, self.count())) catch return null;
        self.list.append(gpa, .{ .name = n }) catch {
            gpa.free(n);
            return null;
        };
        const index = self.count() - 1;
        self.extAdd(index);
        self.extSync();
        emit(&self.events.created, index);
        return index;
    }

    /// wWorkspaceMake.
    pub fn make(self: *Workspaces, n: u32) void {
        var i: u32 = 0;
        while (i < n) : (i += 1) _ = self.create();
    }

    /// wWorkspaceDelete on the last workspace, the only one Window Maker
    /// deletes. Refuses the first workspace, and one with windows on it
    /// with Window Maker's error dialog.
    pub fn delete(self: *Workspaces, index: u32) bool {
        if (index == 0 or index + 1 != self.count()) return false;
        for (self.server.views.items) |v| {
            if (!v.omnipresent and v.workspace == index) {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "Workspace \"{s}\" in use; cannot delete", .{self.name(index)}) catch buf[0..];
                self.server.ui.messageDialog("Error", msg, "OK", null, null, ignoreAnswer, null);
                return false;
            }
        }
        var w = self.list.pop().?;
        if (w.handle) |h| c.wlr_ext_workspace_handle_v1_destroy(h);
        w.deinit();
        self.extSync();
        emit(&self.events.destroyed, self.count());
        if (self.current >= self.count()) self.switchTo(self.count() - 1);
        if (self.last >= self.count()) self.last = 0;
        return true;
    }

    /// processClientMessage's _NET_NUMBER_OF_DESKTOPS decrease, which an
    /// ext-workspace-v1 remove request stands for: deletes the
    /// workspaces from the last down to `index`, stopping at the first
    /// one that is refused.
    pub fn deleteFrom(self: *Workspaces, index: u32) void {
        if (index == 0) return;
        while (self.count() > index) {
            if (!self.delete(self.count() - 1)) break;
        }
    }

    fn ignoreAnswer(_: ?*anyopaque, _: @import("ui/dialog.zig").Answer) void {}

    /// wWorkspaceRename.
    pub fn rename(self: *Workspaces, index: u32, new_name: []const u8) void {
        if (index >= self.count()) return;
        const n = ws.renamedName(gpa, index, new_name) catch return;
        gpa.free(self.list.items[index].name);
        self.list.items[index].name = n;
        self.extSync();
        self.paintClip();
        emit(&self.events.renamed, index);
    }

    /// wWorkspaceRestoreState for $XDG_STATE_HOME/waystep/WMState (the screen's
    /// session_state). Only the names: each workspace's Clip is the Dock
    /// area's.
    fn restoreStateFromFile(self: *Workspaces) void {
        const srv = self.server;
        const home = gnustep_paths.homeDir(srv.opts.env);
        const path = xdg_paths.userDefaultsPath(gpa, srv.opts.env, home, "WMState") catch return;
        defer gpa.free(path);
        const state = (config.readDomainFile(gpa, srv.opts.io, path, config.logWarning) catch return) orelse return;
        defer state.release();
        self.restoreState(state);
    }

    /// wWorkspaceRestoreState: makes as many workspaces as the state lists
    /// and names them. The Clip keeps showing the name it was painted
    /// with.
    pub fn restoreState(self: *Workspaces, state: *const PropList) void {
        if (!state.isDictionary()) return;
        const parr = state.getStr("Workspaces") orelse return;
        if (!parr.isArray()) return;
        const n = @min(parr.count(), ws.MAX_WORKSPACES);
        for (0..n) |i| {
            const wks = parr.at(i) orelse continue;
            const pstr = if (wks.isDictionary()) wks.getStr("Name") else wks;
            if (i >= self.count()) _ = self.create();
            const str = (pstr orelse continue).getString() orelse continue;
            const dup = gpa.dupe(u8, str) catch continue;
            gpa.free(self.list.items[i].name);
            self.list.items[i].name = dup;
            emit(&self.events.renamed, @intCast(i));
        }
        self.extSync();
    }

    /// wGetWorkspaceNumber: a 1-based number or a name; -1 when neither.
    pub fn numberFromName(self: *const Workspaces, value: []const u8) i64 {
        var names: [ws.MAX_WORKSPACES][]const u8 = undefined;
        for (self.list.items, 0..) |w, i| names[i] = w.name;
        return ws.numberFromName(names[0..self.list.items.len], value);
    }

    // ---- changing workspace ----

    /// wWorkspaceChange.
    pub fn switchTo(self: *Workspaces, workspace: u32) void {
        if (workspace != self.current) self.forceChange(workspace);
    }

    /// wWorkspaceRelativeChange.
    pub fn relativeChange(self: *Workspaces, amount: i32) void {
        if (ws.relativeTarget(self.prefs, self.current, self.count(), amount)) |w| self.switchTo(w);
    }

    /// The workspace menu's "Last used" (lastWSCommand).
    pub fn switchToLast(self: *Workspaces) void {
        self.switchTo(self.last);
    }

    /// The workspace menu's "New" (newWSCommand): creates a workspace and
    /// changes to it.
    pub fn createAndSwitch(self: *Workspaces) void {
        if (self.create()) |w| self.switchTo(w);
    }

    /// wWorkspaceForceChange with click-to-focus.
    pub fn forceChange(self: *Workspaces, workspace: u32) void {
        if (workspace >= ws.MAX_WORKSPACES) return;
        if (self.prefs.enable_pager and !self.pager_busy) self.mapUpdate();
        if (workspace >= self.count()) self.make(workspace - self.count() + 1);
        self.last = self.current;
        self.current = workspace;

        const srv = self.server;
        // srv.views is the focus list; its last entry is focused_window.
        const views = srv.views.items;
        if (views.len > 0) {
            const head = views[views.len - 1];
            var foc: ?*View = null;
            var foc2: ?*View = null;
            if ((head.omnipresent and head.isVisible()) or head == self.carrying) foc = head;
            var to_unmap: std.ArrayList(*View) = .empty;
            defer to_unmap.deinit(gpa);
            var i = views.len;
            while (i > 0) {
                i -= 1;
                const v = views[i];
                if (v.workspace != workspace and !v.selected) {
                    // Unmap windows not on this workspace.
                    if (v.isVisible() and !v.omnipresent and v != self.carrying) to_unmap.append(gpa, v) catch {};
                    // Omnipresent windows follow.
                    if (v.omnipresent) {
                        v.workspace = workspace;
                        if (foc2 == null and v.isVisible()) foc2 = v;
                    }
                } else if (v.selected) {
                    self.moveViewTo(v, workspace);
                    if (foc == null and !v.hidden) foc = v;
                } else if (!v.hidden and v.mapped and v.ws_hidden) {
                    // Remap windows on this workspace.
                    v.setWorkspaceHidden(false);
                    if (foc == null) foc = v;
                }
            }
            while (to_unmap.pop()) |v| v.setWorkspaceHidden(true);
            if (foc == null) foc = foc2;
            if (foc == null and head.isVisible()) foc = head;
            // Sloppy focus prefers the window under the pointer.
            if (!srv.clickToFocus()) {
                if (@import("pointer.zig").viewUnderPointer(srv, null)) |v| foc = v;
            }
            srv.setFocus(foc);
        }

        // SendHelperMessage(scr, 'C', workspace + 1, NULL).
        if (self.back.helper) self.showBackFor(workspace + 1);
        self.paintClip();
        self.extSync();
        self.showName(workspace);
        emit(&self.events.changed, workspace);
    }

    /// wWindowChangeWorkspace.
    pub fn moveViewTo(self: *Workspaces, v: *View, workspace: u32) void {
        if (workspace >= self.count() or workspace == v.workspace) return;
        if (workspace != self.current) {
            // Sent to another workspace: unmap it.
            if (v.isVisible() and !v.omnipresent and v != self.carrying) {
                self.server.setFocus(null);
                v.setWorkspaceHidden(true);
            }
        } else if (v.mapped and v.ws_hidden and !v.hidden) {
            // Brought to the current workspace.
            v.setWorkspaceHidden(false);
        }
        if (!v.omnipresent) v.workspace = workspace;
        self.server.icons.viewMovedWorkspace(v);
    }

    /// wWindowChangeWorkspaceRelative.
    pub fn moveViewRelative(self: *Workspaces, v: *View, amount: i32) void {
        const w = ws.relativeTarget(self.prefs, self.current, self.count(), amount) orelse return;
        // wWorkspaceMake(scr, workspace): `w` more workspaces, not just the
        // missing ones.
        if (w >= self.count()) self.make(w);
        self.moveViewTo(v, w);
    }

    /// moveres.c's checkWorkspaceChange and crossWorkspace, for a window
    /// dragged against the left or right screen edge (DontLinkWorkspaces =
    /// NO). `rub_count` is MoveData.rubCount; the mouse positions are this
    /// motion's and the previous one's. On a change the pointer is warped
    /// to the other side of the screen, and true is returned: the caller
    /// then handles the pointer's new position as a motion.
    pub fn checkEdgeChange(self: *Workspaces, v: *View, rub_count: *i32, mouse_x: i32, mouse_y: i32, omouse_x: i32, omouse_y: i32, opaque_move: bool) bool {
        const box = self.layoutBox();
        const cross = ws.edgeCheck(self.prefs, self.current, self.count(), box.width, .{ mouse_x, mouse_y }, .{ omouse_x, omouse_y }, rub_count) orelse return false;
        if (cross.create) _ = self.create();
        // crossWorkspace: an opaque move carries the window along.
        if (opaque_move) {
            self.carrying = v;
            self.moveViewTo(v, cross.workspace);
        }
        self.switchTo(cross.workspace);
        self.carrying = null;
        const dx: f64 = @floatFromInt(box.width - 20);
        const srv = self.server;
        c.wlr_cursor_warp_closest(srv.cursor, null, srv.cursor.x + if (cross.rewind) dx else -dx, srv.cursor.y);
        return true;
    }

    // ---- the Clip (dock.c) ----

    pub fn paintClip(self: *Workspaces) void {
        if (self.server.icons.mergedClipTile()) |ai| self.server.icons.paintAppIcon(ai);
        const t = if (self.server.tiles) |*t| t else return;
        t.paintClip(self.clipState());
    }

    /// The Clip's main icon: the Clip tile, or the Dock's with
    /// ClipMergedInDock.
    fn clipNode(self: *Workspaces) ?*c.struct_wlr_scene_buffer {
        if (self.server.icons.mergedClipTile()) |ai| return ai.icon.buf;
        const t = self.server.tiles orelse return null;
        return t.clip;
    }

    pub fn clipState(self: *Workspaces) dock.ClipState {
        return .{
            .workspace = self.current,
            .name = self.name(self.current),
            .collapsed = self.server.icons.clipCollapsed(),
            .left_pushed = self.left_pushed,
            .right_pushed = self.right_pushed,
            .show_title = self.server.settings.defaults.boolean("ShowClipTitle"),
        };
    }

    /// The pointer's position in the Clip's main icon, when the Clip is
    /// what is under it.
    fn clipPoint(self: *Workspaces) ?[2]i32 {
        const srv = self.server;
        const clip = self.clipNode() orelse return null;
        var sx: f64 = 0;
        var sy: f64 = 0;
        const node = c.wlr_scene_node_at(&srv.scene.tree.node, srv.cursor.x, srv.cursor.y, &sx, &sy);
        if (node != &clip.node) return null;
        return self.clipRelative();
    }

    fn clipRelative(self: *Workspaces) ?[2]i32 {
        const srv = self.server;
        const clip = self.clipNode() orelse return null;
        var lx: c_int = 0;
        var ly: c_int = 0;
        _ = c.wlr_scene_node_coords(&clip.node, &lx, &ly);
        return .{
            @as(i32, @intFromFloat(@floor(srv.cursor.x))) - lx,
            @as(i32, @intFromFloat(@floor(srv.cursor.y))) - ly,
        };
    }

    /// iconMouseDown on the Clip's arrows: Button1 starts
    /// handleClipChangeWorkspace. Returns true when the press was taken.
    pub fn clipPress(self: *Workspaces, button: u32, mods: u32) bool {
        if (button != c.BTN_LEFT) return false;
        const p = self.clipPoint() orelse return false;
        const dir = ws.clipButton(p[0], p[1]);
        if (dir == .idle) return false;
        self.clip_direction = dir;
        self.clip_ctrl = mods & ControlMask != 0;
        self.setPushed(dir);
        return true;
    }

    /// Motion during the press: the arrow looks pushed while the pointer
    /// is over it.
    pub fn clipMotion(self: *Workspaces) void {
        const p = self.clipRelative() orelse return;
        const dir = ws.clipButton(p[0], p[1]);
        if (dir != self.clip_direction) {
            self.clip_direction = dir;
            self.setPushed(dir);
        }
    }

    /// The release that ends the press: changes workspace in the
    /// direction of the arrow under the pointer.
    pub fn clipRelease(self: *Workspaces) void {
        self.left_pushed = false;
        self.right_pushed = false;
        const new_ws = self.prefs.ws_advance or self.clip_ctrl;
        if (ws.clipTarget(self.prefs, self.current, self.count(), self.clip_direction, new_ws)) |w| self.switchTo(w);
        self.clip_direction = .idle;
        self.paintClip();
    }

    fn setPushed(self: *Workspaces, dir: ws.ClipButton) void {
        self.left_pushed = dir == .rewind;
        self.right_pushed = dir == .forward;
        self.paintClip();
    }

    /// Button4 and Button5 on the Clip: the wheel changes workspace.
    /// Returns true when the event was taken.
    pub fn clipAxis(self: *Workspaces, event: *c.struct_wlr_pointer_axis_event) bool {
        if (event.orientation != c.WL_POINTER_AXIS_VERTICAL_SCROLL or event.delta == 0) return false;
        _ = self.clipPoint() orelse return false;
        self.relativeChange(if (event.delta < 0) 1 else -1);
        return true;
    }

    // ---- the workspace name (showWorkspaceName, hideWorkspaceName) ----

    fn layoutBox(self: *Workspaces) c.struct_wlr_box {
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(self.server.output_layout, null, &box);
        return box;
    }

    fn showName(self: *Workspaces, workspace: u32) void {
        if (self.prefs.name_display_position == .none or self.count() < 2) return;
        const timer = self.name_timer orelse return;
        c.wlr_scene_node_set_enabled(&self.name_node.node, false);
        _ = c.wl_event_source_timer_update(timer, ws.WORKSPACE_NAME_DELAY);
        if (self.name_data) |*d| d.deinit();
        self.name_data = null;

        var pic = ws.renderName(gpa, self.name_font, self.name(workspace), buffer.chrome_scale) catch return self.nameError();
        const srv = self.server;
        const scr = self.layoutBox();
        var head = scr;
        const out = c.wlr_output_layout_output_at(srv.output_layout, srv.cursor.x, srv.cursor.y);
        if (out != null) c.wlr_output_layout_get_box(srv.output_layout, out, &head);
        const r = struct {
            fn rect(b: c.struct_wlr_box) ws.Rect {
                return .{ .x = b.x, .y = b.y, .width = b.width, .height = b.height };
            }
        }.rect;
        const w: i32 = @intCast(pic.width);
        const h: i32 = @intCast(pic.height);
        const pos = ws.namePosition(self.prefs.name_display_position, r(scr), r(head), w, h);
        c.wlr_scene_node_set_position(&self.name_node.node, pos[0], pos[1]);
        self.setNamePixels(&pic, null, null);
        c.wlr_scene_node_raise_to_top(&self.name_node.node);

        // RGetXImage of the screen under the name, before it maps.
        const back = self.snapshot(pos[0], pos[1], w, h, pic.dw, pic.dh, true) orelse {
            c.wlr_scene_node_set_enabled(&self.name_node.node, true);
            pic.deinit();
            return self.nameError();
        };
        c.wlr_scene_node_set_enabled(&self.name_node.node, true);
        self.name_data = .{
            .count = 10,
            .pic = pic,
            .back = back,
            .timeout = @as(i64, c.time(null)) + 2 + (ws.WORKSPACE_NAME_DELAY + ws.WORKSPACE_NAME_FADE_DELAY * 10) / 1000,
            .x = pos[0],
            .y = pos[1],
        };
    }

    /// showWorkspaceName's error path: hide after the whole fade's time.
    fn nameError(self: *Workspaces) void {
        if (self.name_timer) |t| _ = c.wl_event_source_timer_update(t, ws.WORKSPACE_NAME_DELAY + 10 * ws.WORKSPACE_NAME_FADE_DELAY);
    }

    /// The name window's pixels: inside the shape, the text, blended over
    /// `back` at `opacity` when given; outside it, nothing.
    fn setNamePixels(self: *Workspaces, pic: *const ws.NamePicture, back: ?[]const u32, opacity: ?u32) void {
        const buf = PixelBuffer.createAlpha(pic.dw, pic.dh) catch return;
        defer buf.drop();
        if (pic.dw != pic.width or pic.dh != pic.height) {
            buf.logical_w = pic.width;
            buf.logical_h = pic.height;
        }
        for (pic.text, pic.mask, 0..) |t, m, i| {
            if (!m) continue;
            const p = if (back) |b| ws.combine(b[i], t, opacity.?) else t;
            buf.pixels[i * 4 ..][0..4].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p), 0xff };
        }
        buf.showOn(self.name_node);
        c.wlr_buffer_unlock(self.name_buf);
        self.name_buf = c.wlr_buffer_lock(&buf.base);
    }

    fn onNameTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Workspaces = @ptrCast(@alignCast(data));
        self.hideName();
        return 0;
    }

    /// hideWorkspaceName: one fade step, or the end of the display.
    fn hideName(self: *Workspaces) void {
        const d = if (self.name_data) |*d| d else null;
        if (d == null or d.?.count == 0 or @as(i64, c.time(null)) > d.?.timeout) {
            c.wlr_scene_node_set_enabled(&self.name_node.node, false);
            if (self.name_data) |*nd| nd.deinit();
            self.name_data = null;
            return;
        }
        const nd = d.?;
        if (self.name_timer) |t| _ = c.wl_event_source_timer_update(t, ws.WORKSPACE_NAME_FADE_DELAY);
        self.setNamePixels(&nd.pic, nd.back, ws.fadeOpacity(nd.count));
        nd.count -= 1;
    }

    /// The window under the name takes clicks outside its shape.
    fn nameAcceptsInput(sbuf: [*c]c.struct_wlr_scene_buffer, sx: [*c]f64, sy: [*c]f64) callconv(.c) bool {
        const b: *c.struct_wlr_buffer = sbuf.*.buffer orelse return false;
        const buf: *PixelBuffer = @alignCast(@fieldParentPtr("base", b));
        // (sx, sy) are logical; a scaled buffer holds device pixels.
        const fx: f64 = if (buf.logical_w != 0) @as(f64, @floatFromInt(buf.width)) / @as(f64, @floatFromInt(buf.logical_w)) else 1;
        const fy: f64 = if (buf.logical_h != 0) @as(f64, @floatFromInt(buf.height)) / @as(f64, @floatFromInt(buf.logical_h)) else 1;
        const x: i64 = @intFromFloat(@floor(sx.* * fx));
        const y: i64 = @intFromFloat(@floor(sy.* * fy));
        if (x < 0 or y < 0 or x >= buf.width or y >= buf.height) return false;
        return buf.pixels[@intCast((y * buf.width + x) * 4 + 3)] != 0;
    }

    /// The screen's pixels in a rectangle (0xRRGGBB), rendered off screen,
    /// as `dw` x `dh` samples spread evenly over it; null when the
    /// rectangle is not inside one output. With `hide_name`, without the
    /// workspace name.
    pub fn snapshot(self: *Workspaces, x: i32, y: i32, w: i32, h: i32, dw: u32, dh: u32, hide_name: bool) ?[]u32 {
        const srv = self.server;
        const out = c.wlr_output_layout_output_at(srv.output_layout, @floatFromInt(x), @floatFromInt(y)) orelse return null;
        var ob: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(srv.output_layout, out, &ob);
        if (w <= 0 or h <= 0 or x + w > ob.x + ob.width or y + h > ob.y + ob.height) return null;
        const so = c.wlr_scene_get_scene_output(srv.scene, out) orelse return null;
        const main_sc = out.*.swapchain orelse return null;
        const sc = c.wlr_swapchain_create(out.*.allocator, main_sc.*.width, main_sc.*.height, &main_sc.*.format) orelse return null;
        defer c.wlr_swapchain_destroy(sc);

        const was = self.name_node.node.enabled;
        if (hide_name) c.wlr_scene_node_set_enabled(&self.name_node.node, false);
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        var opts = std.mem.zeroes(c.struct_wlr_scene_output_state_options);
        opts.swapchain = sc;
        const built = c.wlr_scene_output_build_state(so, &state, &opts);
        c.wlr_scene_node_set_enabled(&self.name_node.node, was);
        // That render took the damage the output had pending: repaint
        // everything on its next frame.
        c.wlr_scene_node_set_enabled(&srv.background.node, false);
        c.wlr_scene_node_set_enabled(&srv.background.node, true);
        if (!built or state.buffer == null) return null;

        var ptr: ?*anyopaque = null;
        var format: u32 = 0;
        var stride: usize = 0;
        if (!c.wlr_buffer_begin_data_ptr_access(state.buffer, c.WLR_BUFFER_DATA_PTR_ACCESS_READ, &ptr, &format, &stride)) return null;
        defer c.wlr_buffer_end_data_ptr_access(state.buffer);
        if (format != c.DRM_FORMAT_XRGB8888 and format != c.DRM_FORMAT_ARGB8888) return null;
        if (dw == 0 or dh == 0) return null;
        const px = gpa.alloc(u32, @as(usize, dw) * dh) catch return null;
        const base: [*]const u8 = @ptrCast(ptr.?);
        const ox: usize = @intCast(x - ob.x);
        const oy: usize = @intCast(y - ob.y);
        const scale = out.*.scale;
        if (scale == 1 and dw == w and dh == h) {
            for (0..dh) |row| {
                const line: [*]align(1) const u32 = @ptrCast(base + (oy + row) * stride + ox * 4);
                for (0..dw) |col| px[row * dw + col] = line[col] & 0xffffff;
            }
            return px;
        }
        // Sample i of n over a logical span of `len` from `o`, in the
        // output's device pixels.
        const at = struct {
            fn f(o: usize, i: usize, n: u32, len: i32, s: f32, limit: c_int) usize {
                const logical = @as(f32, @floatFromInt(o)) + @as(f32, @floatFromInt(i)) * @as(f32, @floatFromInt(len)) / @as(f32, @floatFromInt(n));
                return @min(@as(usize, @intCast(limit - 1)), @as(usize, @intFromFloat(logical * s)));
            }
        }.f;
        for (0..dh) |row| {
            const line: [*]align(1) const u32 = @ptrCast(base + at(oy, row, dh, h, scale, state.buffer.*.height) * stride);
            for (0..dw) |col| px[row * dw + col] = line[at(ox, col, dw, w, scale, state.buffer.*.width)] & 0xffffff;
        }
        return px;
    }

    /// wWorkspaceMapUpdate: the current workspace's miniature, the screen
    /// scaled to 1/WORKSPACE_MAP_RATIO.
    pub fn mapUpdate(self: *Workspaces) void {
        const box = self.layoutBox();
        const mw: u32 = @intCast(@max(1, @divTrunc(box.width, ws.WORKSPACE_MAP_RATIO)));
        const mh: u32 = @intCast(@max(1, @divTrunc(box.height, ws.WORKSPACE_MAP_RATIO)));
        // Four samples a side for each miniature pixel are enough for the
        // filter; the whole screen's took most of a switch's time.
        const sw = @min(4 * mw, @as(u32, @intCast(box.width)));
        const sh = @min(4 * mh, @as(u32, @intCast(box.height)));
        const px = self.snapshot(box.x, box.y, box.width, box.height, sw, sh, false) orelse return;
        defer gpa.free(px);
        const img = raster.Image.create(gpa, sw, sh, false) catch return;
        defer img.release();
        for (px, 0..) |p, i| img.data[i * 3 ..][0..3].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) };
        const mini = raster.smoothScaleImage(img, mw, mh, .mitchell) catch return;
        const w = &self.list.items[self.current];
        if (w.map) |m| m.release();
        w.map = mini;
    }

    // ---- ext-workspace-v1 (wNETWMUpdateDesktop's job) ----

    /// A new output joins the workspace group.
    pub fn outputAdded(self: *Workspaces, output: *c.struct_wlr_output) void {
        if (self.ext_group) |g| c.wlr_ext_workspace_group_handle_v1_output_enter(g, output);
        self.redrawBack();
    }

    /// The screen changed size or its heads moved: draws the background
    /// again.
    pub fn redrawBack(self: *Workspaces) void {
        self.back.clearCache();
        if (self.back.shown) |spec| {
            self.back.shown = null;
            self.showBack(spec);
            spec.release();
        }
    }

    fn extAdd(self: *Workspaces, index: u32) void {
        const m = self.ext_manager orelse return;
        var idbuf: [32]u8 = undefined;
        const id = std.fmt.bufPrintSentinel(&idbuf, "waystep-{d}", .{self.ext_serial}, 0) catch return;
        self.ext_serial += 1;
        const caps = c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ACTIVATE | c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_DEACTIVATE |
            c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_REMOVE | c.EXT_WORKSPACE_HANDLE_V1_WORKSPACE_CAPABILITIES_ASSIGN;
        const h = c.wlr_ext_workspace_handle_v1_create(m, id.ptr, caps) orelse return;
        c.wlr_ext_workspace_handle_v1_set_group(h, self.ext_group);
        h.*.data = self;
        self.list.items[index].handle = h;
    }

    /// Names, coordinates and the active flag of every workspace.
    fn extSync(self: *Workspaces) void {
        for (self.list.items, 0..) |w, i| {
            const h = w.handle orelse continue;
            var nbuf: [ws.MAX_WORKSPACENAME_WIDTH + 1]u8 = undefined;
            const n = @min(w.name.len, ws.MAX_WORKSPACENAME_WIDTH);
            @memcpy(nbuf[0..n], w.name[0..n]);
            nbuf[n] = 0;
            c.wlr_ext_workspace_handle_v1_set_name(h, &nbuf);
            const coord = [1]u32{@intCast(i)};
            c.wlr_ext_workspace_handle_v1_set_coordinates(h, &coord, 1);
            c.wlr_ext_workspace_handle_v1_set_active(h, i == self.current);
        }
    }

    fn indexOfHandle(self: *const Workspaces, h: ?*c.struct_wlr_ext_workspace_handle_v1) ?u32 {
        const handle = h orelse return null;
        for (self.list.items, 0..) |w, i| if (w.handle == handle) return @intCast(i);
        return null;
    }

    fn onExtCommit(self: *Workspaces, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_ext_workspace_v1_commit_event = @ptrCast(@alignCast(data));
        var it = wl.ListIter(c.struct_wlr_ext_workspace_v1_request, "link").init(ev.requests);
        while (it.next()) |req| {
            switch (req.type) {
                c.WLR_EXT_WORKSPACE_V1_REQUEST_CREATE_WORKSPACE => {
                    const idx = self.create() orelse continue;
                    if (req.unnamed_0.create_workspace.name) |n| {
                        const s = std.mem.span(n);
                        if (s.len > 0) self.rename(idx, s);
                    }
                },
                c.WLR_EXT_WORKSPACE_V1_REQUEST_ACTIVATE => if (self.indexOfHandle(req.unnamed_0.activate.workspace)) |i| self.switchTo(i),
                c.WLR_EXT_WORKSPACE_V1_REQUEST_REMOVE => if (self.indexOfHandle(req.unnamed_0.remove.workspace)) |i| {
                    self.deleteFrom(i);
                },
                // Window Maker always shows one workspace: deactivating the
                // current one goes back to the last one used, as the
                // workspace menu's "Last used" does.
                c.WLR_EXT_WORKSPACE_V1_REQUEST_DEACTIVATE => if (self.indexOfHandle(req.unnamed_0.deactivate.workspace)) |i| {
                    if (i == self.current) self.switchToLast();
                },
                // Every workspace is in the one group already.
                c.WLR_EXT_WORKSPACE_V1_REQUEST_ASSIGN => if (self.indexOfHandle(req.unnamed_0.assign.workspace)) |i| {
                    const g = req.unnamed_0.assign.group;
                    if (g != null and g == self.ext_group) c.wlr_ext_workspace_handle_v1_set_group(self.list.items[i].handle, g);
                },
                else => {},
            }
        }
    }

    // ---- preferences ----

    /// Reads CycleWorkspaces, AdvanceToNewWorkspace,
    /// WorkspaceNameDisplayPosition and EnableWorkspacePager. The config
    /// area calls this again when the defaults change.
    pub fn applyDefaults(self: *Workspaces, d: *const config.Defaults) void {
        self.applyBackgrounds(d);
        self.prefs.ws_cycle = d.boolean("CycleWorkspaces");
        self.prefs.ws_advance = d.boolean("AdvanceToNewWorkspace");
        self.prefs.enable_pager = d.boolean("EnableWorkspacePager");
        self.prefs.name_display_position = switch (d.enumeration("WorkspaceNameDisplayPosition", config.DisplayPosition)) {
            .none => .none,
            .top => .top,
            .bottom => .bottom,
            .top_left => .top_left,
            .top_right => .top_right,
            .bottom_left => .bottom_left,
            .bottom_right => .bottom_right,
            else => .center,
        };
    }

    // ---- the background (setWorkspaceBack, setWorkspaceSpecificBack) ----

    /// WorkspaceSpecificBack, then WorkspaceBack, as wReadDefaults applies
    /// them when they change. Without workspace-specific backgrounds
    /// wmaker runs `wmsetbg -p WorkspaceBack` once; with them it starts
    /// wmsetbg as a helper that changes the background with the
    /// workspace.
    fn applyBackgrounds(self: *Workspaces, d: *const config.Defaults) void {
        const b = &self.back;
        b.smooth = d.boolean("SmoothWorkspaceBack");
        const specific = d.get("WorkspaceSpecificBack").ws_specific_back;
        const default = d.get("WorkspaceBack").ws_back;
        var update_default = false;
        if (Backgrounds.differ(b.specific, specific)) {
            Backgrounds.store(&b.specific, specific);
            const n = if (specific) |sp| sp.count() else 0;
            if (b.helper) {
                if (n == 0) {
                    // 'C' 0 then 'K': the default background, and the
                    // helper quits.
                    self.showBackFor(0);
                    b.helper = false;
                }
            } else if (n > 0) {
                b.helper = true;
                update_default = true;
            }
        }
        if (Backgrounds.differ(b.default, default) or update_default) {
            Backgrounds.store(&b.default, default);
            if (b.helper) {
                if (default != null) self.showBackFor(self.current + 1);
            } else if (default) |spec| self.showBack(spec);
        }
    }

    /// The helper's 'C' message: workspace `n`'s texture (0 is the
    /// default), or the default one when it has none. With neither, the
    /// background stays as it is.
    fn showBackFor(self: *Workspaces, n: u32) void {
        const b = &self.back;
        if (n > 0) if (b.specific) |sp| if (sp.at(n - 1)) |t| if (t.isArray() and t.count() > 0) {
            return self.showBack(t);
        };
        if (b.default) |t| self.showBack(t);
    }

    /// changeTexture: the texture on the whole screen. A texture wmsetbg
    /// cannot draw leaves the background as it was.
    fn showBack(self: *Workspaces, spec: *PropList) void {
        const b = &self.back;
        if (b.shown) |old| if (old.isEqual(spec)) return;
        const box = self.layoutBox();
        if (box.width <= 0 or box.height <= 0) {
            // No screen yet: outputAdded draws it.
            Backgrounds.store(&b.shown, spec);
            return;
        }
        const buf = b.cached(spec) orelse blk: {
            const srv = self.server;
            var heads: std.ArrayList(wsback.Rect) = .empty;
            defer heads.deinit(gpa);
            for (srv.outputs.items) |o| {
                var ob: c.struct_wlr_box = .{};
                c.wlr_output_layout_get_box(srv.output_layout, o.wlr_output, &ob);
                if (ob.width > 0) heads.append(gpa, .{ .x = ob.x - box.x, .y = ob.y - box.y, .width = ob.width, .height = ob.height }) catch {};
            }
            const r = wsback.render(gpa, spec, .{
                .width = @intCast(box.width),
                .height = @intCast(box.height),
                .heads = heads.items,
                .smooth = b.smooth,
                .loader = srv.settings.imageLoader(),
            }) orelse return;
            defer r.release();
            const nb = backBuffer(r) catch return;
            b.cache.append(gpa, .{ .spec = spec.retain(), .buffer = nb }) catch {
                spec.release();
                nb.drop();
                return;
            };
            break :blk nb;
        };
        c.wlr_scene_buffer_set_buffer(self.back_node, &buf.base);
        c.wlr_scene_buffer_set_dest_size(self.back_node, box.width, box.height);
        c.wlr_scene_node_set_position(&self.back_node.node, box.x, box.y);
        Backgrounds.store(&b.shown, spec);
    }

    /// wsback's RGB image as a buffer the scene stretches over the
    /// screen.
    fn backBuffer(img: *const raster.Image) !*PixelBuffer {
        const buf = try PixelBuffer.createAlpha(img.width, img.height);
        const n: usize = @as(usize, img.width) * img.height;
        for (0..n) |i| {
            const p = img.data[i * 3 ..][0..3];
            buf.pixels[i * 4 ..][0..4].* = .{ p[0], p[1], p[2], 0xff };
        }
        return buf;
    }

    // ---- the control socket ----

    /// `workspace ...` commands:
    ///   workspace                      the current workspace: N NAME
    ///   workspace list                 every workspace, `;`-separated
    ///   workspace switch|delete WS     WS = 1-based number or name
    ///   workspace rename WS NAME...
    ///   workspace move WS              the focused window
    ///   workspace next|prev|last|new
    ///   workspace set cycle|advance|pager on|off
    ///   workspace set position center|top|bottom|top_left|...|none
    ///   workspace pager [delay MS|default | speed SPEED|default]
    pub fn command(self: *Workspaces, it: *std.mem.TokenIterator(u8, .any), reply: []u8) []const u8 {
        const eql = std.mem.eql;
        const sub = it.next() orelse
            return std.fmt.bufPrint(reply, "{d} {s}", .{ self.current + 1, self.name(self.current) }) catch "error: reply too long";
        if (eql(u8, sub, "next")) {
            self.relativeChange(1);
        } else if (eql(u8, sub, "prev")) {
            self.relativeChange(-1);
        } else if (eql(u8, sub, "last")) {
            self.switchToLast();
        } else if (eql(u8, sub, "new")) {
            self.createAndSwitch();
        } else if (eql(u8, sub, "pager")) {
            return self.server.pager.command(it);
        } else if (eql(u8, sub, "list")) {
            var n: usize = 0;
            for (self.list.items, 0..) |w, i| {
                const part = std.fmt.bufPrint(reply[n..], "{s}{d} {s}{s}", .{ if (i == 0) "" else "; ", i + 1, w.name, if (i == self.current) " *" else "" }) catch return "error: reply too long";
                n += part.len;
            }
            return reply[0..n];
        } else if (eql(u8, sub, "set")) {
            const key = it.next() orelse return "error: usage: workspace set KEY VALUE";
            const val = it.next() orelse return "error: usage: workspace set KEY VALUE";
            if (eql(u8, key, "position")) {
                self.prefs.name_display_position = std.meta.stringToEnum(ws.DisplayPosition, val) orelse return "error: bad position";
                return "ok";
            }
            const on = if (eql(u8, val, "on")) true else if (eql(u8, val, "off")) false else return "error: value must be on or off";
            if (eql(u8, key, "cycle")) self.prefs.ws_cycle = on else if (eql(u8, key, "advance")) self.prefs.ws_advance = on else if (eql(u8, key, "pager")) self.prefs.enable_pager = on else return "error: unknown setting";
        } else if (eql(u8, sub, "switch") or eql(u8, sub, "delete") or eql(u8, sub, "rename") or eql(u8, sub, "move")) {
            const arg = it.next() orelse return "error: usage: workspace switch|delete|rename|move WS";
            const w = self.numberFromName(arg);
            if (w < 0 or w >= ws.MAX_WORKSPACES) return "error: no such workspace";
            const idx: u32 = @intCast(w);
            if (eql(u8, sub, "switch")) {
                self.switchTo(idx);
            } else if (eql(u8, sub, "delete")) {
                if (!self.delete(idx)) return "error: cannot delete";
            } else if (eql(u8, sub, "rename")) {
                if (idx >= self.count()) return "error: no such workspace";
                self.rename(idx, it.rest());
            } else {
                const v = self.server.focused orelse return "error: no focused window";
                if (idx >= self.count()) return "error: no such workspace";
                self.moveViewTo(v, idx);
            }
        } else return "error: unknown workspace command";
        return "ok";
    }
};

const ControlMask: u32 = 1 << 2;
