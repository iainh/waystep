//! The Run dialog's Tab completion: dialog.c's ScanFiles and
//! GenerateVariants.

const std = @import("std");
const c = @import("c");

const gpa = @import("../alloc.zig").gpa;

/// ScanFiles: names in `dir` starting with `prefix` (and longer), whose
/// mode has a bit of `accept` and none of `decline`, as the rest of the
/// name; directories get a '/'.
fn scanFiles(dir: []const u8, prefix: []const u8, accept: u32, decline: u32, out: *std.ArrayList([]u8)) void {
    const dz = gpa.dupeSentinel(u8, dir, 0) catch return;
    defer gpa.free(dz);
    const d = c.opendir(dz.ptr) orelse return;
    defer _ = c.closedir(d);
    while (c.readdir(d)) |de| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&de.*.d_name)), 0);
        if (name.len <= prefix.len or !std.mem.startsWith(u8, name, prefix)) continue;
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const full = std.mem.concatWithSentinel(gpa, u8, &.{ dir, "/", name }, 0) catch continue;
        defer gpa.free(full);
        var sb: c.struct_stat = undefined;
        if (c.stat(full.ptr, &sb) != 0) continue;
        const mode: u32 = @intCast(sb.st_mode);
        if (mode & accept == 0 or mode & decline != 0) continue;
        const rest = name[prefix.len..];
        const dup = for (out.items) |e| {
            if (std.mem.eql(u8, e, rest)) break true;
        } else false;
        if (dup) continue;
        const isdir = mode & c.S_IFDIR != 0;
        const s = std.mem.concat(gpa, u8, &.{ rest, if (isdir) "/" else "" }) catch continue;
        out.append(gpa, s) catch gpa.free(s);
    }
}

/// GenerateVariants: completions of the last word of `complete`.
pub fn generateVariants(complete_: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    var complete = std.mem.trimStart(u8, complete_, " ");
    var first_word = true;
    if (std.mem.lastIndexOfScalar(u8, complete, ' ')) |p| {
        complete = complete[p + 1 ..];
        first_word = false;
    }
    if (std.mem.lastIndexOfScalar(u8, complete, '/')) |p| {
        const tmp = complete[0 .. p + 1];
        var dir: []u8 = undefined;
        const home: ?[]const u8 = if (c.getenv("HOME")) |h| std.mem.span(h) else null;
        if (tmp.len >= 2 and tmp[0] == '~' and tmp[1] == '/' and home != null) {
            dir = try std.mem.concat(gpa, u8, &.{ home.?, tmp[1..] });
        } else dir = try gpa.dupe(u8, tmp);
        defer gpa.free(dir);
        scanFiles(dir, complete[p + 1 ..], 0xffff_ffff, 0, &out);
    } else if (complete.len > 0 and complete[0] == '~') {
        try out.append(gpa, try gpa.dupe(u8, "/"));
    } else if (first_word) {
        if (c.getenv("PATH")) |path_z| {
            const path = std.mem.span(path_z);
            var it = std.mem.splitScalar(u8, path, ':');
            while (it.next()) |dir| {
                if (dir.len == 0) continue;
                scanFiles(dir, complete, c.S_IXOTH | c.S_IXGRP | c.S_IXUSR, c.S_IFDIR, &out);
            }
        }
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return out;
}

test "completion lists directory entries after the last slash" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "alpha", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "alps", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "beta", .data = "" });
    try tmp.dir.createDir(io, "alder", .default_dir);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    const line = try std.mem.concat(gpa, u8, &.{ "ls ", buf[0..n], "/al" });
    defer gpa.free(line);
    var v = try generateVariants(line);
    defer {
        for (v.items) |s| gpa.free(s);
        v.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 3), v.items.len);
    try std.testing.expectEqualStrings("der/", v.items[0]);
    try std.testing.expectEqualStrings("pha", v.items[1]);
    try std.testing.expectEqualStrings("ps", v.items[2]);
}
