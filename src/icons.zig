//! Miniwindows, applications and their icons at run time (icon.c,
//! appicon.c, application.c and the icon parts of actions.c): iconify and
//! deiconify, applications grouped by xdg app_id or the X window group
//! (standing in for
//! WM_CLASS and the window group), Hide, Hide Others, Show All, Arrange
//! Icons, the icon mouse handling, and their WMState keys. The Dock, Clips and
//! drawers are in docks.zig.
//!
//! Entry points for other areas: `iconify`, `deiconify`,
//! `hideApplication`, `unhideApplication`, `hideOthers`, `showAll`,
//! `hideAll`, `arrange`, `launch`, `autoLaunchAll`, `putState` (the
//! Dock, Clip, Workspaces and Drawers keys of the state session.zig
//! saves), and `open_menu_hook`, for the Dock, Clip, application icon
//! and miniwindow menus.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const cursors = @import("cursors.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const View = @import("view.zig").View;
const raster = @import("wstk").raster;
const font = @import("wstk").font;
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const icon_paint = @import("wm/icon.zig");
const iconyard = @import("wm/iconyard.zig");
const xinerama = @import("wm/xinerama.zig");
const config = @import("wstk").defaults;
const window_attributes = config.window_attributes;
const session = @import("session.zig");
const iconmenus = @import("iconmenus.zig");
const proplist = @import("wstk").proplist;
const bounce = @import("bounce.zig");
const balloon = @import("ui/balloon.zig");
const PropList = proplist.PropList;
const dock_tiles = @import("dock.zig");
const wl = @import("wl.zig");
pub const docks = @import("docks.zig");
pub const drawers = @import("drawers.zig");
pub const dockedapp = @import("dockedapp.zig");
const DockApp = @import("dockapps.zig").DockApp;
const DockItem = @import("dockitems.zig").DockItem;
const filechooser = @import("filechooser.zig");
const anim = @import("anim.zig");
const clienticon = @import("clienticon.zig");
const xdnd_mod = @import("xdnd.zig");
pub const Dock = docks.Dock;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.icons);

/// For timer callbacks, which only get the dock.
pub var the_icons: ?*Icons = null;

// X masks (WLR_MODIFIER_* bits are the same).
const ShiftMask: u32 = 1 << 0;
const ControlMask: u32 = 1 << 2;
/// MOVE_THRESHOLD.
const move_threshold = 5;

/// One icon window: a scene buffer showing an icon_paint.Paint.
pub const Icon = struct {
    buf: *scene.Buffer,
    x: i32 = 0,
    y: i32 = 0,
    painted_scale: f32 = 0,
    p: icon_paint.Paint = .{},
    /// icon->file_image (owned reference).
    image: ?*raster.Image = null,
    /// icon->file: the path of the database or chosen image file while
    /// `image` is loaded from it (owned).
    file: ?[]u8 = null,
    title: ?[]u8 = null,
    mapped: bool = false,
    /// The scene node belongs to the Clip tile drawing (dock.zig and the
    /// workspaces area), not to this icon.
    borrowed: bool = false,
    /// The dockapp whose icon window this tile shows (icon->icon_win).
    dockapp: ?*DockApp = null,
    /// The Wayland dock item drawn over this tile and the tiles after it
    /// (dockitems.zig).
    dock_item: ?*DockItem = null,
    /// icon->mini_preview: the window scaled to MiniPreviewSize less the
    /// border, taken when it was miniaturized.
    preview: ?*raster.Image = null,

    pub fn node(ic: *Icon) *scene.Node {
        return ic.buf.node();
    }

    /// The icon window's geometry (icon->core).
    fn rect(ic: *const Icon, size: i32) iconyard.Rect {
        return .{ .x = ic.x, .y = ic.y, .w = size, .h = size };
    }
};

/// What a window has of the icon code (WWindow's icon fields and flags).
pub const WindowState = struct {
    mini: ?*Icon = null,
    app: ?*Application = null,
    miniaturized: bool = false,
    /// flags.hidden: hidden with its application.
    hidden: bool = false,
    icon_moved: bool = false,
    icon_x: i32 = 0,
    icon_y: i32 = 0,
    /// flags.skip_next_animation.
    skip_next_animation: bool = false,
};

pub const AppIconKind = enum { app, dock_main, clip_main, drawer_main };

/// WAppIcon.
pub const AppIcon = struct {
    icon: Icon,
    kind: AppIconKind = .app,
    wm_instance: ?[]u8 = null,
    wm_class: ?[]u8 = null,
    command: ?[]u8 = null,
    dnd_command: ?[]u8 = null,
    paste_command: ?[]u8 = null,
    /// icon->owner: the application's main window while it runs.
    owner: ?*View = null,
    /// The application this icon stands for (main_window).
    app: ?*Application = null,
    dock: ?*Dock = null,
    xindex: i32 = -1,
    yindex: i32 = -1,
    x_pos: i32 = 0,
    y_pos: i32 = 0,
    docked: bool = false,
    running: bool = false,
    launching: bool = false,
    relaunching: bool = false,
    /// Bouncing while it launches (bounce.zig).
    launch_bounce: ?*bounce.Launcher = null,
    attracted: bool = false,
    lock: bool = false,
    auto_launch: bool = false,
    forced_dock: bool = false,
    buggy_app: bool = false,
    omnipresent: bool = false,
    editing: bool = false,
    /// In scr->app_icon_list.
    listed: bool = false,
    pid: c.pid_t = 0,
    /// The Docked Application Settings panel, while open.
    panel: ?*anyopaque = null,
    /// The XdndAware window for drops on the tile (xdnd.zig).
    dnd: xdnd_mod.Proxy = .{},

    /// icon->owner: the application's main window is known, also for a
    /// dockapp, whose main window Window Maker does not manage.
    pub fn hasOwner(ai: *const AppIcon) bool {
        if (ai.owner != null) return true;
        const a = ai.app orelse return false;
        return (a.dockapp != null or a.dock_item != null) and a.app_icon == ai;
    }

    /// The dock slots the icon takes: a dock item's granted tiles, else
    /// one.
    pub fn span(ai: *const AppIcon) i32 {
        const d = ai.icon.dock_item orelse return 1;
        return d.granted;
    }
};

/// WApplication: the windows with the same xdg app_id, or the same X
/// window group (main_window).
pub const Application = struct {
    /// "xdg:APP_ID" or "x:LEADER".
    key: []u8,
    /// The application icon's WM_CLASS: the app_id twice for xdg windows,
    /// the first window's instance and class for X windows.
    instance: ?[]u8,
    class: ?[]u8,
    refcount: u32 = 1,
    app_icon: ?*AppIcon = null,
    /// main_window_desc: the first window of the application; null for a
    /// dockapp, whose main window is withdrawn.
    leader: ?*View,
    dockapp: ?*DockApp = null,
    /// A Wayland dock item, which has no window either.
    dock_item: ?*DockItem = null,
    hidden: bool = false,
    last_focused: ?*View = null,
    last_workspace: usize = 0,
    /// flags.skip_next_animation.
    skip_next_animation: bool = false,
    /// flags.bouncing: a wAppBounce holds a reference (bounce.zig).
    bouncing: bool = false,
    urgent_timer: ?*c.struct_wl_event_source = null,
    /// main_window_desc's net_icon_image (the first window's, owned) and
    /// wm_hints (the X main window's when the application was made).
    net_icon: ?*raster.Image = null,
    wm_hints: ?c.xcb_icccm_wm_hints_t = null,

    fn setLeader(a: *Application, v: ?*View) void {
        a.leader = v;
        if (a.app_icon) |ai| ai.owner = v;
    }

    /// icon->owner of the application icon, for wIconUpdate.
    fn owner(a: *const Application) Owner {
        return .{ .instance = a.instance, .class = a.class, .net_icon = a.net_icon, .wm_hints = a.wm_hints };
    }
};

/// What wIconUpdate reads from an icon's owner window.
pub const Owner = struct {
    instance: ?[]const u8,
    class: ?[]const u8,
    net_icon: ?*raster.Image,
    wm_hints: ?c.xcb_icccm_wm_hints_t = null,

    fn ofView(v: *const View) Owner {
        const id = Icons.instanceClass(v);
        return .{
            .instance = id[0],
            .class = id[1],
            .net_icon = v.net_icon,
            .wm_hints = if (v.shell == .xwayland) v.shell.xwayland.wm_hints else null,
        };
    }
};

/// The menus the menus area opens on icons (openDockMenu,
/// openApplicationMenu, OpenMiniwindowMenu).
pub const MenuTarget = union(enum) {
    /// A Dock, Clip or drawer icon (its dock tells which menu).
    dock_icon: *AppIcon,
    appicon: *AppIcon,
    miniwindow: *View,
};
pub const MenuRequest = struct { target: MenuTarget, x: i32, y: i32 };
pub const OpenMenuHook = *const fn (ctx: ?*anyopaque, req: MenuRequest) void;

pub const Prefs = struct {
    icon_size: i32 = 64,
    enforce_margin: bool = true,
    yard: iconyard.Yard = .{ .vertical = false, .top = false, .right = false },
    auto_arrange: bool = false,
    highlight_active_app: bool = true,
    single_click: bool = false,
    no_dock: bool = false,
    no_clip: bool = false,
    no_drawer: bool = false,
    no_miniwindows: bool = false,
    superfluous: bool = true,
    auto_raise_delay: i32 = 600,
    auto_lower_delay: i32 = 1000,
    auto_expand_delay: i32 = 600,
    auto_collapse_delay: i32 = 1000,
    sticky_icons: bool = false,
    /// DisableAnimations.
    no_animations: bool = false,
    iconification_style: iconyard.Style = .zoom,
    bounce_when_urgent: bool = true,
    raise_when_bouncing: bool = false,
    /// DoNotMakeAppIconsBounce.
    no_bounce: bool = false,
};

const Watch = struct {
    pid: c.pid_t,
    fd: c_int,
    source: ?*c.struct_wl_event_source,
    dock: *Dock,
};

const Grab = union(enum) {
    none,
    mini: struct { v: *View, dx: i32, dy: i32, x: i32, y: i32, grabbed: bool, moved: bool, button: u32 },
    appicon: AppIconMove,
    dock_move: struct { dock: *Dock, ai: *AppIcon, ofs_x: i32, ofs_y: i32, grabbed: bool, prev_right: bool, prev_x: i32, button: u32, shad: [2]i32 },

    /// Past MOVE_THRESHOLD, where the grab changes to MoveCursor.
    fn moving(g: Grab) bool {
        return switch (g) {
            .none => false,
            inline else => |x| x.grabbed,
        };
    }
};

/// wHandleAppIconMove's state between events.
const AppIconMove = struct {
    ai: *AppIcon,
    button: u32,
    original: ?*Dock,
    last: ?*Dock,
    dockable: bool,
    ondock: bool,
    grabbed: bool = false,
    collapsed: bool = false,
    has_moved: bool = false,
    ofs_x: i32,
    ofs_y: i32,
    x: i32,
    y: i32,
    shad_x: i32,
    shad_y: i32,
    ix: i32,
    iy: i32,
    old_x: i32,
    old_y: i32,
};

pub const Icons = struct {
    server: *Server,
    looks: std.ArrayList(icon_paint.Look) = .empty,
    prefs: Prefs = .{},
    scr_width: i32 = 0,
    scr_height: i32 = 0,
    ready: bool = false,

    dock: ?*Dock = null,
    /// One Clip per workspace.
    clips: std.ArrayList(*Dock) = .empty,
    /// The workspace whose Clip is shown (scr->current_workspace while
    /// wClipUpdateForWorkspaceChange runs).
    clip_ws: u32 = 0,
    ws_created: c.struct_wl_listener = .{},
    ws_destroyed: c.struct_wl_listener = .{},
    ws_changed: c.struct_wl_listener = .{},
    clip_icon: ?*AppIcon = null,
    drawers: std.ArrayList(*Dock) = .empty,
    last_dock: ?*Dock = null,
    attracting_drawer: ?*Dock = null,
    global_icons: std.ArrayList(*AppIcon) = .empty,

    /// scr->app_icon_list, newest first.
    app_icon_list: std.ArrayList(*AppIcon) = .empty,
    /// Every appicon, docked or not, for hit tests and cleanup.
    appicons: std.ArrayList(*AppIcon) = .empty,
    apps: std.ArrayList(*Application) = .empty,
    active_app: ?*Application = null,
    def_image: ?*raster.Image = null,
    /// wDockDoAutoLaunch asked for before the screen was ready.
    autolaunch_pending: bool = false,
    dock_shadow: ?*Icon = null,
    watches: std.ArrayList(*Watch) = .empty,
    grab: Grab = .none,
    /// The dock the pointer is in, for auto raise and collapse.
    hover_dock: ?*Dock = null,

    open_menu_hook: ?OpenMenuHook = null,
    /// The Dock, Clip, drawer and application icon menus.
    menu_state: iconmenus.State = .{},
    open_menu_ctx: ?*anyopaque = null,

    pub fn init(ic: *Icons, s: *Server) !void {
        ic.* = .{ .server = s };
        ic.readPrefs();
        the_icons = ic;
    }

    /// The preferences this module reads, from the WindowMaker domain.
    fn readPrefs(ic: *Icons) void {
        const s = ic.server;
        const d = &s.settings.defaults;
        ic.prefs = .{
            .icon_size = @intCast(s.theme.icon_size),
            .enforce_margin = d.boolean("EnforceIconMargin"),
            .yard = d.enumeration("IconPosition", config.IconPosition),
            .auto_arrange = d.boolean("AutoArrangeIcons"),
            .highlight_active_app = d.boolean("HighlightActiveApp"),
            .single_click = d.boolean("SingleClickLaunch"),
            // The Disable options, --no-dock, --no-clip, --no-drawer and
            // ClipMergedInDock.
            .no_dock = d.flags.nodock,
            .no_clip = d.flags.noclip,
            .no_drawer = d.flags.nodrawer,
            .no_miniwindows = d.boolean("DisableMiniwindows"),
            .superfluous = d.boolean("Superfluous"),
            .auto_raise_delay = d.int("ClipAutoraiseDelay"),
            .auto_lower_delay = d.int("ClipAutolowerDelay"),
            .auto_expand_delay = d.int("ClipAutoexpandDelay"),
            .auto_collapse_delay = d.int("ClipAutocollapseDelay"),
            .sticky_icons = d.boolean("StickyIcons"),
            .no_animations = d.boolean("DisableAnimations"),
            .iconification_style = d.enumeration("IconificationStyle", config.IconificationStyle),
            .bounce_when_urgent = d.boolean("BounceAppIconsWhenUrgent"),
            .raise_when_bouncing = d.boolean("RaiseAppIconsWhenBouncing"),
            .no_bounce = d.boolean("DoNotMakeAppIconsBounce"),
        };
    }

    /// Icons on different heads share tiles only at the same scale.
    fn lookFor(ic: *Icons, scale: f32) !*const icon_paint.Look {
        for (ic.looks.items) |*look| if (look.scale == scale) return look;
        const s = ic.server;
        const title_font = try s.fonts.getFont(s.theme.icon_title_font);
        defer title_font.release();
        try ic.looks.ensureUnusedCapacity(gpa, 1);
        const right = if (ic.dock) |d| d.on_right_side else true;
        ic.looks.appendAssumeCapacity(try icon_paint.Look.init(gpa, &s.theme, title_font, right, scale));
        return &ic.looks.items[ic.looks.items.len - 1];
    }

    fn clearLooks(ic: *Icons) void {
        for (ic.looks.items) |*look| look.deinit();
        ic.looks.clearRetainingCapacity();
    }

    pub fn setDockSide(ic: *Icons, right: bool) void {
        for (ic.looks.items) |*look| look.setDockSide(right) catch {};
    }

    /// The look or the icon database changed (a reload): the server drew
    /// a new Clip tile; every other icon is painted again here.
    pub fn lookChanged(ic: *Icons) void {
        if (!ic.ready) return;
        const s = ic.server;
        ic.readPrefs();
        ic.clearLooks();
        if (ic.def_image) |i| i.release();
        ic.def_image = null;
        if (s.tiles) |*t| {
            if (t.dock) |b| b.node().destroy();
            t.dock = null;
            if (ic.clip_icon) |ci| if (t.clip) |b| {
                ci.icon.buf = b;
                if (ic.currentClip()) |cl| ic.placeOnLevel(ci, s.level(if (cl.lowered) .normal else .dock));
                ic.moveAppIcon(ci, ci.x_pos, ci.y_pos);
            };
        }
        for (ic.appicons.items) |ai| {
            if (ai.icon.borrowed) continue;
            // A dock item draws its own tile.
            if ((ai.kind == .app or ai.kind == .dock_main or ai.kind == .drawer_main) and ai.icon.dock_item == null) {
                setImage(&ai.icon, null);
                ic.setUserImage(&ai.icon, ai.wm_instance, ai.wm_class, appIconOwner(ai));
            }
            ic.chrome(&ai.icon).place(ai.icon.node(), ai.icon.x, ai.icon.y);
            ic.paintAppIcon(ai);
        }
        for (s.views.items) |v| if (v.iconic.mini) |m| {
            const id = instanceClass(v);
            setImage(m, null);
            ic.setUserImage(m, id[0], id[1], Owner.ofView(v));
            ic.chrome(m).place(m.node(), m.x, m.y);
            ic.repaint(m);
        };
        if (ic.dock_shadow) |sh| if (sh.mapped) {
            switch (ic.grab) {
                inline .appicon, .dock_move => |g| ic.showShadow(g.ai, sh.x, sh.y),
                else => {},
            }
        };
        // Dock items get the new tile size.
        s.dock_items.syncAll();
    }

    fn modMask(ic: *Icons) u32 {
        return ic.server.settings.defaults.modMask("ModifierKey");
    }

    pub fn deinit(ic: *Icons) void {
        for (ic.watches.items) |w| {
            if (w.source) |src| _ = c.wl_event_source_remove(src);
            _ = c.close(w.fd);
            gpa.destroy(w);
        }
        ic.watches.deinit(gpa);
        for (ic.appicons.items) |ai| freeAppIcon(ai);
        ic.appicons.deinit(gpa);
        ic.app_icon_list.deinit(gpa);
        for (ic.apps.items) |a| {
            freeApp(a);
        }
        ic.apps.deinit(gpa);
        for (ic.clips.items) |d| freeDock(d);
        ic.clips.deinit(gpa);
        for (ic.drawers.items) |d| freeDock(d);
        ic.drawers.deinit(gpa);
        if (ic.dock) |d| freeDock(d);
        if (ic.ready) inline for (.{ "ws_created", "ws_destroyed", "ws_changed" }) |f| wl.disconnect(&@field(ic, f));
        ic.global_icons.deinit(gpa);
        if (ic.dock_shadow) |sh| {
            if (sh.image) |i| i.release();
            gpa.destroy(sh);
        }
        if (ic.def_image) |i| i.release();
        ic.clearLooks();
        ic.looks.deinit(gpa);
        the_icons = null;
    }

    fn freeDock(d: *Dock) void {
        inline for (.{ "auto_raise_timer", "auto_lower_timer", "auto_expand_timer", "auto_collapse_timer" }) |f|
            if (@field(d, f)) |t| {
                _ = c.wl_event_source_remove(t);
            };
        gpa.free(d.icon_array);
        gpa.destroy(d);
    }

    fn freeAppIcon(ai: *AppIcon) void {
        inline for (.{ "wm_instance", "wm_class", "command", "dnd_command", "paste_command" }) |f|
            if (@field(ai, f)) |s| gpa.free(s);
        setImage(&ai.icon, null);
        gpa.destroy(ai);
    }

    /// The application icon's owner: the main window while the
    /// application runs. A dockapp's icon window stands in for an image.
    fn appIconOwner(ai: *const AppIcon) ?Owner {
        const a = ai.app orelse return null;
        if (a.app_icon != ai or a.dockapp != null or a.dock_item != null) return null;
        return a.owner();
    }

    pub fn iconSize(ic: *const Icons) i32 {
        return ic.prefs.icon_size;
    }

    pub fn currentClip(ic: *Icons) ?*Dock {
        if (ic.clip_ws < ic.clips.items.len) return ic.clips.items[ic.clip_ws];
        return null;
    }

    pub fn globalIconCount(ic: *const Icons) usize {
        return ic.global_icons.items.len;
    }

    // ---- icon windows ----

    fn newIcon(ic: *Icons, tree: *scene.Tree) !Icon {
        _ = ic;
        const buf = scene.Buffer.create(tree, null) orelse return error.OutOfMemory;
        buf.node().setEnabled(false);
        return .{ .buf = buf };
    }

    fn chrome(ic: *Icons, i: *Icon) buffer.Chrome {
        return buffer.chromeFor(i.x, i.y, ic.iconSize(), ic.iconSize());
    }

    fn renderIcon(ic: *Icons, i: *Icon) !*PixelBuffer {
        const size: u32 = @intCast(ic.iconSize());
        const grid = ic.chrome(i);
        const pb = try grid.create(size, size);
        errdefer pb.drop();
        var p = i.p;
        p.image = i.image;
        p.title = i.title;
        try icon_paint.render(try ic.lookFor(grid.scale), p, pb.canvas());
        i.painted_scale = grid.scale;
        return pb;
    }

    fn repaint(ic: *Icons, i: *Icon) void {
        const pb = ic.renderIcon(i) catch return;
        defer pb.drop();
        pb.present(i.buf);
    }

    pub fn placeOnLevel(ic: *Icons, ai: *AppIcon, tree: *scene.Tree) void {
        _ = ic;
        if (ai.icon.node().parent() != tree) {
            ai.icon.node().reparent(tree);
        }
        syncDockApp(ai);
    }

    /// Keeps the tile's X windows with the tile: a dockapp's tile window
    /// and the drop window. Dock items follow their tiles, and may get
    /// tiles a moved icon left free.
    pub fn syncDockApp(ai: *AppIcon) void {
        if (ai.icon.dockapp) |d| d.sync();
        const ic = the_icons orelse return;
        ic.server.dock_items.syncAll();
        if (ic.xdnd()) |x| x.sync(ai, ic.iconSize());
    }

    fn xdnd(ic: *Icons) ?*xdnd_mod.Xdnd {
        const xw = ic.server.xwayland orelse return null;
        return xw.xdnd;
    }

    /// Gives every appicon its drop window, once XWayland is ready.
    pub fn syncDrops(ic: *Icons) void {
        for (ic.appicons.items) |ai| syncDockApp(ai);
    }

    /// The first half of acceptXDND: the tile is in the Dock or the
    /// current workspace's Clip.
    pub fn takesDrops(ic: *Icons, ai: *AppIcon) bool {
        const d = ai.dock orelse return false;
        if (d != ic.dock and d != ic.currentClip()) return false;
        for (d.icon_array) |slot| if (slot == ai) return true;
        return false;
    }

    /// wDockReceiveDNDDrop: runs the DropCommand with %d replaced by the
    /// dropped file names (` "path"` each).
    pub fn receiveDrop(ic: *Icons, btn: *AppIcon, names: []const u8) void {
        if (!ic.takesDrops(btn)) return;
        // A drop on a dockapp or dock item is the application's.
        if (btn.icon.dockapp != null or btn.icon.dock_item != null) return;
        const cmd = btn.dnd_command orelse return;
        if (!btn.forced_dock) {
            btn.relaunching = btn.running;
            btn.running = true;
        }
        if (btn.wm_instance != null or btn.wm_class != null) {
            const f = window_attributes.fill(ic.server.settings.attributes, btn.wm_instance, btn.wm_class, true, ignoreWarning);
            if (!f.attr.contains(.no_appicon)) btn.launching = true else btn.running = false;
        }
        ic.last_dock = btn.dock;
        btn.pid = docks.execCommand(cmd, names);
        if (btn.pid > 0) {
            ic.paintAppIcon(btn);
            if (btn.launching) bounce.launch(ic, btn);
            if (btn.dock) |d| ic.watchProcess(btn.pid, d);
        } else {
            btn.launching = false;
            if (!btn.relaunching) btn.running = false;
        }
    }

    pub fn raiseIcon(ic: *Icons, ai: *AppIcon) void {
        _ = ic;
        ai.icon.node().raiseToTop();
        syncDockApp(ai);
    }

    pub fn lowerIcon(ic: *Icons, ai: *AppIcon) void {
        _ = ic;
        ai.icon.node().lowerToBottom();
        syncDockApp(ai);
    }

    /// wAppIconMove.
    pub fn moveAppIcon(ic: *Icons, ai: *AppIcon, x: i32, y: i32) void {
        ai.x_pos = x;
        ai.y_pos = y;
        ai.icon.x = x;
        ai.icon.y = y;
        const grid = ic.chrome(&ai.icon);
        grid.place(ai.icon.node(), x, y);
        if (ai.icon.borrowed) {
            if (ic.server.tiles) |*t| if (t.clip_grid.scale != grid.scale) {
                const look = ic.lookFor(grid.scale) catch return;
                t.rescaleClip(grid, look.clip_tile, ic.server.workspaces.clipState());
            };
        } else if (ai.icon.painted_scale != grid.scale) ic.paintAppIcon(ai);
        syncDockApp(ai);
        // XMoveWindow, for `anim capture DIR move`.
        ic.server.anim.captureExternal();
    }

    pub fn setIconMapped(ic: *Icons, ai: *AppIcon, on: bool) void {
        _ = ic;
        ai.icon.mapped = on;
        ai.icon.node().setEnabled(on);
        syncDockApp(ai);
    }

    /// wAppIconPaint, wClipIconPaint and wDrawerIconPaint.
    pub fn paintAppIcon(ic: *Icons, ai: *AppIcon) void {
        if (ai.icon.borrowed) return;
        const p = &ai.icon.p;
        const merged = ai.kind == .dock_main and ic.server.settings.defaults.flags.clip_merged_in_dock;
        p.tile = if (merged) .clip else switch (ai.kind) {
            .clip_main => .clip,
            .drawer_main => .drawer,
            else => .normal,
        };
        p.dots = ai.docked and !ai.running and ai.command != null and ai.kind != .drawer_main;
        p.hidden_dot = if (ai.owner) |o| if (o.iconic.app) |a| a.hidden else false else if (ai.hasOwner()) ai.app.?.hidden else false;
        p.omnipresent = ai.omnipresent;
        p.launching = ai.launching;
        const pb = ic.renderIcon(&ai.icon) catch return;
        defer pb.drop();
        if (ai.kind == .drawer_main) drawers.paintArrow(ic, ai, pb.canvas());
        if (merged) {
            const s = ic.server;
            dock_tiles.paintClipText(pb.canvas(), &s.theme, s.clip_font, s.workspaces.clipState());
        }
        pb.present(ai.icon.buf);
    }

    /// The Dock's tile when ClipMergedInDock makes it the Clip.
    pub fn mergedClipTile(ic: *Icons) ?*AppIcon {
        if (!ic.server.settings.defaults.flags.clip_merged_in_dock) return null;
        const d = ic.dock orelse return null;
        return d.main();
    }

    // ---- images (wdefaults.c, icon.c) ----

    fn iconSource(ic: *Icons) dock_tiles.IconSource {
        return ic.server.settings.iconSource();
    }

    fn ignoreWarning(_: []const u8) void {}

    /// RLoadImage of `file` found on IconPath (FindImage), unscaled.
    pub fn loadIconFile(ic: *Icons, file: []const u8) ?*raster.Image {
        const path = dock_tiles.findFile(ic.iconSource(), file) orelse return null;
        defer gpa.free(path);
        return raster.loadImage(gpa, path, .{}) catch null;
    }

    fn loadFile(ic: *Icons, file: []const u8) ?*raster.Image {
        return ic.loadFileAt(file, null);
    }

    /// FindImage, then get_rimage_from_file; `path_out` gets the path the
    /// image came from.
    fn loadFileAt(ic: *Icons, file: []const u8, path_out: ?*?[]u8) ?*raster.Image {
        const path = dock_tiles.findFile(ic.iconSource(), file) orelse return null;
        defer gpa.free(path);
        const img = raster.loadImage(gpa, path, .{}) catch {
            log.info("error loading image file \"{s}\"", .{path});
            return null;
        };
        if (path_out) |p| p.* = gpa.dupe(u8, path) catch null;
        const res = icon_paint.validateIconSize(img, @intCast(ic.iconSize()), ic.prefs.enforce_margin);
        // HiDPI outputs look for bigger files next to it.
        if (res.source == null) res.source = gpa.dupeSentinel(u8, path, 0) catch null;
        return res;
    }

    /// set_icon_image_from_database on an icon, which keeps its image when
    /// there is no database entry, then wIconUpdate.
    fn setUserImage(ic: *Icons, i: *Icon, instance: ?[]const u8, class: ?[]const u8, owner: ?Owner) void {
        if (window_attributes.iconFile(ic.server.settings.attributes, instance, class, false, ignoreWarning)) |file| {
            var path: ?[]u8 = null;
            if (ic.loadFileAt(file, &path)) |img| {
                setImage(i, img);
                i.file = path;
            }
        }
        ic.updateIcon(i, owner);
    }

    /// wIconUpdate (for icons without an icon window): AlwaysUserIcon
    /// keeps the user's image; otherwise the client's _NET_WM_ICON, else
    /// its WM_HINTS icon pixmap, wins over it. An icon left without an
    /// image gets the default one.
    fn updateIcon(ic: *Icons, i: *Icon, owner: ?Owner) void {
        const o = owner orelse return ic.userIcon(i);
        if (ic.server.settings.windowAttributes(o.instance, o.class).contains(.always_user_icon)) return ic.userIcon(i);
        if (o.net_icon) |n| return setImage(i, n.retain());
        if (o.wm_hints) |h| if (h.flags & c.XCB_ICCCM_WM_HINT_ICON_PIXMAP != 0) {
            // get_rimage_icon_from_wm_hints: scaled to fit.
            const xw = ic.server.xwayland orelse return ic.userIcon(i);
            setImage(i, if (xw.hintsImage(h)) |img| icon_paint.validateIconSize(img, @intCast(ic.iconSize()), ic.prefs.enforce_margin) else null);
            return ic.userIcon(i);
        };
        ic.userIcon(i);
    }

    /// save_appicon: wIconStore saves a docked icon's client image in the
    /// icon cache as "instance.class.png" (Window Maker writes XPM), unless
    /// that file exists, and wApplicationSaveIconPathFor names it in
    /// WMWindowAttributes. When the image came from a file, copies of it
    /// at the hi-res sizes go beside it for HiDPI outputs.
    pub fn saveAppIcon(ic: *Icons, ai: *AppIcon) void {
        if (!ai.docked or ai.attracted) return;
        const o = appIconOwner(ai) orelse return;
        const s = ic.server.settings;
        const dir = s.iconCachePath() orelse return;
        defer gpa.free(dir);
        const name = if (o.instance != null and o.class != null)
            std.fmt.allocPrint(gpa, "{s}.{s}.png", .{ o.instance.?, o.class.? }) catch return
        else
            std.fmt.allocPrint(gpa, "{s}.png", .{(o.class orelse o.instance) orelse return}) catch return;
        defer gpa.free(name);
        // The names are the client's: one with a slash, such as an app_id
        // of "../../x", would name a file outside the cache.
        std.mem.replaceScalar(u8, name, '/', '_');
        const path = std.fmt.allocPrintSentinel(gpa, "{s}{s}", .{ dir, name }, 0) catch return;
        defer gpa.free(path);
        const img = ic.storeImage(o);
        defer if (img) |i| i.release();
        if (c.access(path.ptr, c.F_OK) != 0) {
            if (img == null or !raster.savePng(img.?, path)) return;
        }
        if (img) |i| if (i.source) |src| saveHiresIcons(s.io, src, path);
        s.saveIconPathFor(name, ai.wm_instance, ai.wm_class) catch |e|
            log.err("cannot save the icon setting: {t}", .{e});
    }

    /// The icon file `src` at each hi-res size it is big enough for, as
    /// SIZE/NAME beside the cached icon `path`, unless that file exists.
    fn saveHiresIcons(io: std.Io, src: [:0]const u8, path: []const u8) void {
        for (icon_paint.hires_sizes) |size| {
            const out = icon_paint.hiresPath(gpa, path, size) catch continue;
            defer gpa.free(out);
            if (c.access(out.ptr, c.F_OK) == 0) continue;
            const img = raster.loadImage(gpa, src, .{ .svg_size = size }) catch return;
            defer img.release();
            const long = @max(img.width, img.height);
            if (long < size) return;
            const w = @max(1, img.width * size / long);
            const h = @max(1, img.height * size / long);
            const scaled = raster.smoothScaleImage(img, w, h, .mitchell) catch continue;
            defer scaled.release();
            std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(out).?) catch continue;
            _ = raster.savePng(scaled, out);
        }
    }

    /// remove_cache_icon: an icon leaving the dock deletes its image file
    /// when it is in the icon cache, and its hi-res copies.
    pub fn removeCacheIcon(ic: *Icons, ai: *AppIcon) void {
        const file = ai.icon.file orelse return;
        const dir = ic.server.settings.iconCachePath() orelse return;
        defer gpa.free(dir);
        if (!std.mem.startsWith(u8, file, dir)) return;
        const z = gpa.dupeSentinel(u8, file, 0) catch return;
        defer gpa.free(z);
        _ = c.unlink(z.ptr);
        for (icon_paint.hires_sizes) |size| {
            const hires = icon_paint.hiresPath(gpa, file, size) catch continue;
            defer gpa.free(hires);
            _ = c.unlink(hires.ptr);
        }
    }

    /// The client changed its icon: wIconUpdate on the miniwindow and the
    /// application icon. A WM_HINTS change updates the miniwindow only
    /// while the window is miniaturized (client.c).
    pub fn clientIconChanged(ic: *Icons, v: *View, from_hints: bool) void {
        if (v.iconic.mini) |m| if (!from_hints or v.iconic.miniaturized) {
            ic.updateIcon(m, Owner.ofView(v));
            ic.repaint(m);
        };
        const a = v.iconic.app orelse return;
        const ai = a.app_icon orelse return;
        if (appIconOwner(ai) == null) return;
        ic.updateIcon(&ai.icon, a.owner());
        ic.paintAppIcon(ai);
    }

    /// get_rimage_icon_from_user_icon.
    fn userIcon(ic: *Icons, i: *Icon) void {
        if (i.image == null) setImage(i, ic.defaultImage());
    }

    /// wIconStore's image: the client's _NET_WM_ICON, else its WM_HINTS
    /// pixmap as it is.
    fn storeImage(ic: *Icons, o: Owner) ?*raster.Image {
        if (o.net_icon) |n| return n.retain();
        const h = o.wm_hints orelse return null;
        const xw = ic.server.xwayland orelse return null;
        return xw.hintsImage(h);
    }

    /// get_rimage_icon_from_default_icon.
    fn defaultImage(ic: *Icons) ?*raster.Image {
        if (ic.def_image == null) {
            const file = window_attributes.iconFile(ic.server.settings.attributes, null, null, true, ignoreWarning) orelse return null;
            ic.def_image = ic.loadFile(file);
        }
        return if (ic.def_image) |i| i.retain() else null;
    }

    /// wIconChangeImageFile: false when the file is not found on
    /// IconPath or does not load.
    pub fn changeImageFile(ic: *Icons, ai: *AppIcon, file: []const u8) bool {
        var path: ?[]u8 = null;
        const img = ic.loadFileAt(file, &path) orelse return false;
        setImage(&ai.icon, img);
        ai.icon.file = path;
        ic.paintAppIcon(ai);
        return true;
    }

    /// set_icon_image_from_image (unset_icon_image forgets the file).
    fn setImage(i: *Icon, img: ?*raster.Image) void {
        if (i.image) |old| old.release();
        if (i.file) |f| gpa.free(f);
        i.file = null;
        i.image = img;
    }

    // ---- appicons ----

    fn dupe(s: ?[]const u8) ?[]u8 {
        return if (s) |x| gpa.dupe(u8, x) catch null else null;
    }

    fn newAppIcon(ic: *Icons, instance: ?[]const u8, class: ?[]const u8) !*AppIcon {
        const ai = try gpa.create(AppIcon);
        errdefer gpa.destroy(ai);
        ai.* = .{ .icon = try ic.newIcon(ic.server.level(.normal)) };
        ai.wm_instance = dupe(instance);
        ai.wm_class = dupe(class);
        try ic.appicons.append(gpa, ai);
        return ai;
    }

    fn addToList(ic: *Icons, ai: *AppIcon) void {
        if (ai.listed) return;
        ic.app_icon_list.insert(gpa, 0, ai) catch return;
        ai.listed = true;
    }

    fn removeFromList(ic: *Icons, ai: *AppIcon) void {
        if (!ai.listed) return;
        for (ic.app_icon_list.items, 0..) |x, i| if (x == ai) {
            _ = ic.app_icon_list.orderedRemove(i);
            break;
        };
        ai.listed = false;
    }

    /// wAppIconCreateForDock.
    pub fn appIconForDock(ic: *Icons, command: ?[]const u8, instance: ?[]const u8, class: ?[]const u8) !*AppIcon {
        const ai = try ic.newAppIcon(instance, class);
        ai.command = dupe(command);
        ic.addToList(ai);
        ic.setUserImage(&ai.icon, instance, class, null);
        ic.setIconMapped(ai, true);
        ic.paintAppIcon(ai);
        return ai;
    }

    /// mainIconCreate.
    pub fn mainIconCreate(ic: *Icons, d: *Dock, kind: docks.Kind, name: ?[]const u8) !*AppIcon {
        _ = d;
        switch (kind) {
            .clip => {
                if (ic.clip_icon) |ci| return ci;
                const ai = try gpa.create(AppIcon);
                errdefer gpa.destroy(ai);
                const tiles = &(ic.server.tiles orelse return error.NoClipTile);
                const buf = tiles.clip orelse return error.NoClipTile;
                ai.* = .{ .icon = .{ .buf = buf, .borrowed = true, .mapped = true }, .kind = .clip_main };
                ai.wm_instance = dupe("Logo");
                ai.wm_class = dupe("WMClip");
                ic.addToList(ai);
                try ic.appicons.append(gpa, ai);
                ai.xindex = 0;
                ai.yindex = 0;
                ai.x_pos = 0;
                ai.y_pos = 0;
                ai.docked = true;
                ic.clip_icon = ai;
                return ai;
            },
            .dock => {
                const ai = try ic.appIconForDock(null, "Logo", "WMDock");
                ai.kind = .dock_main;
                ai.xindex = 0;
                ai.yindex = 0;
                ai.x_pos = docks.dockXPosition(ic, true);
                ai.docked = true;
                return ai;
            },
            .drawer => {
                const n = name orelse ic.uniqueDrawerName();
                const ai = try ic.appIconForDock(null, n, "WMDrawer");
                ai.kind = .drawer_main;
                ai.xindex = 0;
                ai.yindex = 0;
                ai.docked = true;
                return ai;
            },
        }
    }

    fn cancelGrab(ic: *Icons) void {
        if (ic.grab.moving()) cursors.set(ic.server, .root);
        ic.grab = .none;
        ic.hideShadow();
    }

    /// The shared Clip tile and running applications can outlive their Dock.
    pub fn dockGoingAway(ic: *Icons, d: *Dock) void {
        switch (ic.grab) {
            .dock_move => |g| if (g.dock == d) ic.cancelGrab(),
            .appicon => |g| if (g.original == d or g.last == d) {
                ic.moveAppIcon(g.ai, g.old_x, g.old_y);
                ic.cancelGrab();
            },
            else => {},
        }
    }

    /// wAppIconDestroy.
    pub fn destroyAppIcon(ic: *Icons, ai: *AppIcon) void {
        ic.server.anim.finishNow();
        const dragged = switch (ic.grab) {
            .appicon => |g| g.ai == ai,
            .dock_move => |g| g.ai == ai,
            else => false,
        };
        if (dragged) ic.cancelGrab();
        bounce.stopLaunch(ai);
        ic.closeSettingsPanel(ai);
        ic.removeFromList(ai);
        for (ic.appicons.items, 0..) |x, i| if (x == ai) {
            _ = ic.appicons.orderedRemove(i);
            break;
        };
        if (ic.server.last_click_window == @as(?*const anyopaque, ai)) ic.server.last_click_window = null;
        if (ai.icon.dockapp) |d| d.releaseIcon();
        if (ai.icon.dock_item) |d| d.releaseIcon();
        if (ic.xdnd()) |x| x.forget(ai);
        if (!ai.icon.borrowed) ai.icon.node().destroy();
        ic.server.ui.balloon.forget(ai);
        freeAppIcon(ai);
    }

    // ---- placement ----

    fn yardArea(ic: *Icons) iconyard.Area {
        const a = ic.server.usableArea();
        const dock_side: ?bool = if (ic.dock) |d| d.on_right_side else null;
        return iconyard.yardArea(.{ .x1 = a.x1, .y1 = a.y1, .x2 = a.x2, .y2 = a.y2 }, ic.iconSize(), dock_side);
    }

    /// PlaceIcon.
    pub fn placeIcon(ic: *Icons) iconyard.Point {
        var occ: std.ArrayList(iconyard.Point) = .empty;
        defer occ.deinit(gpa);
        for (ic.app_icon_list.items) |ai| if (!ai.docked) {
            occ.append(gpa, .{ .x = ai.x_pos, .y = ai.y_pos }) catch {};
        };
        for (ic.server.views.items) |v| {
            const st = &v.iconic;
            if (!ic.stickyOrPresent(v)) continue;
            if (st.mini) |m| if (m.mapped) {
                occ.append(gpa, .{ .x = st.icon_x, .y = st.icon_y }) catch {};
            };
            if (st.icon_moved) occ.append(gpa, .{ .x = st.icon_x, .y = st.icon_y }) catch {};
        }
        return iconyard.placeIcon(gpa, ic.yardArea(), ic.iconSize(), ic.prefs.yard, occ.items) catch .{ .x = 0, .y = 0 };
    }

    /// wArrangeIcons.
    pub fn arrange(ic: *Icons, all: bool) void {
        const s = ic.server;
        s.anim.finishNow();
        const wk = gpa.create(ArrangeWalk) catch return;
        const apps = gpa.dupe(*AppIcon, ic.app_icon_list.items) catch {
            gpa.destroy(wk);
            return;
        };
        const views = gpa.dupe(*View, s.views.items) catch {
            gpa.free(apps);
            gpa.destroy(wk);
            return;
        };
        wk.* = .{ .ic = ic, .all = all, .walk = iconyard.Walk.init(ic.yardArea(), ic.iconSize(), ic.prefs.yard), .apps = apps, .i = apps.len, .views = views };
        arrangeWalk(wk);
    }

    /// wArrangeIcons' walk; each icon that moves slides there first
    /// (slide_window, move_window) and the walk goes on when it arrived.
    const ArrangeWalk = struct {
        ic: *Icons,
        all: bool,
        walk: iconyard.Walk,
        /// app_icon_list, walked from the end.
        apps: []*AppIcon,
        i: usize,
        views: []*View,
        j: usize = 0,
    };

    fn arrangeWalk(ctx: ?*anyopaque) void {
        const wk: *ArrangeWalk = @ptrCast(@alignCast(ctx));
        const ic = wk.ic;
        const s = ic.server;
        const animate = ic.ready and !ic.prefs.no_animations;
        while (wk.i > 0) {
            wk.i -= 1;
            const ai = wk.apps[wk.i];
            if (ai.docked) continue;
            const p = wk.walk.current();
            const from_x = ai.x_pos;
            const from_y = ai.y_pos;
            ic.moveAppIcon(ai, p.x, p.y);
            wk.walk.advance();
            if (animate and (from_x != p.x or from_y != p.y)) {
                const node = ai.icon.node();
                anim.slideNodes(s, &.{node}, from_x, from_y, node.x, node.y, null, null);
                if (s.anim.running()) return s.anim.then(arrangeWalk, wk);
            }
        }
        while (wk.j < wk.views.len) {
            const v = wk.views[wk.j];
            wk.j += 1;
            const st = &v.iconic;
            if (st.mini != null and st.miniaturized and !st.hidden and ic.stickyOrPresent(v)) {
                if (wk.all or !st.icon_moved) {
                    const p = wk.walk.current();
                    const from_x = st.icon_x;
                    const from_y = st.icon_y;
                    st.icon_x = p.x;
                    st.icon_y = p.y;
                    ic.moveMini(v);
                    wk.walk.advance();
                    if (wk.all) st.icon_moved = false;
                    if (animate and (from_x != p.x or from_y != p.y)) {
                        const node = st.mini.?.node();
                        anim.slideNodes(s, &.{node}, from_x, from_y, node.x, node.y, null, null);
                        if (s.anim.running()) return s.anim.then(arrangeWalk, wk);
                    }
                    continue;
                }
            }
            if (wk.all) st.icon_moved = false;
        }
        gpa.free(wk.apps);
        gpa.free(wk.views);
        gpa.destroy(wk);
    }

    // ---- applications ----

    fn appOf(ic: *Icons, key: []const u8) ?*Application {
        for (ic.apps.items) |a| if (std.mem.eql(u8, a.key, key)) return a;
        return null;
    }

    fn freeApp(a: *Application) void {
        gpa.free(a.key);
        if (a.instance) |s| gpa.free(s);
        if (a.class) |s| gpa.free(s);
        if (a.net_icon) |i| i.release();
        gpa.destroy(a);
    }

    /// The window's WM_CLASS: the xdg app_id as both, or an X window's.
    pub fn instanceClass(v: *const View) [2]?[]const u8 {
        switch (v.shell) {
            .xdg => |t| {
                const id: ?[]const u8 = if (t.app_id) |a| std.mem.span(a) else null;
                const id2 = if (id != null and id.?.len == 0) null else id;
                return .{ id2, id2 };
            },
            .xwayland => |xv| return .{ xv.instance, xv.class },
        }
    }

    /// The application key: the app_id, or the X window group.
    fn appKey(v: *const View, buf: []u8) ?[]const u8 {
        switch (v.shell) {
            .xdg => {
                const id = instanceClass(v)[0] orelse return null;
                return std.fmt.bufPrint(buf, "xdg:{s}", .{id}) catch null;
            },
            .xwayland => |xv| {
                if (xv.group_leader == 0) return null;
                return std.fmt.bufPrint(buf, "x:{d}", .{xv.group_leader}) catch null;
            },
        }
    }

    /// The window's title as its frame shows it. An X window that starts
    /// iconic has no title in wlroots yet; the frame has the one
    /// wManageWindow read.
    pub fn viewTitle(v: *const View) ?[]const u8 {
        return v.frame.title;
    }

    /// wApplicationCreate, run when a window is managed.
    pub fn viewMapped(ic: *Icons, v: *View) void {
        if (!ic.ready or v.iconic.app != null) return;
        var key_buf: [600]u8 = undefined;
        const key = appKey(v, &key_buf) orelse return;
        if (ic.appOf(key)) |a| {
            a.refcount += 1;
            v.iconic.app = a;
            // A bounce may have kept the application alive between windows.
            if (a.leader == null and a.dockapp == null and a.dock_item == null) a.setLeader(v);
            if (v.urgent) bounce.whileUrgent(ic, a);
            if (a.app_icon) |ai| if (ai.docked and ai.relaunching) ic.finishLaunch(ai);
            if (!v.isVisible()) ic.bounceApp(a);
            return;
        }
        const a = gpa.create(Application) catch return;
        const ident = instanceClass(v);
        a.* = .{
            .key = gpa.dupe(u8, key) catch {
                gpa.destroy(a);
                return;
            },
            .instance = dupe(ident[0]),
            .class = dupe(ident[1]),
            .leader = v,
            .last_workspace = ic.server.workspaces.current,
            .net_icon = if (v.net_icon) |i| i.retain() else null,
        };
        // makeMainWindow reads the main window's WM_HINTS.
        if (v.shell == .xwayland) if (ic.server.xwayland) |xw| {
            a.wm_hints = xw.wmHints(v.shell.xwayland.group_leader);
        };
        ic.apps.append(gpa, a) catch {};
        v.iconic.app = a;
        if (!v.attributes.contains(.no_appicon)) ic.createAppIconFor(a);
        if (!v.isVisible()) ic.bounceApp(a);
    }

    /// wAppBounce, after a launch slide whose end gives the application
    /// its docked icon. Only for a window that maps out of sight (on
    /// another workspace, or iconified), unlike Window Maker: the window
    /// itself shows that one in sight arrived.
    fn bounceApp(ic: *Icons, a: *Application) void {
        if (!ic.server.anim.running()) return bounce.bounce(ic, a);
        ic.server.anim.then(bounceLater, a);
    }

    fn bounceLater(ctx: ?*anyopaque) void {
        const a: *Application = @ptrCast(@alignCast(ctx));
        const ic = the_icons orelse return;
        for (ic.apps.items) |x| if (x == a) return bounce.bounce(ic, a);
    }

    /// Drops a window's or bouncer's reference to the application.
    pub fn releaseApplication(ic: *Icons, a: *Application) void {
        a.refcount -|= 1;
        if (a.refcount == 0) ic.destroyApplication(a);
    }

    /// A window's urgency changed: wAppBounceWhileUrgent.
    pub fn urgencyChanged(ic: *Icons, v: *View) void {
        if (v.iconic.app) |a| bounce.whileUrgent(ic, a);
    }

    /// create_appicon_for_application.
    fn createAppIconFor(ic: *Icons, a: *Application) void {
        // create_appicon_from_dock
        var found: ?*AppIcon = null;
        if (ic.last_dock) |d| found = ic.findDockIconFor(d, a);
        if (found == null) if (ic.dock) |d| {
            found = ic.findDockIconFor(d, a);
        };
        if (found == null) for (ic.clips.items) |d| {
            found = ic.findDockIconFor(d, a);
            if (found != null) break;
        };
        if (found == null) for (ic.drawers.items) |d| {
            found = ic.findDockIconFor(d, a);
            if (found != null) break;
        };
        if (found) |ai| {
            // After the launch slide, if one runs.
            if (ic.server.anim.running()) {
                if (gpa.create(DockedFound)) |df| {
                    df.* = .{ .ic = ic, .a = a, .ai = ai };
                    return ic.server.anim.then(dockedFoundLater, df);
                } else |_| {}
            }
            ic.dockedFound(a, ai);
            return;
        }
        // wAppIconCreate, then paint_app_icon.
        const ai = ic.newAppIcon(a.instance, a.class) catch return;
        a.app_icon = ai;
        ai.app = a;
        ai.owner = a.leader;
        // The WM_COMMAND PropertyNotify fixLeaderProperties causes
        // (client.c) gives an undocked icon its main window's command.
        if (a.leader) |l| ai.command = ic.commandForView(l);
        if (a.dock_item) |d| {
            // A dock item lives in the Dock: it takes a free slot there,
            // else it is an application icon like any other.
            ai.command = d.command();
            d.setIcon(ai);
            ic.dockItemToDock(ai, d);
        } else if (a.dockapp != null and a.dockapp.?.icon_window != 0) {
            a.dockapp.?.setIcon(ai);
        } else ic.setUserImage(&ai.icon, a.instance, a.class, a.owner());
        ic.paintAppIconFor(a);
    }

    /// Docks a new dock item's tile in the Dock's first free slot with
    /// room for the tiles it wants, else in the first free one.
    fn dockItemToDock(ic: *Icons, ai: *AppIcon, d: *DockItem) void {
        const dock = ic.dock orelse return;
        if (ai.wm_instance == null and ai.wm_class == null) return;
        const y = docks.freeDockSlot(ic, dock, @intCast(@min(d.wanted_tiles, 64))) orelse return;
        if (!docks.attachIcon(ic, dock, ai, 0, y, true)) return;
        ic.addToList(ai);
        ic.setIconMapped(ai, !dock.collapsed);
    }

    const DockedFound = struct { ic: *Icons, a: *Application, ai: *AppIcon };

    fn dockedFoundLater(ctx: ?*anyopaque) void {
        const df: *DockedFound = @ptrCast(@alignCast(ctx));
        const ic = df.ic;
        const a = df.a;
        const ai = df.ai;
        gpa.destroy(df);
        ic.dockedFound(a, ai);
    }

    /// The application's icon is the docked one: create_appicon_from_dock's
    /// end.
    fn dockedFound(ic: *Icons, a: *Application, ai: *AppIcon) void {
        {
            a.app_icon = ai;
            ai.app = a;
            ai.running = true;
            ai.owner = a.leader;
            // A dockapp's tile is the bare tile under its icon window, and
            // a dock item draws its own.
            if (a.dock_item) |d| {
                setImage(&ai.icon, null);
                d.setIcon(ai);
            } else if (a.dockapp != null and a.dockapp.?.icon_window != 0) {
                setImage(&ai.icon, null);
                a.dockapp.?.setIcon(ai);
            } else ic.updateIcon(&ai.icon, a.owner());
            ic.paintAppIcon(ai);
        }
        // The end of create_appicon_for_application: the docked
        // application's icon is cached for the next start.
        ic.saveAppIcon(ai);
    }

    /// paint_app_icon.
    fn paintAppIconFor(ic: *Icons, a: *Application) void {
        const ai = a.app_icon orelse return;
        if (ai.docked) return;
        const attracting: ?*Dock = ic.attracting_drawer orelse ic.currentClip();
        var placed = false;
        if (attracting) |d| if (d.attract_icons) {
            if (docks.findFreeSlot(ic, d)) |slot| {
                ai.attracted = true;
                ai.icon.p.shadowed = true;
                _ = docks.attachIcon(ic, d, ai, slot[0], slot[1], true);
                placed = true;
            }
        };
        if (!placed and !ai.listed) {
            const p = ic.placeIcon();
            ic.moveAppIcon(ai, p.x, p.y);
            ic.lowerIcon(ai);
        }
        ic.addToList(ai);
        const hide = if (attracting) |d| ai.attracted and d.collapsed else false;
        if (!hide) ic.setIconMapped(ai, true);
        ic.paintAppIcon(ai);
        if (ic.prefs.auto_arrange and !ai.attracted) ic.arrange(true);
    }

    /// findDockIconFor: wDockFindIconForWindow, else wDockTrackWindowLaunch
    /// and look again.
    fn findDockIconFor(ic: *Icons, d: *Dock, a: *Application) ?*AppIcon {
        for (d.icon_array) |slot| if (slot) |ai| if (ai.app == a) return ai;
        ic.trackWindowLaunch(d, a);
        for (d.icon_array) |slot| if (slot) |ai| if (ai.app == a) return ai;
        return null;
    }

    /// wDockTrackWindowLaunch: a launching (or not running) docked icon of
    /// the same instance and class takes the new application, preferring
    /// one whose command matches the window's.
    fn trackWindowLaunch(ic: *Icons, d: *Dock, a: *Application) void {
        const command = if (a.dockapp) |da| da.command() else if (a.dock_item) |di| di.command() else if (a.leader) |l| ic.commandForView(l) else null;
        defer if (command) |cm| gpa.free(cm);
        var first = true;
        while (true) : (first = false) {
            for (d.icon_array) |slot| {
                const ai = slot orelse continue;
                if (ai.app == a) return;
                if ((ai.wm_instance == null and ai.wm_class == null) or !(ai.launching or !ai.running)) continue;
                if (ai.wm_instance) |wi| if (a.instance == null or !std.mem.eql(u8, wi, a.instance.?)) continue;
                if (ai.wm_class) |wc| if (a.class == null or !std.mem.eql(u8, wc, a.class.?)) continue;
                if (first) if (command) |cm| if (ai.command == null or !std.mem.eql(u8, ai.command.?, cm)) continue;
                if (!ai.relaunching and !ai.forced_dock) ai.app = a;
                if (ic.ready and !ic.prefs.no_animations and !ai.launching and !d.collapsed) {
                    // A temporary icon slides from the icon yard to the
                    // docked one, which shows as launching meanwhile.
                    ai.launching = true;
                    ic.paintAppIcon(ai);
                    if (ic.newAppIcon(a.instance, a.class)) |tmp| {
                        ic.addToList(tmp);
                        ic.setUserImage(&tmp.icon, a.instance, a.class, null);
                        const p = ic.placeIcon();
                        ic.moveAppIcon(tmp, p.x, p.y);
                        if (d.lowered) ic.lowerIcon(tmp) else ic.raiseIcon(tmp);
                        tmp.launching = true;
                        ic.setIconMapped(tmp, true);
                        ic.paintAppIcon(tmp);
                        const ctx = gpa.create(LaunchSlide) catch {
                            ic.destroyAppIcon(tmp);
                            ic.finishLaunch(ai);
                            return;
                        };
                        ctx.* = .{ .ic = ic, .tmp = tmp, .ai = ai };
                        anim.slideNodesMoved(ic.server, &.{tmp.icon.node()}, p.x, p.y, ai.x_pos, ai.y_pos, launchSlideDone, ctx, launchSlideMoved);
                        return;
                    } else |_| {}
                }
                ic.finishLaunch(ai);
                return;
            }
            if (!first) return;
        }
    }

    const LaunchSlide = struct { ic: *Icons, tmp: *AppIcon, ai: *AppIcon };

    /// The launching stipple, drawn on the temporary icon's window, is gone
    /// once it moved.
    fn launchSlideMoved(ctx: ?*anyopaque) void {
        const ls: *LaunchSlide = @ptrCast(@alignCast(ctx));
        ls.tmp.launching = false;
        ls.ic.paintAppIcon(ls.tmp);
    }

    /// After the launch slide: the temporary icon goes, then
    /// wDockFinishLaunch.
    fn launchSlideDone(ctx: ?*anyopaque) void {
        const ls: *LaunchSlide = @ptrCast(@alignCast(ctx));
        const ic = ls.ic;
        const ai = ls.ai;
        ic.setIconMapped(ls.tmp, false);
        ic.destroyAppIcon(ls.tmp);
        gpa.destroy(ls);
        ic.finishLaunch(ai);
    }

    /// wDockFinishLaunch.
    pub fn finishLaunch(ic: *Icons, ai: *AppIcon) void {
        ai.launching = false;
        ai.relaunching = false;
        ic.paintAppIcon(ai);
    }

    /// wApplicationDestroy and the miniwindow part of wUnmanageWindow, run
    /// when a window goes away (unmapped or destroyed).
    pub fn viewUnmanaged(ic: *Icons, v: *View) void {
        // Finish any restore or slide before freeing the mini's scene node
        // or allowing a new map of this toplevel.
        if (v.hidden or v.iconic.mini != null) ic.server.anim.finishNow();
        if (v.iconic.mini) |m| ic.destroyMini(v, m);
        v.hidden = false;
        v.iconic.miniaturized = false;
        v.iconic.hidden = false;
        const a = v.iconic.app orelse return;
        v.iconic.app = null;
        if (a.last_focused == v) a.last_focused = null;
        if (a.leader == v) {
            a.setLeader(null);
            if (a.refcount > 1) for (ic.server.views.items) |o| if (o.iconic.app == a) {
                a.setLeader(o);
                break;
            };
        }
        ic.releaseApplication(a);
    }

    /// The end of wApplicationDestroy, once no window holds the
    /// application.
    pub fn destroyApplication(ic: *Icons, a: *Application) void {
        bounce.stopUrgent(a);
        // The bounce's last tick destroys it.
        if (a.bouncing) {
            a.refcount = 1;
            return;
        }
        ic.server.anim.finishNow();
        if (ic.active_app == a) ic.active_app = null;
        ic.removeAppIconFor(a);
        for (ic.apps.items, 0..) |x, i| if (x == a) {
            _ = ic.apps.orderedRemove(i);
            break;
        };
        if (a.dockapp) |d| d.app = null;
        if (a.dock_item) |d| d.app = null;
        freeApp(a);
    }

    /// wApplicationOf for an X main window.
    pub fn appForWindow(ic: *Icons, window: u32) ?*Application {
        var key_buf: [32]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "x:{d}", .{window}) catch return null;
        return ic.appOf(key);
    }

    /// wApplicationCreate for a dockapp's main window (makeMainWindow's
    /// WM_CLASS), then create_appicon_for_application.
    pub fn dockAppStarted(ic: *Icons, d: *DockApp, instance: ?[]const u8, class: ?[]const u8) void {
        const a = gpa.create(Application) catch return;
        a.* = .{
            .key = std.fmt.allocPrint(gpa, "x:{d}", .{d.main_window}) catch {
                gpa.destroy(a);
                return;
            },
            .instance = dupe(instance),
            .class = dupe(class),
            .leader = null,
            .dockapp = d,
            .last_workspace = ic.server.workspaces.current,
        };
        ic.apps.append(gpa, a) catch {};
        d.app = a;
        if (!ic.ready) return;
        if (!ic.server.settings.windowAttributes(a.instance, a.class).contains(.no_appicon)) ic.createAppIconFor(a);
    }

    /// wApplicationCreate for a Wayland dock item, which has no window: an
    /// application of its own, named by the toplevel's app_id as an xdg
    /// window's is, then create_appicon_for_application.
    pub fn dockItemStarted(ic: *Icons, d: *DockItem, app_id: ?[]const u8) void {
        if (d.app != null) return;
        const a = gpa.create(Application) catch return;
        a.* = .{
            .key = std.fmt.allocPrint(gpa, "dock:{x}", .{@intFromPtr(d)}) catch {
                gpa.destroy(a);
                return;
            },
            .instance = dupe(app_id),
            .class = dupe(app_id),
            .leader = null,
            .dock_item = d,
            .last_workspace = ic.server.workspaces.current,
        };
        ic.apps.append(gpa, a) catch {
            freeApp(a);
            return;
        };
        d.app = a;
        if (ic.ready) ic.createAppIconFor(a);
    }

    /// xdg_toplevel.move on a dock item: its tile moves as when dragged
    /// with the button the program saw pressed.
    pub fn clientMove(ic: *Icons, ai: *AppIcon) void {
        if (ic.grabbing() or ic.server.interact.active()) return;
        ic.beginAppIconMove(ai, 0, ic.server.interact.last_button);
    }

    /// The command of an icon's application: its main window's, from
    /// WM_COMMAND for a dockapp.
    pub fn ownerCommand(ic: *Icons, ai: *AppIcon) ?[]u8 {
        if (ai.owner) |o| return ic.commandForView(o);
        if (!ai.hasOwner()) return null;
        if (ai.app.?.dockapp) |d| return d.command();
        if (ai.app.?.dock_item) |d| return d.command();
        return null;
    }

    /// Whether Window Maker gets a press on a surface: true only for a
    /// dockapp's icon window whose press goes to its tile, and for a press
    /// with the modifier on a dock item.
    pub fn takesSurfacePress(ic: *Icons, surface: *c.struct_wlr_surface, xb: u32, mods: u32) bool {
        if (ic.server.dock_items.forSurface(surface)) |d| return d.ai != null and mods & ic.modMask() != 0;
        for (ic.appicons.items) |ai| if (ai.icon.dockapp) |d| {
            // The tile window gets the presses on the icon window.
            const xv = d.tile_xv orelse continue;
            if (xv.xs.surface != surface) continue;
            const Mod2: u32 = 1 << 4;
            return d.wmTakesPress(xb, mods & ~Mod2, ic.modMask());
        };
        return false;
    }

    /// paint_app_icon (`on`) or unpaint_app_icon: the inspector's No
    /// application icon.
    pub fn showAppIcon(ic: *Icons, a: *Application, on: bool) void {
        if (on) {
            if (a.app_icon == null) ic.createAppIconFor(a);
        } else ic.removeAppIconFor(a);
    }

    /// removeAppIconFor.
    fn removeAppIconFor(ic: *Icons, a: *Application) void {
        const ai = a.app_icon orelse return;
        a.app_icon = null;
        ai.icon.p.highlighted = false;
        if (ai.docked and !ai.attracted) {
            if (ai.icon.dockapp) |d| d.releaseIcon();
            if (ai.icon.dock_item) |d| d.releaseIcon();
            ai.running = false;
            ai.icon.p.shadowed = false;
            ai.app = null;
            ai.owner = null;
            ai.pid = 0;
            // The client's image stays when the database has none.
            ic.setUserImage(&ai.icon, ai.wm_instance, ai.wm_class, null);
            ic.paintAppIcon(ai);
        } else if (ai.docked) {
            ai.running = false;
            const d = ai.dock.?;
            ai.app = null;
            ai.owner = null;
            if (d.kind == .drawer) drawers.fillTheGap(ic, d, ai, true);
            docks.detach(ic, d, ai);
        } else {
            ic.destroyAppIcon(ai);
        }
        if (ic.prefs.auto_arrange) ic.arrange(true);
    }

    /// The application side of wSetFocusTo: HighlightActiveApp.
    pub fn focusChanged(ic: *Icons, v: ?*View) void {
        const napp: ?*Application = if (v) |w| w.iconic.app else null;
        if (v) |w| if (napp) |a| {
            a.last_workspace = ic.server.workspaces.current;
            _ = w;
        };
        const oapp = ic.active_app;
        ic.active_app = napp;
        if (!ic.prefs.highlight_active_app) return;
        if (oapp) |o| if (o != napp) ic.setHighlight(o, false);
        if (napp) |n| ic.setHighlight(n, true);
    }

    fn setHighlight(ic: *Icons, a: *Application, on: bool) void {
        const ai = a.app_icon orelse return;
        if (ai.icon.p.highlighted == on) return;
        ai.icon.p.highlighted = on;
        ic.paintAppIcon(ai);
    }

    /// wIconChangeTitle.
    pub fn titleChanged(ic: *Icons, v: *View) void {
        const m = v.iconic.mini orelse return;
        if (m.title) |t| gpa.free(t);
        m.title = dupe(viewTitle(v));
        ic.repaint(m);
    }

    /// The outputs moved (Server.followLayout): each icon, Dock, Clip and
    /// drawer, and each miniwindow's place, moves with the output it was
    /// on.
    pub fn followHeads(ic: *Icons, f: xinerama.Follow) void {
        const size = ic.iconSize();
        const S = struct {
            fn move(fl: xinerama.Follow, x: i32, y: i32, sz: i32) [2]i32 {
                const m = fl.move(.{ .x = x, .y = y, .w = sz, .h = sz });
                return .{ m.x, m.y };
            }
        };
        // A docked icon moves as its dock does, which keeps the dock's
        // icons together; the Clip's tile moves with the Clip shown.
        for (ic.appicons.items) |ai| {
            const dk = ai.dock orelse if (ai == ic.clip_icon) ic.currentClip() else null;
            const to = if (dk) |d| blk: {
                const p = S.move(f, d.x_pos, d.y_pos, size);
                break :blk [2]i32{ ai.x_pos + p[0] - d.x_pos, ai.y_pos + p[1] - d.y_pos };
            } else S.move(f, ai.x_pos, ai.y_pos, size);
            if (to[0] != ai.x_pos or to[1] != ai.y_pos) ic.moveAppIcon(ai, to[0], to[1]);
        }
        const main_dock: []const *Dock = if (ic.dock) |dk| &.{dk} else &.{};
        for ([_][]const *Dock{ main_dock, ic.drawers.items, ic.clips.items }) |list| for (list) |dk| {
            dk.x_pos, dk.y_pos = S.move(f, dk.x_pos, dk.y_pos, size);
        };
        for (ic.server.views.items) |v| {
            const st = &v.iconic;
            st.icon_x, st.icon_y = S.move(f, st.icon_x, st.icon_y, size);
            ic.moveMini(v);
        }
    }

    // ---- miniwindows ----

    fn moveMini(ic: *Icons, v: *View) void {
        const m = v.iconic.mini orelse return;
        ic.placeMini(m, v.iconic.icon_x, v.iconic.icon_y);
    }

    fn placeMini(ic: *Icons, m: *Icon, x: i32, y: i32) void {
        m.x = x;
        m.y = y;
        const grid = ic.chrome(m);
        grid.place(m.node(), x, y);
        if (m.painted_scale != grid.scale) ic.repaint(m);
    }

    fn setMiniMapped(m: *Icon, on: bool) void {
        m.mapped = on;
        m.node().setEnabled(on);
    }

    fn destroyMini(ic: *Icons, v: *View, m: *Icon) void {
        if (ic.grab == .mini and ic.grab.mini.v == v) ic.cancelGrab();
        if (ic.server.last_click_window == @as(?*const anyopaque, m)) ic.server.last_click_window = null;
        m.node().destroy();
        ic.server.ui.balloon.forget(m);
        setImage(m, null);
        if (m.preview) |p| p.release();
        if (m.title) |t| gpa.free(t);
        gpa.destroy(m);
        v.iconic.mini = null;
    }

    /// Shows or hides a window for iconify and hide, keeping it unmapped
    /// on other workspaces, and tells an X client its WM_STATE.
    fn setShown(v: *View, shown: bool) void {
        v.hidden = !shown;
        v.tree.node().setEnabled(v.isVisible());
        if (v.shell == .xwayland) c.wlr_xwayland_surface_set_minimized(v.shell.xwayland.xs, !shown);
    }

    /// getAnimationGeometry: the rectangle the iconify animation runs to or
    /// from, or null when there is no animation.
    fn animationGeometry(ic: *Icons, v: *View) ?iconyard.Rect {
        const st = &v.iconic;
        if (!ic.ready or ic.prefs.no_animations or st.skip_next_animation) return null;
        if (!ic.prefs.no_miniwindows) {
            const m = st.mini orelse return null;
            _ = m;
            return .{ .x = st.icon_x, .y = st.icon_y, .w = ic.prefs.icon_size, .h = ic.prefs.icon_size };
        }
        return .{ .x = 0, .y = 0, .w = ic.scr_width, .h = ic.scr_height };
    }

    fn frameRect(v: *const View) iconyard.Rect {
        return .{ .x = v.frame_x, .y = v.frame_y, .w = v.frame.width, .h = v.frame.height };
    }

    /// wIconifyWindow. The miniwindow appears once the animation from the
    /// window to it ends.
    pub fn iconify(ic: *Icons, v: *View) void {
        const st = &v.iconic;
        // A restore clears miniaturized before it shows the window and
        // destroys its mini. Finish that callback before replacing the mini.
        if (!st.miniaturized and (st.mini != null or v.hidden)) ic.server.anim.finishNow();
        if (st.miniaturized or !v.mapped) return;
        if (v.transientOwner()) |o| if (o.iconic.miniaturized) return;
        unmapTransientsFor(v, 0);
        if (!ic.prefs.no_miniwindows) {
            if (!st.icon_moved) {
                const p = ic.placeIcon();
                st.icon_x = p.x;
                st.icon_y = p.y;
            }
            const m = gpa.create(Icon) catch return;
            m.* = ic.newIcon(ic.server.level(.normal)) catch {
                gpa.destroy(m);
                return;
            };
            m.p.show_title = true;
            m.title = dupe(viewTitle(v));
            const id = instanceClass(v);
            ic.setUserImage(m, id[0], id[1], Owner.ofView(v));
            st.mini = m;
            ic.moveMini(v);
            // Taken every time, as the option can be turned on at any time.
            v.raise();
            m.preview = ic.miniPreview(v);
        }
        st.miniaturized = true;
        setShown(v, false);
        const present = v.workspace == ic.server.workspaces.current;
        if (present) if (ic.animationGeometry(v)) |to|
            return anim.animateResize(v, ic.prefs.iconification_style, frameRect(v), to, iconifyDone, v);
        iconifyDone(v);
    }

    /// The window's contents as wIconifyWindow reads them with XGetImage,
    /// for set_icon_minipreview; null when they are not all on the screen.
    fn miniPreview(ic: *Icons, v: *View) ?*raster.Image {
        const x = v.clientX();
        const y = v.clientY();
        // attribs.x and attribs.y: the client's place in its frame.
        const ax = x - v.frame_x;
        const ay = y - v.frame_y;
        var w = v.client_w;
        var h = v.client_h;
        if (x - ax + w > ic.scr_width) w = ic.scr_width - x + ax;
        if (y - ay + h > ic.scr_height) h = ic.scr_height - y + ay;
        if (w <= 0 or h <= 0) return null;
        const n = ic.server.ui.prefs.minipreview_size - 2 * balloon.minipreview_border;
        if (n <= 0) return null;
        // Capture once for all heads: the window is hidden by the time
        // the miniwindow moves and its balloon needs the preview.
        const sc = buffer.chrome_scale;
        const sw = buffer.devicePixels(@intCast(w), sc);
        const sh = buffer.devicePixels(@intCast(h), sc);
        const px = ic.server.workspaces.snapshot(x, y, w, h, sw, sh) orelse return null;
        defer gpa.free(px);
        const img = raster.Image.create(gpa, sw, sh, false) catch return null;
        defer img.release();
        for (px, 0..) |p, i| img.data[i * 3 ..][0..3].* = .{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) };
        const dn = buffer.devicePixels(@intCast(n), sc);
        return raster.smoothScaleImage(img, dn, dn, .mitchell) catch null;
    }

    /// wBalloonEnteredObject for the icon at the pointer; false when there
    /// is none.
    pub fn balloonEntered(ic: *Icons, b: *balloon.Balloon, lx: f64, ly: f64) bool {
        if (!ic.ready) return false;
        var sx: f64 = 0;
        var sy: f64 = 0;
        const n = ic.server.scene.tree().node().at(lx, ly, &sx, &sy) orelse return false;
        const size = ic.iconSize();
        for (ic.appicons.items) |ai| {
            // A dockapp's or dock item's own drawing has no balloon.
            if (ai.icon.dockapp) |d| if (d.owns(n)) return false;
            if (ai.icon.dock_item) |d| if (d.owns(n)) return false;
            if (ai.icon.node() != n) continue;
            const kind: balloon.Kind = if (ai.dock != null or ai == ic.clip_icon) .dock_icon else .appicon;
            const node = ai.icon.node();
            b.enterObject(ai, kind, node.pos().x, node.pos().y, size, size - 2, ic.appIconBalloon(ai));
            return true;
        }
        for (ic.server.views.items) |v| if (v.iconic.mini) |m| if (m.node() == n) {
            const prefs = &ic.server.ui.prefs;
            const content: balloon.Content = if (!prefs.miniwin_title_balloon and !prefs.miniwin_preview_balloon)
                .off
            else if (m.title) |t| .{ .show = .{ .text = t, .preview = m.preview } } else .hide;
            b.enterObject(m, .miniwindow, m.node().pos().x, m.node().pos().y, size, size, content);
            return true;
        };
        return false;
    }

    /// appiconBalloon's text: the Clip's long workspace name, or the
    /// icon's command and name.
    fn appIconBalloon(ic: *Icons, ai: *AppIcon) balloon.Content {
        if (!ic.server.ui.prefs.appicon_balloon) return .off;
        const static = struct {
            var buf: [4096]u8 = undefined;
        };
        if (ai == ic.clip_icon) {
            const ws = &ic.server.workspaces;
            const name = ws.list.items[ws.current].name;
            return if (name.len > 5) .{ .show = .{ .text = name } } else .hide;
        }
        if (ai.command) |cmd| {
            // A docked icon's window count is that of a fake group.
            if (ai.wm_class != null) {
                const t = std.fmt.bufPrint(&static.buf, "{s}\n({s})", .{ ai.wm_instance orelse "(null)", cmd }) catch return .hide;
                return .{ .show = .{ .text = t } };
            }
            return .{ .show = .{ .text = cmd } };
        }
        if (ai.wm_class) |class| {
            const name = if (std.mem.eql(u8, class, "GNUstep")) ai.wm_instance orelse return .hide else class;
            return .{ .show = .{ .text = name } };
        }
        return .hide;
    }

    /// The rest of wIconifyWindow, after the animation.
    fn iconifyDone(ctx: ?*anyopaque) void {
        const v: *View = @ptrCast(@alignCast(ctx));
        const ic = &v.server.icons;
        v.iconic.skip_next_animation = false;
        if (!v.mapped) return;
        if (v.iconic.mini) |m| {
            setMiniMapped(m, ic.stickyOrPresent(v));
            m.node().lowerToBottom();
        }
        ic.server.viewHidden(v);
        if (ic.prefs.auto_arrange) ic.arrange(true);
    }

    /// wDeiconifyWindow. The window maps once the animation from its
    /// miniwindow ends.
    pub fn deiconify(ic: *Icons, v: *View) void {
        const st = &v.iconic;
        if (!st.miniaturized or !v.mapped) return;
        // Finish iconification and any slide before hiding or freeing its mini.
        ic.server.anim.finishNow();
        if (!st.miniaturized or !v.mapped) return;
        st.miniaturized = false;
        if (st.mini) |m| setMiniMapped(m, false);
        if (ic.animationGeometry(v)) |from|
            return anim.animateResize(v, ic.prefs.iconification_style, from, frameRect(v), deiconifyDone, v);
        deiconifyDone(v);
    }

    fn deiconifyDone(ctx: ?*anyopaque) void {
        const v: *View = @ptrCast(@alignCast(ctx));
        const ic = &v.server.icons;
        const st = &v.iconic;
        st.skip_next_animation = false;
        if (!v.mapped) return;
        mapTransientsFor(v, 0);
        setShown(v, true);
        v.raise();
        if (st.mini) |m| ic.destroyMini(v, m);
        ic.server.focusView(v);
        if (ic.prefs.auto_arrange) ic.arrange(true);
        v.unshade();
        ic.server.protocols.syncView(v);
    }

    /// unmapTransientsFor: the window's shown transients, and theirs, go
    /// with it, miniaturized without miniwindows.
    fn unmapTransientsFor(v: *View, depth: u8) void {
        if (depth > 8) return;
        const s = v.server;
        var i = s.views.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= s.views.items.len) continue;
            const t = s.views.items[i];
            if (t == v or t.transientOwner() != v or !(t.isVisible() or t.shaded)) continue;
            unmapTransientsFor(t, depth + 1);
            t.iconic.miniaturized = true;
            setShown(t, false);
            s.viewHidden(t);
        }
    }

    /// mapTransientsFor: the transients that went with the window, and
    /// theirs, come back.
    fn mapTransientsFor(v: *View, depth: u8) void {
        if (depth > 8) return;
        const s = v.server;
        var i = s.views.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= s.views.items.len) continue;
            const t = s.views.items[i];
            if (t == v or t.transientOwner() != v or !t.iconic.miniaturized or t.iconic.mini != null) continue;
            mapTransientsFor(t, depth + 1);
            t.iconic.miniaturized = false;
            setShown(t, true);
            t.semi_focused = false;
            s.protocols.syncView(t);
        }
    }

    /// wManageWindow and handleMapRequest for a window whose WM_HINTS ask
    /// for IconicState: managed, then wIconifyWindow without focusing it.
    pub fn manageIconic(ic: *Icons, v: *View) void {
        const s = ic.server;
        v.mapped = true;
        v.tree.node().setPosition(v.frame_x, v.frame_y);
        s.views.insert(gpa, 0, v) catch {};
        ic.viewMapped(v);
        v.iconic.skip_next_animation = true;
        ic.iconify(v);
        if (v.iconic.app) |a| ic.bounceApp(a);
        s.protocols.syncView(v);
    }

    // ---- hiding ----

    /// hideWindow.
    fn hideWindow(ic: *Icons, v: *View, ai: *AppIcon, animate: bool) void {
        const st = &v.iconic;
        if (st.miniaturized) {
            if (st.mini) |m| setMiniMapped(m, false);
            st.hidden = true;
            return;
        }
        st.hidden = true;
        setShown(v, false);
        if (ic.ready and !ic.prefs.no_animations and !st.skip_next_animation and animate)
            anim.animateResize(v, ic.prefs.iconification_style, frameRect(v), ai.icon.rect(ic.prefs.icon_size), noop, null);
        st.skip_next_animation = false;
    }

    fn noop(_: ?*anyopaque) void {}

    /// wHideApplication and wUnhideApplication walk the application's
    /// windows; an animation on the way holds the rest of the walk until it
    /// ends, as the X loop would.
    const AppWalk = struct {
        ic: *Icons,
        a: *Application,
        /// A copy of the focus list, last focused last.
        list: []*View,
        i: usize,
        animate: bool,
        hadfocus: bool = false,
        focused: ?*View = null,
        miniwindows: bool = false,

        fn create(ic: *Icons, a: *Application) ?*AppWalk {
            const w = gpa.create(AppWalk) catch return null;
            const list = gpa.dupe(*View, ic.server.views.items) catch {
                gpa.destroy(w);
                return null;
            };
            w.* = .{ .ic = ic, .a = a, .list = list, .i = 0, .animate = !a.skip_next_animation };
            return w;
        }

        fn destroy(w: *AppWalk) void {
            gpa.free(w.list);
            gpa.destroy(w);
        }
    };

    /// wHideApplication for `v`'s application, unless it has no
    /// application icon.
    pub fn hideWindowApplication(ic: *Icons, v: *View) void {
        const a = v.iconic.app orelse return;
        if (a.app_icon != null) ic.hideApplication(a);
    }

    /// wHideApplication.
    pub fn hideApplication(ic: *Icons, a: *Application) void {
        const s = ic.server;
        s.anim.finishNow();
        const focused = s.focused orelse return;
        a.last_focused = if (focused.iconic.app == a) focused else null;
        const w = AppWalk.create(ic, a) orelse return;
        // From the focused window down the list.
        w.i = w.list.len;
        hideWalk(w);
    }

    fn hideWalk(ctx: ?*anyopaque) void {
        const wk: *AppWalk = @ptrCast(@alignCast(ctx));
        const ic = wk.ic;
        const a = wk.a;
        const s = ic.server;
        while (wk.i > 0) {
            wk.i -= 1;
            const w = wk.list[wk.i];
            if (w.iconic.app != a) continue;
            if (w.focused) wk.hadfocus = true;
            if (a.app_icon) |ai| {
                ic.hideWindow(w, ai, wk.animate);
                wk.animate = false;
                if (s.anim.running()) return s.anim.then(hideWalk, wk);
            }
        }
        const hadfocus = wk.hadfocus;
        wk.destroy();
        a.skip_next_animation = false;
        if (hadfocus) {
            if (s.focused) |f| if (f.hidden) s.viewHidden(f);
        }
        a.hidden = true;
        if (ic.prefs.auto_arrange) ic.arrange(true);
        if (a.app_icon) |ai| ic.paintAppIcon(ai);
        ic.server.protocols.focusChanged();
    }

    /// wUnhideApplication.
    pub fn unhideApplication(ic: *Icons, a: *Application, miniwindows: bool, bring_here: bool) void {
        _ = bring_here;
        const s = ic.server;
        s.anim.finishNow();
        if (s.views.items.len == 0) return;
        const w = AppWalk.create(ic, a) orelse return;
        w.miniwindows = miniwindows;
        unhideWalk(w);
    }

    fn unhideWalk(ctx: ?*anyopaque) void {
        const wk: *AppWalk = @ptrCast(@alignCast(ctx));
        const ic = wk.ic;
        const a = wk.a;
        const s = ic.server;
        while (wk.i < wk.list.len) {
            const w = wk.list[wk.i];
            wk.i += 1;
            if (!w.mapped or w.iconic.app != a) continue;
            if (w.focused) wk.focused = w else if (wk.focused == null or !wk.focused.?.focused) wk.focused = w;
            const st = &w.iconic;
            if (st.miniaturized) {
                if (st.mini) |m| {
                    if (!m.mapped) {
                        const p = ic.placeIcon();
                        st.icon_x = p.x;
                        st.icon_y = p.y;
                        ic.moveMini(w);
                        setMiniMapped(m, true);
                    }
                    m.node().raiseToTop();
                }
                st.hidden = false;
                if (wk.miniwindows) ic.deiconify(w);
            } else if (st.hidden) {
                st.hidden = false;
                // unhideWindow: the animation from the application icon,
                // then the window maps.
                if (a.app_icon != null and ic.ready and !ic.prefs.no_animations and wk.animate) {
                    anim.animateResize(w, ic.prefs.iconification_style, a.app_icon.?.icon.rect(ic.prefs.icon_size), frameRect(w), unhideDone, w);
                } else unhideDone(w);
                wk.animate = false;
            } else {
                w.raise();
            }
            if (s.anim.running()) return s.anim.then(unhideWalk, wk);
        }
        const focused = wk.focused;
        wk.destroy();
        a.skip_next_animation = false;
        a.hidden = false;
        if (a.last_focused) |lf| {
            if (lf.mapped and !lf.hidden) {
                lf.raise();
                s.focusView(lf);
            } else if (focused) |f| if (f.mapped and !f.hidden) s.focusView(f);
        } else if (focused) |f| if (f.mapped and !f.hidden) s.focusView(f);
        a.last_focused = null;
        if (ic.prefs.auto_arrange) ic.arrange(true);
        if (a.app_icon) |ai| ic.paintAppIcon(ai);
        ic.server.protocols.focusChanged();
    }

    fn unhideDone(ctx: ?*anyopaque) void {
        const w: *View = @ptrCast(@alignCast(ctx));
        w.iconic.skip_next_animation = false;
        if (!w.mapped) return;
        setShown(w, true);
        w.raise();
    }

    /// wHideOtherApplications.
    pub fn hideOthers(ic: *Icons, awin: *View) void {
        const s = ic.server;
        var i = s.views.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= s.views.items.len) continue;
            const w = s.views.items[i];
            if (w == awin or w.iconic.miniaturized or w.iconic.hidden or !w.mapped) continue;
            if (w.iconic.app) |a| {
                if (a != awin.iconic.app) {
                    a.skip_next_animation = true;
                    ic.hideApplication(a);
                }
            } else {
                w.iconic.skip_next_animation = true;
                ic.iconify(w);
            }
        }
    }

    /// wHideAll.
    pub fn hideAll(ic: *Icons) void {
        const list = gpa.dupe(*View, ic.server.views.items) catch return;
        defer gpa.free(list);
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const w = list[i];
            if (!w.iconic.miniaturized and !w.iconic.hidden and w.mapped) {
                w.iconic.skip_next_animation = true;
                ic.iconify(w);
            }
        }
    }

    /// wShowAllWindows.
    pub fn showAll(ic: *Icons) void {
        const s = ic.server;
        const old = s.focused;
        const list = gpa.dupe(*View, s.views.items) catch return;
        defer gpa.free(list);
        var i = list.len;
        while (i > 0) {
            i -= 1;
            const w = list[i];
            if (w.iconic.miniaturized) {
                w.iconic.skip_next_animation = true;
                ic.deiconify(w);
            } else if (w.iconic.hidden) {
                if (w.iconic.app) |a| ic.unhideApplication(a, false, false);
            }
        }
        if (old) |o| if (!o.hidden) s.focusView(o);
    }

    // ---- launching ----

    /// launchDockedApplication.
    pub fn launch(ic: *Icons, btn: *AppIcon, with_selection: bool) void {
        if (btn.launching) return;
        const cmd = (if (with_selection) btn.paste_command else btn.command) orelse return;
        if (!btn.forced_dock) {
            btn.relaunching = btn.running;
            btn.running = true;
        }
        if (btn.wm_instance != null or btn.wm_class != null) {
            const f = window_attributes.fill(ic.server.settings.attributes, btn.wm_instance, btn.wm_class, true, ignoreWarning);
            const no_appicon = f.attr.contains(.no_appicon);
            if (!no_appicon and !btn.buggy_app) btn.launching = true else btn.running = false;
        }
        ic.last_dock = btn.dock;
        // ExpandOptions' %s (the selection) and other escapes are not
        // expanded yet.
        btn.pid = docks.execCommand(cmd, null);
        if (btn.pid > 0) {
            if (btn.buggy_app) {
                btn.launching = true;
                ic.paintAppIcon(btn);
                btn.launching = false;
                ic.paintAppIcon(btn);
            } else {
                ic.paintAppIcon(btn);
                if (btn.launching) bounce.launch(ic, btn);
            }
            if (btn.dock) |d| ic.watchProcess(btn.pid, d);
        } else {
            log.info("could not launch application {s}", .{cmd});
            btn.launching = false;
            if (!btn.relaunching) btn.running = false;
        }
    }

    fn watchProcess(ic: *Icons, pid: c.pid_t, d: *Dock) void {
        const rc = std.os.linux.pidfd_open(pid, 0);
        // A command that fails at once, such as one not installed, can be
        // gone and reaped already; its icon would stay launching for good.
        if (std.os.linux.errno(rc) == .SRCH) return ic.trackDeadProcess(d, pid);
        if (@as(isize, @bitCast(rc)) < 0) return;
        const w = gpa.create(Watch) catch return;
        w.* = .{ .pid = pid, .fd = @intCast(rc), .source = null, .dock = d };
        w.source = c.wl_event_loop_add_fd(ic.server.loop, w.fd, c.WL_EVENT_READABLE, onProcessExit, w);
        ic.watches.append(gpa, w) catch {};
    }

    fn onProcessExit(fd: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
        _ = fd;
        _ = mask;
        const w: *Watch = @ptrCast(@alignCast(data));
        const ic = the_icons orelse return 0;
        for (ic.watches.items, 0..) |x, i| if (x == w) {
            _ = ic.watches.orderedRemove(i);
            break;
        };
        if (w.source) |src| _ = c.wl_event_source_remove(src);
        _ = c.close(w.fd);
        ic.trackDeadProcess(w.dock, w.pid);
        gpa.destroy(w);
        return 0;
    }

    /// trackDeadProcess (the exit status is not known: children are
    /// reaped by the SIGCHLD handler, so the "Could not execute" dialog for
    /// status 111 is not shown).
    fn trackDeadProcess(ic: *Icons, d: *Dock, pid: c.pid_t) void {
        if (!ic.dockAlive(d)) return;
        for (d.icon_array) |slot| {
            const ai = slot orelse continue;
            if (ai.launching and ai.pid == pid) {
                if (!ai.relaunching) {
                    ai.running = false;
                    ai.app = null;
                }
                ic.finishLaunch(ai);
                ai.pid = 0;
                break;
            }
        }
    }

    /// Whether `ai` still exists, after a dialog or an animation.
    pub fn appIconAlive(ic: *Icons, ai: *AppIcon) bool {
        for (ic.appicons.items) |x| if (x == ai) return true;
        return false;
    }

    pub fn dockAlive(ic: *Icons, d: *Dock) bool {
        if (ic.dock == d) return true;
        for (ic.clips.items) |x| if (x == d) return true;
        for (ic.drawers.items) |x| if (x == d) return true;
        return false;
    }

    pub fn timerFired(ic: *Icons, d: *Dock, comptime cb: fn (*Icons, *Dock) void) void {
        cb(ic, d);
    }

    /// GetCommandForWindow: an X window's WM_COMMAND, or a Wayland
    /// client's /proc/PID/cmdline, read to EOF, as wtokenjoin joins
    /// WM_COMMAND.
    pub fn commandForView(ic: *Icons, v: *View) ?[]u8 {
        _ = ic;
        var pid: c.pid_t = 0;
        var uid: c.uid_t = 0;
        var gid: c.gid_t = 0;
        switch (v.shell) {
            .xdg => |t| c.wl_client_get_credentials(c.wl_resource_get_client(t.resource), &pid, &uid, &gid),
            // GetCommandForWindow: an X client's WM_COMMAND, or, as
            // fixLeaderProperties sets it, its process's command line
            // (wlroots finds the pid with XRes, like getWindowPid).
            .xwayland => |xv| {
                if (DockApp.windowCommand(xv.xw, xv.xs.window_id)) |cmd| return cmd;
                pid = xv.xs.pid;
            },
        }
        return commandForPid(pid);
    }

    /// A process's /proc/PID/cmdline, joined as wtokenjoin joins
    /// WM_COMMAND.
    pub fn commandForPid(pid: c.pid_t) ?[]u8 {
        if (pid <= 0) return null;
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/cmdline", .{pid}, 0) catch return null;
        const fd = c.open(path.ptr, c.O_RDONLY);
        if (fd < 0) return null;
        defer _ = c.close(fd);
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(gpa);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = c.read(fd, &chunk, chunk.len);
            if (n <= 0) break;
            data.appendSlice(gpa, chunk[0..@intCast(n)]) catch return null;
        }
        return iconyard.joinCommand(gpa, data.items) catch null;
    }

    // ---- omnipresence and drawers (the latter in drawers code) ----

    /// wClipMakeIconOmnipresent.
    pub fn makeOmnipresent(ic: *Icons, ai: *AppIcon, on: bool) void {
        if ((ic.dock != null and ai.dock == ic.dock) or ai == ic.clip_icon) return;
        if (ai.omnipresent == on) return;
        if (on) {
            ai.omnipresent = true;
            ic.global_icons.insert(gpa, 0, ai) catch {};
        } else {
            ai.omnipresent = false;
            for (ic.global_icons.items, 0..) |x, i| if (x == ai) {
                _ = ic.global_icons.orderedRemove(i);
                break;
            };
        }
        ic.paintAppIcon(ai);
    }

    pub fn drawerAt(ic: *Icons, y_index: i32) ?*Dock {
        return drawers.at(ic, y_index);
    }

    fn uniqueDrawerName(ic: *Icons) []const u8 {
        const S = struct {
            var buf: [128]u8 = undefined;
        };
        var i: usize = 0;
        while (i < 128) : (i += 1) {
            const n = std.fmt.bufPrint(&S.buf, "Drawer{d}", .{i}) catch return "Drawer";
            var used = false;
            for (ic.drawers.items) |d| if (d.icon_array[0]) |m| if (m.wm_instance) |wi| if (std.mem.eql(u8, wi, n)) {
                used = true;
            };
            if (!used) return n;
        }
        log.info("Couldn't find a unique name for drawer in 128 attempts.", .{});
        return S.buf[0..0];
    }

    /// The Clip tile's title colour follows collapse (wClipIconPaint).
    pub fn clipCollapsedChanged(ic: *Icons, d: *Dock) void {
        if (d.kind == .clip and d == ic.currentClip()) ic.server.workspaces.paintClip();
    }

    /// Whether the current workspace's Clip is collapsed, for
    /// wClipIconPaint.
    pub fn clipCollapsed(ic: *Icons) bool {
        const d = ic.currentClip() orelse return false;
        return d.collapsed;
    }

    /// DestroyDockAppSettingsPanel, when the icon leaves its dock.
    pub fn closeSettingsPanel(ic: *Icons, ai: *AppIcon) void {
        const p = ai.panel orelse return;
        ic.server.ui.closeDialog(@ptrCast(@alignCast(p)));
        ai.panel = null;
    }

    // ---- startup and WMState ----

    /// wScreenRestoreState, run once the first output exists: the Dock,
    /// the Clip, drawers and the workspace Clips.
    pub fn screenReady(ic: *Icons, width: i32, height: i32) void {
        if (ic.ready) return;
        ic.scr_width = width;
        ic.scr_height = height;
        const st = session.loadState(ic.server) orelse return;

        // The Dock's tile is drawn here from now on.
        if (ic.server.tiles) |*t| if (t.dock) |b| {
            b.node().destroy();
            t.dock = null;
        };
        if (!ic.prefs.no_dock) {
            ic.dock = docks.restoreState(ic, st.getStr("Dock"), .dock) catch null;
            if (ic.dock) |d| if (!d.on_right_side) ic.setDockSide(false);
        }
        if (!ic.prefs.no_clip) {
            _ = ic.mainIconCreate(undefined, .clip, null) catch null;
            docks.clipRestoreState(ic, st.getStr("Clip"));
        }
        if (!ic.prefs.no_drawer and ic.dock != null) drawers.restoreState(ic, st);
        ic.restoreWorkspaces(st);
        if (ic.currentClip()) |cl| {
            if (ic.clip_icon) |ci| {
                ic.placeOnLevel(ci, ic.server.level(if (cl.lowered) .normal else .dock));
                if (cl.lowered) ic.lowerIcon(ci);
            }
        }
        ic.ready = true;
        ic.listenToWorkspaces();
        // Windows that mapped before the screen was ready.
        for (ic.server.views.items) |v| if (v.mapped) ic.viewMapped(v);
        for (ic.apps.items) |a| if (a.dockapp != null and a.app_icon == null and
            !ic.server.settings.windowAttributes(a.instance, a.class).contains(.no_appicon)) ic.createAppIconFor(a);
        for (ic.apps.items) |a| if (a.dock_item != null and a.app_icon == null) ic.createAppIconFor(a);
        if (ic.autolaunch_pending) ic.autoLaunchAll();
    }

    /// wDockDoAutoLaunch for the Dock, every workspace's Clip and the
    /// drawers, which session startup runs; waits for the screen when it
    /// comes first. A Clip's applications get its workspace.
    pub fn autoLaunchAll(ic: *Icons) void {
        if (!ic.ready) {
            ic.autolaunch_pending = true;
            return;
        }
        ic.autolaunch_pending = false;
        if (ic.dock) |d| ic.autoLaunch(d, 0);
        if (!ic.prefs.no_clip) for (ic.clips.items, 0..) |d, i| ic.autoLaunch(d, @intCast(i));
        for (ic.drawers.items) |d| ic.autoLaunch(d, 0);
    }

    fn autoLaunch(ic: *Icons, d: *Dock, workspace: i32) void {
        ic.last_dock = d;
        for (d.icon_array) |slot| {
            const btn = slot orelse continue;
            if (!btn.auto_launch) continue;
            if (ic.launchWithState(btn) > 0)
                session.addLaunchState(btn.wm_instance, btn.wm_class, btn.command.?, workspace);
        }
    }

    /// wDockLaunchWithState: starts a docked application that is not
    /// running. Returns its pid, or 0 when nothing started.
    pub fn launchWithState(ic: *Icons, btn: *AppIcon) c.pid_t {
        const cmd = btn.command orelse return 0;
        if (btn.running or btn.launching) return 0;
        btn.pid = docks.execCommand(cmd, null);
        if (btn.pid <= 0) return 0;
        if (!btn.forced_dock and !btn.buggy_app) {
            btn.launching = true;
            ic.paintAppIcon(btn);
            if (btn.dock) |d| ic.watchProcess(btn.pid, d);
        }
        return btn.pid;
    }

    /// The Dock key of makeWindowState: "Dock", the workspace name of a
    /// Clip, or a drawer's name, for a window whose appicon is docked.
    pub fn sessionDockName(ic: *Icons, v: *const View) ?[]const u8 {
        const app = v.iconic.app orelse return null;
        const ai = app.app_icon orelse return null;
        const d = ai.dock orelse return null;
        if (d == ic.dock) return "Dock";
        for (ic.clips.items, 0..) |cl, i| if (cl == d) return ic.server.workspaces.name(@intCast(i));
        const main_icon = d.main() orelse return null;
        return main_icon.wm_instance;
    }

    /// The window's application is hidden (WApplication.flags.hidden).
    pub fn appHidden(v: *const View) bool {
        const app = v.iconic.app orelse return false;
        return app.hidden;
    }

    /// wSessionRestoreState's search of the dock an entry names ("Dock",
    /// a workspace name, a drawer name, or a number: 0 for the Dock, N
    /// for the Clip of workspace N) for an icon with the same instance,
    /// class and command that is not launching.
    pub fn dockedIcon(ic: *Icons, dock_name: []const u8, instance: ?[]const u8, class: ?[]const u8, command: []const u8) ?*AppIcon {
        const d = ic.dockNamed(dock_name) orelse return null;
        for (d.icon_array) |slot| {
            const btn = slot orelse continue;
            if (sameName(instance, btn.wm_instance) and sameName(class, btn.wm_class) and
                sameName(command, btn.command) and !btn.launching) return btn;
        }
        return null;
    }

    fn dockNamed(ic: *Icons, name: []const u8) ?*Dock {
        if (session.scanInt(name)) |n| {
            if (n == 0) return ic.dock;
            if (n > 0 and n <= ic.clips.items.len) return ic.clips.items[@intCast(n - 1)];
            return null;
        }
        if (std.ascii.eqlIgnoreCase(name, "DOCK")) if (ic.dock) |d| return d;
        for (ic.clips.items, 0..) |cl, i| if (std.mem.eql(u8, ic.server.workspaces.name(@intCast(i)), name)) return cl;
        for (ic.drawers.items) |d| if (d.main()) |m| if (m.wm_instance) |w| if (std.mem.eql(u8, w, name)) return d;
        return null;
    }

    /// is_same: both null, or equal strings.
    fn sameName(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null or b == null) return a == null and b == null;
        return std.mem.eql(u8, a.?, b.?);
    }

    /// The Clip part of wWorkspaceRestoreState and wWorkspaceNew: one Clip
    /// per workspace the workspaces area made, restored from the state's
    /// Workspaces list. The workspaces area keeps the names.
    fn restoreWorkspaces(ic: *Icons, st: *PropList) void {
        const wss = &ic.server.workspaces;
        ic.clip_ws = wss.current;
        if (ic.prefs.no_clip) return;
        const arr: ?*PropList = if (st.getStr("Workspaces")) |a| (if (a.isArray()) a else null) else null;
        var i: u32 = 0;
        while (i < wss.count()) : (i += 1) {
            var clip_state: ?*PropList = null;
            if (arr) |a| if (a.at(i)) |ws| if (ws.isDictionary()) {
                clip_state = ws.getStr("Clip");
            };
            const d = docks.restoreState(ic, clip_state, .clip) catch continue;
            ic.clips.append(gpa, d) catch {};
            if (i != ic.clip_ws) docks.hideIcons(ic, d);
            for (d.icon_array[1..]) |slot| if (slot) |ai| if (ai.omnipresent) {
                ai.omnipresent = false;
                ic.makeOmnipresent(ai, true);
            };
        }
        if (ic.currentClip()) |cl| if (ic.clip_icon) |ci| {
            ci.dock = cl;
        };
    }

    fn listenToWorkspaces(ic: *Icons) void {
        const ev = &ic.server.workspaces.events;
        wl.connect(&ev.created, Icons, "ws_created", ic, onWorkspaceCreated);
        wl.connect(&ev.destroyed, Icons, "ws_destroyed", ic, onWorkspaceDestroyed);
        wl.connect(&ev.changed, Icons, "ws_changed", ic, onWorkspaceChanged);
    }

    /// wWorkspaceNew: the new workspace's empty Clip.
    fn onWorkspaceCreated(ic: *Icons, _: ?*anyopaque) void {
        if (ic.prefs.no_clip) return;
        while (ic.clips.items.len < ic.server.workspaces.count()) {
            const d = docks.create(ic, .clip, null) catch return;
            ic.clips.append(gpa, d) catch return;
            if (ic.clips.items.len - 1 != ic.clip_ws) docks.hideIcons(ic, d);
            // docks.create made the shared Clip tile point at the new Clip.
            if (ic.currentClip()) |cl| if (ic.clip_icon) |ci| {
                ci.dock = cl;
            };
        }
    }

    /// wWorkspaceDelete: Window Maker only deletes the last workspace;
    /// its Clip goes with it (wDockDestroy).
    fn onWorkspaceDestroyed(ic: *Icons, _: ?*anyopaque) void {
        while (ic.clips.items.len > ic.server.workspaces.count()) {
            const d = ic.clips.pop().?;
            if (ic.hover_dock == d) ic.hover_dock = null;
            if (ic.clip_ws >= ic.clips.items.len and ic.clips.items.len > 0) ic.clip_ws = @intCast(ic.clips.items.len - 1);
            d.icon_array[0] = null;
            docks.destroy(ic, d);
        }
    }

    fn stickyOrPresent(ic: *Icons, v: *const View) bool {
        return ic.prefs.sticky_icons or v.omnipresent or v.workspace == ic.server.workspaces.current;
    }

    /// The icon side of wWorkspaceForceChange: wClipUpdateForWorkspaceChange,
    /// the miniwindows of the other workspaces, and wArrangeIcons.
    fn onWorkspaceChanged(ic: *Icons, _: ?*anyopaque) void {
        if (!ic.ready) return;
        const workspace = ic.server.workspaces.current;
        if (!ic.prefs.no_clip and workspace != ic.clip_ws and workspace < ic.clips.items.len and ic.clip_ws < ic.clips.items.len) {
            const old = ic.clips.items[ic.clip_ws];
            const new = ic.clips.items[workspace];
            if (ic.clip_icon) |ci| ci.dock = new;
            const globals = gpa.dupe(*AppIcon, ic.global_icons.items) catch &.{};
            defer gpa.free(globals);
            for (globals) |ai| {
                if (ai.dock) |src| _ = docks.moveIconBetweenDocks(ic, src, new, ai, ai.xindex, ai.yindex);
                if (new.collapsed) ic.setIconMapped(ai, false);
            }
            docks.hideIcons(ic, old);
            if (old.auto_raise_lower) docks.lower(ic, old);
            if (old.auto_collapse) old.collapsed = true;
            ic.clip_ws = workspace;
            docks.showIcons(ic, new);
            if (ic.clip_icon) |ci| ic.placeOnLevel(ci, ic.server.level(if (new.lowered) .normal else .dock));
        }
        ic.clip_ws = workspace;
        if (!ic.prefs.sticky_icons) {
            for (ic.server.views.items) |v| {
                const st = &v.iconic;
                const m = st.mini orelse continue;
                if (!st.miniaturized or v.omnipresent) continue;
                if (v.workspace != workspace) setMiniMapped(m, false) else if (!st.hidden) setMiniMapped(m, true);
            }
            ic.arrange(false);
        }
        if (ic.dock) |d| if (d.main()) |m| ic.paintAppIcon(m);
    }

    /// wWindowChangeWorkspace for a miniaturized window: its miniwindow
    /// shows only on the current workspace.
    pub fn viewMovedWorkspace(ic: *Icons, v: *View) void {
        const st = &v.iconic;
        if (!st.miniaturized or ic.prefs.sticky_icons) return;
        const m = st.mini orelse return;
        setMiniMapped(m, ic.stickyOrPresent(v) and !st.hidden);
    }

    /// wScreenSaveState's Dock, Clip, Workspaces and Drawers keys, put in
    /// the new state `st` in that order; `old` is the state they replace.
    /// Before the screen is ready the old keys are kept.
    pub fn putState(ic: *Icons, old: ?*PropList, st: *PropList) !void {
        if (!ic.ready) {
            inline for (.{ "Dock", "Clip", "Workspaces", "Drawers" }) |key| {
                if (old) |o| if (o.getStr(key)) |v| try st.putStr(key, v);
            }
            return;
        }
        if (ic.dock != null) {
            const ds = try docks.dockSaveState(ic, if (old) |o| o.getStr("Dock") else null);
            defer ds.release();
            try st.putStr("Dock", ds);
        } else if (old) |o| if (o.getStr("Dock")) |v| try st.putStr("Dock", v);
        if (ic.clip_icon) |ci| {
            const cs = try docks.iconState(ic, ci);
            defer cs.release();
            try st.putStr("Clip", cs);
        } else if (old) |o| if (o.getStr("Clip")) |v| try st.putStr("Clip", v);

        // wWorkspaceSaveState
        const old_ws = if (old) |o| o.getStr("Workspaces") else null;
        const parr = try PropList.createArray(gpa);
        defer parr.release();
        const wss = &ic.server.workspaces;
        var i: u32 = 0;
        while (i < wss.count()) : (i += 1) {
            const wks = try PropList.createDictionary(gpa);
            defer wks.release();
            const n = try PropList.createString(gpa, wss.name(i));
            defer n.release();
            try wks.putStr("Name", n);
            if (i < ic.clips.items.len) {
                const cs = try docks.saveState(ic, ic.clips.items[i]);
                defer cs.release();
                try wks.putStr("Clip", cs);
            } else if (old_ws) |ow| if (ow.isArray()) if (ow.at(i)) |foo| if (foo.isDictionary()) if (foo.getStr("Clip")) |bar| {
                try wks.putStr("Clip", bar);
            };
            try parr.append(wks);
        }
        try st.putStr("Workspaces", parr);

        if (!ic.prefs.no_drawer) {
            const all = try PropList.createArray(gpa);
            defer all.release();
            try drawers.saveState(ic, all);
            try st.putStr("Drawers", all);
        } else if (old) |o| if (o.getStr("Drawers")) |v| try st.putStr("Drawers", v);
    }

    // ---- input ----

    fn iconAt(ic: *Icons, lx: f64, ly: f64) ?union(enum) { appicon: *AppIcon, mini: *View } {
        var sx: f64 = 0;
        var sy: f64 = 0;
        const n = ic.server.scene.tree().node().at(lx, ly, &sx, &sy) orelse return null;
        for (ic.appicons.items) |ai| {
            if (ai.icon.node() == n) return .{ .appicon = ai };
            if (ai.icon.dockapp) |d| if (d.owns(n)) return .{ .appicon = ai };
            if (ai.icon.dock_item) |d| if (d.owns(n)) return .{ .appicon = ai };
        }
        for (ic.server.views.items) |v| if (v.iconic.mini) |m| if (m.node() == n) return .{ .mini = v };
        return null;
    }

    pub fn grabbing(ic: *const Icons) bool {
        return ic.grab != .none;
    }

    fn cursor(ic: *Icons) [2]i32 {
        return .{ @intFromFloat(@floor(ic.server.cursor.x)), @intFromFloat(@floor(ic.server.cursor.y)) };
    }

    /// A press on the root window: returns the clicked icon (the window
    /// IsDoubleClick compares), or null when no icon is under the pointer.
    pub fn press(ic: *Icons, time: u32, xb: u32, mods: u32, button: u32) ?*const anyopaque {
        if (!ic.ready) return null;
        const hit = ic.iconAt(ic.server.cursor.x, ic.server.cursor.y) orelse return null;
        switch (hit) {
            .mini => |v| {
                ic.miniMouseDown(v, time, xb, mods, button);
                // A double-click deiconifies and destroys the miniwindow;
                // the press was still the miniwindow's, not the root's.
                return v.iconic.mini orelse @as(*const anyopaque, v);
            },
            .appicon => |ai| {
                if (ai.docked and ai.dock != null) ic.dockIconMouseDown(ai, time, xb, mods, button) else ic.appIconMouseDown(ai, time, xb, mods, button);
                return ai;
            },
        }
    }

    /// openDockMenu, openApplicationMenu and OpenMiniwindowMenu for a
    /// Button3 press; open_menu_hook, when set, takes them instead.
    fn openMenu(ic: *Icons, target: MenuTarget) void {
        const p = ic.cursor();
        if (ic.open_menu_hook) |h| return h(ic.open_menu_ctx, .{ .target = target, .x = p[0], .y = p[1] });
        switch (target) {
            .dock_icon => |ai| iconmenus.openDockMenu(ic, ai, p[0], p[1], 3),
            .appicon => |ai| if (ai.app) |a| iconmenus.openApplicationMenu(ic, a, p[0], p[1], 3),
            .miniwindow => |v| ic.server.menus.openMiniwindowMenu(v, p[0], p[1]),
        }
    }

    /// Destroys the icon menus while the menus area still runs.
    pub fn closeMenus(ic: *Icons) void {
        iconmenus.deinit(ic);
    }

    /// miniwindowMouseDown.
    fn miniMouseDown(ic: *Icons, v: *View, time: u32, xb: u32, mods: u32, button: u32) void {
        const m = v.iconic.mini.?;
        if (ic.server.isDoubleClick(time, xb, m)) {
            ic.deiconify(v);
            return;
        }
        if (xb == 1) {
            if (mods & ic.modMask() != 0) m.node().lowerToBottom() else m.node().raiseToTop();
            if (mods & ShiftMask != 0) {
                m.p.selected = !m.p.selected;
                ic.repaint(m);
            }
        } else if (xb == 3) {
            ic.openMenu(.{ .miniwindow = v });
            return;
        }
        const p = ic.cursor();
        ic.grab = .{ .mini = .{ .v = v, .dx = p[0] - m.x, .dy = p[1] - m.y, .x = v.iconic.icon_x, .y = v.iconic.icon_y, .grabbed = false, .moved = false, .button = button } };
    }

    /// appIconMouseDown (an undocked application icon).
    fn appIconMouseDown(ic: *Icons, ai: *AppIcon, time: u32, xb: u32, mods: u32, button: u32) void {
        if (ai.editing) return;
        if (ic.server.isDoubleClick(time, xb, ai)) {
            if (xb == 1) ic.appIconDblClick(ai, xb, mods);
            return;
        }
        const a = ai.app orelse return;
        if (xb == 2) {
            ic.relaunch(a);
            return;
        }
        if (xb == 3) {
            ic.openMenu(.{ .appicon = ai });
            return;
        }
        ic.beginAppIconMove(ai, mods, button);
    }

    /// iconDblClick (appicon.c).
    fn appIconDblClick(ic: *Icons, ai: *AppIcon, xb: u32, mods: u32) void {
        const a = ai.app orelse return;
        if (mods & ControlMask != 0) return ic.relaunch(a);
        ic.unhideApplication(a, xb == 2, mods & ShiftMask != 0);
        if (mods & ic.modMask() != 0) if (ai.owner) |o| ic.hideOthers(o);
    }

    /// RelaunchWindow: runs the window's command again.
    pub fn relaunchWindow(ic: *Icons, v: *View) void {
        const cmd = ic.commandForView(v) orelse {
            log.info("cannot relaunch the application because no associated command could be retrieved", .{});
            return;
        };
        defer gpa.free(cmd);
        _ = docks.execCommand(cmd, null);
    }

    /// relaunchApplication: runs the first window's command again.
    pub fn relaunch(ic: *Icons, a: *Application) void {
        for (ic.server.views.items) |v| if (v.iconic.app == a) {
            const cmd = ic.commandForView(v) orelse continue;
            defer gpa.free(cmd);
            _ = docks.execCommand(cmd, null);
            return;
        };
    }

    /// iconMouseDown (dock.c): Dock, Clip and drawer icons.
    fn dockIconMouseDown(ic: *Icons, ai: *AppIcon, time: u32, xb: u32, mods: u32, button: u32) void {
        if (ai.editing) return;
        const d = ai.dock.?;
        ic.last_dock = d;
        const p = ic.cursor();
        const lx = p[0] - ai.x_pos;
        const ly = p[1] - ai.y_pos;
        if (ic.server.isDoubleClick(time, xb, ai)) {
            if (d.kind != .clip or ai.xindex != 0 or ai.yindex != 0 or clipButton(ic, lx, ly) == .idle) {
                ic.dockIconDblClick(ai, xb, mods);
                return;
            }
        }
        if (xb == 1) {
            if (mods & ic.modMask() != 0) docks.lower(ic, d) else docks.raise(ic, d);
            if (mods & ShiftMask != 0 and ai != ic.clip_icon and d.kind != .dock) {
                ai.icon.p.selected = !ai.icon.p.selected;
                ic.paintAppIcon(ai);
                return;
            }
            if (ai.xindex == 0 and ai.yindex == 0) {
                if (d.kind == .clip and clipButton(ic, lx, ly) != .idle) {
                    log.info("the Clip's workspace buttons belong to the workspaces area", .{});
                } else ic.beginDockMove(d, ai, lx, ly, button);
            } else ic.beginAppIconMove(ai, mods, button);
        } else if (xb == 2 and ai == ic.clip_icon) {
            ic.server.menus.openClipWorkspaceMenu(xb, mods);
        } else if (xb == 2 and d.kind == .clip and mods & ShiftMask != 0 and ai != ic.clip_icon) {
            ic.makeOmnipresent(ai, !ai.omnipresent);
        } else if (xb == 3) {
            ic.openMenu(.{ .dock_icon = ai });
        } else if (xb == 2) {
            if (!ai.launching and (!ai.running or mods & ControlMask != 0)) ic.launch(ai, true);
        }
    }

    /// iconDblClick (dock.c).
    fn dockIconDblClick(ic: *Icons, btn: *AppIcon, xb: u32, mods: u32) void {
        const d = btn.dock.?;
        if (btn.hasOwner() and mods & ControlMask == 0) {
            const a = btn.app orelse return;
            ic.unhideApplication(a, xb == 2, mods & ShiftMask != 0);
            if (mods & ic.modMask() != 0) if (btn.owner) |o| ic.hideOthers(o);
            return;
        }
        if (xb != 1) return;
        if (mods & ic.modMask() != 0) {
            docks.toggleLowered(ic, d);
        } else if (btn == ic.clip_icon) {
            docks.toggleCollapsed(ic, d);
        } else if (btn.kind == .drawer_main) {
            docks.toggleCollapsed(ic, d);
        } else if (btn.command != null) {
            if (!btn.launching and (!btn.running or mods & ControlMask != 0)) ic.launch(btn, false);
        } else if (btn.xindex == 0 and btn.yindex == 0 and d.kind == .dock) {
            log.info("the Info panel belongs to the panels area", .{});
        }
    }

    const ClipButton = enum { idle, forward, rewind };

    /// getClipButton.
    fn clipButton(ic: *Icons, px: i32, py: i32) ClipButton {
        const size = ic.iconSize();
        const pt = @divTrunc((icon_paint.clip_button_size + 2) * size, 64);
        if (px < 0 or py < 0 or px >= size or py >= size) return .idle;
        if (py <= pt - (size - 1 - px)) return .forward;
        if (px <= pt - (size - 1 - py)) return .rewind;
        return .idle;
    }

    fn beginDockMove(ic: *Icons, d: *Dock, ai: *AppIcon, lx: i32, ly: i32, button: u32) void {
        ic.grab = .{ .dock_move = .{ .dock = d, .ai = ai, .ofs_x = lx, .ofs_y = ly, .grabbed = false, .prev_right = d.on_right_side, .prev_x = d.x_pos, .button = button, .shad = .{ ai.x_pos, ai.y_pos } } };
        if (d.kind == .drawer) ic.showShadow(ai, ai.x_pos, ai.y_pos);
    }

    /// The start of wHandleAppIconMove.
    fn beginAppIconMove(ic: *Icons, ai: *AppIcon, mods: u32, button: u32) void {
        const p = ic.cursor();
        if (mods & ic.modMask() == 0) ic.raiseIcon(ai) else if (ai.dock == null) ic.lowerIcon(ai);
        const original = ai.dock;
        const dockable = if (original != null) true else if (ic.prefs.no_dock and ic.prefs.no_clip and ic.prefs.no_drawer) false else (ai.wm_instance != null or ai.wm_class != null);
        ic.grab = .{ .appicon = .{
            .ai = ai,
            .button = button,
            .original = original,
            .last = original,
            .dockable = dockable,
            .ondock = original != null,
            .ofs_x = p[0] - ai.x_pos,
            .ofs_y = p[1] - ai.y_pos,
            .x = ai.x_pos,
            .y = ai.y_pos,
            .shad_x = ai.x_pos,
            .shad_y = ai.y_pos,
            .ix = ai.xindex,
            .iy = ai.yindex,
            .old_x = ai.x_pos,
            .old_y = ai.y_pos,
        } };
        if (original != null) ic.showShadow(ai, ai.x_pos, ai.y_pos);
    }

    /// scr->dock_shadow: with Superfluous, a ghost of the icon (the icon
    /// cleared towards white, MakeGhostIcon); else white.
    pub fn showShadow(ic: *Icons, ai: *AppIcon, x: i32, y: i32) void {
        if (ic.dock_shadow == null) {
            const sh = gpa.create(Icon) catch return;
            sh.* = ic.newIcon(ai.icon.node().parent().?) catch {
                gpa.destroy(sh);
                return;
            };
            ic.dock_shadow = sh;
        }
        const sh = ic.dock_shadow.?;
        sh.node().reparent(ai.icon.node().parent().?);
        sh.node().placeBelow(ai.icon.node());
        sh.x = x;
        sh.y = y;
        const grid = ic.chrome(sh);
        const size: u32 = @intCast(ic.iconSize());
        const pb = grid.create(size, size) catch return;
        defer pb.drop();
        if (ic.prefs.superfluous) {
            var p = ai.icon.p;
            p.image = ai.icon.image;
            p.dots = false;
            p.hidden_dot = false;
            p.omnipresent = false;
            p.launching = false;
            p.selected = false;
            icon_paint.render(ic.lookFor(grid.scale) catch return, p, pb.canvas()) catch return;
            ghost(pb.canvas());
        } else @memset(pb.pixels, 0xff);
        pb.present(sh.buf);
        sh.painted_scale = grid.scale;
        grid.place(sh.node(), x, y);
        setMiniMapped(sh, true);
    }

    pub fn hideShadow(ic: *Icons) void {
        if (ic.dock_shadow) |sh| setMiniMapped(sh, false);
    }

    pub fn moveShadow(ic: *Icons, ai: *AppIcon, x: i32, y: i32) void {
        const sh = ic.dock_shadow orelse return;
        sh.x = x;
        sh.y = y;
        const grid = ic.chrome(sh);
        if (sh.painted_scale != grid.scale) return ic.showShadow(ai, x, y);
        grid.place(sh.node(), x, y);
    }

    fn ghost(cv: font.Canvas) void {
        // RClearImage with white at alpha 200.
        var i: usize = 0;
        while (i < cv.pixels.len) : (i += 4) {
            for (0..3) |k| {
                const v: u32 = cv.pixels[i + k];
                cv.pixels[i + k] = @intCast((v * (255 - 200) + 255 * 200) / 256);
            }
        }
    }

    /// Pointer motion during an icon grab. Returns false without a grab.
    pub fn motion(ic: *Icons) bool {
        const was_moving = ic.grab.moving();
        defer if (!was_moving and ic.grab.moving()) cursors.set(ic.server, .move);
        const p = ic.cursor();
        switch (ic.grab) {
            .none => {
                ic.hoverMotion();
                return false;
            },
            .mini => |*g| {
                const m = g.v.iconic.mini orelse {
                    ic.grab = .none;
                    return true;
                };
                g.moved = true;
                if (!g.grabbed) {
                    if (@abs(g.dx - (p[0] - m.x)) >= move_threshold or @abs(g.dy - (p[1] - m.y)) >= move_threshold) g.grabbed = true else return true;
                }
                g.x = p[0] - g.dx;
                g.y = p[1] - g.dy;
                ic.placeMini(m, g.x, g.y);
            },
            .appicon => |*g| ic.appIconMoveMotion(g, p),
            .dock_move => |*g| ic.dockMoveMotion(g, p),
        }
        return true;
    }

    fn appIconMoveMotion(ic: *Icons, g: *AppIconMove, p: [2]i32) void {
        const ai = g.ai;
        g.has_moved = true;
        if (!g.grabbed) {
            if (@abs(g.ofs_x - (p[0] - ai.x_pos)) >= move_threshold or @abs(g.ofs_y - (p[1] - ai.y_pos)) >= move_threshold) g.grabbed = true else return;
        }
        g.x = p[0] - g.ofs_x;
        g.y = p[1] - g.ofs_y;
        ic.moveAppIcon(ai, g.x, g.y);
        const mods = ic.server.modifiers();
        var new_dock: ?*Dock = null;
        if (mods & ic.modMask() == 0 or ai.launching or ai.lock or g.original == null) {
            if (g.dockable) {
                var cands: std.ArrayList(*Dock) = .empty;
                defer cands.deinit(gpa);
                if (g.original) |o| cands.append(gpa, o) catch {};
                for (ic.drawers.items) |dr| if (dr != g.original) cands.append(gpa, dr) catch {};
                if (ic.dock) |dk| if (dk != g.original) cands.append(gpa, dk) catch {};
                if (ic.currentClip()) |cl| if (cl != g.original) cands.append(gpa, cl) catch {};
                for (cands.items) |d| {
                    if (docks.snapIcon(ic, d, ai, g.x, g.y, d == g.original)) |slot| {
                        g.ix = slot[0];
                        g.iy = slot[1];
                        new_dock = d;
                        break;
                    }
                }
            }
            if (g.original != null and new_dock == null and (ai.launching or ai.lock or ai.running)) new_dock = g.last;
        }
        if (g.last) |last| if (last != new_dock) {
            if (last.kind == .drawer) drawers.fillTheGap(ic, last, ai, last == g.original);
            if (g.collapsed) {
                last.collapsed = true;
                docks.hideIcons(ic, last);
                g.collapsed = false;
            }
            if (last.auto_raise_lower) docks.lower(ic, last);
        };
        if (new_dock) |nd| {
            if (g.last != nd) {
                g.collapsed = nd.collapsed;
                if (g.collapsed) {
                    nd.collapsed = false;
                    docks.showIcons(ic, nd);
                }
                if (nd.auto_raise_lower) {
                    docks.raise(ic, nd);
                    ic.raiseIcon(ai);
                }
                g.last = nd;
            }
            g.shad_x = nd.x_pos + g.ix * ic.iconSize();
            g.shad_y = nd.y_pos + g.iy * ic.iconSize();
            if (!g.ondock) ic.showShadow(ai, g.shad_x, g.shad_y) else ic.moveShadow(ai, g.shad_x, g.shad_y);
            g.ondock = true;
        } else {
            g.last = null;
            if (g.ondock) ic.hideShadow();
            g.ondock = false;
        }
    }

    fn dockMoveMotion(ic: *Icons, g: anytype, p: [2]i32) void {
        const d = g.dock;
        if (!g.grabbed) {
            if (@abs(g.ofs_x - (p[0] - g.ai.x_pos)) >= move_threshold or @abs(g.ofs_y - (p[1] - g.ai.y_pos)) >= move_threshold) g.grabbed = true;
            return;
        }
        var x = p[0] - g.ofs_x;
        var y = p[1] - g.ofs_y;
        switch (d.kind) {
            .clip => {
                docks.keepInside(ic, &x, &y, ic.iconSize(), ic.iconSize());
                docks.moveDock(ic, d, x, y);
            },
            .dock => {
                const now_right = if (g.prev_right) p[0] >= g.prev_x - ic.iconSize() else p[0] > g.prev_x + ic.iconSize() * 2;
                if (now_right != d.on_right_side) {
                    d.on_right_side = now_right;
                    docks.swap(ic, d);
                    ic.arrange(false);
                }
                docks.keepInside(ic, &x, &y, ic.iconSize(), ic.iconSize());
                docks.moveDock(ic, d, d.x_pos, y);
                if (ic.server.settings.defaults.flags.wrap_appicons_in_dock) docks.wrapIcons(ic, d);
            },
            .drawer => drawers.moveMotion(ic, d, g.ai, x, y, &g.shad),
        }
    }

    /// A button release during an icon grab. Returns false when it does
    /// not end one.
    pub fn release(ic: *Icons, button: u32) bool {
        const was_moving = ic.grab.moving();
        defer if (was_moving and ic.grab == .none) cursors.set(ic.server, .root);
        switch (ic.grab) {
            .none => return false,
            .mini => |g| {
                if (g.button != button) return true;
                ic.grab = .none;
                const v = g.v;
                const st = &v.iconic;
                if (st.icon_x != g.x or st.icon_y != g.y) st.icon_moved = true;
                st.icon_x = g.x;
                st.icon_y = g.y;
                ic.moveMini(v);
                if (ic.prefs.auto_arrange) ic.arrange(true);
                if (ic.prefs.single_click and !g.moved) ic.deiconify(v);
            },
            .appicon => |g| {
                if (g.button != button) return true;
                ic.grab = .none;
                ic.appIconMoveRelease(g);
            },
            .dock_move => |g| {
                if (g.button != button) return true;
                ic.grab = .none;
                if (g.dock.kind == .drawer) drawers.moveRelease(ic, g.dock, g.shad);
            },
        }
        return true;
    }

    /// slide_window for an application icon, which then is at (to_x, to_y).
    /// It slides even with DisableAnimations, as in Window Maker.
    fn slideAppIcon(ic: *Icons, ai: *AppIcon, from_x: i32, from_y: i32, to_x: i32, to_y: i32) void {
        ic.moveAppIcon(ai, to_x, to_y);
        const node = ai.icon.node();
        anim.slideNodes(ic.server, &.{node}, from_x, from_y, node.x, node.y, null, null);
    }

    /// wHandleAppIconMove's ButtonRelease: an icon dropped on a dock
    /// slides to the shadow first.
    fn appIconMoveRelease(ic: *Icons, g: AppIconMove) void {
        if (!g.ondock) return ic.appIconMoveDrop(g);
        const g2 = gpa.create(AppIconMove) catch return ic.appIconMoveDrop(g);
        g2.* = g;
        ic.slideAppIcon(g.ai, g.x, g.y, g.shad_x, g.shad_y);
        ic.server.anim.then(appIconMoveDropLater, g2);
    }

    fn appIconMoveDropLater(ctx: ?*anyopaque) void {
        const g: *AppIconMove = @ptrCast(@alignCast(ctx));
        const copy = g.*;
        gpa.destroy(g);
        if (the_icons) |ic| ic.appIconMoveDrop(copy);
    }

    fn appIconMoveDrop(ic: *Icons, g: AppIconMove) void {
        const ai = g.ai;
        ic.hideShadow();
        if (!ic.appIconAlive(ai)) return;
        if (g.original) |orig| if (!ic.dockAlive(orig)) return;
        if (g.ondock) {
            const last = g.last.?;
            if (!ic.dockAlive(last)) return ic.moveAppIcon(ai, g.old_x, g.old_y);
            ic.moveAppIcon(ai, g.shad_x, g.shad_y);
            if (g.original == last) {
                docks.reattachIcon(ic, last, ai, g.ix, g.iy);
                ic.moveAppIcon(ai, ai.x_pos, ai.y_pos);
                return ic.appIconMoveDropDone(g, true);
            }
            // The dock may ask for a command first.
            const t = gpa.create(DropTail) catch return ic.appIconMoveDropDone(g, false);
            t.* = .{ .g = g, .docked = false };
            if (g.original) |orig|
                docks.moveIconBetweenDocksAsking(ic, orig, last, ai, g.ix, g.iy, dockedLater, t)
            else
                docks.attachIconAsking(ic, last, ai, g.ix, g.iy, dockedLater, t);
            return;
        }
        if (g.original) |orig| {
            // DoKaboom is not drawn.
            docks.detach(ic, orig, ai);
            if (orig.auto_collapse and !orig.collapsed) {
                orig.collapsed = true;
                docks.hideIcons(ic, orig);
            }
            if (orig.auto_raise_lower) docks.lower(ic, orig);
        }
        ic.appIconMoveDropDone(g, false);
    }

    fn dockedLater(ctx: ?*anyopaque, docked: bool) void {
        const t: *DropTail = @ptrCast(@alignCast(ctx));
        const g = t.g;
        gpa.destroy(t);
        const ic = the_icons orelse return;
        const ai = g.ai;
        const last = g.last.?;
        if (!ic.appIconAlive(ai)) return;
        if (g.original) |orig| if (!ic.dockAlive(orig)) return;
        if (!ic.dockAlive(last)) return ic.moveAppIcon(ai, g.old_x, g.old_y);
        if (!docked) {
            // Rejected (no command): it slides back.
            if (last.kind == .drawer) drawers.fillTheGap(ic, last, ai, false);
            ic.slideAppIcon(ai, g.x, g.y, g.old_x, g.old_y);
            if (g.original) |orig| docks.reattachIcon(ic, orig, ai, ai.xindex, ai.yindex);
        } else if (g.original) |orig| {
            if (orig.auto_collapse and !orig.collapsed) {
                orig.collapsed = true;
                docks.hideIcons(ic, orig);
            }
            if (orig.auto_raise_lower) docks.lower(ic, orig);
        }
        ic.appIconMoveDropDone(g, docked);
    }

    /// The tail runs after a slide back.
    fn appIconMoveDropDone(ic: *Icons, g: AppIconMove, docked: bool) void {
        if (ic.server.anim.running()) {
            if (gpa.create(DropTail)) |t| {
                t.* = .{ .g = g, .docked = docked };
                return ic.server.anim.then(dropTailLater, t);
            } else |_| {}
        }
        ic.appIconMoveDropTail(g, docked);
    }

    const DropTail = struct { g: AppIconMove, docked: bool };

    fn dropTailLater(ctx: ?*anyopaque) void {
        const t: *DropTail = @ptrCast(@alignCast(ctx));
        const copy = t.*;
        gpa.destroy(t);
        if (the_icons) |ic| ic.appIconMoveDropTail(copy.g, copy.docked);
    }

    fn appIconMoveDropTail(ic: *Icons, g: AppIconMove, docked: bool) void {
        const ai = g.ai;
        if (ic.prefs.auto_arrange and !(g.original != null and docked)) ic.arrange(true);
        // A detached icon may be gone now: look it up before using it.
        if (ic.appIconAlive(ai) and ic.prefs.single_click and !g.has_moved) {
            if (ai.dock != null) ic.dockIconDblClick(ai, 1, 0) else ic.appIconDblClick(ai, 1, 0);
        }
    }

    /// Enter and leave of Dock, Clip and drawer icons, for auto raise and
    /// collapse.
    fn hoverMotion(ic: *Icons) void {
        if (!ic.ready) return;
        var now: ?*Dock = null;
        if (ic.iconAt(ic.server.cursor.x, ic.server.cursor.y)) |h| switch (h) {
            .appicon => |ai| if (ai.docked) {
                now = ai.dock;
            },
            .mini => {},
        };
        if (now == ic.hover_dock) return;
        if (ic.hover_dock) |old| if (ic.dockAlive(old)) docks.leave(ic, old);
        ic.hover_dock = now;
        if (now) |d| docks.enter(ic, d);
    }
};

// ---- the `icons` control command ----

fn logChoice(_: ?*anyopaque, path: ?[]const u8) void {
    log.info("file chooser: {s}", .{path orelse "(cancelled)"});
}

/// waystepctl icons iconify|deiconify|hide|hideothers|unhide|showall|
/// hideall|arrange|adddrawer|removedrawer N|appsettings Y F=V...|browse|save: the actions on the focused window, or for
/// deiconify and unhide, the most recently focused hidden one.
pub fn runCommand(ic: *Icons, it: anytype) []const u8 {
    const sub = it.next() orelse return "error: usage: icons iconify|deiconify|hide|hideothers|unhide|showall|hideall|arrange|adddrawer|removedrawer N|appsettings Y F=V...|browse|save";
    const s = ic.server;
    const eql = std.mem.eql;
    if (eql(u8, sub, "iconify")) {
        ic.iconify(s.focused orelse return "error: no focused window");
    } else if (eql(u8, sub, "deiconify")) {
        var i = s.views.items.len;
        while (i > 0) {
            i -= 1;
            if (s.views.items[i].iconic.miniaturized) {
                ic.deiconify(s.views.items[i]);
                return "ok";
            }
        }
        return "error: no miniaturized window";
    } else if (eql(u8, sub, "hide")) {
        const a = (s.focused orelse return "error: no focused window").iconic.app orelse return "error: the window has no application";
        ic.hideApplication(a);
    } else if (eql(u8, sub, "hideothers")) {
        ic.hideOthers(s.focused orelse return "error: no focused window");
    } else if (eql(u8, sub, "unhide")) {
        for (ic.apps.items) |a| if (a.hidden) {
            ic.unhideApplication(a, false, false);
            return "ok";
        };
        return "error: no hidden application";
    } else if (eql(u8, sub, "showall")) {
        ic.showAll();
    } else if (eql(u8, sub, "hideall")) {
        ic.hideAll();
    } else if (eql(u8, sub, "arrange")) {
        ic.arrange(true);
    } else if (eql(u8, sub, "adddrawer")) {
        if (!drawers.add(ic)) return "error: no room for a drawer";
    } else if (eql(u8, sub, "removedrawer")) {
        const n = std.fmt.parseInt(usize, it.next() orelse "0", 10) catch return "error: bad drawer index";
        if (n >= ic.drawers.items.len) return "error: no such drawer";
        drawers.remove(ic, ic.drawers.items[n]);
    } else if (eql(u8, sub, "appsettings")) {
        // appsettings Y|drawer N [autolaunch=yes|no] [lock=yes|no]
        // [command=..] [paste=..] [drop=..] [icon=..]: OK in the Docked
        // Application Settings panel of the Dock icon in slot Y, or of
        // the first icon in drawer N, with those fields changed (values
        // without spaces).
        const usage = "error: usage: icons appsettings Y|drawer N FIELD=VALUE...";
        const target = it.next() orelse return usage;
        const ai = if (eql(u8, target, "drawer")) blk: {
            const n = std.fmt.parseInt(usize, it.next() orelse return usage, 10) catch return "error: bad drawer index";
            if (n >= ic.drawers.items.len) return "error: no such drawer";
            for (ic.drawers.items[n].icon_array[1..]) |slot| if (slot) |x| break :blk x;
            return "error: the drawer is empty";
        } else blk: {
            const y = std.fmt.parseInt(i32, target, 10) catch return "error: bad slot";
            const d = ic.dock orelse return "error: no Dock";
            for (d.icon_array) |slot| if (slot) |x| if (x.yindex == y) break :blk x;
            return "error: no icon in that slot";
        };
        var f = dockedapp.fieldsOf(ic, ai);
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return "error: fields are FIELD=VALUE";
            const k = kv[0..eq];
            const v = kv[eq + 1 ..];
            if (eql(u8, k, "autolaunch")) f.auto_launch = eql(u8, v, "yes") else if (eql(u8, k, "lock")) f.lock = eql(u8, v, "yes") else if (eql(u8, k, "command")) f.command = v else if (eql(u8, k, "paste")) f.paste_command = v else if (eql(u8, k, "drop")) f.drop_command = v else if (eql(u8, k, "icon")) f.icon = v else return "error: unknown field";
        }
        dockedapp.apply(ic, ai, f) catch return "error: could not open the icon file";
    } else if (eql(u8, sub, "browse")) {
        // The Browse button's chooser; the choice is logged.
        _ = dockedapp.browse(ic, logChoice, null) catch return "error: no file chooser";
    } else if (eql(u8, sub, "save")) {
        session.saveState(ic.server);
    } else return "error: unknown icons command";
    return "ok";
}
