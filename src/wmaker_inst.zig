//! The first start: sets up the user's XDG directories (xdg_paths.zig).
//!
//! When waystep's configuration directory does not exist yet and the
//! Window Maker user directory (~/GNUstep, or $WMAKER_USER_ROOT or
//! $GNUSTEP_USER_ROOT) has Window Maker's files, they are copied into the
//! XDG directories, with the paths inside them that point into ~/GNUstep
//! changed to the new places. The GNUstep directory is only read, and
//! after the first start it is never read again.
//!
//! Then, as check_defaults and `wmaker.inst --batch` do, a missing
//! WindowMaker domain is set up from the installed defaults, with the
//! autostart and exitscript scripts and the directories users keep their
//! icons, pixmaps, themes and styles in. Nothing that exists is replaced.

const std = @import("std");
const c = @import("c");
const gnustep_paths = @import("config/gnustep_paths.zig");
const xdg_paths = @import("config/xdg_paths.zig");
const session = @import("session.zig");

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.first_start);
const Env = std.process.Environ.Map;
const Allocator = std.mem.Allocator;

/// The user's XDG directories for waystep.
const Dirs = struct {
    config: []const u8,
    state: []const u8,
    cache: []const u8,
    data: []const u8,

    fn init(a: Allocator, env: *const Env, home: []const u8) !Dirs {
        return .{
            .config = try xdg_paths.userDir(a, env, home, .config),
            .state = try xdg_paths.userDir(a, env, home, .state),
            .cache = try xdg_paths.userDir(a, env, home, .cache),
            .data = try xdg_paths.userDir(a, env, home, .data),
        };
    }
};

/// The data directories users keep their own files in.
const data_subdirs = [_][]const u8{ "Icons", "Pixmaps", "Backgrounds", "Themes", "Styles", "IconSets" };

/// check_defaults: imports ~/GNUstep when the configuration directory is
/// new, then installs the defaults when the user's Settings domain cannot
/// be read.
pub fn checkDefaults(env: *const Env) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const home = gnustep_paths.homeDir(env);
    const dirs = Dirs.init(a, env, home) catch return;
    if (!isDir(dirs.config)) {
        const root = gnustep_paths.userGnustepPath(a, env, home) catch return;
        if (hasWindowMaker(a, root)) importGnustep(a, env, home, root, dirs) catch |e|
            log.err("importing {s} failed: {t}", .{ root, e });
    }
    const path = join(a, &.{ dirs.config, "Settings" }) catch return;
    if (readable(path)) return;
    log.warn("could not find the user configuration ({s}).", .{path});
    if (install(env)) {
        log.warn("{s} created with the default configuration.", .{dirs.config});
    } else |_| {
        log.warn("There was an error while creating {s}, please make sure WayStep is installed correctly", .{dirs.config});
    }
}

/// Whether `root` holds Window Maker's defaults or library.
fn hasWindowMaker(a: Allocator, root: []const u8) bool {
    const def = join(a, &.{ root, "Defaults/WindowMaker" }) catch return false;
    const lib = join(a, &.{ root, "Library/WindowMaker" }) catch return false;
    return exists(def) or isDir(lib);
}

// ---- files ----

fn z(a: Allocator, path: []const u8) ![:0]u8 {
    return a.dupeSentinel(u8, path, 0);
}

fn statOf(path: []const u8, follow: bool) ?c.struct_stat {
    const p = gpa.dupeSentinel(u8, path, 0) catch return null;
    defer gpa.free(p);
    var st: c.struct_stat = undefined;
    const rc = if (follow) c.stat(p.ptr, &st) else c.lstat(p.ptr, &st);
    return if (rc == 0) st else null;
}

fn isDir(path: []const u8) bool {
    const st = statOf(path, true) orelse return false;
    return (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

fn exists(path: []const u8) bool {
    return statOf(path, false) != null;
}

fn readable(path: []const u8) bool {
    const p = gpa.dupeSentinel(u8, path, 0) catch return false;
    defer gpa.free(p);
    return c.access(p.ptr, c.R_OK) == 0;
}

/// mkdir -p, with mode 0700 for the directories it creates, as the XDG
/// specification asks.
fn makeDirs(path: []const u8) !void {
    if (isDir(path)) return;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const part = path[0..i];
        if (isDir(part)) continue;
        const p = try gpa.dupeSentinel(u8, part, 0);
        defer gpa.free(p);
        if (c.mkdir(p.ptr, 0o700) != 0 and !isDir(part)) return error.MkdirFailed;
    }
}

/// chmod +MODE: the bits added, less the umask.
fn addMode(path: [:0]const u8, bits: c.mode_t) void {
    var st: c.struct_stat = undefined;
    if (c.stat(path.ptr, &st) != 0) return;
    const mask = c.umask(0);
    _ = c.umask(mask);
    _ = c.chmod(path.ptr, (st.st_mode & 0o7777) | (bits & ~mask));
}

fn join(a: Allocator, parts: []const []const u8) ![]u8 {
    return std.fs.path.join(a, parts);
}

fn readFile(a: Allocator, path: []const u8) ![]u8 {
    const p = try z(a, path);
    defer a.free(p);
    const fd = c.open(p.ptr, c.O_RDONLY | c.O_CLOEXEC);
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

/// Writes a new file; an existing one is left alone.
fn writeNewFile(path: []const u8, data: []const u8, mode: c.mode_t) !void {
    const p = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(p);
    const fd = c.open(p.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, mode);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var rest = data;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return error.WriteFailed;
        rest = rest[@intCast(n)..];
    }
}

/// The names in `dir` but "." and "..", sorted.
fn list(a: Allocator, dir: []const u8) ![][]const u8 {
    const p = try z(a, dir);
    const d = c.opendir(p.ptr) orelse return error.OpenFailed;
    defer _ = c.closedir(d);
    var out: std.ArrayList([]const u8) = .empty;
    while (c.readdir(d)) |e| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&e.*.d_name)), 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        try out.append(a, try a.dupe(u8, name));
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return out.toOwnedSlice(a);
}

// ---- importing ~/GNUstep ----

/// Changes paths that point into the GNUstep directory, in any of the ways
/// Window Maker's files write them, to where the files were imported.
const Rewriter = struct {
    /// The ways the GNUstep directory is written, longest first.
    roots: []const []const u8,
    rules: []const Rule,
    /// How many paths into GNUstep no rule covers; they are kept.
    kept: usize = 0,

    const Rule = struct { suffix: []const u8, target: []const u8 };

    fn init(a: Allocator, env: *const Env, home: []const u8, root: []const u8, dirs: Dirs) !Rewriter {
        var roots: std.ArrayList([]const u8) = .empty;
        for ([_][]const u8{ "~/GNUstep", "$HOME/GNUstep", "$(HOME)/GNUstep", "${HOME}/GNUstep", "#usergnusteppath#" }) |r|
            try roots.append(a, r);
        try roots.append(a, try join(a, &.{ home, "GNUstep" }));
        try roots.append(a, root);
        for ([_][]const u8{ "WMAKER_USER_ROOT", "GNUSTEP_USER_ROOT" }) |name| if (env.get(name)) |v| if (v.len > 0) try roots.append(a, v);
        std.mem.sort([]const u8, roots.items, {}, struct {
            fn longer(_: void, x: []const u8, y: []const u8) bool {
                return x.len > y.len;
            }
        }.longer);
        const d = dirs;
        var rules: std.ArrayList(Rule) = .empty;
        try rules.appendSlice(a, &.{
            .{ .suffix = "/Library/WindowMaker/CachedPixmaps", .target = try join(a, &.{ d.cache, "CachedPixmaps" }) },
            .{ .suffix = "/Library/WindowMaker/Pixmaps", .target = try join(a, &.{ d.data, "Pixmaps" }) },
            .{ .suffix = "/Library/WindowMaker/Backgrounds", .target = try join(a, &.{ d.data, "Backgrounds" }) },
            .{ .suffix = "/Library/WindowMaker/Themes", .target = try join(a, &.{ d.data, "Themes" }) },
            .{ .suffix = "/Library/WindowMaker/Styles", .target = try join(a, &.{ d.data, "Styles" }) },
            .{ .suffix = "/Library/WindowMaker/IconSets", .target = try join(a, &.{ d.data, "IconSets" }) },
            .{ .suffix = "/Library/WindowMaker", .target = d.config },
            .{ .suffix = "/Library/Icons", .target = try join(a, &.{ d.data, "Icons" }) },
        });
        for (xdg_paths.renamed_domains) |r| try rules.append(a, .{
            .suffix = try join(a, &.{ "/Defaults", r.old }),
            .target = try xdg_paths.userDefaultsPath(a, env, home, r.new),
        });
        try rules.appendSlice(a, &.{
            .{ .suffix = "/Defaults", .target = d.config },
            .{ .suffix = "/.AppInfo/WindowMaker", .target = d.state },
        });
        return .{ .roots = roots.items, .rules = rules.items };
    }

    fn nameChar(ch: u8) bool {
        return std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.';
    }

    /// The replacement for the path at the start of `rest`, and how much
    /// of `rest` it replaces.
    fn match(r: *Rewriter, rest: []const u8) ?struct { []const u8, usize } {
        for (r.roots) |root| {
            if (!std.mem.startsWith(u8, rest, root)) continue;
            const after = rest[root.len..];
            if (after.len > 0 and nameChar(after[0])) continue;
            for (r.rules) |rule| {
                if (!std.mem.startsWith(u8, after, rule.suffix)) continue;
                if (after.len > rule.suffix.len and nameChar(after[rule.suffix.len])) continue;
                return .{ rule.target, root.len + rule.suffix.len };
            }
            r.kept += 1;
            return null;
        }
        return null;
    }

    fn rewrite(r: *Rewriter, a: Allocator, text: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        var i: usize = 0;
        while (i < text.len) {
            const starts = i == 0 or !(nameChar(text[i - 1]) or text[i - 1] == '/');
            if (starts) if (r.match(text[i..])) |m| {
                try out.appendSlice(a, m[0]);
                i += m[1];
                continue;
            };
            try out.append(a, text[i]);
            i += 1;
        }
        return out.toOwnedSlice(a);
    }
};

const Counts = struct { files: usize = 0, skipped: usize = 0 };

/// Copies `src` (a file, symbolic link or directory) to `dst`, rewriting
/// the paths in text files and link targets. Nothing at `dst` is
/// replaced.
fn copyTree(rw: *Rewriter, src: []const u8, dst: []const u8, depth: u8, n: *Counts) anyerror!void {
    const st = statOf(src, false) orelse return;
    const kind = st.st_mode & c.S_IFMT;
    if (kind != c.S_IFDIR and exists(dst)) {
        n.skipped += 1;
        return;
    }
    switch (kind) {
        c.S_IFDIR => {
            if (depth == 0) return;
            try makeDirs(dst);
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            // One file that cannot be copied does not stop the rest.
            for (try list(a, src)) |name| {
                const from = try join(a, &.{ src, name });
                copyTree(rw, from, try join(a, &.{ dst, name }), depth - 1, n) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => log.warn("could not import {s}: {t}", .{ from, e }),
                };
            }
        },
        c.S_IFLNK => {
            var buf: [std.posix.PATH_MAX]u8 = undefined;
            const s = try gpa.dupeSentinel(u8, src, 0);
            defer gpa.free(s);
            const len = c.readlink(s.ptr, &buf, buf.len);
            if (len < 0) return error.ReadlinkFailed;
            const target = try rw.rewrite(gpa, buf[0..@intCast(len)]);
            defer gpa.free(target);
            const t = try gpa.dupeSentinel(u8, target, 0);
            defer gpa.free(t);
            const d = try gpa.dupeSentinel(u8, dst, 0);
            defer gpa.free(d);
            if (c.symlink(t.ptr, d.ptr) != 0) return error.SymlinkFailed;
            n.files += 1;
        },
        c.S_IFREG => {
            const data = try readFile(gpa, src);
            defer gpa.free(data);
            const text = std.mem.indexOfScalar(u8, data[0..@min(data.len, 8192)], 0) == null;
            const out = if (text) try rw.rewrite(gpa, data) else data;
            defer if (text) gpa.free(out);
            try writeNewFile(dst, out, st.st_mode & 0o777);
            n.files += 1;
        },
        else => {},
    }
}

/// Copies one item and logs it.
fn importItem(rw: *Rewriter, src: []const u8, dst: []const u8) void {
    if (!exists(src)) return;
    var n: Counts = .{};
    if (std.fs.path.dirname(dst)) |dir| makeDirs(dir) catch {};
    copyTree(rw, src, dst, 32, &n) catch |e| {
        log.err("could not import {s} to {s}: {t}", .{ src, dst, e });
        return;
    };
    if (isDir(src)) {
        log.info("imported {s} to {s} ({d} files)", .{ src, dst, n.files });
    } else if (n.files > 0) log.info("imported {s} to {s}", .{ src, dst });
    if (n.skipped > 0) log.info("kept {d} files that were already in {s}", .{ n.skipped, dst });
}

/// The Library/WindowMaker directories imported to the data directory.
const imported_data = [_][]const u8{ "Pixmaps", "Backgrounds", "Themes", "Styles", "IconSets" };

/// Copies Window Maker's files from `root` into the XDG directories.
fn importGnustep(a: Allocator, env: *const Env, home: []const u8, root: []const u8, dirs: Dirs) !void {
    log.info("importing the Window Maker configuration from {s} (it is left unchanged)", .{root});
    try makeDirs(dirs.config);
    var rw = try Rewriter.init(a, env, home, root, dirs);

    for (xdg_paths.renamed_domains) |r|
        importItem(&rw, try join(a, &.{ root, "Defaults", r.old }), try xdg_paths.userDefaultsPath(a, env, home, r.new));

    const lib = try join(a, &.{ root, "Library/WindowMaker" });
    if (isDir(lib)) for (try list(a, lib)) |name| {
        const src = try join(a, &.{ lib, name });
        if (isDir(src)) {
            const dst = for (imported_data) |d| {
                if (std.mem.eql(u8, name, d)) break try join(a, &.{ dirs.data, name });
            } else if (std.mem.eql(u8, name, "CachedPixmaps"))
                try join(a, &.{ dirs.cache, name })
            else {
                log.info("not imported: {s}", .{src});
                continue;
            };
            importItem(&rw, src, dst);
        } else if (std.mem.startsWith(u8, name, "README")) {
            continue;
        } else {
            // autostart, exitscript and menu files.
            importItem(&rw, src, try join(a, &.{ dirs.config, name }));
        }
    };
    importItem(&rw, try join(a, &.{ root, "Library/Icons" }), try join(a, &.{ dirs.data, "Icons" }));

    const history = try join(a, &.{ root, ".AppInfo/WindowMaker" });
    if (isDir(history)) for (try list(a, history)) |name| {
        if (!std.mem.startsWith(u8, name, "History")) continue;
        importItem(&rw, try join(a, &.{ history, name }), try join(a, &.{ dirs.state, name }));
    };
    if (rw.kept > 0) log.warn("{d} paths into {s} matched no new location and were kept as they are", .{ rw.kept, root });
}

// ---- installing the defaults ----

/// wmaker.inst --batch for the XDG directories: the directories, then the
/// installed WindowMaker domain and the autostart and exitscript scripts
/// where the user has none.
pub fn install(env: *const Env) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const global_dir = session.pkgdatadir(env);
    log.info("Installing the WayStep configuration for the current user...", .{});
    if (!isDir(global_dir)) {
        log.err("Could not find global data files", .{});
        return error.NoGlobalData;
    }
    const global_defaults = try xdg_paths.globalDefaultsPath(a, env, session.pkgconfdir(env), "Settings");
    if (!readable(global_defaults)) {
        log.err("Could not find global configurations files", .{});
        return error.NoGlobalDefaults;
    }
    const home = env.get("HOME") orelse "";
    if (!isDir(home)) {
        log.err("Could not find user directory {s}", .{home});
        return error.NoHome;
    }
    const dirs = try Dirs.init(a, env, home);
    try makeDirs(dirs.config);
    try makeDirs(dirs.state);
    try makeDirs(try join(a, &.{ dirs.cache, "CachedPixmaps" }));
    for (data_subdirs) |sub| try makeDirs(try join(a, &.{ dirs.data, sub }));

    log.info("Copying defaults database...", .{});
    const defaults = try join(a, &.{ dirs.config, "Settings" });
    if (!exists(defaults)) try writeNewFile(defaults, try readFile(a, global_defaults), 0o666);

    inline for (.{ .{ "autostart", "autostart.sh" }, .{ "exitscript", "exitscript.sh" } }) |s| {
        const target = try z(a, try join(a, &.{ dirs.config, s[0] }));
        if (!exists(target)) {
            const source = try join(a, &.{ global_dir, s[1] });
            const mode: c.mode_t = if (statOf(source, true)) |st| st.st_mode & 0o777 else 0o644;
            try writeNewFile(target, try readFile(a, source), mode);
            addMode(target, 0o555);
        }
    }
    log.info("Installation Finished", .{});
}

// ---- tests ----

const testing = std.testing;

/// Every file, link and directory under `dir` with its mode and contents,
/// to check that a directory is unchanged.
fn snapshot(a: Allocator, dir: []const u8, out: *std.ArrayList(u8)) !void {
    for (try list(a, dir)) |name| {
        const path = try join(a, &.{ dir, name });
        const st = statOf(path, false).?;
        try out.print(a, "{s} {o}\n", .{ path, st.st_mode });
        switch (st.st_mode & c.S_IFMT) {
            c.S_IFDIR => try snapshot(a, path, out),
            c.S_IFLNK => {
                var buf: [std.posix.PATH_MAX]u8 = undefined;
                const len = c.readlink((try z(a, path)).ptr, &buf, buf.len);
                try out.appendSlice(a, buf[0..@intCast(len)]);
            },
            else => try out.appendSlice(a, try readFile(a, path)),
        }
    }
}

/// A temporary prefix with the installed data and global defaults, and an
/// empty home, with the environment pointing at them.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: Env,
    root: []const u8,
    home: []const u8,

    fn init(f: *Fixture) !void {
        const io = testing.io;
        f.tmp = testing.tmpDir(.{});
        f.arena = .init(gpa);
        f.env = .init(gpa);
        const a = f.arena.allocator();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        f.root = try a.dupe(u8, buf[0..try f.tmp.dir.realPath(io, &buf)]);
        f.home = try join(a, &.{ f.root, "home" });
        for ([_][]const u8{ "share", "etc", "home" }) |d| try f.tmp.dir.createDirPath(io, d);
        try f.tmp.dir.writeFile(io, .{ .sub_path = "etc/Settings", .data = "{ IconPath = (\"~/pixmaps\"); }\n" });
        try f.tmp.dir.writeFile(io, .{ .sub_path = "share/autostart.sh", .data = "#!/bin/sh\n" });
        try f.tmp.dir.writeFile(io, .{ .sub_path = "share/exitscript.sh", .data = "#!/bin/sh\n" });
        try f.env.put("HOME", f.home);
        try f.env.put("WAYSTEP_PKGDATADIR", try join(a, &.{ f.root, "share" }));
        try f.env.put("WAYSTEP_PKGCONFDIR", try join(a, &.{ f.root, "etc" }));
        try f.env.put("XDG_CONFIG_DIRS", try join(a, &.{ f.root, "none" }));
    }

    fn deinit(f: *Fixture) void {
        f.env.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn path(f: *Fixture, sub: []const u8) []const u8 {
        return join(f.arena.allocator(), &.{ f.root, sub }) catch unreachable;
    }

    fn read(f: *Fixture, sub: []const u8) ![]const u8 {
        return readFile(f.arena.allocator(), f.path(sub));
    }

    fn put(f: *Fixture, sub: []const u8, data: []const u8) !void {
        const io = testing.io;
        if (std.fs.path.dirname(sub)) |d| try f.tmp.dir.createDirPath(io, d);
        try f.tmp.dir.writeFile(io, .{ .sub_path = sub, .data = data });
    }

    /// `text` with "@H@" replaced by the home directory.
    fn inHome(f: *Fixture, text: []const u8) ![]const u8 {
        return std.mem.replaceOwned(u8, f.arena.allocator(), text, "@H@", f.home);
    }
};

test "the first start without GNUstep installs the defaults into the XDG directories" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    checkDefaults(&f.env);

    try testing.expectEqualStrings("{ IconPath = (\"~/pixmaps\"); }\n", try f.read("home/.config/waystep/Settings"));
    const auto = try z(f.arena.allocator(), f.path("home/.config/waystep/autostart"));
    try testing.expect(c.access(auto.ptr, c.X_OK) == 0);
    try testing.expect(exists(f.path("home/.config/waystep/exitscript")));
    try testing.expect(isDir(f.path("home/.local/state/waystep")));
    try testing.expect(isDir(f.path("home/.cache/waystep/CachedPixmaps")));
    for (data_subdirs) |sub| try testing.expect(isDir(try join(f.arena.allocator(), &.{ f.path("home/.local/share/waystep"), sub })));
    try testing.expect(!exists(f.path("home/GNUstep")));

    // A later start keeps the user's file.
    try f.put("home/.config/waystep/Settings", "{}\n");
    checkDefaults(&f.env);
    try testing.expectEqualStrings("{}\n", try f.read("home/.config/waystep/Settings"));
}

test "the first start imports ~/GNUstep into the XDG directories and leaves it unchanged" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // The configuration directory follows XDG_CONFIG_HOME; the others
    // use their defaults.
    try f.env.put("XDG_CONFIG_HOME", f.path("cfg"));

    try f.put("home/GNUstep/Defaults/WindowMaker", try f.inHome(
        \\{ IconPath = ("~/GNUstep/Library/Icons", "$HOME/GNUstep/Library/WindowMaker/Pixmaps",
        \\    "@H@/GNUstep/Library/WindowMaker/CachedPixmaps", "~/GNUstepOther/x", "/usr/share/pixmaps");
        \\  PixmapPath = ("~/GNUstep/Library/WindowMaker/Backgrounds/"); }
        \\
    ));
    try f.put("home/GNUstep/Defaults/WMWindowAttributes",
        \\{ xterm.XTerm = {Icon = "~/GNUstep/Library/WindowMaker/CachedPixmaps/xterm.XTerm.xpm";};
        \\  Odd = {Icon = "~/GNUstep/Unknown/a.xpm";}; }
        \\
    );
    try f.put("home/GNUstep/Defaults/WMState", "{ Workspace = \"1\"; }\n");
    try f.put("home/GNUstep/Defaults/WMRootMenu",
        \\("Root", ("Themes", OPEN_MENU, "-noext $HOME/GNUstep/Library/WindowMaker/Themes WITH setstyle"),
        \\ ("Menu", OPEN_MENU, "#usergnusteppath#/Library/WindowMaker/menu"),
        \\ ("State", EXEC, "cat ~/GNUstep/Defaults/WMState ~/GNUstep/Defaults/WindowMakerX"))
        \\
    );
    try f.put("home/GNUstep/Defaults/OtherApp", "{}\n");
    try f.put("home/GNUstep/Library/WindowMaker/autostart", "#!/bin/sh\nwmsetbg ~/GNUstep/Library/WindowMaker/Backgrounds/b.jpg\n");
    _ = c.chmod((try z(a, f.path("home/GNUstep/Library/WindowMaker/autostart"))).ptr, 0o750);
    try f.put("home/GNUstep/Library/WindowMaker/menu", "\"Root\" MENU\n\"Root\" END\n");
    try f.put("home/GNUstep/Library/WindowMaker/README", "readme\n");
    try f.put("home/GNUstep/Library/WindowMaker/Themes/Blue.themed/style", "{ WorkspaceBack = (spixmap, \"~/GNUstep/Library/WindowMaker/Backgrounds/blue.jpg\", black); }\n");
    const binary = "\x00\x01~/GNUstep/Library/Icons\xff";
    try f.put("home/GNUstep/Library/WindowMaker/CachedPixmaps/xterm.XTerm.xpm", binary);
    try f.put("home/GNUstep/Library/WindowMaker/WPrefs/WPrefs.tiff", "x");
    try f.put("home/GNUstep/Library/WindowMaker/Pixmaps/p.xpm", "p");
    try f.tmp.dir.createDirPath(testing.io, "home/GNUstep/Library/Icons");
    const link_target = try f.inHome("@H@/GNUstep/Library/WindowMaker/Pixmaps/p.xpm");
    try testing.expect(c.symlink((try z(a, link_target)).ptr, (try z(a, f.path("home/GNUstep/Library/Icons/p.xpm"))).ptr) == 0);
    try f.put("home/GNUstep/.AppInfo/WindowMaker/History", "(xterm)\n");
    // A file already in the data directory is kept.
    try f.put("home/.local/share/waystep/Pixmaps/p.xpm", "mine");

    var before: std.ArrayList(u8) = .empty;
    try snapshot(a, f.path("home/GNUstep"), &before);
    checkDefaults(&f.env);
    var after: std.ArrayList(u8) = .empty;
    try snapshot(a, f.path("home/GNUstep"), &after);
    try testing.expectEqualStrings(before.items, after.items);

    try testing.expectEqualStrings(try f.inHome(
        \\{ IconPath = ("@H@/.local/share/waystep/Icons", "@H@/.local/share/waystep/Pixmaps",
        \\    "@H@/.cache/waystep/CachedPixmaps", "~/GNUstepOther/x", "/usr/share/pixmaps");
        \\  PixmapPath = ("@H@/.local/share/waystep/Backgrounds/"); }
        \\
    ), try f.read("cfg/waystep/Settings"));
    try testing.expectEqualStrings(try f.inHome(
        \\{ xterm.XTerm = {Icon = "@H@/.cache/waystep/CachedPixmaps/xterm.XTerm.xpm";};
        \\  Odd = {Icon = "~/GNUstep/Unknown/a.xpm";}; }
        \\
    ), try f.read("cfg/waystep/WindowAttributes"));
    try testing.expectEqualStrings(try std.mem.replaceOwned(u8, a, try f.inHome(
        \\("Root", ("Themes", OPEN_MENU, "-noext @H@/.local/share/waystep/Themes WITH setstyle"),
        \\ ("Menu", OPEN_MENU, "CFG/menu"),
        \\ ("State", EXEC, "cat @H@/.local/state/waystep/State CFG/WindowMakerX"))
        \\
    ), "CFG", f.path("cfg/waystep")), try f.read("cfg/waystep/RootMenu"));
    try testing.expectEqualStrings("{ Workspace = \"1\"; }\n", try f.read("home/.local/state/waystep/State"));
    try testing.expect(!exists(f.path("cfg/waystep/State")));
    try testing.expect(!exists(f.path("cfg/waystep/OtherApp")));
    try testing.expect(!exists(f.path("cfg/waystep/README")));
    try testing.expect(!exists(f.path("home/.local/share/waystep/WPrefs")));
    try testing.expect(!exists(f.path("cfg/waystep/WPrefs")));

    try testing.expectEqualStrings(try f.inHome("#!/bin/sh\nwmsetbg @H@/.local/share/waystep/Backgrounds/b.jpg\n"), try f.read("cfg/waystep/autostart"));
    try testing.expectEqual(@as(c.mode_t, 0o750), statOf(f.path("cfg/waystep/autostart"), false).?.st_mode & 0o777);
    try testing.expectEqualStrings("\"Root\" MENU\n\"Root\" END\n", try f.read("cfg/waystep/menu"));
    try testing.expectEqualStrings(try f.inHome("{ WorkspaceBack = (spixmap, \"@H@/.local/share/waystep/Backgrounds/blue.jpg\", black); }\n"), try f.read("home/.local/share/waystep/Themes/Blue.themed/style"));
    try testing.expectEqualStrings(binary, try f.read("home/.cache/waystep/CachedPixmaps/xterm.XTerm.xpm"));
    try testing.expectEqualStrings("mine", try f.read("home/.local/share/waystep/Pixmaps/p.xpm"));
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const len = c.readlink((try z(a, f.path("home/.local/share/waystep/Icons/p.xpm"))).ptr, &buf, buf.len);
    try testing.expectEqualStrings(try f.inHome("@H@/.local/share/waystep/Pixmaps/p.xpm"), buf[0..@intCast(len)]);
    try testing.expectEqualStrings("(xterm)\n", try f.read("home/.local/state/waystep/History"));

    // The Settings domain was imported, so no defaults were installed.
    try testing.expect(!exists(f.path("cfg/waystep/exitscript")));

    // Later starts never read GNUstep again.
    try f.put("home/GNUstep/Defaults/WMRootMenu", "(\"Changed\")\n");
    try f.put("home/GNUstep/Defaults/WMGLOBAL", "{}\n");
    checkDefaults(&f.env);
    try testing.expect(std.mem.indexOf(u8, try f.read("cfg/waystep/RootMenu"), "Changed") == null);
    try testing.expect(!exists(f.path("cfg/waystep/Global")));
}

test "a file the import cannot read does not stop the rest of its directory" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.put("home/GNUstep/Defaults/WindowMaker", "{}\n");
    for ([_][]const u8{ "a.xpm", "b.xpm", "c.xpm" }) |name|
        try f.put(try join(a, &.{ "home/GNUstep/Library/WindowMaker/Pixmaps", name }), name);
    const locked = try z(a, f.path("home/GNUstep/Library/WindowMaker/Pixmaps/b.xpm"));
    _ = c.chmod(locked.ptr, 0);
    defer _ = c.chmod(locked.ptr, 0o644);
    // Root reads it anyway.
    if (readable(locked)) return error.SkipZigTest;
    checkDefaults(&f.env);
    try testing.expectEqualStrings("a.xpm", try f.read("home/.local/share/waystep/Pixmaps/a.xpm"));
    try testing.expectEqualStrings("c.xpm", try f.read("home/.local/share/waystep/Pixmaps/c.xpm"));
    try testing.expect(!exists(f.path("home/.local/share/waystep/Pixmaps/b.xpm")));
}

test "the import finds the GNUstep directory through GNUSTEP_USER_ROOT and installs what it lacks" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("GNUSTEP_USER_ROOT", "~/gs");
    try f.put("home/gs/Library/WindowMaker/menu", "\"M\" MENU\n\"M\" END\n");
    // Not the root in use.
    try f.put("home/GNUstep/Defaults/WindowMaker", "{ Ignored = YES; }\n");
    checkDefaults(&f.env);
    try testing.expectEqualStrings("\"M\" MENU\n\"M\" END\n", try f.read("home/.config/waystep/menu"));
    // It had no settings to import: the installed ones are used.
    try testing.expectEqualStrings("{ IconPath = (\"~/pixmaps\"); }\n", try f.read("home/.config/waystep/Settings"));
    try testing.expect(exists(f.path("home/.config/waystep/autostart")));
}
