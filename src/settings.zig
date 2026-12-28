//! The Settings and WindowAttributes defaults domains (defaults.c,
//! wdefaults.c): where they are, loading them at startup, watching the
//! user files and reloading what changed (wDefaultsCheckDomains), writing
//! WindowAttributes back (UpdateDomainFile), the PixmapPath and IconPath
//! lookups (FindImage), and retheming open windows when the look changes.
//!
//! Each domain is the user file (`$XDG_CONFIG_HOME/waystep/<domain>`,
//! normally ~/.config/waystep) merged over the global one (the first
//! `$XDG_CONFIG_DIRS/waystep/<domain>`, else `<prefix>/etc/waystep/<domain>`,
//! Window Maker's PKGCONFDIR). See config/xdg_paths.zig.
//!
//! Window Maker compares whole-second mtimes; this compares nanoseconds, so
//! two saves within one second both reload. It reloads on IN_MODIFY only;
//! this also reloads on IN_CLOSE_WRITE, IN_MOVED_TO and IN_CREATE so that
//! editors that save by renaming a new file into place are seen. When the
//! configuration directory cannot be watched, the files are polled every two
//! seconds, as Window Maker does without inotify.

const std = @import("std");
const c = @import("c");
const linux = std.os.linux;
const build_options = @import("build_options");
const config = @import("wstk").defaults;
const wattr = config.window_attributes;
const client = @import("wm/client.zig");
const gnustep_paths = @import("wstk").gnustep_paths;
const xdg_paths = @import("wstk").xdg_paths;
const proplist = @import("wstk").proplist;
const PropList = proplist.PropList;
const raster = @import("wstk").raster;
const texture = @import("wstk").texture;
const wm_theme = @import("wstk").theme;
const dock = @import("dock.zig");
const moveres = @import("wm/moveres.zig");
const Server = @import("server.zig").Server;
const session = @import("session.zig");

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.settings);

/// DEFAULTS_CHECK_INTERVAL in wconfig.h, in milliseconds.
const check_interval_ms = 2000;

/// One domain's files and the user file's mtime when last read.
const Domain = struct {
    name: []const u8,
    global_path: []u8,
    user_path: []u8,
    stamp: i96 = 0,

    fn deinit(d: *Domain) void {
        gpa.free(d.global_path);
        gpa.free(d.user_path);
    }
};

/// What a check of the domains reloaded.
pub const Changed = struct {
    /// The Settings options whose value changed, when it was reloaded.
    window_maker: ?config.Changes = null,
    window_attributes: bool = false,
    /// The user's Global domain changed, such as the accent colour.
    global: bool = false,

    pub fn any(ch: Changed) bool {
        return ch.window_maker != null or ch.window_attributes or ch.global;
    }
};

pub const Settings = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// The Settings domain, converted.
    defaults: config.Defaults = undefined,
    /// The merged WindowAttributes domain.
    attributes: ?*PropList = null,
    has_linear_xr24: bool = false,
    window_maker: Domain,
    window_attr: Domain,
    /// The user's Global domain (the toolkit's settings, such as the
    /// accent colour), watched for its time only.
    global_path: []u8 = &.{},
    global_stamp: i96 = 0,
    /// IconPath and PixmapPath with the XDG data directories around them
    /// (xdg_paths.searchPath), made again when Settings reloads.
    icon_path: []u8 = &.{},
    pixmap_path: []u8 = &.{},

    inotify_fd: i32 = -1,
    source: ?*c.struct_wl_event_source = null,
    timer: ?*c.struct_wl_event_source = null,
    server: ?*Server = null,

    /// Loads both domains (wDefaultsInitDomain, wReadStaticDefaults and
    /// wReadDefaults at startup).
    pub fn create(io: std.Io, env: *const std.process.Environ.Map) !*Settings {
        const s = try gpa.create(Settings);
        errdefer gpa.destroy(s);
        const home_dir = gnustep_paths.homeDir(env);
        s.* = .{
            .io = io,
            .env = env,
            .window_maker = try domain(env, home_dir, "Settings"),
            .window_attr = undefined,
        };
        errdefer s.window_maker.deinit();
        s.window_attr = try domain(env, home_dir, "WindowAttributes");
        errdefer s.window_attr.deinit();

        s.window_maker.stamp = s.mtime(s.window_maker.user_path) orelse 0;
        s.window_attr.stamp = s.mtime(s.window_attr.user_path) orelse 0;
        s.global_path = try xdg_paths.userDefaultsPath(gpa, env, home_dir, "Global");
        errdefer gpa.free(s.global_path);
        s.global_stamp = s.mtime(s.global_path) orelse 0;
        s.defaults = try config.Defaults.load(gpa, io, .{
            .screen_width = 0x7fff,
            .screen_height = 0x7fff,
            .pkgdatadir = build_options.pkgdatadir,
            .pixmapdir = build_options.pixmapdir,
            .image_found = imageFound,
            .ctx = s,
            .flags = session.commandLineFlags(),
        }, s.window_maker.global_path, s.window_maker.user_path);
        errdefer s.defaults.deinit();
        try s.makeSearchPaths();
        errdefer s.freeSearchPaths();
        s.attributes = try config.readDomain(gpa, io, s.window_attr.global_path, s.window_attr.user_path, true, config.logWarning);
        s.checkLinearXR24();
        return s;
    }

    // Avoid a /proc lookup on every new surface in the default configuration.
    fn checkLinearXR24(s: *Settings) void {
        s.has_linear_xr24 = false;
        const attrs = s.attributes orelse return;
        var it = attrs.iterator();
        while (it.next()) |entry| {
            const name = entry.key.getString() orelse continue;
            if (s.linearXR24(name)) {
                s.has_linear_xr24 = true;
                return;
            }
        }
    }

    pub fn linearXR24(s: *const Settings, name: []const u8) bool {
        if (std.mem.eql(u8, name, "*")) return false;
        const rule = s.attributes.?.getStr(name) orelse return false;
        if (!rule.isDictionary()) return false;
        const value = rule.getStr("LinearXR24") orelse return false;
        const text = value.getString() orelse return false;
        return wattr.attributeBool(text, config.logWarning);
    }

    fn domain(env: *const std.process.Environ.Map, home_dir: []const u8, name: []const u8) !Domain {
        const global = try xdg_paths.globalDefaultsPath(gpa, env, session.pkgconfdir(env), name);
        errdefer gpa.free(global);
        return .{ .name = name, .global_path = global, .user_path = try xdg_paths.userDefaultsPath(gpa, env, home_dir, name) };
    }

    fn makeSearchPaths(s: *Settings) !void {
        const icons = try xdg_paths.searchPath(gpa, s.env, s.homeDir(), &xdg_paths.icon_dirs, s.defaults.pathList("IconPath"));
        errdefer gpa.free(icons);
        const pixmaps = try xdg_paths.searchPath(gpa, s.env, s.homeDir(), &xdg_paths.pixmap_dirs, s.defaults.pathList("PixmapPath"));
        s.freeSearchPaths();
        s.icon_path = icons;
        s.pixmap_path = pixmaps;
    }

    fn freeSearchPaths(s: *Settings) void {
        gpa.free(s.icon_path);
        gpa.free(s.pixmap_path);
        s.icon_path = &.{};
        s.pixmap_path = &.{};
    }

    pub fn destroy(s: *Settings) void {
        s.unwatch();
        if (s.timer) |t| _ = c.wl_event_source_remove(t);
        if (s.attributes) |p| p.release();
        s.freeSearchPaths();
        s.defaults.deinit();
        s.window_maker.deinit();
        s.window_attr.deinit();
        gpa.free(s.global_path);
        gpa.destroy(s);
    }

    fn homeDir(s: *const Settings) []const u8 {
        return gnustep_paths.homeDir(s.env);
    }

    fn mtime(s: *const Settings, path: []const u8) ?i96 {
        const st = std.Io.Dir.cwd().statFile(s.io, path, .{}) catch return null;
        return st.mtime.nanoseconds;
    }

    // ---- lookups ----

    /// IconPath, for icon lookups (dock.loadIcon and dock.findFile).
    pub fn iconSource(s: *const Settings) dock.IconSource {
        return .{ .attributes = s.attributes, .icon_path = s.icon_path, .env = s.env, .home = s.homeDir() };
    }

    /// FindImage: `file` on PixmapPath (a "file:..." suffix is tried
    /// without it first). The caller owns the result.
    pub fn findPixmap(s: *const Settings, file: []const u8) ?[:0]u8 {
        return findImage(s.pixmap_path, s.env, s.homeDir(), file);
    }

    /// The loader textures use: FindImage on PixmapPath, then RLoadImage.
    pub fn imageLoader(s: *Settings) texture.ImageLoader {
        return .{ .ctx = s, .load = loadPixmap };
    }

    fn loadPixmap(ctx: ?*anyopaque, alloc: std.mem.Allocator, file: []const u8) ?*raster.Image {
        const s: *Settings = @ptrCast(@alignCast(ctx));
        const path = s.findPixmap(file) orelse {
            log.warn("could not find image file \"{s}\"", .{file});
            return null;
        };
        defer gpa.free(path);
        return raster.loadImage(alloc, path, .{}) catch |e| {
            log.warn("could not load image file \"{s}\" ({t})", .{ path, e });
            return null;
        };
    }

    /// Options.image_found: a texture's image must load, a cursor's bitmap
    /// must exist. `pixmap_path` is the PixmapPath being converted.
    fn imageFound(ctx: ?*anyopaque, use: config.ImageUse, pixmap_path: []const u8, file: []const u8) bool {
        const s: *Settings = @ptrCast(@alignCast(ctx));
        const paths = xdg_paths.searchPath(gpa, s.env, s.homeDir(), &xdg_paths.pixmap_dirs, pixmap_path) catch return false;
        defer gpa.free(paths);
        const path = findImage(paths, s.env, s.homeDir(), file) orelse return false;
        defer gpa.free(path);
        if (use == .cursor_bitmap) return true;
        const img = raster.loadImage(gpa, path, .{}) catch return false;
        img.release();
        return true;
    }

    /// The WindowAttributes a window gets (wDefaultFillAttributes with
    /// the "*" defaults), with WWindow's fix-ups from wManageWindow: a
    /// window kept both on top and at the bottom is only kept on top.
    pub fn windowAttributes(s: *const Settings, instance: ?[]const u8, class: ?[]const u8) wattr.Set {
        var set = wattr.fill(s.attributes, instance, class, true, config.logWarning).attr;
        if (set.contains(.floating) and set.contains(.sunken)) set.remove(.sunken);
        return set;
    }

    /// wWindowSetupInitialAttributes' user_flags and defined_user_flags:
    /// the values with the "*" defaults, defined where that fill turned
    /// them on or the window's own entries define them.
    pub fn userAttributes(s: *const Settings, instance: ?[]const u8, class: ?[]const u8) client.UserAttributes {
        const all = wattr.fill(s.attributes, instance, class, true, config.logWarning);
        const own = wattr.fill(s.attributes, instance, class, false, config.logWarning);
        return .{ .attr = all.attr, .mask = all.attr.unionWith(own.mask) };
    }

    // ---- writing ----

    /// wDefaultChangeIcon: sets (or, with null, removes) the Icon of the
    /// "instance.class" window, then saves the domain.
    pub fn changeIcon(s: *Settings, instance: ?[]const u8, class: ?[]const u8, file: ?[]const u8) !void {
        const dict = s.attributes orelse blk: {
            s.attributes = try PropList.createDictionary(gpa);
            break :blk s.attributes.?;
        };
        const saved = proplist.case_sensitive;
        proplist.setCaseSensitive(true);
        defer proplist.setCaseSensitive(saved);

        const key_text = if (instance != null and class != null)
            try std.fmt.allocPrint(gpa, "{s}.{s}", .{ instance.?, class.? })
        else
            try gpa.dupe(u8, instance orelse class orelse "*");
        defer gpa.free(key_text);

        var same = false;
        if (file) |f| if (dict.getStr("*")) |any| if (any.getStr("Icon")) |icon| if (icon.getString()) |name| {
            same = std.mem.eql(u8, name, f);
        };
        if (dict.getStr(key_text)) |attr| {
            if (attr.isDictionary()) {
                if (file != null and !same) try putString(attr, "Icon", file.?) else attr.removeStr("Icon");
            }
        } else if (file != null and !same) {
            const entry = try PropList.createDictionary(gpa);
            defer entry.release();
            try putString(entry, "Icon", file.?);
            try dict.putStr(key_text, entry);
        }
        try s.writeUserWindowAttributes();
    }

    /// wApplicationSaveIconPathFor: gives the "instance.class" window the
    /// Icon `path` when it has none, then saves the domain.
    pub fn saveIconPathFor(s: *Settings, path: []const u8, instance: ?[]const u8, class: ?[]const u8) !void {
        const dict = s.attributes orelse blk: {
            s.attributes = try PropList.createDictionary(gpa);
            break :blk s.attributes.?;
        };
        // get_name_for_instance_class.
        const key = if (instance != null and class != null)
            try std.fmt.allocPrint(gpa, "{s}.{s}", .{ instance.?, class.? })
        else
            try gpa.dupe(u8, class orelse instance orelse "");
        defer gpa.free(key);
        const attr = dict.getStr(key) orelse blk: {
            const entry = try PropList.createDictionary(gpa);
            defer entry.release();
            try dict.putStr(key, entry);
            break :blk entry;
        };
        if (!attr.isDictionary() or attr.getStr("Icon") != null) return;
        try putString(attr, "Icon", path);
        if (!session.flags.no_updates) try s.writeUserWindowAttributes();
    }

    /// get_icon_cache_path: $XDG_CACHE_HOME/waystep/CachedPixmaps/,
    /// created when missing.
    pub fn iconCachePath(s: *const Settings) ?[]u8 {
        const cache = xdg_paths.userDir(gpa, s.env, s.homeDir(), .cache) catch return null;
        defer gpa.free(cache);
        const path = std.fmt.allocPrint(gpa, "{s}/CachedPixmaps/", .{cache}) catch return null;
        std.Io.Dir.cwd().createDirPath(s.io, path) catch {
            gpa.free(path);
            return null;
        };
        return path;
    }

    /// UpdateDomainFile for WindowAttributes: writes the domain without
    /// the values it shares with the global file. Like Window Maker, the
    /// next check reloads the file it wrote.
    pub fn writeUserWindowAttributes(s: *Settings) !void {
        const dict = s.attributes orelse return;
        if (std.fs.path.dirname(s.window_attr.user_path)) |dir|
            try std.Io.Dir.cwd().createDirPath(s.io, dir);
        try config.writeDomain(gpa, s.io, dict, s.window_attr.global_path, s.window_attr.user_path);
    }

    // ---- reloading ----

    /// wDefaultsCheckDomains: re-reads each user file whose mtime changed.
    /// An unreadable or broken file is reported and keeps the settings.
    pub fn checkDomains(s: *Settings) Changed {
        var ch: Changed = .{};
        if (s.mtime(s.window_maker.user_path)) |t| if (t > s.window_maker.stamp) {
            s.window_maker.stamp = t;
            ch.window_maker = s.defaults.reloadFromFiles(s.io, s.window_maker.global_path, s.window_maker.user_path) catch |e| blk: {
                log.err("reloading {s} failed: {t}", .{ s.window_maker.user_path, e });
                break :blk null;
            };
            if (ch.window_maker != null) s.makeSearchPaths() catch |e| log.err("cannot set the image search paths: {t}", .{e});
        };
        if (s.mtime(s.window_attr.user_path)) |t| if (t > s.window_attr.stamp) {
            s.window_attr.stamp = t;
            ch.window_attributes = s.reloadAttributes();
        };
        if (s.mtime(s.global_path)) |t| if (t > s.global_stamp) {
            s.global_stamp = t;
            ch.global = true;
        };
        return ch;
    }

    fn reloadAttributes(s: *Settings) bool {
        const user = config.readDomainFile(gpa, s.io, s.window_attr.user_path, config.logWarning) catch null;
        const dict = user orelse {
            log.warn("could not load domain {s} from user defaults database", .{"WindowAttributes"});
            return false;
        };
        if (!dict.isDictionary()) {
            log.warn("Domain {s} ({s}) of defaults database is corrupted!", .{ "WindowAttributes", s.window_attr.user_path });
            dict.release();
            return false;
        }
        var merged = dict;
        const shared = config.readGlobalDomain(gpa, s.io, s.window_attr.global_path, true, config.logWarning) catch null;
        if (shared) |g| {
            g.merge(dict, true) catch {
                g.release();
                dict.release();
                return false;
            };
            dict.release();
            merged = g;
        }
        if (s.attributes) |old| old.release();
        s.attributes = merged;
        s.checkLinearXR24();
        return true;
    }

    /// Starts watching the user configuration directory; changes are applied to
    /// `server` (see `apply`).
    pub fn watch(s: *Settings, server: *Server) void {
        s.server = server;
        const loop = server.loop;
        const dir = std.fs.path.dirname(s.window_maker.user_path) orelse ".";
        const dirz = gpa.dupeSentinel(u8, dir, 0) catch return s.poll(loop);
        defer gpa.free(dirz);
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        if (linux.errno(rc) != .SUCCESS) return s.poll(loop);
        const fd: i32 = @intCast(rc);
        const mask = linux.IN.MODIFY | linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE | linux.IN.DELETE_SELF | linux.IN.UNMOUNT;
        if (linux.errno(linux.inotify_add_watch(fd, dirz.ptr, mask)) != .SUCCESS) {
            _ = linux.close(fd);
            log.info("cannot watch {s}; checking the defaults every {d} ms", .{ dir, check_interval_ms });
            return s.poll(loop);
        }
        s.inotify_fd = fd;
        s.source = c.wl_event_loop_add_fd(loop, fd, c.WL_EVENT_READABLE, onInotify, s);
    }

    fn unwatch(s: *Settings) void {
        if (s.source) |src| _ = c.wl_event_source_remove(src);
        s.source = null;
        if (s.inotify_fd >= 0) _ = linux.close(s.inotify_fd);
        s.inotify_fd = -1;
    }

    fn poll(s: *Settings, loop: *c.struct_wl_event_loop) void {
        s.timer = c.wl_event_loop_add_timer(loop, onTimer, s);
        if (s.timer) |t| _ = c.wl_event_source_timer_update(t, check_interval_ms);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const s: *Settings = @ptrCast(@alignCast(data));
        s.checkAndApply();
        if (s.timer) |t| _ = c.wl_event_source_timer_update(t, check_interval_ms);
        return 0;
    }

    /// handle_inotify_events: drains the queue, then checks the domains once.
    fn onInotify(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
        const s: *Settings = @ptrCast(@alignCast(data));
        var buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        var check = false;
        var gone = false;
        while (true) {
            const rc = linux.read(fd, &buf, buf.len);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            var i: usize = 0;
            while (i < rc) {
                const ev: *const linux.inotify_event = @ptrCast(@alignCast(&buf[i]));
                if (ev.mask & linux.IN.DELETE_SELF != 0) {
                    log.warn("the defaults database has been deleted! Restart WayStep to create the database with the default settings", .{});
                    gone = true;
                }
                if (ev.mask & linux.IN.UNMOUNT != 0) {
                    log.warn("the unit containing the defaults database has been unmounted. Setting --static mode. Any changes will not be saved.", .{});
                    gone = true;
                }
                if (ev.mask & (linux.IN.MODIFY | linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.CREATE) != 0) check = true;
                i += @sizeOf(linux.inotify_event) + ev.len;
            }
        }
        if (check) s.checkAndApply();
        if (gone) s.unwatch();
        return 0;
    }

    fn checkAndApply(s: *Settings) void {
        const ch = s.checkDomains();
        if (!ch.any()) return;
        log.info("Inotify: Reading config files in defaults database.", .{});
        if (s.server) |srv| apply(srv, ch);
    }
};

/// wfindfile on a ':'-separated path list, with FindImage's handling of a
/// "file:index" name.
fn findImage(paths: []const u8, env: *const std.process.Environ.Map, home_dir: []const u8, file: []const u8) ?[:0]u8 {
    const src: dock.IconSource = .{ .attributes = null, .icon_path = paths, .env = env, .home = home_dir };
    if (std.mem.lastIndexOfScalar(u8, file, ':')) |colon| {
        if (dock.findFile(src, file[0..colon])) |p| return p;
    }
    return dock.findFile(src, file);
}

/// Applies a reload to the running compositor: the new look for windows
/// and the Dock and Clip (the WN*AppearanceSettingsChanged observers), and
/// the preferences other modules read when they need them.
pub fn apply(srv: *Server, ch: Changed) void {
    if (ch.window_maker != null) {
        srv.interact.prefs = moveres.Prefs.fromDefaults(&srv.settings.defaults);
        srv.workspaces.applyDefaults(&srv.settings.defaults);
        retheme(srv) catch |e| log.err("cannot apply the new look: {t}", .{e});
        srv.ui.reload();
        srv.menus.applySettings();
        const ch_wm = ch.window_maker.?;
        // updateDock: wDockSwap puts the Dock back on its side's edge.
        if (config.changed(ch_wm, "KeepDockOnPrimaryHead")) if (srv.icons.dock) |d| @import("docks.zig").swap(&srv.icons, d);
        if (config.changed(ch_wm, "OutputScales")) srv.applyOutputScales();
        if (config.changed(ch_wm, "OutputLayout")) {
            srv.applyOutputLayout();
            // A Notch entry can change with nothing else.
            srv.notches.rebuild();
        }
        srv.applyInputSettings(ch_wm);
        srv.idle.applySettings();
        srv.notifications.applySettings();
        srv.notifications.redraw();
        // Clients started from now on get the new XCURSOR_THEME and size.
        if (config.changed(ch_wm, "CursorTheme") or config.changed(ch_wm, "CursorSize")) srv.loadCursorTheme();
        // updateUsableArea: wScreenUpdateUsableArea rearranges the icons.
        if ((config.changed(ch_wm, "NoWindowOverDock") or config.changed(ch_wm, "NoWindowOverIcons")) and srv.icons.prefs.auto_arrange) srv.icons.arrange(true);
        // The root window's cursor, which the frames and menus inherit.
        @import("cursors.zig").forget(srv);
        if (!srv.pointerGrabbed() and srv.seat.pointer_state.focused_surface == null) @import("cursors.zig").set(srv, .root);
    }
    // wDefaultUpdateIcons changes no icon image (wIconChangeImageFile
    // with no file does nothing); create_logo_image reloads the panels'
    // logo.
    if (ch.window_attributes and ch.window_maker == null) srv.ui.reload();
    if (ch.global) srv.ui.reloadAccent();
}

/// Rebuilds the theme and the title fonts from the defaults, then
/// redraws every frame, keeping each window's client where it was when
/// the titlebar height changes (wWindowConfigureBorders), and the Dock and
/// Clip.
pub fn retheme(srv: *Server) !void {
    var theme = try wm_theme.Theme.fromDefaults(gpa, &srv.settings.defaults, srv.settings.imageLoader());
    errdefer theme.deinit();
    const title_font = try srv.fonts.getFont(theme.window_title_font);
    errdefer title_font.release();
    const clip_font = try srv.fonts.getFont(theme.clip_title_font);

    var old = srv.theme;
    const old_title = srv.style.title_font;
    const old_clip = srv.clip_font;
    srv.theme = theme;
    srv.style.title_font = title_font;
    srv.clip_font = clip_font;
    old.deinit();

    for (srv.views.items) |v| v.retheme();
    old_title.release();
    old_clip.release();
    srv.redrawDock();
}

fn putString(dict: *PropList, key: []const u8, value: []const u8) !void {
    const v = try PropList.createString(gpa, value);
    defer v.release();
    try dict.putStr(key, v);
}
