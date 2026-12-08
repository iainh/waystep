//! check_defaults and `wmaker.inst --batch`: the first start sets up the
//! user's GNUstep directory from the installed defaults and data. The
//! script's quirks are kept: copy() writes only the file named
//! WindowMaker (with ~/GNUstep replaced) unless WMAKER_USER_ROOT is set,
//! so the other defaults and the menus are left out.

const std = @import("std");
const c = @import("c");
const gnustep_paths = @import("config/gnustep_paths.zig");
const session = @import("session.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.wmaker_inst);
const Env = std.process.Environ.Map;

/// check_defaults: runs the installation when the user's WindowMaker
/// defaults cannot be read.
pub fn checkDefaults(env: *const Env) void {
    const home = gnustep_paths.homeDir(env);
    const path = gnustep_paths.defaultsPathForDomain(gpa, env, home, "WindowMaker") catch return;
    defer gpa.free(path);
    const z = gpa.dupeSentinel(u8, path, 0) catch return;
    defer gpa.free(z);
    if (c.access(z.ptr, c.R_OK) == 0) return;
    log.warn("could not find user GNUstep directory ({s}).", .{path});
    if (install(env)) {
        log.warn("{s} directory created with default configuration.", .{path});
    } else |_| {
        log.warn("There was an error while creating GNUstep directory, please make sure you have installed Window Maker correctly and run wmaker.inst", .{});
    }
}

fn isDir(path: []const u8) bool {
    const z = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(z);
    var st: c.struct_stat = undefined;
    return c.stat(z.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

fn exists(path: []const u8) bool {
    const z = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(z);
    return c.access(z.ptr, c.F_OK) == 0;
}

/// make_dir: mkdir, then chmod +rwx.
fn makeDir(path: []const u8) !void {
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    if (c.mkdir(z.ptr, 0o777) != 0) return error.MkdirFailed;
    addMode(z, 0o777);
}

/// chmod +MODE: the bits added, less the umask.
fn addMode(path: [:0]const u8, bits: c.mode_t) void {
    var st: c.struct_stat = undefined;
    if (c.stat(path.ptr, &st) != 0) return;
    const mask = c.umask(0);
    _ = c.umask(mask);
    _ = c.chmod(path.ptr, (st.st_mode & 0o7777) | (bits & ~mask));
}

fn ensureDir(path: []const u8) !void {
    if (!isDir(path)) try makeDir(path);
}

fn join(a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(a, parts);
}

fn readFile(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const z = try a.dupeSentinel(u8, path, 0);
    const fd = c.open(z.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(a, buf[0..@intCast(n)]);
    }
    return out.toOwnedSlice(a);
}

fn writeFile(path: []const u8, data: []const u8, mode: c.mode_t) !void {
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    const fd = c.open(z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, mode);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var rest = data;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

fn unlink(path: []const u8) void {
    const z = gpa.dupeSentinel(u8, path, 0) catch return;
    defer gpa.free(z);
    _ = c.unlink(z.ptr);
}

/// copy(): removes the target, then writes it with sed's replacement:
/// ~/GNUstep for the file named WindowMaker, $HOME/GNUstep for the others
/// only when WMAKER_USER_ROOT is set.
fn copy(a: std.mem.Allocator, source: []const u8, target: []const u8, gsdir: []const u8, user_root: bool) !void {
    unlink(target);
    const file = std.fs.path.basename(source);
    const pattern: []const u8 = if (std.mem.eql(u8, file, "WindowMaker"))
        "~/GNUstep"
    else if (user_root) "$HOME/GNUstep" else return;
    const data = try readFile(a, source);
    const out = try std.mem.replaceOwned(u8, a, data, pattern, gsdir);
    try writeFile(target, out, 0o666);
}

/// cp: the source's permissions less the umask.
fn cp(a: std.mem.Allocator, source: []const u8, target: []const u8) !void {
    const data = try readFile(a, source);
    const z = try a.dupeSentinel(u8, source, 0);
    var st: c.struct_stat = undefined;
    const mode: c.mode_t = if (c.stat(z.ptr, &st) == 0) st.st_mode & 0o777 else 0o644;
    try writeFile(target, data, mode);
}

/// The names in `dir`, sorted as ls sorts them in the C locale.
fn list(a: std.mem.Allocator, dir: []const u8) ![][]const u8 {
    const z = try a.dupeSentinel(u8, dir, 0);
    const d = c.opendir(z.ptr) orelse return error.OpenFailed;
    defer _ = c.closedir(d);
    var out: std.ArrayList([]const u8) = .empty;
    while (c.readdir(d)) |e| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.*.d_name)), 0);
        if (name[0] == '.') continue;
        try out.append(a, try a.dupe(u8, name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.toOwnedSlice(a);
}

/// `ls menu menu.* plmenu plmenu.?? wmmacros`.
fn isMenuFile(name: []const u8) bool {
    if (std.mem.eql(u8, name, "menu") or std.mem.eql(u8, name, "plmenu") or std.mem.eql(u8, name, "wmmacros")) return true;
    if (std.mem.startsWith(u8, name, "menu.")) return true;
    return std.mem.startsWith(u8, name, "plmenu.") and name.len == "plmenu.".len + 2;
}

/// GenerateMenu: wmgenmenu's output becomes WMRootMenu, when wmgenmenu is
/// on PATH.
fn generateMenu(a: std.mem.Allocator, env: *const Env, target: []const u8) void {
    const path = env.get("PATH") orelse return;
    var it = std.mem.tokenizeScalar(u8, path, ':');
    while (it.next()) |dir| {
        const prog = join(a, &.{ dir, "wmgenmenu" }) catch return;
        const z = a.dupeSentinel(u8, prog, 0) catch return;
        if (c.access(z.ptr, c.X_OK) != 0) continue;
        const cmd = std.fmt.allocPrintSentinel(a, "'{s}' > '{s}'", .{ prog, target }, 0) catch return;
        // check_defaults runs before SIGCHLD is ignored, so system()
        // can wait.
        if (c.system(cmd.ptr) != 0) log.warn("wmgenmenu failed", .{});
        return;
    }
}

/// wmaker.inst --batch.
pub fn install(env: *const Env) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const global_dir = session.pkgdatadir(env);
    const global_def_dir = session.pkgconfdir(env);
    log.info("Installing WindowMaker 0.96.0 for current user...", .{});
    if (!isDir(global_dir)) {
        log.err("Could not find global data files", .{});
        return error.NoGlobalData;
    }
    if (!isDir(global_def_dir)) {
        log.err("Could not find global configurations files", .{});
        return error.NoGlobalDefaults;
    }
    const home = env.get("HOME") orelse "";
    if (!isDir(home)) {
        log.err("Could not find user directory {s}", .{home});
        return error.NoHome;
    }
    const user_root = env.get("WMAKER_USER_ROOT");
    const gsdir: []const u8 = if (user_root) |r| r else try join(a, &.{ home, "GNUstep" });
    if (!isDir(gsdir)) {
        if (user_root != null) {
            // mkdir -p.
            var i: usize = 1;
            while (i <= gsdir.len) : (i += 1) {
                if (i == gsdir.len or gsdir[i] == '/') {
                    if (!isDir(gsdir[0..i])) makeDir(gsdir[0..i]) catch {};
                }
            }
            if (!isDir(gsdir)) return error.NoUserRoot;
        } else try makeDir(gsdir);
    }
    const defaults = try join(a, &.{ gsdir, "Defaults" });
    try ensureDir(defaults);

    log.info("Copying defaults database...", .{});
    for (try list(a, global_def_dir)) |name| {
        const src = try join(a, &.{ global_def_dir, name });
        if (isDir(src)) continue;
        try copy(a, src, try join(a, &.{ defaults, name }), gsdir, user_root != null);
    }
    generateMenu(a, env, try join(a, &.{ defaults, "WMRootMenu" }));

    const lib = try join(a, &.{ gsdir, "Library" });
    try ensureDir(lib);
    try ensureDir(try join(a, &.{ lib, "Icons" }));
    const wm = try join(a, &.{ lib, "WindowMaker" });
    try ensureDir(wm);
    for ([_][]const u8{ "Styles", "Themes", "Backgrounds", "IconSets", "Pixmaps", "CachedPixmaps", "WPrefs" }) |sub|
        try ensureDir(try join(a, &.{ wm, sub }));

    for (try list(a, global_dir)) |name| {
        if (!isMenuFile(name)) continue;
        try copy(a, try join(a, &.{ global_dir, name }), try join(a, &.{ wm, name }), gsdir, user_root != null);
    }
    try cp(a, try join(a, &.{ global_dir, "README.themes" }), try join(a, &.{ wm, "README.themes" }));
    try cp(a, try join(a, &.{ global_dir, "README" }), try join(a, &.{ wm, "README" }));
    inline for (.{ .{ "autostart", "autostart.sh" }, .{ "exitscript", "exitscript.sh" } }) |s| {
        const target = try a.dupeSentinel(u8, try join(a, &.{ wm, s[0] }), 0);
        if (!exists(target)) try cp(a, try join(a, &.{ global_dir, s[1] }), target);
        addMode(target, 0o555);
    }
    log.info("Installation Finished", .{});
}

test "the batch installation sets up a GNUstep directory as wmaker.inst does" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const root = buf[0..n];
    // A small installation: global data and defaults.
    try tmp.dir.createDirPath(io, "share");
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/WindowMaker", .data = "{ IconPath = (\"~/GNUstep/Library/Icons\"); }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/WMState", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "share/menu", .data = "menu\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "share/README", .data = "r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "share/README.themes", .data = "t\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "share/autostart.sh", .data = "#!/bin/sh\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "share/exitscript.sh", .data = "#!/bin/sh\n" });

    var env: Env = .init(gpa);
    defer env.deinit();
    const home = try std.fs.path.join(gpa, &.{ root, "home" });
    defer gpa.free(home);
    const share = try std.fs.path.join(gpa, &.{ root, "share" });
    defer gpa.free(share);
    const etc = try std.fs.path.join(gpa, &.{ root, "etc" });
    defer gpa.free(etc);
    try env.put("HOME", home);
    try env.put("WAYSTEP_PKGDATADIR", share);
    try env.put("WAYSTEP_PKGCONFDIR", etc);
    try install(&env);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const wmdefaults = try readFile(a, try std.fs.path.join(a, &.{ home, "GNUstep/Defaults/WindowMaker" }));
    const expected = try std.fmt.allocPrint(a, "{{ IconPath = (\"{s}/GNUstep/Library/Icons\"); }}\n", .{home});
    try std.testing.expectEqualStrings(expected, wmdefaults);
    // copy() leaves out every other file without WMAKER_USER_ROOT.
    try std.testing.expect(!exists(try std.fs.path.join(a, &.{ home, "GNUstep/Defaults/WMState" })));
    try std.testing.expect(!exists(try std.fs.path.join(a, &.{ home, "GNUstep/Library/WindowMaker/menu" })));
    try std.testing.expect(isDir(try std.fs.path.join(a, &.{ home, "GNUstep/Library/WindowMaker/CachedPixmaps" })));
    try std.testing.expect(isDir(try std.fs.path.join(a, &.{ home, "GNUstep/Library/Icons" })));
    try std.testing.expectEqualStrings("r\n", try readFile(a, try std.fs.path.join(a, &.{ home, "GNUstep/Library/WindowMaker/README" })));
    const auto = try a.dupeSentinel(u8, try std.fs.path.join(a, &.{ home, "GNUstep/Library/WindowMaker/autostart" }), 0);
    try std.testing.expect(c.access(auto.ptr, c.X_OK) == 0);
}
