//! The applications (root) menu: rootmenu.c from Window Maker 0.96.0.
//! Reads RootMenu (a property list, or a string naming a menu file),
//! old-style menu files through the WINGs menu parser, menu directories
//! and pipes, the applications from XDG desktop entries (XDG_MENU, see
//! xdgmenu.zig), and builds the menus. Commands go to the compositor
//! through `Actions`; OPEN_MENU and XDG_MENU cascades are built when they
//! are first opened.

const std = @import("std");
const c = @import("c");
const menu_mod = @import("menu.zig");
const menucmd = @import("menucmd.zig");
const menuparser = @import("menuparser.zig");
const proplist = @import("wstk").proplist;
const gnustep_paths = @import("wstk").gnustep_paths;
const xdg_paths = @import("wstk").xdg_paths;
const defaults = @import("wstk").defaults;
const xdgmenu = @import("wstk").xdgmenu;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const PropList = proplist.PropList;
const Menu = menu_mod.Menu;
const Entry = menu_mod.Entry;

/// VERSION.
pub const wm_version = "0.96.0";
/// DEF_MENU_FILE.
const def_menu_file = "menu";
/// MAXLINE in WindowMaker.h, the flattened pipe command's buffer.
const maxline = 1024;

/// The built-in commands a menu entry runs.
pub const Command = enum {
    /// ExecuteInputCommand with the argument (EXEC adds "exec ").
    exec,
    exit,
    exit_quick,
    shutdown,
    shutdown_quick,
    /// Restart, with the window manager to run instead, if any.
    restart,
    refresh,
    arrange_icons,
    show_all,
    hide_others,
    save_session,
    clear_session,
    info_panel,
    legal_panel,
    open_menu,
    open_plmenu,
    /// The applications from XDG desktop entries.
    xdg_menu,
};

/// What the menus ask of the compositor.
pub const Actions = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, cmd: Command, arg: ?[]const u8) void,
    /// wWorkspaceMenuMake + wWorkspaceMenuUpdate; null when there is none.
    workspace_menu: *const fn (ctx: *anyopaque) ?*Menu,
    /// The "Window List" menu filled with the windows (addWindowsMenu).
    windows_menu: *const fn (ctx: *anyopaque) ?*Menu,
    warn: *const fn (msg: []const u8) void,
};

/// An entry's clientdata: the command and its argument.
const Cmd = struct {
    command: Command,
    arg: ?[]u8,
};

/// A root menu keyboard shortcut (struct Shortcut).
pub const Shortcut = struct {
    modifiers: u32,
    keysym: u32,
    entry: *Entry,
    menu: *Menu,
};

/// What an OPEN_MENU path starts with to name the user data directory,
/// $XDG_DATA_HOME/waystep (Window Maker's #usergnusteppath#).
pub const user_data_placeholder = "#userdatadir#";

pub const Loader = struct {
    gpa: Allocator,
    io: Io,
    env: *const Environ.Map,
    home: []const u8,
    /// DEF_CONFIG_PATHS: the user configuration directory, then
    /// PKGDATADIR.
    config_paths: []u8,
    /// PKGCONFDIR, for the global RootMenu and GlobalMenu.pre/post when
    /// no $XDG_CONFIG_DIRS directory has them.
    pkgconfdir: []const u8,
    /// w_global.locale without its encoding, or null for C and POSIX.
    locale: ?[]const u8,
    modifiers: defaults.ModifierMap = .xwayland,
    screen_width: i32 = 0,
    screen_height: i32 = 0,
    display: []const u8 = ":0",
    menus: *menu_mod.Context,
    actions: Actions,
    /// Submenus open around parseCascade, which recurses for each.
    cascade_depth: u32 = 0,

    /// w_global.domain.root_menu: its path, contents and timestamp.
    domain_path: []u8,
    domain: ?*PropList = null,
    domain_timestamp: i64 = 0,
    /// scr->root_menu.
    root_menu: ?*Menu = null,
    shortcuts: std.ArrayList(Shortcut) = .empty,
    added_workspace_menu: bool = false,
    added_windows_menu: bool = false,
    /// What XDG_MENU cascades watch, and the scan they must be from: it
    /// goes up whenever the application directories change.
    xdg_watch: xdgmenu.Watcher = .{},
    xdg_generation: i64 = 0,

    pub const Options = struct {
        gpa: Allocator,
        io: Io,
        env: *const Environ.Map,
        home: []const u8,
        pkgdatadir: []const u8,
        pkgconfdir: []const u8,
        menus: *menu_mod.Context,
        actions: Actions,
    };

    /// Reads the RootMenu domain as wDefaultsInitDomain does, and makes
    /// the loader reachable from the menus' callbacks.
    pub fn init(l: *Loader, o: Options) anyerror!void {
        const config_dir = try xdg_paths.userDir(o.gpa, o.env, o.home, .config);
        defer o.gpa.free(config_dir);
        const paths = try std.mem.concat(o.gpa, u8, &.{ config_dir, ":", o.pkgdatadir });
        errdefer o.gpa.free(paths);
        const dpath = try xdg_paths.userDefaultsPath(o.gpa, o.env, o.home, "RootMenu");
        l.* = .{
            .gpa = o.gpa,
            .io = o.io,
            .env = o.env,
            .home = o.home,
            .config_paths = paths,
            .pkgconfdir = o.pkgconfdir,
            .locale = localeOf(o.env),
            .menus = o.menus,
            .actions = o.actions,
            .domain_path = dpath,
        };
        o.menus.owner = l;
        l.initDomain();
    }

    pub fn deinit(l: *Loader) void {
        if (l.root_menu) |m| m.destroy(true);
        l.root_menu = null;
        if (l.domain) |d| d.release();
        l.shortcuts.deinit(l.gpa);
        l.xdg_watch.deinit();
        l.gpa.free(l.domain_path);
        l.gpa.free(l.config_paths);
        if (l.menus.owner == @as(?*anyopaque, l)) l.menus.owner = null;
    }

    fn warn(l: *const Loader, comptime fmt: []const u8, args: anytype) void {
        var buf: [2048]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch return;
        l.actions.warn(msg);
    }

    fn readPropList(l: *Loader, path: []const u8) ?*PropList {
        return defaults.readDomainFile(l.gpa, l.io, path, l.actions.warn) catch null;
    }

    fn mtime(l: *Loader, path: []const u8) ?i64 {
        const st = Io.Dir.cwd().statFile(l.io, path, .{}) catch return null;
        return st.mtime.toSeconds();
    }

    /// wDefaultsInitDomain for RootMenu and
    /// wDefaultsMergeGlobalMenus.
    fn initDomain(l: *Loader) void {
        if (l.mtime(l.domain_path)) |t| {
            if (l.readPropList(l.domain_path)) |d| {
                l.domain = d;
                l.domain_timestamp = t;
            } else l.warn("could not load domain RootMenu from user defaults database", .{});
        }
        if (l.domain == null) {
            const global = xdg_paths.globalDefaultsPath(l.gpa, l.env, l.pkgconfdir, "RootMenu") catch return;
            defer l.gpa.free(global);
            l.domain = defaults.readGlobalDomain(l.gpa, l.io, global, false, l.actions.warn) catch null;
        }
        l.mergeGlobalMenus();
    }

    /// The RootMenu part of wDefaultsCheckDomains: reread the user file
    /// when it changed.
    pub fn checkDomain(l: *Loader) void {
        const t = l.mtime(l.domain_path) orelse return;
        if (l.domain_timestamp >= t) return;
        if (l.readPropList(l.domain_path)) |dict| {
            if (!dict.isArray() and !dict.isString()) {
                dict.release();
                l.warn("Domain RootMenu ({s}) of defaults database is corrupted!", .{l.domain_path});
            } else {
                if (l.domain) |d| d.release();
                l.domain = dict;
                l.mergeGlobalMenus();
            }
        } else l.warn("could not load domain RootMenu from user defaults database", .{});
        l.domain_timestamp = t;
    }

    fn mergeGlobalMenus(l: *Loader) void {
        const menu = l.domain orelse return;
        if (!menu.isArray()) return;
        inline for (.{ "GlobalMenu.pre", "GlobalMenu.post" }, 0..) |name, n| {
            const path = xdg_paths.globalDefaultsPath(l.gpa, l.env, l.pkgconfdir, name) catch return;
            defer l.gpa.free(path);
            if (l.readPropList(path)) |sub| {
                defer sub.release();
                if (!sub.isArray()) {
                    l.warn("invalid global menu file {s}", .{name});
                } else for (sub.items(), 0..) |item, i| {
                    if (n == 0) menu.insert(i + 1, item) catch {} else menu.append(item) catch {};
                }
            }
        }
    }

    // ---- files ----

    /// wfindfile on DEF_CONFIG_PATHS.
    fn findFile(l: *Loader, file: []const u8) ?[]u8 {
        return findFileOn(l.gpa, l.env, l.home, l.config_paths, file);
    }

    /// getLocalizedMenuFile.
    fn localizedMenuFile(l: *Loader, menu: []const u8) ?[]u8 {
        var locale = l.locale orelse return null;
        // menu.aa_BB.enc, then menu.aa_BB, then menu.aa.
        var tries: [3][]const u8 = undefined;
        var n: usize = 0;
        tries[n] = locale;
        n += 1;
        if (std.mem.indexOfScalar(u8, locale, '.')) |dot| {
            locale = locale[0..dot];
            tries[n] = locale;
            n += 1;
        }
        if (std.mem.indexOfScalar(u8, locale, '_')) |us| {
            tries[n] = locale[0..us];
            n += 1;
        }
        for (tries[0..n]) |loc| {
            const name = std.mem.concat(l.gpa, u8, &.{ menu, ".", loc }) catch return null;
            if (exists(name)) return name;
            l.gpa.free(name);
        }
        return null;
    }

    fn expand(l: *Loader, path: []const u8) ?[]u8 {
        return gnustep_paths.expandPath(l.gpa, l.env, l.home, path) catch null;
    }

    // ---- shortcuts ----

    /// addShortcut.
    fn addShortcut(l: *Loader, file: []const u8, def: []const u8, menu: *Menu, e: *Entry) bool {
        var buf: [32]u8 = undefined;
        const text = def[0..@min(def.len, buf.len - 1)];
        var mods: u32 = 0;
        var rest = text;
        while (std.mem.indexOfScalar(u8, rest, '+')) |k| {
            const name = rest[0..k];
            mods |= defaults.modifierFromName(l.modifiers, name) orelse {
                l.warn("{s}: invalid key modifier \"{s}\"", .{ file, name });
                return false;
            };
            rest = rest[k + 1 ..];
        }
        @memcpy(buf[0..rest.len], rest);
        buf[rest.len] = 0;
        const sym = c.xkb_keysym_from_name(@ptrCast(&buf), c.XKB_KEYSYM_NO_FLAGS);
        if (sym == 0) {
            l.warn("{s}:invalid kbd shortcut specification \"{s}\" for entry {s}", .{ file, def, e.text });
            return false;
        }
        l.shortcuts.append(l.gpa, .{ .modifiers = mods, .keysym = sym, .entry = e, .menu = menu }) catch return false;
        return true;
    }

    /// removeShortcutsForMenu.
    fn removeShortcuts(l: *Loader, menu: *Menu) void {
        var i: usize = 0;
        while (i < l.shortcuts.items.len) {
            if (l.shortcuts.items[i].menu == menu) _ = l.shortcuts.swapRemove(i) else i += 1;
        }
    }

    /// wRootMenuPerformShortcut: runs the entries bound to the key.
    /// `modifiers` should already have CapsLock and NumLock masked out.
    pub fn performShortcut(l: *Loader, modifiers: u32, keysym: u32) bool {
        var done = false;
        var i: usize = 0;
        while (i < l.shortcuts.items.len) : (i += 1) {
            const s = l.shortcuts.items[i];
            if (s.keysym == keysym and s.modifiers == modifiers) {
                if (s.entry.callback) |cb| cb(s.menu, s.entry);
                done = true;
            }
        }
        return done;
    }

    // ---- building menus ----

    fn newMenu(l: *Loader, title: ?[]const u8, main_menu: bool) anyerror!*Menu {
        const m = try Menu.create(l.menus, title, main_menu);
        m.on_destroy = removeShortcutsForMenu;
        return m;
    }

    fn addCmd(l: *Loader, menu: *Menu, title: []const u8, cb: menu_mod.Callback, command: Command, arg: ?[]const u8) anyerror!*Entry {
        const cmd = try l.gpa.create(Cmd);
        errdefer l.gpa.destroy(cmd);
        cmd.* = .{ .command = command, .arg = if (arg) |a| try l.gpa.dupe(u8, a) else null };
        errdefer if (cmd.arg) |a| l.gpa.free(a);
        const e = try menu.addCallback(title, cb, @intFromPtr(cmd));
        e.free_data = freeCmd;
        return e;
    }

    /// addMenuEntry.
    fn addMenuEntry(l: *Loader, menu: *Menu, title: []const u8, shortcut: ?[]const u8, command: []const u8, params: ?[]const u8, file_name: []const u8) anyerror!?*Entry {
        const eql = std.mem.eql;
        var e: ?*Entry = null;
        var shortcut_ok = true;
        if (eql(u8, command, "OPEN_MENU") or eql(u8, command, "OPEN_PLMENU")) {
            shortcut_ok = false;
            if (params) |p| {
                const path = l.findFile(p);
                defer if (path) |q| l.gpa.free(q);
                const dummy = try l.newMenu(title, false);
                errdefer dummy.destroy(true);
                const which: Command = if (eql(u8, command, "OPEN_MENU")) .open_menu else .open_plmenu;
                const cb: menu_mod.Callback = if (which == .open_menu) constructMenu else constructPLMenuFromPipe;
                e = try l.addCmd(menu, title, cb, which, path orelse p);
                try menu.setCascade(e.?, dummy);
            } else l.warn("{s}:missing parameter for menu command \"{s}\"", .{ file_name, command });
        } else if (eql(u8, command, "XDG_MENU")) {
            shortcut_ok = false;
            const dummy = try l.newMenu(title, false);
            errdefer dummy.destroy(true);
            e = try l.addCmd(menu, title, constructXdgMenu, .xdg_menu, null);
            try menu.setCascade(e.?, dummy);
        } else if (eql(u8, command, "EXEC")) {
            if (params) |p| {
                const full = try std.mem.concat(l.gpa, u8, &.{ "exec ", p });
                defer l.gpa.free(full);
                e = try l.addCmd(menu, title, runCommand, .exec, full);
            } else l.warn("{s}:missing parameter for menu command \"{s}\"", .{ file_name, command });
        } else if (eql(u8, command, "SHEXEC")) {
            if (params) |p| {
                e = try l.addCmd(menu, title, runCommand, .exec, p);
            } else l.warn("{s}:missing parameter for menu command \"{s}\"", .{ file_name, command });
        } else if (eql(u8, command, "EXIT") or eql(u8, command, "SHUTDOWN")) {
            const quick = params != null and eql(u8, params.?, "QUICK");
            const cmd: Command = if (eql(u8, command, "EXIT"))
                (if (quick) .exit_quick else .exit)
            else if (quick) .shutdown_quick else .shutdown;
            e = try l.addCmd(menu, title, runCommand, cmd, null);
        } else if (eql(u8, command, "WORKSPACE_MENU")) {
            e = try l.addWorkspaceMenu(menu, title);
        } else if (eql(u8, command, "WINDOWS_MENU")) {
            e = try l.addWindowsMenu(menu, title);
        } else if (eql(u8, command, "RESTART")) {
            e = try l.addCmd(menu, title, runCommand, .restart, params);
        } else {
            const simple = [_]struct { []const u8, Command }{
                .{ "REFRESH", .refresh },           .{ "ARRANGE_ICONS", .arrange_icons },
                .{ "HIDE_OTHERS", .hide_others },   .{ "SHOW_ALL", .show_all },
                .{ "SAVE_SESSION", .save_session }, .{ "CLEAR_SESSION", .clear_session },
                .{ "INFO_PANEL", .info_panel },     .{ "LEGAL_PANEL", .legal_panel },
            };
            for (simple) |s| {
                if (eql(u8, command, s[0])) {
                    e = try l.addCmd(menu, title, runCommand, s[1], null);
                    break;
                }
            } else {
                l.warn("{s}:unknown command \"{s}\" in menu config.", .{ file_name, command });
                return null;
            }
        }
        if (shortcut) |sc| if (e) |entry| {
            if (!shortcut_ok) {
                l.warn("{s}:can't add shortcut for entry \"{s}\"", .{ file_name, title });
            } else if (l.addShortcut(file_name, sc, menu, entry)) {
                entry.setRtext(l.gpa, try menucmd.shortcutString(l.gpa, l.modifiers, sc));
            }
        };
        return e;
    }

    fn addWorkspaceMenu(l: *Loader, menu: *Menu, title: []const u8) anyerror!?*Entry {
        if (l.added_workspace_menu) {
            l.warn("There are more than one WORKSPACE_MENU commands in the applications menu. Only one is allowed.", .{});
            return null;
        }
        l.added_workspace_menu = true;
        const ws = l.actions.workspace_menu(l.actions.ctx) orelse return null;
        const e = try menu.addCallback(title, null, 0);
        try menu.setCascade(e, ws);
        return e;
    }

    fn addWindowsMenu(l: *Loader, menu: *Menu, title: []const u8) anyerror!?*Entry {
        if (l.added_windows_menu) {
            l.warn("There are more than one WINDOWS_MENU commands in the applications menu. Only one is allowed.", .{});
            return null;
        }
        l.added_windows_menu = true;
        const wl = l.actions.windows_menu(l.actions.ctx) orelse return null;
        const e = try menu.addCallback(title, null, 0);
        try menu.setCascade(e, wl);
        return e;
    }

    const max_cascade_depth = 64;

    /// parseCascade.
    fn parseCascade(l: *Loader, menu: *Menu, parser: *menuparser.Parser) anyerror!bool {
        while (try parser.getLine()) |line| {
            defer line.deinit(l.gpa);
            const command = line.command orelse "";
            const title = line.title orelse "";
            if (command.len == 0) {
                parser.err("missing command in menu config", .{});
                return false;
            }
            if (std.ascii.eqlIgnoreCase(command, "MENU")) {
                // Each level takes stack; a generated menu could nest
                // until it overflowed.
                if (l.cascade_depth == max_cascade_depth) {
                    parser.err("menus nested too deeply", .{});
                    return false;
                }
                const cascade = try l.newMenu(title, false);
                l.cascade_depth += 1;
                defer l.cascade_depth -= 1;
                if (!try l.parseCascade(cascade, parser)) {
                    cascade.destroy(true);
                } else {
                    const e = try menu.addCallback(title, null, 0);
                    try menu.setCascade(e, cascade);
                }
            } else if (std.ascii.eqlIgnoreCase(command, "END")) {
                return true;
            } else {
                _ = try l.addMenuEntry(menu, title, line.shortcut, command, line.parameter, parser.fileName());
            }
        }
        parser.err("syntax error in menu file: END declaration missing", .{});
        return false;
    }

    /// readMenu.
    fn readMenu(l: *Loader, flat_file: []const u8, data: []const u8) anyerror!?*Menu {
        const parser = try menuparser.Parser.create(l.gpa, flat_file, data, l.config_paths, l.home, l.actions.warn);
        defer parser.destroy();
        try l.registerMacros(parser);
        var menu: ?*Menu = null;
        if (try parser.getLine()) |line| {
            defer line.deinit(l.gpa);
            const command = line.command orelse "";
            if (command.len == 0) {
                parser.err("missing command in menu config", .{});
            } else if (std.ascii.eqlIgnoreCase(command, "MENU")) {
                const m = try l.newMenu(line.title orelse "", true);
                if (!try l.parseCascade(m, parser)) m.destroy(true) else menu = m;
            } else {
                parser.err("invalid menu, no menu title given", .{});
            }
        }
        return menu;
    }

    /// menu_parser_register_macros.
    fn registerMacros(l: *Loader, p: *menuparser.Parser) anyerror!void {
        var buf: [32]u8 = undefined;
        try p.registerSimpleMacro("__VERSION__", wm_version);
        // TrueColor and the depth Xwayland gives the root window.
        try p.registerSimpleMacro("VISUAL", "4");
        try p.registerSimpleMacro("DEPTH", "24");
        try p.registerSimpleMacro("SCR_WIDTH", try std.fmt.bufPrint(&buf, "{d}", .{l.screen_width}));
        try p.registerSimpleMacro("SCR_HEIGHT", try std.fmt.bufPrint(&buf, "{d}", .{l.screen_height}));
        try p.registerSimpleMacro("DISPLAY", l.display);
        try p.registerSimpleMacro("WM_VERSION", "\"" ++ wm_version ++ "\"");
    }

    /// readMenuFile.
    fn readMenuFile(l: *Loader, file_name: []const u8) anyerror!?*Menu {
        const data = readWholeFile(l.gpa, file_name) orelse {
            l.warn("could not open menu file \"{s}\"", .{file_name});
            return null;
        };
        defer l.gpa.free(data);
        return l.readMenu(file_name, data);
    }

    /// readMenuPipe.
    fn readMenuPipe(l: *Loader, words: []const []const u8) anyerror!?*Menu {
        var flat: [maxline]u8 = undefined;
        const cmd = flatten(&flat, words) orelse {
            l.warn("could not open menu file \"{s}\": pipe command is too long", .{words[0]});
            return null;
        };
        const data = readPipe(l.gpa, pipeCommand(cmd), pipe_timeout_ms) orelse {
            l.warn("could not open menu file \"{s}\"", .{pipeCommand(cmd)});
            return null;
        };
        defer l.gpa.free(data);
        return l.readMenu(cmd, data);
    }

    /// readPLMenuPipe.
    fn readPLMenuPipe(l: *Loader, words: []const []const u8) anyerror!?*Menu {
        var flat: [maxline]u8 = undefined;
        const cmd = flatten(&flat, words) orelse {
            l.warn("could not open menu file \"{s}\": pipe command for PropertyList is too long", .{words[0]});
            return null;
        };
        const data = readPipe(l.gpa, pipeCommand(cmd), pipe_timeout_ms) orelse return null;
        defer l.gpa.free(data);
        const pl = proplist.parse(l.gpa, data, null) catch return null;
        defer pl.release();
        return l.configureMenu(pl);
    }

    /// constructPLMenu.
    fn constructPLMenu(l: *Loader, path: []const u8) anyerror!?*Menu {
        const pl = l.readPropList(path) orelse return null;
        defer pl.release();
        return l.configureMenu(pl);
    }

    /// readMenuDirectory.
    fn readMenuDirectory(l: *Loader, title: []const u8, paths: []const []const u8, command: ?[]const u8) anyerror!?*Menu {
        const gpa = l.gpa;
        const Item = struct { name: []u8, index: usize };
        var dirs: std.ArrayList(Item) = .empty;
        var files: std.ArrayList(Item) = .empty;
        defer {
            for (dirs.items) |d| gpa.free(d.name);
            for (files.items) |f| gpa.free(f.name);
            dirs.deinit(gpa);
            files.deinit(gpa);
        }
        var strip = false;
        for (paths, 0..) |path, i| {
            if (std.mem.eql(u8, path, "-noext")) {
                strip = true;
                continue;
            }
            var dir = Io.Dir.cwd().openDir(l.io, path, .{ .iterate = true }) catch continue;
            defer dir.close(l.io);
            var it = dir.iterate();
            while (it.next(l.io) catch null) |de| {
                if (de.name.len == 0 or de.name[0] == '.') continue;
                const full = try std.mem.concatWithSentinel(gpa, u8, &.{ path, "/", de.name }, 0);
                defer gpa.free(full);
                const st = Io.Dir.cwd().statFile(l.io, full, .{}) catch {
                    l.warn("{s}:could not stat file \"{s}\" in menu directory", .{ path, de.name });
                    continue;
                };
                const is_pack = std.mem.endsWith(u8, de.name, ".themed") and de.name.len > 7;
                if (st.kind == .directory and !is_pack) {
                    if (c.access(full.ptr, c.X_OK) == 0)
                        try dirs.append(gpa, .{ .name = try gpa.dupe(u8, de.name), .index = i });
                } else if (st.kind == .file or is_pack) {
                    const ixany: u32 = 0o111;
                    const ok = if (command != null)
                        c.access(full.ptr, c.R_OK) == 0
                    else
                        c.access(full.ptr, c.X_OK) == 0 and (@as(u32, @intCast(st.permissions.toMode())) & ixany) != 0;
                    if (ok) try files.append(gpa, .{ .name = try gpa.dupe(u8, de.name), .index = i });
                }
            }
        }
        if (dirs.items.len == 0 and files.items.len == 0) return null;
        const lessThan = struct {
            fn f(_: void, a: Item, b: Item) bool {
                return std.mem.order(u8, a.name, b.name) == .lt;
            }
        }.f;
        std.mem.sort(Item, dirs.items, {}, lessThan);
        std.mem.sort(Item, files.items, {}, lessThan);

        const menu = try l.newMenu(title, false);
        errdefer menu.destroy(true);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        for (dirs.items) |d| {
            const path = paths[d.index];
            buf.clearRetainingCapacity();
            if (strip) try buf.appendSlice(gpa, "-noext ");
            const space = std.mem.indexOfScalar(u8, path, ' ') != null or std.mem.indexOfScalar(u8, d.name, ' ') != null;
            if (space) try buf.append(gpa, '"');
            try buf.appendSlice(gpa, path);
            try buf.append(gpa, '/');
            try buf.appendSlice(gpa, d.name);
            if (space) try buf.append(gpa, '"');
            if (command) |cmd| {
                try buf.appendSlice(gpa, " WITH ");
                try buf.appendSlice(gpa, cmd);
            }
            _ = try l.addMenuEntry(menu, d.name, null, "OPEN_MENU", buf.items, path);
        }
        for (files.items) |f| {
            const path = paths[f.index];
            buf.clearRetainingCapacity();
            const space = std.mem.indexOfScalar(u8, path, ' ') != null or std.mem.indexOfScalar(u8, f.name, ' ') != null;
            if (command) |cmd| {
                try buf.appendSlice(gpa, cmd);
                try buf.append(gpa, ' ');
            }
            if (space) try buf.append(gpa, '"');
            try buf.appendSlice(gpa, path);
            try buf.append(gpa, '/');
            try buf.appendSlice(gpa, f.name);
            if (space) try buf.append(gpa, '"');
            var name: []const u8 = f.name;
            if (strip) {
                if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
                    if (dot != 0) name = name[0..dot];
                }
            }
            _ = try l.addMenuEntry(menu, name, null, "SHEXEC", buf.items, path);
        }
        return menu;
    }

    /// constructMenu: the OPEN_MENU callback.
    fn construct(l: *Loader, menu: *Menu, e: *Entry) anyerror!void {
        const spec = cmdOf(e).arg orelse "";
        var sep = try separateCommand(l, spec);
        defer sep.deinit(l.gpa);
        const path = sep.files.items;
        if (path.len == 0 or path[0].len == 0) {
            l.warn("invalid OPEN_MENU specification: {s}", .{spec});
            return;
        }
        const current = menu.cascadeOf(e);
        var submenu: ?*Menu = null;
        if (path[0][0] == '|') {
            if (current == null or current.?.timestamp == 0) {
                submenu = try l.readMenuPipe(path);
                if (submenu) |s| s.timestamp = if (path[0].len > 1 and path[0][1] == '|') 0 else 1;
            }
        } else {
            submenu = try l.constructPLMenu(path[0]);
            if (submenu == null) {
                var first: ?usize = null;
                var last: i64 = 0;
                for (path, 0..) |*p, i| {
                    if (std.mem.eql(u8, p.*, "-noext")) continue;
                    var tmp = l.expand(p.*) orelse try l.gpa.dupe(u8, "");
                    if (std.mem.startsWith(u8, tmp, user_data_placeholder)) {
                        const root = try xdg_paths.userDir(l.gpa, l.env, l.home, .data);
                        defer l.gpa.free(root);
                        const joined = try std.mem.concat(l.gpa, u8, &.{ root, tmp[user_data_placeholder.len..] });
                        l.gpa.free(tmp);
                        tmp = joined;
                    }
                    l.gpa.free(p.*);
                    if (l.localizedMenuFile(tmp)) |lp| {
                        l.gpa.free(tmp);
                        p.* = lp;
                    } else p.* = tmp;
                    if (l.mtime(p.*)) |t| {
                        if (last < t) last = t;
                        if (first == null) first = i;
                    } else l.warn("{s}:could not stat menu", .{p.*});
                }
                const f = first orelse {
                    l.warn("OPEN_MENU:could not stat menu:{s}", .{spec});
                    return;
                };
                const st = Io.Dir.cwd().statFile(l.io, path[f], .{}) catch return;
                if (current == null or current.?.timestamp < last) {
                    if (st.kind == .directory) {
                        submenu = try l.readMenuDirectory(e.text, path, sep.command);
                        if (submenu) |s| s.timestamp = last;
                    } else if (st.kind == .file) {
                        if (sep.command != null or path.len > 1)
                            l.warn("too many parameters in OPEN_MENU: {s}", .{spec});
                        submenu = try l.readMenuFile(path[f]);
                        if (submenu) |s| s.timestamp = st.mtime.toSeconds();
                    }
                }
            }
        }
        if (submenu) |s| {
            menu.removeCascade(e);
            try menu.setCascade(e, s);
        }
    }

    /// constructPLMenuFromPipe: the OPEN_PLMENU callback.
    fn constructPL(l: *Loader, menu: *Menu, e: *Entry) anyerror!void {
        const spec = cmdOf(e).arg orelse "";
        var sep = try separateCommand(l, spec);
        defer sep.deinit(l.gpa);
        const path = sep.files.items;
        if (path.len == 0 or path[0].len == 0) {
            l.warn("invalid OPEN_PLMENU specification: {s}", .{spec});
            return;
        }
        if (path[0][0] != '|') return;
        const current = menu.cascadeOf(e);
        if (current != null and current.?.timestamp != 0) return;
        const submenu = try l.readPLMenuPipe(path) orelse return;
        submenu.timestamp = if (path[0].len > 1 and path[0][1] == '|') 0 else 1;
        menu.removeCascade(e);
        try menu.setCascade(e, submenu);
    }

    /// The XDG_MENU callback: the applications grouped by category, built
    /// again when the application directories changed since the last
    /// build.
    fn constructXdg(l: *Loader, menu: *Menu, e: *Entry) anyerror!void {
        var arena: std.heap.ArenaAllocator = .init(l.gpa);
        defer arena.deinit();
        const dirs = try xdgmenu.applicationDirs(arena.allocator(), l.env, l.home);
        if (l.xdg_watch.changed()) {
            l.xdg_generation += 1;
            l.xdg_watch.arm(l.gpa, l.io, dirs);
        }
        if (menu.cascadeOf(e)) |current| if (current.timestamp == l.xdg_generation) return;
        var apps = try xdgmenu.scan(l.gpa, l.io, dirs, .fromEnv(l.env), .fromEnv(l.env));
        defer apps.deinit();
        const submenu = try l.newMenu(e.text, false);
        errdefer submenu.destroy(true);
        for (std.enums.values(xdgmenu.Category)) |cat| {
            var group: ?*Menu = null;
            for (apps.list) |app| {
                if (!app.categories.contains(cat)) continue;
                if (group == null) {
                    const g = try l.newMenu(cat.title(), false);
                    errdefer g.destroy(true);
                    try submenu.setCascade(try submenu.addCallback(cat.title(), null, 0), g);
                    group = g;
                }
                _ = try l.addCmd(group.?, app.name, runCommand, .exec, app.command);
            }
        }
        submenu.timestamp = l.xdg_generation;
        menu.removeCascade(e);
        try menu.setCascade(e, submenu);
    }

    /// makeDefaultMenu.
    fn makeDefaultMenu(l: *Loader) anyerror!*Menu {
        const m = try Menu.create(l.menus, "Commands", true);
        errdefer m.destroy(true);
        _ = try l.addCmd(m, "Terminal", runCommand, .exec, "waystep-default terminal");
        _ = try l.addCmd(m, "Web Browser", runCommand, .exec, "waystep-default browser");
        _ = try l.addCmd(m, "Restart", runCommand, .restart, null);
        _ = try l.addCmd(m, "Exit...", runCommand, .exit, null);
        return m;
    }

    /// configureMenu: a menu from a RootMenu definition.
    pub fn configureMenu(l: *Loader, def: *const PropList) anyerror!?*Menu {
        if (def.isString()) return l.configureMenuFile(def.getString().?);
        if (!def.isArray()) return null;
        const items = def.items();
        if (items.len == 0) return null;
        const title = items[0].getString() orelse {
            l.formatError(items[0]);
            return null;
        };
        const menu = try l.newMenu(title, false);
        errdefer menu.destroy(true);
        for (items[1..]) |elem| {
            if (!elem.isArray() or elem.count() < 2) {
                l.formatError(elem);
                continue;
            }
            if (elem.at(1).?.isArray()) {
                if (try l.configureMenu(elem)) |sub| {
                    const e = try menu.addCallback(sub.title orelse "", null, 0);
                    try menu.setCascade(e, sub);
                }
                continue;
            }
            var idx: usize = 0;
            const t = elem.at(idx).?;
            idx += 1;
            var shortcut: ?*PropList = elem.at(idx);
            idx += 1;
            var command: ?*PropList = undefined;
            if (shortcut.?.getString() != null and std.mem.eql(u8, shortcut.?.getString().?, "SHORTCUT")) {
                shortcut = elem.at(idx);
                idx += 1;
                command = elem.at(idx);
                idx += 1;
            } else {
                command = shortcut;
                shortcut = null;
            }
            const params = elem.at(idx);
            const ts = t.getString();
            const cs = if (command) |cm| cm.getString() else null;
            if (ts == null or cs == null) {
                l.formatError(elem);
                continue;
            }
            _ = try l.addMenuEntry(menu, ts.?, if (shortcut) |s| s.getString() else null, cs.?, if (params) |p| p.getString() else null, "RootMenu");
        }
        return menu;
    }

    fn formatError(l: *Loader, elem: *const PropList) void {
        const d = elem.description(l.gpa, false) catch return;
        defer l.gpa.free(d);
        l.warn("RootMenu:format error in root menu configuration \"{s}\"", .{d});
    }

    /// configureMenu for a string: the menu file it names.
    fn configureMenuFile(l: *Loader, name: []const u8) anyerror!?*Menu {
        const tmp = l.expand(name) orelse try l.gpa.dupe(u8, name);
        defer l.gpa.free(tmp);
        var is_default = false;
        var path = l.localizedMenuFile(tmp) orelse l.findFile(tmp);
        if (path == null) {
            path = l.findFile(def_menu_file);
            is_default = true;
        }
        const p = path orelse {
            l.warn("could not find menu file \"{s}\" referenced in RootMenu", .{tmp});
            return null;
        };
        defer l.gpa.free(p);
        const t = l.mtime(p) orelse {
            l.warn("could not access menu \"{s}\" referenced in RootMenu", .{p});
            return null;
        };
        if (l.root_menu != null and t <= l.root_menu.?.timestamp and l.domain_timestamp <= l.root_menu.?.timestamp)
            return null;
        if (is_default) l.warn("using default menu file \"{s}\" as the menu referenced in RootMenu could not be found ", .{p});
        var menu: ?*Menu = null;
        if (l.readPropList(p)) |pl| {
            defer pl.release();
            menu = try l.configureMenu(pl);
        } else {
            menu = try l.readMenuFile(p);
        }
        if (menu) |m| m.timestamp = @max(t, l.domain_timestamp);
        return menu;
    }

    /// OpenRootMenu: rebuilds the menu when RootMenu or its file changed,
    /// then maps it (or unmaps it when it is open and not torn off).
    pub fn open(l: *Loader, x: i32, y: i32, keyboard: bool) void {
        l.added_workspace_menu = false;
        l.added_windows_menu = false;
        if (l.root_menu) |m| if (m.mapped) {
            if (!m.buttoned) {
                m.unmap();
            } else {
                l.menus.hooks.raise(l.menus.hooks.ctx, m);
                if (keyboard) m.mapAt(0, 0, true) else m.mapCopyAt(x - @divTrunc(m.width, 2), y);
            }
            return;
        };
        l.checkDomain();
        var menu: ?*Menu = null;
        if (l.domain) |def| {
            if (def.isArray()) {
                if (l.root_menu == null or l.domain_timestamp > l.root_menu.?.timestamp) {
                    menu = l.configureMenu(def) catch null;
                    if (menu) |m| m.timestamp = l.domain_timestamp;
                }
            } else {
                menu = l.configureMenu(def) catch null;
            }
        }
        if (menu) |m| {
            if (l.root_menu) |old| old.destroy(true);
            l.root_menu = m;
        } else if (l.root_menu == null) {
            l.warn("The applications menu could not be loaded. Look at the console output for a detailed description of the errors.", .{});
            l.root_menu = l.makeDefaultMenu() catch return;
        }
        const m = l.root_menu.?;
        m.ensureRealized();
        var nx: i32 = undefined;
        var ny: i32 = undefined;
        if (keyboard and x == 0 and y == 0) {
            nx = 0;
            ny = 0;
        } else if (keyboard and x == @divTrunc(l.screen_width, 2) and y == @divTrunc(l.screen_height, 2)) {
            nx = x - @divTrunc(m.width, 2);
            ny = y - @divTrunc(m.coreHeight(), 2);
        } else {
            nx = x - @divTrunc(m.width, 2);
            ny = y;
        }
        m.mapAt(nx, ny, keyboard);
    }
};

/// The result of separateCommand: the words before WITH and what follows.
const Separated = struct {
    files: std.ArrayList([]u8) = .empty,
    command: ?[]u8 = null,

    fn deinit(s: *Separated, gpa: Allocator) void {
        for (s.files.items) |f| gpa.free(f);
        s.files.deinit(gpa);
        if (s.command) |cmd| gpa.free(cmd);
    }
};

/// separateCommand, with next_token.
fn separateCommand(l: *Loader, line: []const u8) !Separated {
    const gpa = l.gpa;
    var out: Separated = .{};
    errdefer out.deinit(gpa);
    var rest: ?[]const u8 = line;
    while (rest) |r| {
        const tok = nextToken(r, &rest) orelse {
            l.warn("{s}: unmatched '\"' in menu file", .{r});
            break;
        };
        if (std.mem.eql(u8, tok, "WITH")) {
            if (rest) |cmd| {
                out.command = try gpa.dupe(u8, cmd);
            } else l.warn("{s}: missing command", .{line});
            break;
        }
        try out.files.append(gpa, try gpa.dupe(u8, tok));
    }
    return out;
}

/// next_token: a word or a "quoted string"; `next` is the text after the
/// blanks that follow it, or null at the end.
fn nextToken(line_: []const u8, next: *?[]const u8) ?[]const u8 {
    next.* = null;
    var line = line_;
    while (line.len > 0 and (line[0] == ' ' or line[0] == '\t')) line = line[1..];
    var end: usize = 0;
    var tok: []const u8 = undefined;
    if (line.len > 0 and line[0] == '"') {
        line = line[1..];
        end = std.mem.indexOfScalar(u8, line, '"') orelse return null;
        tok = line[0..end];
    } else {
        while (true) {
            if (end < line.len and line[end] == '\\') end += 1;
            if (end < line.len) end += 1;
            if (end >= line.len or line[end] == ' ' or line[end] == '\t') break;
        }
        tok = line[0..end];
    }
    if (end >= line.len) return tok;
    var t = line[end + 1 ..];
    while (t.len > 0 and (t[0] == ' ' or t[0] == '\t')) t = t[1..];
    if (t.len > 0) next.* = t;
    return tok;
}

/// generate_command_from_list: the words joined by spaces, or null when
/// they do not fit.
fn flatten(buf: *[maxline]u8, words: []const []const u8) ?[]const u8 {
    var n: usize = 0;
    for (words, 0..) |w, i| {
        if (i > 0 and n < buf.len - 1) {
            buf[n] = ' ';
            n += 1;
        }
        for (w) |ch| {
            if (n >= buf.len - 1) return null;
            buf[n] = ch;
            n += 1;
        }
    }
    return buf[0..n];
}

/// The command after the leading '|' or '||'.
fn pipeCommand(flat: []const u8) []const u8 {
    return flat[if (flat.len > 1 and flat[1] == '|') 2 else 1..];
}

fn readWholeFile(gpa: Allocator, path: []const u8) ?[]u8 {
    const z = gpa.dupeSentinel(u8, path, 0) catch return null;
    defer gpa.free(z);
    const f = c.fopen(z.ptr, "rb") orelse return null;
    defer _ = c.fclose(f);
    return readStream(gpa, f);
}

/// How long a pipe menu's command may run. The menu waits for it with
/// the compositor stopped, so one that takes longer is killed, with what
/// it started, and its menu is not opened.
const pipe_timeout_ms = 3000;

/// The output of `sh -c cmd`, or null when it is more than
/// menuparser.max_file_size or takes longer than `timeout_ms`.
fn readPipe(gpa: Allocator, cmd: []const u8, timeout_ms: i64) ?[]u8 {
    const z = gpa.dupeSentinel(u8, cmd, 0) catch return null;
    defer gpa.free(z);
    var fds: [2]c_int = undefined;
    if (c.pipe(&fds) != 0) return null;
    for (fds) |fd| _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", z.ptr };
    const pid = c.fork();
    if (pid == 0) {
        _ = c.setpgid(0, 0);
        _ = c.dup2(fds[1], 1);
        _ = c.execv("/bin/sh", @ptrCast(&argv));
        c._exit(127);
    }
    _ = c.close(fds[1]);
    defer _ = c.close(fds[0]);
    if (pid < 0) return null;
    // Also here, so the group exists before any kill below.
    _ = c.setpgid(pid, pid);
    const out = readFd(gpa, fds[0], timeout_ms);
    if (out == null) _ = c.kill(-pid, c.SIGKILL);
    _ = c.waitpid(pid, null, 0);
    return out;
}

/// What `fd` gives until its end, or null past menuparser.max_file_size
/// or after `timeout_ms`.
fn readFd(gpa: Allocator, fd: c_int, timeout_ms: i64) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    const deadline = nowMs() + timeout_ms;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0) break;
        var pfd: c.struct_pollfd = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        const ready = c.poll(&pfd, 1, @intCast(left));
        if (ready < 0 and c.__errno_location().* == c.EINTR) continue;
        if (ready <= 0) break;
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0 and c.__errno_location().* == c.EINTR) continue;
        if (n < 0) break;
        if (n == 0) return out.toOwnedSlice(gpa) catch null;
        const got = chunk[0..@intCast(n)];
        if (out.items.len + got.len > menuparser.max_file_size) break;
        out.appendSlice(gpa, got) catch break;
    }
    out.deinit(gpa);
    return null;
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

/// The whole stream, or null past menuparser.max_file_size.
fn readStream(gpa: Allocator, f: *c.FILE) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        if (out.items.len + n > menuparser.max_file_size) {
            out.deinit(gpa);
            return null;
        }
        out.appendSlice(gpa, chunk[0..n]) catch {
            out.deinit(gpa);
            return null;
        };
    }
    return out.toOwnedSlice(gpa) catch null;
}

fn exists(path: []const u8) bool {
    var buf: [std.posix.PATH_MAX + 1]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    return c.access(z.ptr, c.F_OK) == 0;
}

/// wfindfile: `file` itself when it starts with '/', '~' or '$', else the
/// first of the ':'-separated paths that has it. The caller owns the
/// result.
pub fn findFileOn(gpa: Allocator, env: *const Environ.Map, home: []const u8, paths: []const u8, file: []const u8) ?[]u8 {
    if (file.len > 0 and (file[0] == '/' or file[0] == '~' or file[0] == '$') or paths.len == 0) {
        if (exists(file)) return gpa.dupe(u8, file) catch null;
        const full = (gnustep_paths.expandPath(gpa, env, home, file) catch return null) orelse return null;
        if (exists(full)) return full;
        gpa.free(full);
        return null;
    }
    var it = std.mem.tokenizeScalar(u8, paths, ':');
    while (it.next()) |dir| {
        const sep: []const u8 = if (dir[dir.len - 1] == '/') "" else "/";
        const joined = std.mem.concat(gpa, u8, &.{ dir, sep, file }) catch return null;
        defer gpa.free(joined);
        const full = (gnustep_paths.expandPath(gpa, env, home, joined) catch continue) orelse continue;
        if (exists(full)) return full;
        gpa.free(full);
    }
    return null;
}

/// w_global.locale: $LC_ALL or $LANG without the encoding; null for C
/// and POSIX.
fn localeOf(env: *const Environ.Map) ?[]const u8 {
    const loc = env.get("LC_ALL") orelse env.get("LANG") orelse return null;
    if (std.mem.eql(u8, loc, "C") or std.mem.eql(u8, loc, "POSIX")) return null;
    return loc[0 .. std.mem.indexOfScalar(u8, loc, '.') orelse loc.len];
}

// ---- callbacks ----

fn loaderOf(m: *const Menu) ?*Loader {
    const o = m.ctx.owner orelse return null;
    return @ptrCast(@alignCast(o));
}

fn cmdOf(e: *const Entry) *Cmd {
    return @ptrFromInt(e.data);
}

fn freeCmd(gpa: Allocator, data: usize) void {
    const cmd: *Cmd = @ptrFromInt(data);
    if (cmd.arg) |a| gpa.free(a);
    gpa.destroy(cmd);
}

fn removeShortcutsForMenu(m: *Menu) void {
    if (loaderOf(m)) |l| l.removeShortcuts(m);
}

fn runCommand(m: *Menu, e: *Entry) void {
    const l = loaderOf(m) orelse return;
    const cmd = cmdOf(e);
    l.actions.run(l.actions.ctx, cmd.command, cmd.arg);
}

fn constructMenu(m: *Menu, e: *Entry) void {
    const l = loaderOf(m) orelse return;
    l.construct(m, e) catch |err| l.warn("OPEN_MENU: {s}", .{@errorName(err)});
}

fn constructPLMenuFromPipe(m: *Menu, e: *Entry) void {
    const l = loaderOf(m) orelse return;
    l.constructPL(m, e) catch |err| l.warn("OPEN_PLMENU: {s}", .{@errorName(err)});
}

fn constructXdgMenu(m: *Menu, e: *Entry) void {
    const l = loaderOf(m) orelse return;
    l.constructXdg(m, e) catch |err| l.warn("XDG_MENU: {s}", .{@errorName(err)});
}

/// The command an entry runs and its argument, for callers that inspect
/// root menu entries (tests and the IPC).
pub fn entryCommand(e: *const Entry) ?struct { Command, ?[]const u8 } {
    if (e.callback != runCommand and e.callback != constructMenu and e.callback != constructPLMenuFromPipe and e.callback != constructXdgMenu) return null;
    const cmd = cmdOf(e);
    return .{ cmd.command, cmd.arg };
}

// ---- tests ----

const testing = std.testing;

test "a pipe menu command that never stops is cut off" {
    try testing.expectEqual(@as(?[]u8, null), readPipe(testing.allocator, "yes", 10_000));
}

test "a pipe menu command that does not finish in time is cut off and killed" {
    const t0 = nowMs();
    // The background sleep holds the pipe open after the shell is gone.
    try testing.expectEqual(@as(?[]u8, null), readPipe(testing.allocator, "echo T EXEC x; sleep 30 & wait", 200));
    try testing.expect(nowMs() - t0 < 5000);
    const out = readPipe(testing.allocator, "echo T EXEC x", 5000).?;
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("T EXEC x\n", out);
}

test "next_token and separateCommand" {
    var next: ?[]const u8 = null;
    try testing.expectEqualStrings("a\\ b", nextToken("  a\\ b  c", &next).?);
    try testing.expectEqualStrings("c", next.?);
    try testing.expectEqualStrings("x y", nextToken("\"x y\"", &next).?);
    try testing.expect(next == null);
    try testing.expect(nextToken("\"open", &next) == null);
}

const TestActions = struct {
    var last: ?Command = null;
    var last_arg: [256]u8 = undefined;
    var last_len: usize = 0;

    fn run(_: *anyopaque, cmd: Command, arg: ?[]const u8) void {
        last = cmd;
        const a = arg orelse "";
        @memcpy(last_arg[0..a.len], a);
        last_len = a.len;
    }
    fn none(_: *anyopaque) ?*Menu {
        return null;
    }
    fn warn(_: []const u8) void {}
};

test "RootMenu with shortcuts, submenus, menu files and directories" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = home_buf[0..try tmp.dir.realPath(io, &home_buf)];

    try tmp.dir.createDirPath(io, ".config/waystep");
    try tmp.dir.createDirPath(io, "styles/sub");
    var root_buf: [4096]u8 = undefined;
    const root_def = try std.fmt.bufPrint(&root_buf,
        \\("Apps",
        \\ ("Term", SHORTCUT, "Control+t", EXEC, "xterm"),
        \\ ("Sub", ("Inner", EXEC, "true")),
        \\ ("Text", OPEN_MENU, "text.menu"),
        \\ ("Styles", OPEN_MENU, "-noext {s}/styles WITH setstyle"),
        \\ ("Exit", EXIT, QUICK))
    , .{home});
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/waystep/RootMenu", .data = root_def });
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/waystep/text.menu", .data =
        \\"T" MENU
        \\  "One" SHEXEC echo hi
        \\  "Width" SHEXEC echo SCR_WIDTH
        \\"T" END
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "styles/b.style", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "styles/a.style", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "styles/.hidden", .data = "{}" });

    var env_map: Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("XDG_CONFIG_DIRS", "/nonexistent");

    var tenv: menu_mod.TestEnv = undefined;
    try tenv.init();
    defer tenv.deinit();
    var dummy: u8 = 0;
    var l: Loader = undefined;
    try l.init(.{
        .gpa = gpa,
        .io = io,
        .env = &env_map,
        .home = home,
        .pkgdatadir = "/nonexistent",
        .pkgconfdir = "/nonexistent",
        .menus = &tenv.ctx,
        .actions = .{ .ctx = &dummy, .run = TestActions.run, .workspace_menu = TestActions.none, .windows_menu = TestActions.none, .warn = TestActions.warn },
    });
    defer l.deinit();
    l.screen_width = 1024;
    l.screen_height = 768;

    l.open(400, 200, false);
    const root = l.root_menu.?;
    try testing.expect(root.mapped);
    try testing.expectEqualStrings("Apps", root.title.?);
    try testing.expectEqual(@as(i32, 5), root.count());
    try testing.expectEqualStrings("Ctrl+T", root.entry(0).rtext.?);
    try testing.expectEqual(@as(i32, 400 - @divTrunc(root.width, 2)), root.frame_x);
    try testing.expectEqualStrings("Inner", root.cascadeOf(root.entry(1)).?.entry(0).text);
    try testing.expectEqual(Command.exit_quick, entryCommand(root.entry(4)).?[0]);

    // The shortcut runs EXEC with "exec " in front.
    try testing.expect(l.performShortcut(1 << 2, 't'));
    try testing.expectEqual(Command.exec, TestActions.last.?);
    try testing.expectEqualStrings("exec xterm", TestActions.last_arg[0..TestActions.last_len]);
    try testing.expect(!l.performShortcut(0, 't'));

    // Opening OPEN_MENU entries reads the file, with the screen macros.
    root.selectEntry(2);
    const text = root.cascadeOf(root.entry(2)).?;
    try testing.expectEqualStrings("T", text.title.?);
    try testing.expect(text.mapped);
    try testing.expectEqual(@as(i32, 2), text.count());
    try testing.expectEqualStrings("echo hi", entryCommand(text.entry(0)).?[1].?);
    try testing.expectEqualStrings("echo 1024", entryCommand(text.entry(1)).?[1].?);

    // A directory lists subdirectories first, then files sorted, with
    // -noext stripping extensions and WITH prefixing the command.
    root.selectEntry(3);
    const styles = root.cascadeOf(root.entry(3)).?;
    try testing.expectEqual(@as(i32, 3), styles.count());
    try testing.expectEqualStrings("sub", styles.entry(0).text);
    try testing.expectEqual(Command.open_menu, entryCommand(styles.entry(0)).?[0]);
    try testing.expectEqualStrings("a", styles.entry(1).text);
    try testing.expectEqualStrings("b", styles.entry(2).text);
    var want_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "setstyle {s}/styles/a.style", .{home});
    try testing.expectEqualStrings(want, entryCommand(styles.entry(1)).?[1].?);

    // Opening again unmaps the menu; reopening reuses it unchanged.
    l.open(400, 200, false);
    try testing.expect(!root.mapped);
    l.open(400, 200, false);
    try testing.expectEqual(root, l.root_menu.?);
}

test "XDG_MENU groups desktop entries and rebuilds when they change" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = home_buf[0..try tmp.dir.realPath(io, &home_buf)];

    try tmp.dir.createDirPath(io, ".config/waystep");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/waystep/RootMenu", .data =
        \\("Root", ("Programs", XDG_MENU), ("Exit", EXIT))
    });
    try tmp.dir.createDirPath(io, "sys/applications");
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/applications/b.desktop", .data = "[Desktop Entry]\nType=Application\nName=Beta\nExec=beta %u\nCategories=Network;Utility;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/applications/a.desktop", .data = "[Desktop Entry]\nType=Application\nName=Alpha\nExec=alpha --pct=50%% %F\nCategories=Utility;\n" });

    var env_map: Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("HOME", home);
    try env_map.put("XDG_CONFIG_DIRS", "/nonexistent");
    const sys = try std.mem.concat(gpa, u8, &.{ home, "/sys" });
    defer gpa.free(sys);
    try env_map.put("XDG_DATA_DIRS", sys);

    var tenv: menu_mod.TestEnv = undefined;
    try tenv.init();
    defer tenv.deinit();
    var dummy: u8 = 0;
    var l: Loader = undefined;
    try l.init(.{
        .gpa = gpa,
        .io = io,
        .env = &env_map,
        .home = home,
        .pkgdatadir = "/nonexistent",
        .pkgconfdir = "/nonexistent",
        .menus = &tenv.ctx,
        .actions = .{ .ctx = &dummy, .run = TestActions.run, .workspace_menu = TestActions.none, .windows_menu = TestActions.none, .warn = TestActions.warn },
    });
    defer l.deinit();

    l.open(400, 200, false);
    const root = l.root_menu.?;
    try testing.expectEqual(Command.xdg_menu, entryCommand(root.entry(0)).?[0]);
    root.selectEntry(0);
    const apps = root.cascadeOf(root.entry(0)).?;
    try testing.expect(apps.mapped);
    try testing.expectEqualStrings("Programs", apps.title.?);
    // Groups in category order; Beta is in both of its main categories.
    try testing.expectEqual(@as(i32, 2), apps.count());
    try testing.expectEqualStrings("Accessories", apps.entry(0).text);
    try testing.expectEqualStrings("Internet", apps.entry(1).text);
    const acc = apps.cascadeOf(apps.entry(0)).?;
    try testing.expectEqual(@as(i32, 2), acc.count());
    try testing.expectEqualStrings("Alpha", acc.entry(0).text);
    try testing.expectEqualStrings("Beta", acc.entry(1).text);
    // The command runs the program without its field codes, with the
    // menu's own % expansion escaped.
    try testing.expectEqualStrings("exec alpha --pct=50\\%", entryCommand(acc.entry(0)).?[1].?);
    apps.selectEntry(0);
    acc.selectEntry(0);
    acc.entry(0).callback.?(acc, acc.entry(0));
    try testing.expectEqual(Command.exec, TestActions.last.?);

    // Opening it again keeps the menu while nothing changed...
    root.selectEntry(1);
    root.selectEntry(0);
    try testing.expectEqual(apps, root.cascadeOf(root.entry(0)).?);
    // ...and rebuilds it once an entry is added or removed.
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/applications/c.desktop", .data = "[Desktop Entry]\nType=Application\nName=Gamma\nExec=gamma\n" });
    try tmp.dir.deleteFile(io, "sys/applications/b.desktop");
    root.selectEntry(1);
    root.selectEntry(0);
    const again = root.cascadeOf(root.entry(0)).?;
    try testing.expectEqual(@as(i32, 2), again.count());
    try testing.expectEqualStrings("Accessories", again.entry(0).text);
    try testing.expectEqualStrings("Other", again.entry(1).text);
    try testing.expectEqualStrings("Gamma", again.cascadeOf(again.entry(1)).?.entry(0).text);
}

test "flatten and pipe command" {
    var buf: [maxline]u8 = undefined;
    const f = flatten(&buf, &.{ "||", "ls", "-l" }).?;
    try testing.expectEqualStrings("|| ls -l", f);
    try testing.expectEqualStrings(" ls -l", pipeCommand(f));
    try testing.expectEqualStrings("cmd", pipeCommand("|cmd"));
}
