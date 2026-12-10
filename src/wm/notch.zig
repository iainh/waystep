//! A display's camera notch: the strip along the top of a MacBook's panel
//! on either side of the camera, which windows keep out of and the notch
//! bar (notchbar.zig) fills. Sizes are in the display's pixels.
//!
//! Asahi Linux shows the strip when the boot loader sets
//! /chosen/asahi,show-notch, and the display controller's node gives its
//! height (apple,notch-height). The firmware does not give the width.
//! OutputLayout's Notch = "WxH" sets both for a display, and Notch = None
//! turns the notch off.

const std = @import("std");
const Io = std.Io;

pub const Notch = struct { width: i32, height: i32 };

/// The width of a MacBook's camera housing in its panel's pixels, for a
/// notch whose firmware gives only the height.
pub const default_width = 400;

/// An OutputLayout Notch entry.
pub const Setting = union(enum) { off, size: Notch };

/// "WxH", or None or NO to turn the notch off.
pub fn parseSetting(text: []const u8) ?Setting {
    const t = std.mem.trim(u8, text, " ");
    if (std.ascii.eqlIgnoreCase(t, "None") or std.ascii.eqlIgnoreCase(t, "NO")) return .off;
    const x = std.mem.indexOfAny(u8, t, "xX") orelse return null;
    const w = std.fmt.parseInt(i32, t[0..x], 10) catch return null;
    const h = std.fmt.parseInt(i32, t[x + 1 ..], 10) catch return null;
    if (w <= 0 or h <= 0 or w > 16384 or h > 16384) return null;
    return .{ .size = .{ .width = w, .height = h } };
}

/// The notch Asahi's device tree describes under `base`
/// (/sys/firmware/devicetree/base), when the boot loader shows it.
pub fn fromDeviceTree(io: Io, base: Io.Dir) ?Notch {
    var buf: [8]u8 = undefined;
    const show = base.readFile(io, "chosen/asahi,show-notch", &buf) catch return null;
    if (show.len == 0 or show[0] != '1') return null;
    var dir = base.openDir(io, ".", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    // The built-in panel's controller is dcp@...; dcpext@... drive the
    // external ports.
    while (it.next(io) catch null) |e| {
        if (!std.mem.startsWith(u8, e.name, "dcp@")) continue;
        var path: [256]u8 = undefined;
        const p = std.fmt.bufPrint(&path, "{s}/apple,notch-height", .{e.name}) catch continue;
        const cell = dir.readFile(io, p, &buf) catch continue;
        if (cell.len != 4) continue;
        const h = std.mem.readInt(u32, cell[0..4], .big);
        if (h > 0 and h < 1024) return .{ .width = default_width, .height = @intCast(h) };
    }
    return null;
}

/// Where the notch falls on an output `width` logical pixels wide at
/// `scale`, in logical pixels: the strip's height and where the left
/// ear ends and the right one starts, rounded to cover the notch.
pub const Strip = struct { height: i32, left: i32, right: i32 };

pub fn strip(n: Notch, scale: f32, width: i32) Strip {
    const h: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(n.height)) / scale));
    const nw: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(n.width)) / scale));
    const left = @max(0, @divFloor(width - nw, 2));
    return .{ .height = h, .left = left, .right = width - left };
}

const testing = std.testing;

test "Notch settings" {
    try testing.expectEqual(Setting{ .size = .{ .width = 400, .height = 74 } }, parseSetting(" 400x74 ").?);
    try testing.expectEqual(Setting.off, parseSetting("None").?);
    try testing.expectEqual(Setting.off, parseSetting("no").?);
    for ([_][]const u8{ "", "74", "x74", "400x", "0x74", "400x-1", "axb" }) |bad|
        try testing.expectEqual(@as(?Setting, null), parseSetting(bad));
}

test "the device tree's notch, only when the boot loader shows it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The external ports' controller comes first and has no notch; the
    // panel's has 74 rows.
    try tmp.dir.createDirPath(io, "chosen");
    try tmp.dir.createDirPath(io, "dcpext@1000");
    try tmp.dir.createDirPath(io, "dcp@402e00000");
    try tmp.dir.writeFile(io, .{ .sub_path = "dcpext@1000/apple,notch-height", .data = &.{ 0, 0, 0, 9 } });
    try tmp.dir.writeFile(io, .{ .sub_path = "dcp@402e00000/apple,notch-height", .data = &.{ 0, 0, 0, 0x4a } });
    try testing.expectEqual(@as(?Notch, null), fromDeviceTree(io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "chosen/asahi,show-notch", .data = "0\x00" });
    try testing.expectEqual(@as(?Notch, null), fromDeviceTree(io, tmp.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "chosen/asahi,show-notch", .data = "1\x00" });
    try testing.expectEqual(Notch{ .width = default_width, .height = 74 }, fromDeviceTree(io, tmp.dir).?);
}

test "the strip in logical pixels covers the notch" {
    // A 16-inch MacBook Pro at scale 2: 3456 pixels, 1728 logical.
    try testing.expectEqual(Strip{ .height = 37, .left = 764, .right = 964 }, strip(.{ .width = 400, .height = 74 }, 2, 1728));
    // 74 / 1.75 = 42.3 rows and 400 / 1.75 = 228.6 columns round up.
    try testing.expectEqual(Strip{ .height = 43, .left = 873, .right = 1102 }, strip(.{ .width = 400, .height = 74 }, 1.75, 1975));
    // A notch wider than the output leaves no ears.
    try testing.expectEqual(Strip{ .height = 10, .left = 0, .right = 100 }, strip(.{ .width = 500, .height = 10 }, 1, 100));
}
