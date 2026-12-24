//! Window Maker's menus in the compositor: the root (applications) menu
//! from WMRootMenu, the window list (switchmenu.c), the window menu
//! (winmenu.c) and the workspace menu, shown as scene buffers on the menu
//! levels and driven by pointer and keyboard input. The menu logic itself
//! is in wm/menu.zig and wm/rootmenu.zig; this file connects it to the
//! server: painting, stacking, timers, input routing and commands.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const menu = @import("wm/menu.zig");
const rootmenu = @import("wm/rootmenu.zig");
const menucmd = @import("wm/menucmd.zig");
const texture = @import("wstk").texture;
const font = @import("wstk").font;
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const Shadow = @import("shadow.zig").Shadow;
const config = @import("wstk").defaults;
const gnustep_paths = @import("wstk").gnustep_paths;
const build_options = @import("build_options");
const dialog = @import("ui/dialog.zig");
const inspector = @import("inspector.zig");
const session = @import("session.zig");
const shortcuts = @import("shortcuts.zig");
const cursors = @import("cursors.zig");
const wl = @import("wl.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const Level = server_mod.Level;
const view_mod = @import("view.zig");
const View = view_mod.View;
const Menu = menu.Menu;
const Entry = menu.Entry;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.menus);

/// MAX_WINDOWLIST_WIDTH, MAX_WORKSPACENAME_WIDTH, MAX_WINDOW_SHORTCUTS.
const max_windowlist_width = 400;
const max_workspacename_width = 64;
const max_window_shortcuts = 10;
/// DEF_WINDOW_TITLE.
const def_window_title = "Untitled";
/// MC_WORKSPACE1 in workspace.c: New, Destroy Last, Last Used come first.
const mc_workspace1 = 3;

/// A menu's scene nodes: its buffer over its shadow, in a tree of their
/// own.
const Node = struct {
    menu: *Menu,
    tree: *scene.Tree,
    buffer: *scene.Buffer,
    shadow: Shadow,
    painted: bool = false,
    version: u32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    /// The entry painted selected, and the buffer shown: a new selection
    /// repaints only the entries it changes on a copy of it.
    selected: i32 = -1,
    last: ?*PixelBuffer = null,
    /// Lowered to the normal level (ChangeStackingLevel).
    lowered: bool = false,

    fn keep(n: *Node, pb: *PixelBuffer) void {
        if (n.last) |l| l.drop();
        n.last = pb;
    }

    fn destroy(n: *Node) void {
        if (n.last) |l| l.drop();
        n.tree.node().destroy();
        gpa.destroy(n);
    }
};

/// The window menu's entries (winmenu.c MC_*).
const MC = enum(i32) { maximize, othermax, miniaturize, shade, hide, moveresize, select, changewkspc, properties, options, relaunch, close, kill };
/// The Options submenu's first entries (WO_*).
const WO = enum(i32) { keep_on_top, keep_at_bottom, omnipresent };

const MaxEntry = struct { indicator: menu.Indicator, label: []const u8, key: []const u8, dirs: u32 };
const maximize_entries = [_]MaxEntry{
    .{ .indicator = .snap_v, .label = "Vertical", .key = "VMaximizeKey", .dirs = view_mod.MAX_VERTICAL },
    .{ .indicator = .snap_h, .label = "Horizontal", .key = "HMaximizeKey", .dirs = view_mod.MAX_HORIZONTAL },
    .{ .indicator = .central, .label = "Central", .key = "CenterKey", .dirs = view_mod.MAX_CENTRAL },
    .{ .indicator = .snap_lh, .label = "Left half", .key = "LHMaximizeKey", .dirs = view_mod.MAX_VERTICAL | view_mod.MAX_LEFTHALF },
    .{ .indicator = .snap_rh, .label = "Right half", .key = "RHMaximizeKey", .dirs = view_mod.MAX_VERTICAL | view_mod.MAX_RIGHTHALF },
    .{ .indicator = .snap_th, .label = "Top half", .key = "THMaximizeKey", .dirs = view_mod.MAX_HORIZONTAL | view_mod.MAX_TOPHALF },
    .{ .indicator = .snap_bh, .label = "Bottom half", .key = "BHMaximizeKey", .dirs = view_mod.MAX_HORIZONTAL | view_mod.MAX_BOTTOMHALF },
    .{ .indicator = .snap_tl, .label = "Top left", .key = "TLCMaximizeKey", .dirs = view_mod.MAX_LEFTHALF | view_mod.MAX_TOPHALF },
    .{ .indicator = .snap_tr, .label = "Top right", .key = "TRCMaximizeKey", .dirs = view_mod.MAX_RIGHTHALF | view_mod.MAX_TOPHALF },
    .{ .indicator = .snap_bl, .label = "Bottom left", .key = "BLCMaximizeKey", .dirs = view_mod.MAX_LEFTHALF | view_mod.MAX_BOTTOMHALF },
    .{ .indicator = .snap_br, .label = "Bottom right", .key = "BRCMaximizeKey", .dirs = view_mod.MAX_RIGHTHALF | view_mod.MAX_BOTTOMHALF },
    .{ .indicator = .snap_tiled, .label = "Tiled", .key = "MaximusKey", .dirs = view_mod.MAX_MAXIMUS },
};

const window_shortcut_keys = [_][]const u8{
    "WindowShortcut1Key", "WindowShortcut2Key", "WindowShortcut3Key", "WindowShortcut4Key", "WindowShortcut5Key",
    "WindowShortcut6Key", "WindowShortcut7Key", "WindowShortcut8Key", "WindowShortcut9Key", "WindowShortcut10Key",
};
const workspace_keys = [_][]const u8{
    "Workspace1Key", "Workspace2Key", "Workspace3Key", "Workspace4Key", "Workspace5Key",
    "Workspace6Key", "Workspace7Key", "Workspace8Key", "Workspace9Key", "Workspace10Key",
};
const move_to_workspace_keys = [_][]const u8{
    "MoveToWorkspace1Key", "MoveToWorkspace2Key", "MoveToWorkspace3Key", "MoveToWorkspace4Key", "MoveToWorkspace5Key",
    "MoveToWorkspace6Key", "MoveToWorkspace7Key", "MoveToWorkspace8Key", "MoveToWorkspace9Key", "MoveToWorkspace10Key",
};

/// A menu for an application icon, the Dock or the Clip, which the icons
/// code builds and fills; menus only show it and track the pointer.
pub const IconMenuRequest = struct {
    menu: *Menu,
    x: i32,
    y: i32,
    /// The X button that opened it, which ends the forwarded press.
    button: u32,
};

pub const Menus = struct {
    server: *Server,
    ctx: menu.Context,
    loader: rootmenu.Loader = undefined,
    title_font: ?*font.WMFont = null,
    entry_font: ?*font.WMFont = null,
    /// Scene buffers of the menus that were ever shown, bottom to top.
    nodes: std.ArrayList(*Node) = .empty,
    timers: [3]?*c.struct_wl_event_source = @splat(null),

    /// scr->switch_menu.
    switch_menu: ?*Menu = null,
    /// scr->window_menu, the window it is open for, and its Move To
    /// submenu (scr->workspace_submenu).
    window_menu: ?*Menu = null,
    window_menu_view: ?*View = null,
    workspace_submenu: ?*Menu = null,
    /// scr->workspace_menu: the root menu's WORKSPACE_MENU.
    workspace_menu: ?*Menu = null,
    /// scr->clip_ws_menu: the Clip's untitled workspace menu.
    clip_ws_menu: ?*Menu = null,

    // IsDoubleClick for menu windows.
    last_click_time: u32 = 0,
    last_click_button: u32 = 0,
    last_click_menu: ?*Menu = null,

    /// The workspace "Rename Workspace" is asking for, or -1.
    rename_workspace: i32 = -1,

    /// Keys whose press went to a menu, so their release does too.
    keys_held: std.StaticBitSet(1024) = .empty,

    // The workspaces' changed, created, destroyed and renamed signals.
    ws_changed: c.struct_wl_listener = .{},
    ws_created: c.struct_wl_listener = .{},
    ws_destroyed: c.struct_wl_listener = .{},
    ws_renamed: c.struct_wl_listener = .{},

    pub fn init(m: *Menus, s: *Server) !void {
        m.* = .{ .server = s, .ctx = .{ .gpa = gpa, .style = undefined, .hooks = hooksFor(m) } };
        try m.loadStyle();
        errdefer m.releaseFonts();
        const home = gnustep_paths.homeDir(s.opts.env);
        try m.loader.init(.{
            .gpa = gpa,
            .io = s.opts.io,
            .env = s.opts.env,
            .home = home,
            .pkgdatadir = build_options.pkgdatadir,
            .pkgconfdir = build_options.pkgconfdir,
            .menus = &m.ctx,
            .actions = .{ .ctx = m, .run = runRootCommand, .workspace_menu = makeRootWorkspaceMenu, .windows_menu = makeRootWindowsMenu, .warn = warn },
        });
        m.loadPrefs();
        const ev = &s.workspaces.events;
        wl.connect(&ev.changed, Menus, "ws_changed", m, onWorkspaces);
        wl.connect(&ev.created, Menus, "ws_created", m, onWorkspaces);
        wl.connect(&ev.destroyed, Menus, "ws_destroyed", m, onWorkspaces);
        wl.connect(&ev.renamed, Menus, "ws_renamed", m, onWorkspaceRenamed);
        menu.track_hooks = .{ .switch_menu_button3 = switchMenuButton3, .edit_entry = editEntry };
    }

    /// Destroys every menu. Run after the clients are gone, before the
    /// scene is.
    pub fn deinit(m: *Menus) void {
        inline for (.{ "ws_changed", "ws_created", "ws_destroyed", "ws_renamed" }) |f| wl.disconnect(&@field(m, f));
        m.loader.deinit();
        if (m.window_menu) |w| w.destroy(true);
        if (m.switch_menu) |w| w.destroy(true);
        for (m.timers) |t| if (t) |src| {
            _ = c.wl_event_source_remove(src);
        };
        for (m.nodes.items) |n| n.destroy();
        m.nodes.deinit(gpa);
        m.releaseFonts();
    }

    fn warn(msg: []const u8) void {
        log.warn("{s}", .{msg});
    }

    // ---- look and preferences ----

    fn releaseFonts(m: *Menus) void {
        if (m.title_font) |f| f.release();
        if (m.entry_font) |f| f.release();
        m.title_font = null;
        m.entry_font = null;
    }

    /// The WScreen menu look from the theme.
    fn loadStyle(m: *Menus) !void {
        const s = m.server;
        const t = &s.theme;
        const tf = try s.fonts.getFont(t.menu_title_font);
        errdefer tf.release();
        const ef = try s.fonts.getFont(t.menu_text_font);
        m.releaseFonts();
        m.title_font = tf;
        m.entry_font = ef;
        m.ctx.style = .{
            .title_font = tf,
            .entry_font = ef,
            .title_texture = &t.menu_title_texture,
            .item_texture = &t.menu_text_texture,
            .aux_texture = texture.Texture.makeSolid(widen(t.menu_text_texture.normal)),
            .title_color = t.menu_title_color,
            .text_color = t.menu_text_color,
            .disabled_color = t.menu_disabled_color,
            .highlight_color = t.highlight_color,
            .highlight_text_color = t.highlight_text_color,
            .border_color = t.frame_border_color,
            .border_width = @intCast(t.frame_border_width),
            .title_clearance = t.menu_title_clearance,
            .title_min_height = t.menu_title_min_height,
            .title_max_height = t.menu_title_max_height,
            .text_clearance = t.menu_text_clearance,
            .menu_style = s.settings.defaults.enumeration("MenuStyle", config.MenuStyle),
            .title_style = t.title_style,
            .close_button = &t.button_close,
        };
    }

    /// The 8-bit texture colour as an XColor.
    fn widen(col: anytype) config.Color {
        return .{ .red = @as(u16, col.red) * 257, .green = @as(u16, col.green) * 257, .blue = @as(u16, col.blue) * 257 };
    }

    fn loadPrefs(m: *Menus) void {
        const d = &m.server.settings.defaults;
        m.ctx.prefs = .{
            .wrap_menus = d.boolean("WrapMenus"),
            .align_menus = d.boolean("AlignSubmenus"),
            .scrollable_menus = d.boolean("ScrollableMenus"),
            .scroll_speed = d.enumeration("MenuScrollSpeed", config.Speed),
            .vi_key_menus = d.boolean("ViKeyMenus"),
            .dblclick_time = @intCast(d.int("DoubleClickTime")),
        };
        m.loader.modifiers = d.opts.modifiers;
    }

    /// The WindowMaker domain was reloaded: new preferences and look
    /// (the menus' WNMenuAppearanceSettingsChanged observer).
    pub fn applySettings(m: *Menus) void {
        m.loadStyle() catch |e| log.err("cannot load the menu fonts: {t}", .{e});
        m.loadPrefs();
        for (m.nodes.items) |n| {
            n.menu.realize() catch {};
            n.painted = false;
        }
        m.sync();
    }

    // ---- hooks for wm/menu.zig ----

    fn hooksFor(m: *Menus) menu.Hooks {
        return .{
            .ctx = m,
            .head_for_pointer = headForPointer,
            .head_for_point = headForPoint,
            .pointer = pointerHook,
            .screen_width = screenWidth,
            .menu_at = menuAtHook,
            .raise = raiseHook,
            .lower = lowerHook,
            .set_level = setLevelHook,
            .arm_timer = armTimer,
            .cancel_timer = cancelTimer,
            .destroyed = destroyedHook,
        };
    }

    fn self(ctx: *anyopaque) *Menus {
        return @ptrCast(@alignCast(ctx));
    }

    fn headAt(m: *Menus, x: f64, y: f64) menu.Rect {
        const s = m.server;
        var out = c.wlr_output_layout_output_at(s.output_layout, x, y);
        if (out == null and s.outputs.items.len > 0) out = s.outputs.items[0].wlr_output;
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, out, &box);
        return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
    }

    fn headForPointer(ctx: *anyopaque) menu.Rect {
        const m = self(ctx);
        return m.headAt(m.server.cursor.x, m.server.cursor.y);
    }

    fn headForPoint(ctx: *anyopaque, x: i32, y: i32) menu.Rect {
        return self(ctx).headAt(@floatFromInt(x), @floatFromInt(y));
    }

    fn pointerHook(ctx: *anyopaque) menu.Point {
        return self(ctx).pointer();
    }

    fn pointer(m: *Menus) menu.Point {
        return .{ .x = @intFromFloat(@floor(m.server.cursor.x)), .y = @intFromFloat(@floor(m.server.cursor.y)) };
    }

    fn screenSize(m: *Menus) menu.Rect {
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(m.server.output_layout, null, &box);
        return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
    }

    fn screenWidth(ctx: *anyopaque) i32 {
        return self(ctx).screenSize().w;
    }

    fn menuAtHook(ctx: *anyopaque, x: i32, y: i32) ?*Menu {
        return self(ctx).menuAt(x, y);
    }

    /// The topmost mapped menu whose frame holds the point: main menus,
    /// then submenus, then lowered menus.
    pub fn menuAt(m: *Menus, x: i32, y: i32) ?*Menu {
        for ([_]Level{ .main_menu, .submenu, .normal }) |lvl| {
            var i = m.nodes.items.len;
            while (i > 0) {
                i -= 1;
                const n = m.nodes.items[i];
                const mm = n.menu;
                if (!mm.mapped or m.levelOf(n) != lvl) continue;
                if (x >= mm.frame_x and y >= mm.frame_y and x < mm.frame_x + mm.outerWidth() and y < mm.frame_y + mm.outerHeight()) return mm;
            }
        }
        return null;
    }

    fn levelOf(_: *Menus, n: *const Node) Level {
        if (n.lowered) return .normal;
        return if (n.menu.main_menu) .main_menu else .submenu;
    }

    fn nodeOf(m: *Menus, mm: *Menu) ?*Node {
        _ = m;
        const p = mm.node orelse return null;
        return @ptrCast(@alignCast(p));
    }

    fn ensureNode(m: *Menus, mm: *Menu) ?*Node {
        if (m.nodeOf(mm)) |n| return n;
        const n = gpa.create(Node) catch return null;
        const tree = scene.Tree.create((m.server.level(if (mm.main_menu) .main_menu else .submenu))) orelse {
            gpa.destroy(n);
            return null;
        };
        const shadow = Shadow.init(tree) catch null;
        const content = if (shadow != null) scene.Buffer.create(tree, null) else null;
        if (content == null) {
            tree.node().destroy();
            gpa.destroy(n);
            return null;
        }
        tree.node().setEnabled(false);
        n.* = .{ .menu = mm, .tree = tree, .buffer = content.?, .shadow = shadow.? };
        m.nodes.append(gpa, n) catch {
            tree.node().destroy();
            gpa.destroy(n);
            return null;
        };
        mm.node = n;
        return n;
    }

    fn moveNode(m: *Menus, n: *Node, top: bool) void {
        for (m.nodes.items, 0..) |x, i| if (x == n) {
            _ = m.nodes.orderedRemove(i);
            break;
        };
        if (top) m.nodes.append(gpa, n) catch {} else m.nodes.insert(gpa, 0, n) catch {};
    }

    fn raiseHook(ctx: *anyopaque, mm: *Menu) void {
        const m = self(ctx);
        const n = m.ensureNode(mm) orelse return;
        m.moveNode(n, true);
        n.tree.node().raiseToTop();
    }

    fn lowerHook(ctx: *anyopaque, mm: *Menu) void {
        const m = self(ctx);
        const n = m.ensureNode(mm) orelse return;
        m.moveNode(n, false);
        n.tree.node().lowerToBottom();
    }

    fn setLevelHook(ctx: *anyopaque, mm: *Menu, lowered: bool) void {
        const m = self(ctx);
        const n = m.ensureNode(mm) orelse return;
        n.lowered = lowered;
        n.tree.node().reparent(m.server.level(m.levelOf(n)));
    }

    fn timerCallback(comptime t: menu.Timer) *const fn (?*anyopaque) callconv(.c) c_int {
        return struct {
            fn f(data: ?*anyopaque) callconv(.c) c_int {
                const m: *Menus = @ptrCast(@alignCast(data));
                menu.timerFired(&m.ctx, t);
                m.sync();
                return 0;
            }
        }.f;
    }

    fn armTimer(ctx: *anyopaque, t: menu.Timer, ms: u32) void {
        const m = self(ctx);
        const i = @backingInt(t);
        if (m.timers[i] == null) {
            const cb = switch (t) {
                inline else => |tt| timerCallback(tt),
            };
            m.timers[i] = c.wl_event_loop_add_timer(m.server.loop, cb, m);
        }
        if (m.timers[i]) |src| _ = c.wl_event_source_timer_update(src, @intCast(@max(ms, 1)));
    }

    fn cancelTimer(ctx: *anyopaque, t: menu.Timer) void {
        const m = self(ctx);
        if (m.timers[@backingInt(t)]) |src| _ = c.wl_event_source_timer_update(src, 0);
    }

    fn destroyedHook(ctx: *anyopaque, mm: *Menu) void {
        const m = self(ctx);
        if (m.nodeOf(mm)) |n| {
            for (m.nodes.items, 0..) |x, i| if (x == n) {
                _ = m.nodes.orderedRemove(i);
                break;
            };
            n.destroy();
            mm.node = null;
        }
        if (m.last_click_menu == mm) m.last_click_menu = null;
        inline for (.{ "switch_menu", "window_menu", "workspace_submenu", "workspace_menu", "clip_ws_menu" }) |f| {
            if (@field(m, f) == mm) @field(m, f) = null;
        }
        if (m.window_menu == null) m.window_menu_view = null;
    }

    // ---- painting ----

    /// Shows the menus as they are now: repaints the ones that changed,
    /// moves them and hides the unmapped ones.
    pub fn sync(m: *Menus) void {
        m.refreshSwitchStates();
        for (m.nodes.items) |n| {
            const mm = n.menu;
            if (!mm.mapped) {
                n.tree.node().setEnabled(false);
                continue;
            }
            const w = mm.outerWidth();
            const h = mm.outerHeight();
            const stale = if (n.last) |l| l.scale != buffer.chrome_scale else true;
            if (!n.painted or stale or n.version != mm.version or w != n.width or h != n.height) {
                if (w > 0 and h > 0) {
                    const pb = PixelBuffer.createChrome(@intCast(w), @intCast(h)) catch continue;
                    menu.render(mm, pb.canvas());
                    pb.present(n.buffer);
                    n.keep(pb);
                }
                n.painted = true;
                n.version = mm.version;
                n.width = w;
                n.height = h;
            } else if (n.selected != mm.selected) {
                // The entries selected before and now, on the rest.
                const pb = n.last.?.copy() catch continue;
                const cv = pb.canvas();
                var d: ?font.Canvas.Clip = null;
                for ([2]i32{ n.selected, mm.selected }) |i| {
                    const r = menu.renderEntry(mm, cv, i);
                    if (r.w <= 0) continue;
                    const e = cv.deviceRect(r);
                    d = if (d) |o| .{ .x0 = @min(o.x0, e.x0), .y0 = @min(o.y0, e.y0), .x1 = @max(o.x1, e.x1), .y1 = @max(o.y1, e.y1) } else e;
                }
                if (d) |dd| pb.presentDamaged(n.buffer, dd) else pb.present(n.buffer);
                n.keep(pb);
            }
            n.selected = mm.selected;
            // Menus cast the smaller shadow of windows without the focus.
            n.shadow.setEnabled(m.server.theme.window_shadows);
            n.shadow.update(w, h, .inactive, .{});
            // On a device pixel, so the menu shows unresampled; input
            // follows it there.
            const at = n.tree.node();
            mm.frame_x, mm.frame_y = buffer.snap(.{ at.x, at.y }, mm.frame_x, mm.frame_y);
            n.tree.node().setPosition(mm.frame_x, mm.frame_y);
            n.tree.node().setEnabled(true);
        }
    }

    // ---- input ----

    /// Whether menus hold the pointer (a press on a menu is being tracked,
    /// or a title or close button is held).
    pub fn grabbing(m: *const Menus) bool {
        return m.ctx.grabbing();
    }

    /// Pointer motion. True when a menu grab takes it from everything else.
    pub fn motion(m: *Menus) bool {
        const p = m.pointer();
        const was_dragging = m.titleDragging();
        const taken = menu.motion(&m.ctx, p.x, p.y);
        // menuTitleMouseDown grabs with MoveCursor once the drag starts.
        if (!was_dragging and m.titleDragging()) cursors.set(m.server, .move);
        // Motion changes only what is shown; with no menu up, the next
        // sync that shows one brings the rest up to date.
        if (m.anyShown()) m.sync();
        return taken;
    }

    /// Whether a menu is mapped, or still shown from before it was unmapped.
    fn anyShown(m: *const Menus) bool {
        for (m.nodes.items) |n| if (n.menu.mapped or n.tree.node().isEnabled()) return true;
        return false;
    }

    fn titleDragging(m: *const Menus) bool {
        return if (m.ctx.title_grab) |g| g.started else false;
    }

    /// IsDoubleClick on a menu window.
    fn isDoubleClick(m: *Menus, time: u32, xb: u32, mm: *Menu) bool {
        if (m.last_click_time > 0 and time -% m.last_click_time <= m.ctx.prefs.dblclick_time and xb == m.last_click_button and mm == m.last_click_menu) {
            m.last_click_time = 0;
            return true;
        }
        m.last_click_time = time;
        m.last_click_button = xb;
        m.last_click_menu = mm;
        return false;
    }

    /// A button press or release (X button numbers). True when it belongs
    /// to the menus and nothing else may see it.
    pub fn button(m: *Menus, time: u32, xb: u32, mods: u32, pressed: bool) bool {
        defer m.sync();
        const ctx = &m.ctx;
        if (!pressed) {
            const was_dragging = m.titleDragging();
            const taken = menu.release(ctx, xb);
            if (was_dragging and !m.titleDragging()) cursors.set(m.server, .root);
            return taken;
        }
        // keyboardMenu ends on any press, which is then handled as usual.
        if (ctx.keynav != null) menu.endKeyNav(ctx);
        if (ctx.grabbing()) return true;
        if (xb < 1 or xb > 3) return false;
        const p = m.pointer();
        menu.scrollPressStart(ctx, p.x, p.y);
        defer menu.scrollPressEnd(ctx);
        const target = m.menuAt(p.x, p.y) orelse {
            // Unlike Window Maker, a press outside the menus closes them,
            // and then goes on to what is under the pointer.
            m.closeUnpinned();
            return false;
        };
        const dbl = m.isDoubleClick(time, xb, target);
        menu.press(ctx, target, .{ .button = xb, .state = mods, .x = p.x, .y = p.y, .double_click = dbl });
        return true;
    }

    /// Closes every menu that is not torn off, and clears the selection of
    /// those that are, whose submenus close with it.
    fn closeUnpinned(m: *Menus) void {
        for (m.nodes.items) |n| if (n.menu.mapped and n.menu.buttoned) n.menu.selectEntry(-1);
        if (m.window_menu) |wm| if (wm.mapped and !wm.buttoned) m.closeWindowMenu();
        for (m.nodes.items) |n| if (n.menu.mapped and !n.menu.buttoned) {
            n.menu.selectEntry(-1);
            n.menu.unmap();
        };
    }

    /// A press on the root window (executeButtonAction): opens the menu
    /// the button's MouseXButtonAction names and hands it the press.
    /// False when the action is not a menu.
    pub fn rootPress(m: *Menus, xb: u32, mods: u32) bool {
        const d = &m.server.settings.defaults;
        const action = switch (xb) {
            1 => d.enumeration("MouseLeftButtonAction", config.MouseAction),
            2 => d.enumeration("MouseMiddleButtonAction", config.MouseAction),
            3 => d.enumeration("MouseRightButtonAction", config.MouseAction),
            else => return false,
        };
        const p = m.pointer();
        const target: ?*Menu = switch (action) {
            .open_applications_menu => blk: {
                m.loaderOpen(p.x, p.y, false);
                break :blk m.loader.root_menu;
            },
            .open_window_list_menu => blk: {
                m.openSwitchMenuNoSync(p.x, p.y, false);
                break :blk m.switch_menu;
            },
            else => return false,
        };
        // The "ugly hack": the press goes on to the menu's frame.
        if (target) |t| {
            const to = if (t.brother.mapped) t.brother else t;
            menu.press(&m.ctx, to, .{ .button = xb, .state = mods, .x = p.x, .y = p.y, .on_frame = true });
        }
        m.sync();
        return true;
    }

    /// A key event. True when it belongs to a menu (keyboard navigation).
    pub fn keyEvent(m: *Menus, kb: *c.struct_wlr_keyboard, keycode: u32, pressed: bool) bool {
        if (keycode >= m.keys_held.capacity()) return false;
        if (!pressed) {
            if (!m.keys_held.isSet(keycode)) return false;
            m.keys_held.unset(keycode);
            return true;
        }
        if (m.ctx.keynav == null and m.ctx.scroll == null) return false;
        if (m.server.protocols.overlayHoldsKeyboard()) return false;
        const state = kb.xkb_state orelse return false;
        const sym = c.xkb_state_key_get_one_sym(state, keycode + 8);
        var buf: [16]u8 = undefined;
        const n = c.xkb_state_key_get_utf8(state, keycode + 8, &buf, buf.len);
        const ch: u8 = if (n > 0) buf[0] else 0;
        const taken = menu.key(&m.ctx, sym, ch);
        m.sync();
        if (taken) m.keys_held.set(keycode);
        return taken;
    }

    // ---- the root menu ----

    fn loaderOpen(m: *Menus, x: i32, y: i32, keyboard: bool) void {
        const r = m.screenSize();
        m.loader.screen_width = r.w;
        m.loader.screen_height = r.h;
        if (c.getenv("WAYLAND_DISPLAY")) |d| m.loader.display = std.mem.span(d);
        m.loader.open(x, y, keyboard);
    }

    /// OpenRootMenu.
    pub fn openRootMenu(m: *Menus, x: i32, y: i32, keyboard: bool) void {
        m.loaderOpen(x, y, keyboard);
        m.sync();
    }

    /// wRootMenuPerformShortcut for a key (xkb keycode) with modifiers.
    pub fn performShortcut(m: *Menus, keycode: u32, mods: u32) bool {
        const keymap = m.server.vkbd.keymap orelse return false;
        var syms: [8]u32 = undefined;
        var count: usize = 0;
        const levels = c.xkb_keymap_num_levels_for_key(keymap, keycode, 0);
        var l: u32 = 0;
        while (l < levels and count < syms.len) : (l += 1) {
            var ks: [*c]const c.xkb_keysym_t = null;
            const n = c.xkb_keymap_key_get_syms_by_level(keymap, keycode, 0, l, &ks);
            if (n > 0) {
                syms[count] = ks[0];
                count += 1;
            }
        }
        var ran = false;
        for (syms[0..count]) |sym| {
            if (m.loader.performShortcut(mods, sym)) {
                ran = true;
                break;
            }
        }
        m.sync();
        return ran;
    }

    fn runRootCommand(ctx: *anyopaque, cmd: rootmenu.Command, arg: ?[]const u8) void {
        const m = self(ctx);
        const s = m.server;
        switch (cmd) {
            .exec => s.ui.executeInputCommand(arg orelse return),
            .exit => s.ui.exitCommand(false),
            .exit_quick => s.ui.exitCommand(true),
            .shutdown => s.ui.shutdownCommand(false),
            .shutdown_quick => s.ui.shutdownCommand(true),
            .restart => session.restart(s, arg),
            .refresh => {},
            .arrange_icons => s.icons.arrange(true),
            .show_all => s.icons.showAll(),
            .hide_others => if (s.focused) |v| s.icons.hideOthers(v),
            .save_session => session.saveSessionCommand(s),
            .clear_session => session.clearSessionCommand(s),
            .info_panel => s.ui.showInfoPanel(),
            .legal_panel => s.ui.showLegalPanel(),
            .open_menu, .open_plmenu, .xdg_menu => {},
        }
    }

    /// Control-click on an editable entry, a workspace of a workspace menu
    /// (after New, Destroy Last and Last Used): the root menu closes and
    /// "Rename Workspace" asks for the workspace's new name.
    fn editEntry(ctx: *anyopaque, mm: *Menu, entry_no: i32) void {
        _ = mm;
        const m = self(ctx);
        const number = entry_no - mc_workspace1;
        if (number < 0 or number >= m.server.workspaces.count()) return;
        if (m.loader.root_menu) |r| r.unmap();
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "Type the name for workspace {d}:", .{number + 1}) catch return;
        m.rename_workspace = number;
        m.server.ui.inputDialog("Rename Workspace", msg, m.server.workspaces.name(@intCast(number)), onRenameAnswer, m);
        m.sync();
    }

    fn onRenameAnswer(ctx: ?*anyopaque, a: dialog.Answer) void {
        const m: *Menus = @ptrCast(@alignCast(ctx.?));
        const number = m.rename_workspace;
        m.rename_workspace = -1;
        if (a.result != .default or number < 0) return;
        m.server.workspaces.rename(@intCast(number), a.text orelse "");
    }

    // ---- shortcut labels ----

    /// GetShortcutKey for a key binding option, or null when it is unbound.
    fn keyLabel(m: *Menus, comptime option: []const u8) ?[]u8 {
        return m.shortcutLabel(m.server.settings.defaults.keybind(option));
    }

    fn keyLabelAt(m: *Menus, comptime options: []const []const u8, i: usize) ?[]u8 {
        inline for (options, 0..) |o, j| if (i == j) return m.keyLabel(o);
        return null;
    }

    /// GetShortcutKey: the modifier labels and the name of the unshifted
    /// keysym of the first key that produces the binding's keysym.
    fn shortcutLabel(m: *Menus, sc: config.Shortcut) ?[]u8 {
        if (sc.keysym == 0) return null;
        const keymap = m.server.vkbd.keymap orelse return null;
        var name_buf: [64]u8 = undefined;
        const name = blk: {
            var kc = c.xkb_keymap_min_keycode(keymap);
            const max = c.xkb_keymap_max_keycode(keymap);
            while (kc <= max) : (kc += 1) {
                const levels = c.xkb_keymap_num_levels_for_key(keymap, kc, 0);
                var l: u32 = 0;
                while (l < levels) : (l += 1) {
                    var syms: [*c]const c.xkb_keysym_t = null;
                    const n = c.xkb_keymap_key_get_syms_by_level(keymap, kc, 0, l, &syms);
                    if (n < 1 or syms[0] != sc.keysym) continue;
                    var base: [*c]const c.xkb_keysym_t = null;
                    if (c.xkb_keymap_key_get_syms_by_level(keymap, kc, 0, 0, &base) < 1) break :blk null;
                    const len = c.xkb_keysym_get_name(base[0], &name_buf, name_buf.len);
                    if (len <= 0) break :blk null;
                    break :blk name_buf[0..@intCast(len)];
                }
            }
            break :blk null;
        } orelse return null;
        const d = &m.server.settings.defaults;
        var labels: [7]?[]const u8 = undefined;
        for (&labels, d.modifier_labels) |*l, s| l.* = s;
        return menucmd.shortcutKey(gpa, d.opts.modifiers, labels, sc.modifiers, name) catch null;
    }

    // ---- the window list (switchmenu.c) ----

    fn menusOf(mm: *const Menu) *Menus {
        return @fieldParentPtr("ctx", mm.ctx);
    }

    fn viewOf(e: *const Entry) ?*View {
        if (e.data == 0) return null;
        return @ptrFromInt(e.data);
    }

    /// OpenSwitchMenu.
    pub fn openSwitchMenu(m: *Menus, x: i32, y: i32, keyboard: bool) void {
        m.openSwitchMenuNoSync(x, y, keyboard);
        m.sync();
    }

    fn openSwitchMenuNoSync(m: *Menus, x: i32, y: i32, keyboard: bool) void {
        const r = m.screenSize();
        if (m.switch_menu) |sm| {
            if (sm.mapped) {
                if (!sm.buttoned) {
                    sm.unmap();
                } else {
                    raiseHook(m, sm);
                    if (keyboard) sm.mapAt(0, 0, true) else sm.mapCopyAt(x - @divTrunc(sm.width, 2), y);
                }
            } else {
                var yy = y;
                if (keyboard and x == @divTrunc(r.w, 2) and y == @divTrunc(r.h, 2)) yy = y - @divTrunc(sm.coreHeight(), 2);
                sm.mapAt(x - @divTrunc(sm.width, 2), yy, keyboard);
            }
            return;
        }
        const sm = Menu.create(&m.ctx, "Windows", true) catch return;
        m.switch_menu = sm;
        m.fillSwitchMenu();
        sm.ensureRealized();
        var nx: i32 = x - @divTrunc(sm.width, 2);
        var ny: i32 = y;
        if (keyboard and x == 0 and y == 0) {
            nx = 0;
            ny = 0;
        } else if (keyboard and x == @divTrunc(r.w, 2) and y == @divTrunc(r.h, 2)) {
            ny = y - @divTrunc(sm.coreHeight(), 2);
        }
        sm.mapAt(nx, ny, keyboard);
    }

    /// Adds every window, focused first (scr->focused_window, then prev).
    fn fillSwitchMenu(m: *Menus) void {
        var i = m.server.views.items.len;
        while (i > 0) {
            i -= 1;
            m.switchAdd(m.server.views.items[i]);
        }
    }

    fn switchIndex(m: *Menus, v: *const View) ?i32 {
        const sm = m.switch_menu orelse return null;
        for (sm.entries(), 0..) |e, i| if (e.data == @intFromPtr(v)) return @intCast(i);
        return null;
    }

    /// menuIndexForWindow.
    fn menuIndexForWindow(sm: *Menu, v: *View, old_pos: i32) i32 {
        if (sm.count() <= old_pos) return -1;
        var move_down: i32 = 0;
        for (sm.entries(), 0..) |e, i| {
            const tw = viewOf(e) orelse continue;
            if (tw == v) move_down = 1;
            if (tw.omnipresent or (tw != v and tw.workspace >= v.workspace))
                return @as(i32, @intCast(i)) - move_down;
        }
        return sm.count();
    }

    fn workspaceRtext(m: *Menus, v: *View) ?[]u8 {
        var buf: WorkspaceLabel = undefined;
        return gpa.dupe(u8, m.workspaceLabel(v, &buf)) catch null;
    }

    const WorkspaceLabel = [max_workspacename_width + 8]u8;

    /// A window's workspace as its Window List entry shows it, in `buf`.
    fn workspaceLabel(m: *Menus, v: *View, buf: *WorkspaceLabel) []const u8 {
        if (v.omnipresent) return "[*]";
        // An omnipresent window keeps the number of a workspace that may
        // since have been deleted.
        const name = if (v.workspace < m.server.workspaces.count()) m.server.workspaces.name(v.workspace) else "";
        // snprintf with a MAX_WORKSPACENAME_WIDTH buffer.
        const full = std.fmt.bufPrint(buf, "[{s}]", .{name}) catch buf[0..];
        return full[0..@min(full.len, max_workspacename_width - 1)];
    }

    fn windowTitle(m: *Menus, v: *View) ?[]u8 {
        const title: []const u8 = if (v.frame.title) |t| t else def_window_title;
        return font.shrinkString(gpa, m.entry_font.?, title, max_windowlist_width) catch null;
    }

    /// UpdateSwitchMenu(ACTION_ADD).
    fn switchAdd(m: *Menus, v: *View) void {
        const sm = m.switch_menu orelse return;
        if (v.flags.skip_window_list or m.switchIndex(v) != null) return;
        const t = m.windowTitle(v) orelse return;
        defer gpa.free(t);
        const idx: i32 = if (v.omnipresent) -1 else menuIndexForWindow(sm, v, 0);
        const e = sm.insertCallback(idx, t, focusWindow, @intFromPtr(v)) catch return;
        e.indicator = true;
        e.setRtext(gpa, m.workspaceRtext(v));
        if (v.hidden) {
            e.indicator_type = .miniwindow;
            e.indicator_on = true;
        } else if (v.focused) {
            e.indicator_type = .diamond;
            e.indicator_on = true;
        } else if (v.shaded) {
            e.indicator_type = .shaded;
            e.indicator_on = true;
        }
        sm.realize() catch {};
        checkVisibility(sm);
    }

    /// UpdateSwitchMenu with ACTION_ADD (`add`) or ACTION_REMOVE.
    pub fn updateSwitchMenu(m: *Menus, v: *View, add: bool) void {
        if (add) m.switchAdd(v) else m.switchRemove(v);
        m.sync();
    }

    /// UpdateSwitchMenu(ACTION_REMOVE).
    fn switchRemove(m: *Menus, v: *View) void {
        const sm = m.switch_menu orelse return;
        const i = m.switchIndex(v) orelse return;
        sm.removeItem(i);
        sm.realize() catch {};
        checkVisibility(sm);
    }

    /// UpdateSwitchMenu(ACTION_CHANGE): the title changed.
    fn switchRetitle(m: *Menus, v: *View) void {
        const sm = m.switch_menu orelse return;
        const i = m.switchIndex(v) orelse return;
        const t = m.windowTitle(v) orelse return;
        defer gpa.free(t);
        sm.entry(i).setText(gpa, t) catch return;
        sm.realize() catch {};
        checkVisibility(sm);
    }

    /// UpdateSwitchMenu(ACTION_CHANGE_STATE) for every window: focus,
    /// shading and miniaturization change the indicators.
    fn refreshSwitchStates(m: *Menus) void {
        const sm = m.switch_menu orelse return;
        m.refreshSwitchWorkspaces(sm);
        var changed = false;
        for (sm.entries()) |e| {
            const v = viewOf(e) orelse continue;
            var t: menu.Indicator = .diamond;
            var on = v.focused;
            if (v.hidden) {
                t = .miniwindow;
                on = true;
            } else if (v.shaded and !v.focused) {
                t = .shaded;
                on = true;
            }
            if (!on and !e.indicator_on) continue;
            if (e.indicator_type != t or e.indicator_on != on) {
                e.indicator_type = t;
                e.indicator_on = on;
                changed = true;
            }
        }
        if (changed) {
            sm.changed();
            sm.brother.changed();
        }
    }

    /// UpdateSwitchMenu(ACTION_CHANGE_WORKSPACE) and the workspace name
    /// observer for every entry whose workspace label is out of date: a
    /// window moved, became omnipresent or its workspace was renamed.
    fn refreshSwitchWorkspaces(m: *Menus, sm: *Menu) void {
        var any = false;
        var i: i32 = 0;
        while (i < sm.count()) : (i += 1) {
            const e = sm.entry(i);
            const v = viewOf(e) orelse continue;
            var label: WorkspaceLabel = undefined;
            const now = m.workspaceLabel(v, &label);
            if (e.rtext != null and std.mem.eql(u8, e.rtext.?, now)) continue;
            const rt = gpa.dupe(u8, now) catch continue;
            any = true;
            const text = gpa.dupe(u8, e.text) catch {
                gpa.free(rt);
                continue;
            };
            defer gpa.free(text);
            const it = e.indicator_type;
            const ion = e.indicator_on;
            const idx: i32 = if (v.omnipresent) -1 else menuIndexForWindow(sm, v, i);
            sm.removeItem(i);
            const ne = sm.insertCallback(idx, text, focusWindow, @intFromPtr(v)) catch {
                gpa.free(rt);
                continue;
            };
            ne.setRtext(gpa, rt);
            ne.indicator = true;
            ne.indicator_type = it;
            ne.indicator_on = ion;
        }
        if (any) {
            sm.realize() catch {};
            checkVisibility(sm);
        }
    }

    /// The "bring it to a visible place" check after an update.
    fn checkVisibility(sm: *Menu) void {
        const tmp = sm.top_width + 5;
        if (sm.frame_x < tmp - sm.width) sm.move(tmp - sm.width, sm.frame_y, 0);
    }

    /// focusWindow: wWindowSingleFocus.
    fn focusWindow(mm: *Menu, e: *Entry) void {
        const m = menusOf(mm);
        const v = viewOf(e) orelse return;
        m.makeWindowVisible(v);
    }

    /// wMakeWindowVisible.
    pub fn makeWindowVisible(m: *Menus, v: *View) void {
        const s = m.server;
        s.workspaces.switchTo(v.workspace);
        if (v.shaded) v.unshade();
        if (v.hidden) {
            s.icons.deiconify(v);
        } else {
            if (!v.flags.no_focusable) s.focusView(v);
            v.raise();
        }
    }

    /// The root menu's WINDOWS_MENU (addWindowsMenu).
    fn makeRootWindowsMenu(ctx: *anyopaque) ?*Menu {
        const m = self(ctx);
        const list = Menu.create(&m.ctx, "Window List", false) catch return null;
        // A standalone "Windows" menu gives way; one inside the old root
        // menu goes with it.
        if (m.switch_menu) |old| if (old.parent == null) old.destroy(true);
        m.switch_menu = list;
        m.fillSwitchMenu();
        return list;
    }

    /// The window list's Button3 on an entry: that window's menu
    /// (OpenWindowMenu2), which takes the press.
    fn switchMenuButton3(ctx: *anyopaque, _: *Menu, e: *Entry, x: i32, y: i32) ?*Menu {
        const m = self(ctx);
        const v = viewOf(e) orelse return null;
        const wm = m.windowMenuCore(v) orelse return m.window_menu;
        if (m.workspace_submenu) |ws| {
            for (ws.entries(), 0..) |we, i| {
                we.data = @intFromPtr(v);
                ws.setEnabled(@intCast(i), true);
            }
        }
        var nx = x - @divTrunc(wm.width, 2);
        var ny = y;
        m.prepareMenuPosition(wm, &nx, &ny);
        wm.mapAt(nx, ny, false);
        return wm;
    }

    // ---- view notifications ----

    /// A window was mapped (WMNManaged).
    pub fn viewMapped(m: *Menus, v: *View) void {
        m.switchAdd(v);
        m.sync();
    }

    /// A window was unmapped or destroyed (WMNUnmanaged).
    pub fn viewUnmapped(m: *Menus, v: *View) void {
        if (m.window_menu_view == v) m.closeWindowMenu();
        if (m.window_menu) |wm| forgetView(wm, v);
        m.switchRemove(v);
        m.sync();
    }

    /// The window's title changed (WMNChangedName).
    pub fn viewTitleChanged(m: *Menus, v: *View) void {
        m.switchRetitle(v);
        m.sync();
    }

    fn forgetView(mm: *Menu, v: *View) void {
        for (mm.entries()) |e| {
            if (e.data == @intFromPtr(v)) e.data = 0;
        }
        for (mm.cascades.items) |slot| if (slot) |sub| forgetView(sub, v);
    }

    // ---- the window menu (winmenu.c) ----

    const window_menu_labels = [_][]const u8{ "Maximize", "Other maximization", "Miniaturize", "Shade", "Hide", "Resize/Move", "Select", "Move To", "Attributes...", "Options", "Launch", "Close", "Kill" };
    const option_labels = [_][]const u8{ "Keep on top", "Keep at bottom", "Omnipresent" };

    /// createWindowMenu.
    fn createWindowMenu(m: *Menus) !*Menu {
        const wm = try Menu.create(&m.ctx, null, false);
        errdefer wm.destroy(true);
        for (window_menu_labels, 0..) |label, i| {
            const sub: ?*Menu = switch (@as(MC, @fromBackingInt(@intCast(i)))) {
                .othermax => try m.makeMaximizeMenu(),
                .changewkspc => try m.makeWorkspaceSubmenu(),
                .options => try m.makeOptionsMenu(),
                else => null,
            };
            const e = try wm.addCallback(label, if (sub == null) execMenuCommand else null, 0);
            if (sub) |s| try wm.setCascade(e, s);
        }
        return wm;
    }

    fn makeWorkspaceSubmenu(m: *Menus) !*Menu {
        const ws = try Menu.create(&m.ctx, null, false);
        m.workspace_submenu = ws;
        m.updateWindowWorkspaceMenu(ws);
        return ws;
    }

    fn makeOptionsMenu(m: *Menus) !*Menu {
        const o = try Menu.create(&m.ctx, null, false);
        errdefer o.destroy(true);
        for (option_labels) |label| {
            const e = try o.addCallback(label, execWindowOptionCommand, 0);
            e.indicator = true;
            e.indicator_type = .check;
        }
        for (0..max_window_shortcuts) |_| {
            const e = try o.addCallback("", makeShortcutCommand, 0);
            e.indicator = true;
        }
        return o;
    }

    fn makeMaximizeMenu(m: *Menus) !*Menu {
        const x = try Menu.create(&m.ctx, null, false);
        errdefer x.destroy(true);
        for (maximize_entries) |me| {
            const e = try x.addCallback(me.label, execMaximizeCommand, 0);
            e.indicator = true;
            e.indicator_on = true;
            e.indicator_type = me.indicator;
        }
        return x;
    }

    /// winmenu.c updateWorkspaceMenu: the Move To list.
    fn updateWindowWorkspaceMenu(m: *Menus, ws: *Menu) void {
        const s = m.server;
        const count: i32 = @intCast(s.workspaces.count());
        const current: i32 = @intCast(s.workspaces.current);
        var i: i32 = 0;
        while (i < count) : (i += 1) {
            const full = s.workspaces.name(@intCast(i));
            const name = full[0..@min(full.len, max_workspacename_width)];
            var e: *Entry = undefined;
            if (i < ws.count()) {
                e = ws.entry(i);
                if (!std.mem.eql(u8, e.text, name)) e.setText(gpa, name) catch {};
            } else {
                e = ws.addCallback(name, switchWindowWorkspace, 0) catch return;
            }
            const ui: usize = @intCast(i);
            e.setRtext(gpa, if (@divTrunc(i, 10) == @divTrunc(current, 10)) m.keyLabelAt(&move_to_workspace_keys, ui % 10) else null);
        }
        ws.realize() catch {};
    }

    /// CloseWindowMenu.
    pub fn closeWindowMenu(m: *Menus) void {
        if (m.window_menu) |wm| {
            if (wm.mapped) wm.unmap();
            if (wm.count() > 0) wm.entry(0).data = 0;
        }
        m.window_menu_view = null;
        m.sync();
    }

    /// open_window_menu_core: the window menu set up for `v`, or null when
    /// it was open for `v` and now closed.
    fn windowMenuCore(m: *Menus, v: *View) ?*Menu {
        if (m.window_menu == null) {
            m.window_menu = m.createWindowMenu() catch return null;
        } else if (m.workspace_submenu) |ws| {
            m.updateWindowWorkspaceMenu(ws);
        }
        const wm = m.window_menu.?;
        if (wm.mapped) {
            wm.unmap();
            if (wm.entry(0).data == @intFromPtr(v)) return null;
        }
        m.updateMenuForWindow(wm, v);
        m.window_menu_view = v;
        return wm;
    }

    /// prepare_menu_position.
    fn prepareMenuPosition(m: *Menus, wm: *Menu, x: *i32, y: *i32) void {
        const r = headForPointer(m);
        if (x.* < r.x - @divTrunc(wm.width, 2)) x.* = r.x - @divTrunc(wm.width, 2);
        if (y.* < r.y) y.* = r.y;
    }

    /// OpenWindowMenu.
    pub fn openWindowMenu(m: *Menus, v: *View, x: i32, y: i32, keyboard: bool) void {
        defer m.sync();
        const wm = m.windowMenuCore(v) orelse return;
        var nx = x - @divTrunc(wm.width, 2);
        var ny = y;
        if (nx + wm.width > v.frame_x + v.frame.width) nx = v.frame_x + v.frame.width - wm.width;
        if (nx < v.frame_x) nx = v.frame_x;
        m.prepareMenuPosition(wm, &nx, &ny);
        wm.mapAt(nx, ny, keyboard);
    }

    /// OpenMiniwindowMenu, with the press that opened it (icon.c
    /// miniwindowMouseDown's Button3).
    pub fn openMiniwindowMenu(m: *Menus, v: *View, x: i32, y: i32) void {
        defer m.sync();
        const wm = m.windowMenuCore(v) orelse return;
        wm.mapAt(x - @divTrunc(wm.width, 2), y, false);
        const p = m.pointer();
        menu.track(&m.ctx, wm, .{ .button = 3, .x = p.x, .y = p.y, .synthetic = true });
    }

    /// window.c titlebarMouseDown's Button3: opens the window menu below
    /// the titlebar and hands it the press, so dragging selects.
    pub fn titlebarMenu(m: *Menus, v: *View, mods: u32) void {
        const p = m.pointer();
        m.openWindowMenu(v, p.x, v.frame_y + v.frame.top_width, false);
        if (m.window_menu) |wm| menu.track(&m.ctx, wm, .{ .button = 3, .state = mods, .x = p.x, .y = p.y, .synthetic = true });
        m.sync();
    }

    /// updateMenuForWindow, with updateOptionsMenu, updateMaximizeMenu and
    /// updateMakeShortcutMenu.
    fn updateMenuForWindow(m: *Menus, wm: *Menu, v: *View) void {
        const data = @intFromPtr(v);
        const mini = v.hidden;
        const omni = v.omnipresent;
        const e = struct {
            fn at(mm: *Menu, i: MC) *Entry {
                return mm.entry(@backingInt(i));
            }
        }.at;

        if (wm.cascadeOf(e(wm, .options))) |o| {
            const levels = [_]bool{ v.level == .floating, v.level == .sunken, omni };
            const keys = [_]?[]u8{ m.keyLabel("KeepOnTopKey"), m.keyLabel("KeepAtBottomKey"), m.keyLabel("OmnipresentKey") };
            for (0..3) |i| {
                const oe = o.entry(@intCast(i));
                oe.data = data;
                oe.indicator_on = levels[i];
                oe.setRtext(gpa, keys[i]);
                if (i < 2) o.setEnabled(@intCast(i), !mini);
            }
            for (0..max_window_shortcuts) |n| {
                const i: i32 = @intCast(3 + n);
                if (i >= o.count()) break;
                const se = o.entry(i);
                const st = shortcuts.state(m.server, v, n);
                se.indicator_on = st.set;
                if (st.set) se.indicator_type = if (st.has_window) .diamond else .check;
                var tb: [64]u8 = undefined;
                const text = std.fmt.bufPrint(&tb, "Set Shortcut {d}", .{n + 1}) catch "";
                if (!std.mem.eql(u8, se.text, text)) se.setText(gpa, text) catch {};
                const label = m.keyLabelAt(&window_shortcut_keys, n);
                o.setEnabled(i, label != null);
                se.setRtext(gpa, label);
                se.data = data;
            }
            o.realize() catch {};
        }
        if (wm.cascadeOf(e(wm, .othermax))) |x| {
            for (x.entries(), 0..) |xe, i| {
                xe.data = data;
                inline for (maximize_entries, 0..) |me, j| if (i == j) xe.setRtext(gpa, m.keyLabel(me.key));
            }
            x.realize() catch {};
        }

        // Wayland clients have no application (wApplicationOf is NULL).
        wm.setEnabled(@backingInt(MC.hide), false);
        // DELETE_WINDOW and not NoClosable; Kill stays for the rest.
        wm.setEnabled(@backingInt(MC.close), !v.flags.kill_close and !v.flags.no_closable);
        e(wm, .miniaturize).setText(gpa, if (mini) "Deminiaturize" else "Miniaturize") catch {};
        wm.setEnabled(@backingInt(MC.miniaturize), !v.flags.no_miniaturizable);
        if (v.max.maximized != 0) {
            e(wm, .maximize).setText(gpa, "Unmaximize") catch {};
            e(wm, .maximize).setRtext(gpa, m.unmaximizeLabel(v.max.maximized));
        } else {
            e(wm, .maximize).setText(gpa, "Maximize") catch {};
            e(wm, .maximize).setRtext(gpa, m.keyLabel("MaximizeKey"));
        }
        wm.setEnabled(@backingInt(MC.maximize), v.isResizable());
        wm.setEnabled(@backingInt(MC.moveresize), v.isResizable() and !mini);
        e(wm, .shade).setText(gpa, if (v.shaded) "Unshade" else "Shade") catch {};
        wm.setEnabled(@backingInt(MC.shade), !v.flags.no_shadeable and !mini);
        e(wm, .select).setText(gpa, if (v.selected) "Deselect" else "Select") catch {};
        wm.setEnabled(@backingInt(MC.changewkspc), !omni);
        wm.setEnabled(@backingInt(MC.properties), !@import("inspector.zig").isOpen(v));

        e(wm, .miniaturize).setRtext(gpa, m.keyLabel("MiniaturizeKey"));
        e(wm, .shade).setRtext(gpa, m.keyLabel("ShadeKey"));
        e(wm, .hide).setRtext(gpa, m.keyLabel("HideKey"));
        e(wm, .moveresize).setRtext(gpa, m.keyLabel("MoveResizeKey"));
        e(wm, .select).setRtext(gpa, m.keyLabel("SelectKey"));
        e(wm, .relaunch).setRtext(gpa, m.keyLabel("WindowRelaunchKey"));
        e(wm, .close).setRtext(gpa, m.keyLabel("CloseKey"));

        for (wm.entries()) |we| we.data = data;
        if (m.workspace_submenu) |ws| {
            const current = m.server.workspaces.current;
            for (ws.entries(), 0..) |we, i| {
                we.data = data;
                ws.setEnabled(@intCast(i), i != current);
            }
        }
        wm.realize() catch {};
    }

    /// updateUnmaximizeShortcut.
    fn unmaximizeLabel(m: *Menus, flags: u32) ?[]u8 {
        const V = view_mod.MAX_VERTICAL;
        const H = view_mod.MAX_HORIZONTAL;
        const L = view_mod.MAX_LEFTHALF;
        const R = view_mod.MAX_RIGHTHALF;
        const T = view_mod.MAX_TOPHALF;
        const B = view_mod.MAX_BOTTOMHALF;
        const X = view_mod.MAX_MAXIMUS;
        const C = view_mod.MAX_CENTRAL;
        const f = flags & (H | V | L | R | T | B | X | C);
        if (f == H) return m.keyLabel("HMaximizeKey");
        if (f == V) return m.keyLabel("VMaximizeKey");
        if (f == C) return m.keyLabel("CenterKey");
        if (f == L | V) return m.keyLabel("LHMaximizeKey");
        if (f == R | V) return m.keyLabel("RHMaximizeKey");
        if (f == T | H) return m.keyLabel("THMaximizeKey");
        if (f == B | H) return m.keyLabel("BHMaximizeKey");
        if (f == L | T) return m.keyLabel("TLCMaximizeKey");
        if (f == R | T) return m.keyLabel("TRCMaximizeKey");
        if (f == L | B) return m.keyLabel("BLCMaximizeKey");
        if (f == R | B) return m.keyLabel("BRCMaximizeKey");
        if (f == X) return m.keyLabel("MaximusKey");
        return m.keyLabel("MaximizeKey");
    }

    /// execMenuCommand.
    fn execMenuCommand(mm: *Menu, e: *Entry) void {
        const m = menusOf(mm);
        const v = viewOf(e) orelse return;
        const s = m.server;
        m.closeWindowMenu();
        switch (@as(MC, @fromBackingInt(@intCast(e.order)))) {
            .close => v.close(),
            .kill => s.ui.killWindow(v),
            .miniaturize => if (v.hidden) s.icons.deiconify(v) else v.iconify(),
            .maximize => if (v.max.maximized != 0) v.unmaximize() else v.maximizeTo(view_mod.MAX_VERTICAL | view_mod.MAX_HORIZONTAL),
            .shade => if (v.shaded) v.unshade() else v.shade(),
            .select => s.interact.selectWindow(v, !v.selected),
            .moveresize => s.interact.beginKeyboardMoveResize(v),
            .properties => inspector.show(v),
            .relaunch => s.icons.relaunchWindow(v),
            .hide => s.icons.hideWindowApplication(v),
            .othermax, .changewkspc, .options => {},
        }
    }

    /// execWindowOptionCommand and makeShortcutCommand.
    fn execWindowOptionCommand(_: *Menu, e: *Entry) void {
        const v = viewOf(e) orelse return;
        switch (@as(WO, @fromBackingInt(@intCast(e.order)))) {
            .keep_on_top => v.changeLevel(if (v.level != .floating) .floating else .normal),
            .keep_at_bottom => v.changeLevel(if (v.level != .sunken) .sunken else .normal),
            .omnipresent => v.omnipresent = !v.omnipresent,
        }
    }

    fn makeShortcutCommand(_: *Menu, e: *Entry) void {
        const v = viewOf(e) orelse return;
        shortcuts.bind(v.server, v, @intCast(e.order - @as(i32, option_labels.len)));
    }

    /// execMaximizeCommand.
    fn execMaximizeCommand(_: *Menu, e: *Entry) void {
        const v = viewOf(e) orelse return;
        v.handleMaximize(maximize_entries[@intCast(e.order)].dirs);
    }

    /// winmenu.c switchWSCommand: moves the window to another workspace.
    fn switchWindowWorkspace(mm: *Menu, e: *Entry) void {
        const m = menusOf(mm);
        const v = viewOf(e) orelse return;
        m.server.interact.selectWindow(v, false);
        m.server.workspaces.moveViewTo(v, @intCast(e.order));
    }

    // ---- the workspace menu (workspace.c) ----

    /// The root menu's WORKSPACE_MENU: wWorkspaceMenuMake(scr, True) and
    /// wWorkspaceMenuUpdate.
    fn makeRootWorkspaceMenu(ctx: *anyopaque) ?*Menu {
        const m = self(ctx);
        const ws = m.makeWorkspaceMenu("Workspaces") catch return null;
        m.workspace_menu = ws;
        m.updateWorkspaceMenu(ws);
        return ws;
    }

    /// iconMouseDown's Button2 on the Clip: the untitled workspace menu,
    /// centred under the pointer and kept on the screen, gets the press.
    pub fn openClipWorkspaceMenu(m: *Menus, xb: u32, mods: u32) void {
        defer m.sync();
        if (m.clip_ws_menu == null) m.clip_ws_menu = m.makeWorkspaceMenu(null) catch return;
        const ws = m.clip_ws_menu.?;
        m.updateWorkspaceMenu(ws);
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(m.server.output_layout, null, &box);
        const p = m.pointer();
        var xpos = p.x - @divTrunc(ws.width, 2) - 1;
        if (xpos < 0) {
            xpos = 0;
        } else if (xpos + ws.width > box.width - 2) {
            xpos = box.width - ws.width - 4;
        }
        ws.mapAt(xpos, p.y + 2, false);
        menu.press(&m.ctx, ws, .{ .button = xb, .state = mods, .x = p.x, .y = p.y, .synthetic = true });
    }

    /// wWorkspaceMenuMake. The Clip's workspace menu is untitled.
    pub fn makeWorkspaceMenu(m: *Menus, title: ?[]const u8) !*Menu {
        const ws = try Menu.create(&m.ctx, title, false);
        errdefer ws.destroy(true);
        ws.on_edit = onWorkspaceEdited;
        _ = try ws.addCallback("New", newWorkspaceCommand, 0);
        _ = try ws.addCallback("Destroy Last", deleteWorkspaceCommand, 0);
        const e = try ws.addCallback("Last Used", lastWorkspaceCommand, 0);
        e.setRtext(gpa, m.keyLabel("LastWorkspaceKey"));
        return ws;
    }

    /// wWorkspaceMenuUpdate.
    pub fn updateWorkspaceMenu(m: *Menus, ws: *Menu) void {
        const s = m.server;
        const count: i32 = @intCast(s.workspaces.count());
        const current: i32 = @intCast(s.workspaces.current);
        const last: i32 = @intCast(s.workspaces.last);
        while (ws.count() < count + mc_workspace1) {
            const i = ws.count() - mc_workspace1;
            const full = s.workspaces.name(@intCast(i));
            const e = ws.addCallback(full[0..@min(full.len, max_workspacename_width - 1)], switchWorkspaceCommand, @intCast(i)) catch return;
            e.indicator = true;
            e.editable = true;
        }
        while (ws.count() > count + mc_workspace1) ws.removeItem(ws.count() - 1);
        var i: i32 = 0;
        while (i < count) : (i += 1) {
            const e = ws.entry(i + mc_workspace1);
            const ui: usize = @intCast(i);
            e.setRtext(gpa, if (@divTrunc(i, 10) == @divTrunc(current, 10)) m.keyLabelAt(&workspace_keys, ui % 10) else null);
            e.indicator_on = false;
        }
        if (current >= 0 and current < count) ws.entry(current + mc_workspace1).indicator_on = true;
        ws.realize() catch {};
        ws.setEnabled(1, current != count - 1);
        ws.setEnabled(2, count > 0 and last != current);
        checkVisibility(ws);
    }

    /// Workspaces were added, removed, renamed or switched: brings the
    /// workspace menus and the window list up to date. The workspaces code
    /// calls this.
    pub fn workspacesChanged(m: *Menus) void {
        if (m.workspace_menu) |ws| m.updateWorkspaceMenu(ws);
        if (m.clip_ws_menu) |ws| m.updateWorkspaceMenu(ws);
        // sync() brings the window list's workspace names up to date.
        m.sync();
    }

    fn onWorkspaces(m: *Menus, _: ?*anyopaque) void {
        m.workspacesChanged();
    }

    /// wWorkspaceRename's part: the workspace menus' entries take the new
    /// name.
    fn onWorkspaceRenamed(m: *Menus, data: ?*anyopaque) void {
        const i: i32 = @intCast(@as(*const u32, @ptrCast(@alignCast(data.?))).*);
        const name = m.server.workspaces.name(@intCast(i));
        for ([_]?*Menu{ m.clip_ws_menu, m.workspace_menu }) |slot| {
            const ws = slot orelse continue;
            if (i + mc_workspace1 >= ws.count()) continue;
            const e = ws.entry(i + mc_workspace1);
            if (std.mem.eql(u8, e.text, name)) continue;
            e.setText(gpa, name) catch continue;
            ws.realize() catch {};
        }
        m.workspacesChanged();
    }

    fn newWorkspaceCommand(mm: *Menu, _: *Entry) void {
        const s = menusOf(mm).server;
        s.workspaces.createAndSwitch();
    }

    fn deleteWorkspaceCommand(mm: *Menu, _: *Entry) void {
        const s = menusOf(mm).server;
        _ = s.workspaces.delete(s.workspaces.count() - 1);
    }

    fn lastWorkspaceCommand(mm: *Menu, _: *Entry) void {
        menusOf(mm).server.workspaces.switchToLast();
    }

    fn switchWorkspaceCommand(mm: *Menu, e: *Entry) void {
        menusOf(mm).server.workspaces.switchTo(@intCast(e.data));
    }

    fn onWorkspaceEdited(mm: *Menu, e: *Entry) void {
        menusOf(mm).server.workspaces.rename(@intCast(e.data), e.text);
    }

    // ---- menus of other modules ----

    /// What other modules build their menus with (Dock, Clip and
    /// application icon menus).
    pub fn context(m: *Menus) *menu.Context {
        return &m.ctx;
    }

    /// Shows a menu another module built (an application icon, Dock or
    /// Clip menu) at (x, y) and hands it the press that opened it, as
    /// iconMouseDown and its relatives do.
    pub fn openIconMenu(m: *Menus, req: IconMenuRequest) void {
        req.menu.mapAt(req.x, req.y, false);
        const p = m.pointer();
        menu.track(&m.ctx, req.menu, .{ .button = req.button, .x = p.x, .y = p.y, .synthetic = true });
        m.sync();
    }
};
