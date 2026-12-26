//! The session's lifecycle: the command line flags (wPreferences.flags),
//! State (wScreenRestoreState and wScreenSaveState), the saved
//! applications (session.c), the autostart and exitscript scripts
//! (main.c) and Shutdown and Restart (shutdown.c, main.c).

const std = @import("std");
const c = @import("c");
const child = @import("child.zig");
const build_options = @import("build_options");
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;
const Icons = @import("icons.zig").Icons;
const PropList = @import("wstk").proplist.PropList;
const proplist = @import("wstk").proplist;
const config = @import("wstk").defaults;
const gnustep_paths = @import("wstk").gnustep_paths;
const xdg_paths = @import("wstk").xdg_paths;
const dock = @import("dock.zig");
const settings_mod = @import("settings.zig");

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.session);

/// wPreferences.flags set from the command line.
pub const Flags = struct {
    no_dock: bool = false,
    no_clip: bool = false,
    no_drawer: bool = false,
    no_autolaunch: bool = false,
    /// --dont-restore: the saved applications are not started.
    dont_restore: bool = false,
    /// --static: nothing is written to the defaults database.
    no_updates: bool = false,
    /// 0: a fresh start; 1: Restart (--for-real=); 2: --for-real-.
    restarting: u2 = 0,
};

/// One process manages one screen: like Window Maker's globals.
pub var flags: Flags = .{};
/// The command line, for Restart.
pub var arguments: []const [:0]const u8 = &.{};
/// scr->session_state: the State dictionary.
var session_state: ?*PropList = null;
/// The applications started by wSessionRestoreState, with the state to
/// give their windows.
var saved_states: std.ArrayList(SavedState) = .empty;

pub const SavedState = struct {
    instance: ?[]u8,
    class: ?[]u8,
    command: ?[]u8 = null,
    workspace: i32 = -1,
    shaded: bool = false,
    miniaturized: bool = false,
    hidden: bool = false,
    maximized: u32 = 0,
    shortcuts: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    fn deinit(st: *SavedState) void {
        if (st.instance) |x| gpa.free(x);
        if (st.class) |x| gpa.free(x);
        if (st.command) |x| gpa.free(x);
    }
};

/// The Dock and Clip flags the defaults start from.
pub fn commandLineFlags() config.Flags {
    return .{ .nodock = flags.no_dock, .noclip = flags.no_clip, .nodrawer = flags.no_drawer };
}

/// Releases the State dictionary and the saved window states no window
/// took, at exit.
pub fn deinit() void {
    if (session_state) |st| st.release();
    session_state = null;
    for (saved_states.items) |*st| st.deinit();
    saved_states.deinit(gpa);
}

fn statePath(s: *Server) ![]u8 {
    return xdg_paths.userDefaultsPath(gpa, s.opts.env, gnustep_paths.homeDir(s.opts.env), "State");
}

// ---- startup ----

/// What StartUp and main do once the screen exists: read State,
/// restore the session unless restarting, autolaunch, return to the
/// saved workspace and run the autostart script.
pub fn startup(s: *Server) void {
    installSignals(s);
    restoreState(s);
    if (flags.restarting == 0 and !flags.dont_restore) restoreSession(s);
    if (!flags.no_autolaunch) s.icons.autoLaunchAll();
    restoreLastWorkspace(s);
    execScript(s, "autostart", false);
}

/// wScreenRestoreState's read of State, done once: by the Dock when
/// the first screen comes before startup, else by startup.
pub fn loadState(s: *Server) ?*PropList {
    if (session_state == null) restoreState(s);
    return session_state;
}

fn restoreState(s: *Server) void {
    if (session_state != null) return;
    if (statePath(s)) |path| {
        defer gpa.free(path);
        session_state = config.readDomainFile(gpa, s.opts.io, path, config.logWarning) catch null;
    } else |_| {}
    if (session_state) |st| if (!st.isDictionary()) {
        st.release();
        session_state = null;
    };
    if (session_state == null) session_state = PropList.createDictionary(gpa) catch null;
}

fn getString(dict: *const PropList, key: []const u8) ?[]const u8 {
    const v = dict.getStr(key) orelse return null;
    return v.getString();
}

/// getBool: YES or Y, in any case.
fn getBool(dict: *const PropList, key: []const u8) bool {
    const v = getString(dict, key) orelse return false;
    return v.len > 0 and (v[0] == 'y' or v[0] == 'Y');
}

/// sscanf "%i": decimal, or octal after 0, or hexadecimal after 0x.
pub fn scanInt(text: []const u8) ?i32 {
    const t = std.mem.trimStart(u8, text, " \t\n");
    var i: usize = 0;
    var neg = false;
    if (i < t.len and (t[i] == '-' or t[i] == '+')) {
        neg = t[i] == '-';
        i += 1;
    }
    var base: u8 = 10;
    if (i + 1 < t.len and t[i] == '0' and (t[i + 1] == 'x' or t[i + 1] == 'X') and i + 2 < t.len and std.ascii.isHex(t[i + 2])) {
        base = 16;
        i += 2;
    } else if (i < t.len and t[i] == '0') base = 8;
    const start = i;
    while (i < t.len and (std.fmt.charToDigit(t[i], base) catch null) != null) i += 1;
    if (i == start) return null;
    const v = std.fmt.parseInt(i64, t[start..i], base) catch return null;
    return std.math.cast(i32, if (neg) -v else v);
}

/// ParseWindowName: "instance.class", split at the last dot.
fn parseWindowName(name: []const u8) struct { ?[]const u8, ?[]const u8 } {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return .{ if (name.len > 0) name else null, null };
    const inst = name[0..dot];
    const class = name[dot + 1 ..];
    return .{ if (inst.len > 0) inst else null, if (class.len > 0) class else null };
}

/// getWindowState.
fn windowState(s: *Server, info: *const PropList, instance: ?[]const u8, class: ?[]const u8, command: []const u8) SavedState {
    var st: SavedState = .{
        .instance = if (instance) |x| gpa.dupe(u8, x) catch null else null,
        .class = if (class) |x| gpa.dupe(u8, x) catch null else null,
        .command = gpa.dupe(u8, command) catch null,
    };
    if (getString(info, "Workspace")) |w| {
        if (scanInt(w)) |n| {
            st.workspace = n -| 1;
        } else {
            var i: u32 = 0;
            while (i < s.workspaces.count()) : (i += 1) if (std.mem.eql(u8, s.workspaces.name(i), w)) {
                st.workspace = @intCast(i);
                break;
            };
        }
    }
    st.shaded = getBool(info, "Shaded");
    st.miniaturized = getBool(info, "Miniaturized");
    st.hidden = getBool(info, "Hidden");
    if (getString(info, "Maximized")) |m| st.maximized = std.fmt.parseInt(u32, std.mem.trimStart(u8, if (std.ascii.startsWithIgnoreCase(m, "0x")) m[2..] else m, " "), 16) catch 0;
    if (getString(info, "ShortcutMask")) |m| st.shortcuts = @bitCast(scanInt(m) orelse 0);
    if (getString(info, "Geometry")) |g| {
        if (parseGeometry(g)) |r| {
            st.w = r[0];
            st.h = r[1];
            st.x = r[2];
            st.y = r[3];
        }
    }
    return st;
}

/// "%ix%i+%i+%i".
fn parseGeometry(g: []const u8) ?[4]i32 {
    const x = std.mem.indexOfScalar(u8, g, 'x') orelse return null;
    const p1 = std.mem.indexOfScalarPos(u8, g, x + 1, '+') orelse return null;
    const p2 = std.mem.indexOfScalarPos(u8, g, p1 + 1, '+') orelse return null;
    const rect = [4]i32{
        scanInt(g[0..x]) orelse return null,
        scanInt(g[x + 1 .. p1]) orelse return null,
        scanInt(g[p1 + 1 .. p2]) orelse return null,
        scanInt(g[p2 + 1 ..]) orelse return null,
    };
    // Leave room for frame extents and position arithmetic. Use the size
    // limit from normal hints and the position limit from OutputLayout.
    for (rect[0..2]) |size| if (size <= 0 or size > 32767) return null;
    for (rect[2..]) |pos| if (@abs(pos) > 1 << 20) return null;
    return rect;
}

/// wSessionRestoreState: starts every saved application that is not in a
/// dock (docked ones are the Dock's to launch).
fn restoreSession(s: *Server) void {
    const st = session_state orelse return;
    const apps = st.getStr("Applications") orelse return;
    if (!apps.isArray()) return;
    for (apps.items()) |info| {
        if (!info.isDictionary()) continue;
        const command = getString(info, "Command") orelse continue;
        const name = getString(info, "Name") orelse continue;
        const inst, const class = parseWindowName(name);
        if (inst == null and class == null) continue;
        // An application saved in a dock starts from its docked icon.
        const btn = if (getString(info, "Dock")) |d| s.icons.dockedIcon(d, inst, class, command) else null;
        const pid = if (btn) |b| s.icons.launchWithState(b) else execCommand(command);
        if (pid > 0) {
            saved_states.append(gpa, windowState(s, info, inst, class, command)) catch {};
        }
    }
}

/// The state saved for a window of `instance` and `class` running
/// `command` that the session started, removed from the list
/// (wWindowGetSavedState).
pub fn takeSavedState(instance: ?[]const u8, class: ?[]const u8, command: []const u8) ?SavedState {
    for (saved_states.items, 0..) |st, i| {
        if (same(st.instance, instance) and same(st.class, class) and same(st.command, command)) return saved_states.orderedRemove(i);
    }
    return null;
}

/// A window's instance and class: an xdg toplevel's app_id stands for
/// both; an X window has WM_CLASS.
pub fn instanceClass(v: *const View) struct { ?[]const u8, ?[]const u8 } {
    return switch (v.shell) {
        .xdg => |t| blk: {
            const id: ?[]const u8 = if (t.app_id) |a| std.mem.span(a) else null;
            break :blk .{ id, id };
        },
        .xwayland => |x| .{ x.instance, x.class },
    };
}

/// The client's process, or 0.
fn clientPid(v: *const View) c.pid_t {
    switch (v.shell) {
        .xdg => |t| {
            var pid: c.pid_t = 0;
            c.wl_client_get_credentials(c.wl_resource_get_client(t.resource), &pid, null, null);
            return pid;
        },
        .xwayland => |x| return x.xs.*.pid,
    }
}

/// The application wSessionSaveState saves one entry for: an X
/// window's orig_main_window (its group leader, None when it has none,
/// which all such windows share), a Wayland window's process.
fn appKey(v: *const View) i64 {
    return switch (v.shell) {
        .xdg => clientPid(v),
        .xwayland => |x| -1 - @as(i64, x.group_leader),
    };
}

/// The window a restored application maps takes its saved geometry, as
/// wManageWindow does with wWindowGetSavedState. Returns the state to
/// finish with `applySaved` once the window is shown, or null to place
/// the window as usual.
pub fn placeSaved(v: *View) ?SavedState {
    if (saved_states.items.len == 0 or v.transientOwner() != null) return null;
    const inst, const class = instanceClass(v);
    // GetCommandForWindow: a window without a command gets no state.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const command = commandFor(arena.allocator(), v) orelse return null;
    const st = takeSavedState(inst, class, command) orelse return null;
    // A state without geometry (a docked application's launch) leaves
    // the window to be placed as usual.
    if (st.w > 0 and st.h > 0) v.configure(st.x, st.y, st.w, st.h);
    return st;
}

/// wWindowAddSavedState for a docked application's launch: its window
/// goes to `workspace` (wDockDoAutoLaunch's state).
pub fn addLaunchState(instance: ?[]const u8, class: ?[]const u8, command: []const u8, workspace: i32) void {
    saved_states.insert(gpa, 0, .{
        .instance = if (instance) |x| gpa.dupe(u8, x) catch null else null,
        .class = if (class) |x| gpa.dupe(u8, x) catch null else null,
        .command = gpa.dupe(u8, command) catch null,
        .workspace = workspace,
    }) catch {};
}

/// The rest of the saved state: maximized, shaded, then miniaturized.
pub fn applySaved(v: *View, st_: SavedState) void {
    var st = st_;
    defer st.deinit();
    if (st.workspace >= 0 and st.workspace < v.server.workspaces.count() and st.workspace != v.workspace)
        v.server.workspaces.moveViewTo(v, @intCast(st.workspace));
    if (st.maximized != 0) v.maximizeTo(st.maximized);
    v.server.shortcuts.restore(v, st.shortcuts);
    // handleMapRequest: without animations.
    if (st.shaded) {
        v.skip_next_animation = true;
        v.shade();
    }
    if (st.miniaturized or st.hidden) {
        v.iconic.skip_next_animation = true;
        v.iconify();
    }
}

fn same(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// execCommand: the command split with wtokensplit and run with execvp.
/// Returns the pid, 0 for an empty command or -1.
fn execCommand(command: []const u8) i32 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const args = tokenSplit(arena.allocator(), command) catch return -1;
    return child.spawn(args);
}

/// wtokensplit: words separated by blanks, with "..." and '...' quoting
/// and \ escapes.
pub fn tokenSplit(a: std.mem.Allocator, line: []const u8) ![][:0]u8 {
    var out: std.ArrayList([:0]u8) = .empty;
    var i: usize = 0;
    while (true) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '\n')) i += 1;
        if (i >= line.len) break;
        var word: std.ArrayList(u8) = .empty;
        var quote: u8 = 0;
        while (i < line.len) : (i += 1) {
            const ch = line[i];
            if (quote != 0) {
                if (ch == quote) {
                    quote = 0;
                } else if (ch == '\\' and quote == '"' and i + 1 < line.len) {
                    i += 1;
                    try word.append(a, line[i]);
                } else try word.append(a, ch);
            } else if (ch == '"' or ch == '\'') {
                quote = ch;
            } else if (ch == '\\' and i + 1 < line.len) {
                i += 1;
                try word.append(a, line[i]);
            } else if (ch == ' ' or ch == '\t' or ch == '\n') {
                break;
            } else try word.append(a, ch);
        }
        try out.append(a, try word.toOwnedSliceSentinel(a, 0));
    }
    return out.toOwnedSlice(a);
}

/// wtokenjoin: the words separated by spaces, those with blanks quoted.
pub fn tokenJoin(a: std.mem.Allocator, words: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (words, 0..) |w, i| {
        if (i > 0) try out.append(a, ' ');
        if (std.mem.indexOfAny(u8, w, " \t") != null) {
            try out.append(a, '"');
            try out.appendSlice(a, w);
            try out.append(a, '"');
        } else try out.appendSlice(a, w);
    }
    return out.toOwnedSlice(a);
}

/// wSessionRestoreLastWorkspace.
fn restoreLastWorkspace(s: *Server) void {
    const st = session_state orelse return;
    const name = getString(st, "Workspace") orelse return;
    var w: i32 = -1;
    if (scanInt(name)) |n| {
        w = n -| 1;
    } else {
        var i: u32 = 0;
        while (i < s.workspaces.count()) : (i += 1) if (std.mem.eql(u8, s.workspaces.name(i), name)) {
            w = @intCast(i);
            break;
        };
    }
    if (w >= 0 and w < s.workspaces.count() and w != s.workspaces.current) s.workspaces.switchTo(@intCast(w));
}

/// execInitScript and ExecExitScript: `name` on
/// "<user config>:<pkgdatadir>",
/// run with /bin/sh. The exit script has a time limit; the autostart
/// script runs alongside, since the compositor must answer the clients
/// it starts.
fn execScript(s: *Server, name: []const u8, wait: bool) void {
    const env = s.opts.env;
    const home = gnustep_paths.homeDir(env);
    const config_dir = xdg_paths.userDir(gpa, env, home, .config) catch return;
    defer gpa.free(config_dir);
    const paths = std.fmt.allocPrint(gpa, "{s}:{s}", .{ config_dir, pkgdatadir(env) }) catch return;
    defer gpa.free(paths);
    const file = dock.findFile(.{ .attributes = null, .icon_path = paths, .env = env, .home = home }, name) orelse return;
    defer gpa.free(file);
    if (!child.shell(file, if (wait) .wait else .detach))
        log.err("{s}:could not execute {s} script", .{ file, if (wait) "exit" else "initialization" });
}

/// The installed data directory, or $WAYSTEP_PKGDATADIR.
pub fn pkgdatadir(env: *const std.process.Environ.Map) []const u8 {
    return env.get("WAYSTEP_PKGDATADIR") orelse build_options.pkgdatadir;
}

/// The installed global defaults, or $WAYSTEP_PKGCONFDIR.
pub fn pkgconfdir(env: *const std.process.Environ.Map) []const u8 {
    return env.get("WAYSTEP_PKGCONFDIR") orelse build_options.pkgconfdir;
}

// ---- saving ----

/// GetCommandForWindow: the client's command line from /proc.
fn commandFor(a: std.mem.Allocator, v: *View) ?[]u8 {
    const pid = clientPid(v);
    if (pid <= 0) return null;
    var buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/proc/{d}/cmdline", .{pid}, 0) catch return null;
    const fd = c.open(path.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var data: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n <= 0) break;
        data.appendSlice(a, chunk[0..@intCast(n)]) catch return null;
    }
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, data.items, "\x00"), 0);
    while (it.next()) |w| words.append(a, w) catch return null;
    if (words.items.len == 0 or words.items[0].len == 0) return null;
    return tokenJoin(a, words.items) catch null;
}

fn putString(dict: *PropList, key: []const u8, value: []const u8) !void {
    const v = try PropList.createString(gpa, value);
    defer v.release();
    try dict.putStr(key, v);
}

/// makeWindowState.
fn windowStateOf(a: std.mem.Allocator, s: *Server, v: *View) !?*PropList {
    const command = commandFor(a, v) orelse return null;
    const inst, const class = instanceClass(v);
    const d = try PropList.createDictionary(gpa);
    errdefer d.release();
    const name = if (inst != null and class != null)
        try std.fmt.allocPrint(a, "{s}.{s}", .{ inst.?, class.? })
    else if (inst) |i| i else if (class) |cl| try std.fmt.allocPrint(a, ".{s}", .{cl}) else ".";
    try putString(d, "Name", name);
    try putString(d, "Command", command);
    try putString(d, "Workspace", s.workspaces.name(s.workspaces.current));
    try putString(d, "Shaded", if (v.shaded) "Yes" else "No");
    try putString(d, "Miniaturized", if (v.iconic.miniaturized) "Yes" else "No");
    try putString(d, "Maximized", try std.fmt.allocPrint(a, "0x{X:0>4}", .{v.max.maximized}));
    try putString(d, "Hidden", if (Icons.appHidden(v)) "Yes" else "No");
    try putString(d, "ShortcutMask", try std.fmt.allocPrint(a, "{d}", .{s.shortcuts.mask(v)}));
    try putString(d, "Geometry", try std.fmt.allocPrint(a, "{d}x{d}+{d}+{d}", .{ v.client_w, v.client_h, v.frame_x, v.frame_y }));
    if (s.icons.sessionDockName(v)) |in_dock| try putString(d, "Dock", in_dock);
    return d;
}

/// wSessionSaveState: one entry per application (client), newest focus
/// first, and the current workspace.
fn saveSession(s: *Server, st: *PropList) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try PropList.createArray(gpa);
    defer list.release();
    var seen: std.ArrayList(i64) = .empty;
    var i = s.views.items.len;
    while (i > 0) {
        i -= 1;
        const v = s.views.items[i];
        if (v.transientOwner() != null) continue;
        const app = appKey(v);
        if (app != 0 and std.mem.indexOfScalar(i64, seen.items, app) != null) continue;
        const info = try windowStateOf(a, s, v) orelse continue;
        defer info.release();
        try list.append(info);
        try seen.append(a, app);
    }
    st.removeStr("Applications");
    try st.putStr("Applications", list);
    try putString(st, "Workspace", s.workspaces.name(s.workspaces.current));
}

/// The root menu's SAVE_SESSION (saveSessionCommand): the session goes
/// into State now, as it would at exit with SaveSessionOnExit.
pub fn saveSessionCommand(s: *Server) void {
    if (!s.ui.prefs.save_session_on_exit) {
        if (session_state == null) session_state = PropList.createDictionary(gpa) catch return;
        saveSession(s, session_state.?) catch |e| log.err("cannot save the session: {t}", .{e});
    }
    saveState(s);
}

/// The root menu's CLEAR_SESSION (clearSessionCommand and
/// wSessionClearState): forgets the saved applications and workspace.
/// With SaveSessionOnExit, saving the state puts the current ones back.
pub fn clearSessionCommand(s: *Server) void {
    if (session_state) |st| {
        st.removeStr("Applications");
        st.removeStr("Workspace");
    }
    saveState(s);
}

/// wScreenSaveState: writes State, keeping the keys of the parts that
/// are switched off, and the saved session unless SaveSessionOnExit.
pub fn saveState(s: *Server) void {
    if (flags.no_updates) return;
    saveStateTo(s) catch |e| log.err("cannot save the session state: {t}", .{e});
}

fn saveStateTo(s: *Server) !void {
    const old = session_state;
    defer if (old) |o| o.release();
    const st = try PropList.createDictionary(gpa);
    session_state = st;
    proplist.setCaseSensitive(true);
    defer proplist.setCaseSensitive(false);
    try s.icons.putState(old, st);
    if (s.ui.prefs.save_session_on_exit) {
        try saveSession(s, st);
    } else if (old) |o| {
        inline for (.{ "Applications", "Workspace" }) |key| {
            if (o.getStr(key)) |v| try st.putStr(key, v);
        }
    }
    const path = try statePath(s);
    defer gpa.free(path);
    const dir = std.fs.path.dirname(path) orelse return error.BadPath;
    var cwd = std.Io.Dir.cwd();
    cwd.createDirPath(s.opts.io, dir) catch {};
    try st.writeToFile(s.opts.io, cwd, path);
}

// ---- signals ----

/// handleExitSig: SIGTERM, SIGINT and SIGHUP exit as the Exit command
/// does, SIGUSR1 restarts and SIGUSR2 reads the defaults again.
fn installSignals(s: *Server) void {
    for ([_]c_int{ c.SIGTERM, c.SIGINT, c.SIGHUP, c.SIGUSR1, c.SIGUSR2 }) |sig|
        _ = c.wl_event_loop_add_signal(s.loop, sig, onSignal, s);
}

fn onSignal(sig: c_int, data: ?*anyopaque) callconv(.c) c_int {
    const s: *Server = @ptrCast(@alignCast(data));
    if (sig == c.SIGUSR1) {
        log.warn("got signal {d} - restarting", .{sig});
        restart(s, null);
    } else if (sig == c.SIGUSR2) {
        log.warn("got signal {d} - rereading defaults", .{sig});
        settings_mod.apply(s, s.settings.checkDomains());
    } else {
        log.warn("got signal {d} - exiting...", .{sig});
        shutdown(s, .exit);
    }
    return 0;
}

// ---- shutdown and restart ----

pub const Mode = enum { exit, kill, logout, restart_preparation };

/// Shutdown: saves the state, then for the exit modes runs the exit
/// script and stops the compositor.
pub fn shutdown(s: *Server, mode: Mode) void {
    saveState(s);
    switch (mode) {
        .restart_preparation => {},
        .exit, .kill, .logout => {
            if (mode == .kill) {
                // wipeDesktop: every client is killed.
                for (s.views.items) |v| v.kill();
            }
            execScript(s, "exitscript", true);
            c.wl_display_terminate(s.display);
        },
    }
}

/// Restart: Shutdown(WSRestartPreparationMode), then exec `manager` or,
/// without one, waystep again with the same arguments and --for-real=.
pub fn restart(s: *Server, manager: ?[]const u8) void {
    shutdown(s, .restart_preparation);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // What WayStep set for its clients goes back to how it started: with
    // its own, now closed, display in WAYLAND_DISPLAY or DISPLAY, wlroots
    // would nest in it and fail instead of taking the screen again.
    for ([_][:0]const u8{ "WAYLAND_DISPLAY", "DISPLAY", "WAYSTEP_SOCKET" }) |name| {
        if (s.opts.env.get(name)) |v| {
            const z = a.dupeSentinel(u8, v, 0) catch continue;
            _ = c.setenv(name, z.ptr, 1);
        } else _ = c.unsetenv(name);
    }
    if (manager) |m| if (m.len > 0) {
        if (execv(a, std.mem.tokenizeScalar(u8, m, ' '))) {} else |_| log.err("could not exec {s}", .{m});
    };
    var args: std.ArrayList([]const u8) = .empty;
    for (arguments) |x| {
        if (std.mem.startsWith(u8, x, "--for-real")) continue;
        args.append(a, x) catch return;
    }
    args.append(a, "--for-real=") catch return;
    var words = SliceIter{ .items = args.items };
    execv(a, &words) catch {};
    log.err("failed to restart WayStep.", .{});
    std.process.exit(7);
}

const SliceIter = struct {
    items: []const []const u8,
    i: usize = 0,
    fn next(it: *SliceIter) ?[]const u8 {
        if (it.i >= it.items.len) return null;
        defer it.i += 1;
        return it.items[it.i];
    }
};

fn execv(a: std.mem.Allocator, words: anytype) !void {
    var argv: std.ArrayList(?[*:0]const u8) = .empty;
    var it = words;
    while (it.next()) |w| try argv.append(a, (try a.dupeSentinel(u8, w, 0)).ptr);
    if (argv.items.len == 0) return error.Empty;
    try argv.append(a, null);
    _ = c.execvp(argv.items[0].?, @ptrCast(argv.items.ptr));
    return error.ExecFailed;
}

test "tokenSplit and tokenJoin" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const words = try tokenSplit(arena.allocator(), " xterm -title \"my term\" 'a b'\\ c ");
    try std.testing.expectEqual(4, words.len);
    try std.testing.expectEqualStrings("xterm", words[0]);
    try std.testing.expectEqualStrings("-title", words[1]);
    try std.testing.expectEqualStrings("my term", words[2]);
    try std.testing.expectEqualStrings("a b c", words[3]);
    const joined = try tokenJoin(arena.allocator(), &.{ "xterm", "-title", "my term" });
    try std.testing.expectEqualStrings("xterm -title \"my term\"", joined);
}

test "window names and numbers" {
    const n = parseWindowName("xterm.XTerm");
    try std.testing.expectEqualStrings("xterm", n[0].?);
    try std.testing.expectEqualStrings("XTerm", n[1].?);
    const m = parseWindowName("a.b.C");
    try std.testing.expectEqualStrings("a.b", m[0].?);
    try std.testing.expectEqual(null, parseWindowName(".C")[0]);
    try std.testing.expectEqual(16, scanInt("0x10"));
    try std.testing.expectEqual(8, scanInt("010"));
    try std.testing.expectEqual(null, scanInt("Main"));
    try std.testing.expectEqual([4]i32{ 300, 200, 10, -5 }, parseGeometry("300x200+10+-5").?);
}

test "unsafe saved geometry falls back to normal placement" {
    for ([_][]const u8{ "800x2147483647+0+0", "32768x600+0+0", "0x600+0+0", "800x600+-2147483648+0", "800x600+0+2147483647" }) |g|
        try std.testing.expectEqual(null, parseGeometry(g));
    try std.testing.expectEqual([4]i32{ 32767, 600, -1048576, 0 }, parseGeometry("32767x600+-1048576+0").?);
}
