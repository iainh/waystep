//! The OutputLayout default: what each display is set to when it is
//! plugged in. A dictionary from the display's identity to its settings:
//!
//!   OutputLayout = {
//!     "Dell Inc.|DELL U2720Q|5KC0J33" = { Mode = "3840x2160@60"; Position = "0,0"; Scale = 1.5; };
//!     "eDP-1" = { Enabled = NO; };
//!   };
//!
//! The identity is "make|model|serial" when the monitor reports a serial
//! number, so the entry follows the monitor to another connector, else the
//! connector's name; an entry under the connector's name also applies to a
//! monitor with a serial. Every setting is optional: Mode is WxH or
//! WxH@HZ (the closest rate of that size is used), Position is X,Y in
//! logical pixels, Scale a number from 0.25 to 8, Enabled YES or NO,
//! Notch the camera notch's WxH in the display's pixels or None
//! (wm/notch.zig), AdaptiveSync Off, Fullscreen (the default: while a
//! fullscreen window shows on the display) or Always, and AllowTearing
//! YES (the default) or NO, which lets a fullscreen program that asks for
//! it show frames without waiting for the display's refresh. Primary YES
//! makes the display the primary head while it is on (the first such
//! display in the layout when several say so): KeepDockOnPrimaryHead
//! keeps the Dock on it and X programs see it as RandR's primary output.
//! Without one, the first display in the layout is primary.

const std = @import("std");
const PropList = @import("wstk").proplist.PropList;
const outputscale = @import("wstk").outputscale;
const notch = @import("notch.zig");

pub const Mode = struct {
    width: i32,
    height: i32,
    /// mHz; 0 for any rate.
    refresh: i32 = 0,
};

/// When a display that can runs at a variable refresh rate (FreeSync,
/// G-Sync, VRR): never, while a fullscreen window shows on it, or always.
pub const AdaptiveSync = enum { off, fullscreen, always };

pub const Entry = struct {
    mode: ?Mode = null,
    position: ?[2]i32 = null,
    scale: ?f32 = null,
    enabled: bool = true,
    notch: ?notch.Setting = null,
    adaptive_sync: AdaptiveSync = .fullscreen,
    allow_tearing: bool = true,
    primary: bool = false,
};

/// "Off" or NO, "Fullscreen", "Always" or YES.
fn parseAdaptiveSync(t: []const u8) ?AdaptiveSync {
    if (std.ascii.eqlIgnoreCase(t, "Off") or isNo(t)) return .off;
    if (std.ascii.eqlIgnoreCase(t, "Fullscreen")) return .fullscreen;
    if (std.ascii.eqlIgnoreCase(t, "Always") or isYes(t)) return .always;
    return null;
}

/// "WxH" or "WxH@HZ", such as "2560x1440@143.97".
pub fn parseMode(text: []const u8) ?Mode {
    const t = std.mem.trim(u8, text, " ");
    const at = std.mem.indexOfScalar(u8, t, '@');
    const size = t[0 .. at orelse t.len];
    const x = std.mem.indexOfAny(u8, size, "xX") orelse return null;
    const w = std.fmt.parseInt(i32, size[0..x], 10) catch return null;
    const h = std.fmt.parseInt(i32, size[x + 1 ..], 10) catch return null;
    if (w <= 0 or h <= 0 or w > 16384 or h > 16384) return null;
    var mode: Mode = .{ .width = w, .height = h };
    if (at) |a| {
        const hz = std.fmt.parseFloat(f64, t[a + 1 ..]) catch return null;
        if (!(hz > 0 and hz < 1000)) return null;
        mode.refresh = @intFromFloat(@round(hz * 1000));
    }
    return mode;
}

/// "X,Y".
pub fn parsePosition(text: []const u8) ?[2]i32 {
    const t = std.mem.trim(u8, text, " ");
    const comma = std.mem.indexOfScalar(u8, t, ',') orelse return null;
    const x = std.fmt.parseInt(i32, std.mem.trim(u8, t[0..comma], " "), 10) catch return null;
    const y = std.fmt.parseInt(i32, std.mem.trim(u8, t[comma + 1 ..], " "), 10) catch return null;
    const limit = 1 << 20;
    if (@abs(x) > limit or @abs(y) > limit) return null;
    return .{ x, y };
}

/// The entry for the display `id` (outputId) on connector `name`: under
/// its identity, else under the connector's name; null when it has none.
/// Settings that cannot be read are reported to `warn` and left out.
pub fn lookup(dict: ?*const PropList, id: []const u8, name: []const u8, warn: *const fn ([]const u8) void) ?Entry {
    const d = dict orelse return null;
    if (!d.isDictionary()) return null;
    const key = if (d.getStr(id) != null) id else name;
    const v = d.getStr(key) orelse return null;
    if (!v.isDictionary()) {
        warnBad(warn, key, "entry", "(not a dictionary)");
        return null;
    }
    var e: Entry = .{};
    if (v.getStr("Mode")) |m| {
        const text = m.getString() orelse "(not a string)";
        e.mode = parseMode(text);
        if (e.mode == null) warnBad(warn, key, "Mode", text);
    }
    if (v.getStr("Position")) |p| {
        const text = p.getString() orelse "(not a string)";
        e.position = parsePosition(text);
        if (e.position == null) warnBad(warn, key, "Position", text);
    }
    if (v.getStr("Scale")) |s| {
        const text = s.getString() orelse "(not a string)";
        if (!std.ascii.eqlIgnoreCase(text, "Auto")) {
            const scale = std.fmt.parseFloat(f32, text) catch -1;
            if (scale >= outputscale.min_scale and scale <= outputscale.max_scale) e.scale = scale else warnBad(warn, key, "Scale", text);
        }
    }
    if (v.getStr("Enabled")) |en| {
        const text = en.getString() orelse "(not a string)";
        if (isYes(text)) {
            e.enabled = true;
        } else if (isNo(text)) {
            e.enabled = false;
        } else warnBad(warn, key, "Enabled", text);
    }
    if (v.getStr("Notch")) |n| {
        const text = n.getString() orelse "(not a string)";
        e.notch = notch.parseSetting(text);
        if (e.notch == null) warnBad(warn, key, "Notch", text);
    }
    if (v.getStr("AdaptiveSync")) |a| {
        const text = a.getString() orelse "(not a string)";
        if (parseAdaptiveSync(text)) |m| e.adaptive_sync = m else warnBad(warn, key, "AdaptiveSync", text);
    }
    if (v.getStr("AllowTearing")) |t| {
        const text = t.getString() orelse "(not a string)";
        if (isYes(text)) {
            e.allow_tearing = true;
        } else if (isNo(text)) {
            e.allow_tearing = false;
        } else warnBad(warn, key, "AllowTearing", text);
    }
    if (v.getStr("Primary")) |p| {
        const text = p.getString() orelse "(not a string)";
        if (isYes(text)) {
            e.primary = true;
        } else if (!isNo(text)) warnBad(warn, key, "Primary", text);
    }
    return e;
}

fn isYes(t: []const u8) bool {
    return std.ascii.eqlIgnoreCase(t, "YES") or std.ascii.eqlIgnoreCase(t, "Y") or std.ascii.eqlIgnoreCase(t, "TRUE") or std.mem.eql(u8, t, "1");
}

fn isNo(t: []const u8) bool {
    return std.ascii.eqlIgnoreCase(t, "NO") or std.ascii.eqlIgnoreCase(t, "N") or std.ascii.eqlIgnoreCase(t, "FALSE") or std.mem.eql(u8, t, "0");
}

fn warnBad(warn: *const fn ([]const u8) void, key: []const u8, what: []const u8, text: []const u8) void {
    var buf: [384]u8 = undefined;
    warn(std.fmt.bufPrint(&buf, "OutputLayout: {s} \"{s}\" for \"{s}\" cannot be used; ignoring it", .{ what, text, key }) catch "OutputLayout: bad entry");
}

/// Which of `modes` to use for `want`: one of its size with the closest
/// rate (any rate when `want` gives none: the highest); null when no mode
/// has its size.
pub fn pickMode(modes: []const Mode, want: Mode) ?usize {
    var best: ?usize = null;
    for (modes, 0..) |m, i| {
        if (m.width != want.width or m.height != want.height) continue;
        const b = best orelse {
            best = i;
            continue;
        };
        const better = if (want.refresh == 0)
            m.refresh > modes[b].refresh
        else
            @abs(m.refresh - want.refresh) < @abs(modes[b].refresh - want.refresh);
        if (better) best = i;
    }
    return best;
}

const testing = std.testing;
const proplist = @import("wstk").proplist;

var warned: usize = 0;
fn countWarning(_: []const u8) void {
    warned += 1;
}

test "modes and positions" {
    try testing.expectEqual(Mode{ .width = 2560, .height = 1440 }, parseMode("2560x1440").?);
    try testing.expectEqual(Mode{ .width = 2560, .height = 1440, .refresh = 143970 }, parseMode(" 2560x1440@143.97 ").?);
    try testing.expectEqual(Mode{ .width = 1920, .height = 1080, .refresh = 60000 }, parseMode("1920X1080@60").?);
    for ([_][]const u8{ "", "2560", "x1440", "2560x", "0x10", "-5x10", "10x10@", "10x10@0", "10x10@abc", "99999x10" }) |bad|
        try testing.expectEqual(@as(?Mode, null), parseMode(bad));
    try testing.expectEqual([2]i32{ -1920, 0 }, parsePosition("-1920, 0").?);
    try testing.expectEqual([2]i32{ 2560, 360 }, parsePosition("2560,360").?);
    for ([_][]const u8{ "", "10", "10,", ",10", "a,b", "1,2,3" }) |bad|
        try testing.expectEqual(@as(?[2]i32, null), parsePosition(bad));
}

test "the entry under the identity beats the one under the connector" {
    proplist.setCaseSensitive(false);
    defer proplist.setCaseSensitive(true);
    const dict = try proplist.parse(testing.allocator,
        \\{
        \\  "Dell Inc.|DELL U2720Q|5KC0J33" = { Mode = "3840x2160@60"; Position = "-3840,0"; Scale = 1.5; };
        \\  "DP-1" = { Scale = 2; Notch = None; AdaptiveSync = Always; AllowTearing = NO; Primary = YES; };
        \\  "eDP-1" = { Enabled = NO; Mode = "huge"; Scale = 9; Notch = "400x74"; AdaptiveSync = Sometimes; };
        \\  "eDP-2" = { Notch = "tall"; };
        \\  "HDMI-A-1" = 1.5;
        \\}
    , null);
    defer dict.release();
    warned = 0;
    const dell = lookup(dict, "Dell Inc.|DELL U2720Q|5KC0J33", "DP-1", countWarning).?;
    try testing.expectEqual(Mode{ .width = 3840, .height = 2160, .refresh = 60000 }, dell.mode.?);
    try testing.expectEqual([2]i32{ -3840, 0 }, dell.position.?);
    try testing.expectEqual(@as(f32, 1.5), dell.scale.?);
    try testing.expect(dell.enabled);
    // Another monitor on DP-1 gets DP-1's entry.
    const other = lookup(dict, "LG|27UK850|X1", "DP-1", countWarning).?;
    try testing.expectEqual(@as(f32, 2), other.scale.?);
    try testing.expectEqual(@as(?Mode, null), other.mode);
    try testing.expectEqual(notch.Setting.off, other.notch.?);
    try testing.expectEqual(@as(?notch.Setting, null), dell.notch);
    try testing.expectEqual(AdaptiveSync.always, other.adaptive_sync);
    try testing.expect(!other.allow_tearing);
    try testing.expectEqual(AdaptiveSync.fullscreen, dell.adaptive_sync);
    try testing.expect(dell.allow_tearing);
    try testing.expect(other.primary and !dell.primary);
    try testing.expectEqual(@as(usize, 0), warned);
    // Bad settings are left out with a warning; the good ones stay.
    const edp = lookup(dict, "eDP-1", "eDP-1", countWarning).?;
    try testing.expect(!edp.enabled);
    try testing.expectEqual(@as(?Mode, null), edp.mode);
    try testing.expectEqual(@as(?f32, null), edp.scale);
    try testing.expectEqual(notch.Setting{ .size = .{ .width = 400, .height = 74 } }, edp.notch.?);
    try testing.expectEqual(AdaptiveSync.fullscreen, edp.adaptive_sync);
    try testing.expectEqual(@as(usize, 3), warned);
    try testing.expectEqual(@as(?notch.Setting, null), lookup(dict, "eDP-2", "eDP-2", countWarning).?.notch);
    try testing.expectEqual(@as(usize, 4), warned);
    try testing.expectEqual(@as(?Entry, null), lookup(dict, "HDMI-A-1", "HDMI-A-1", countWarning));
    try testing.expectEqual(@as(usize, 5), warned);
    try testing.expectEqual(@as(?Entry, null), lookup(dict, "DP-2", "DP-2", countWarning));
}

test "the closest rate of the size" {
    const modes = [_]Mode{
        .{ .width = 2560, .height = 1440, .refresh = 59951 },
        .{ .width = 1920, .height = 1080, .refresh = 60000 },
        .{ .width = 2560, .height = 1440, .refresh = 143970 },
        .{ .width = 2560, .height = 1440, .refresh = 119998 },
    };
    try testing.expectEqual(@as(?usize, 2), pickMode(&modes, .{ .width = 2560, .height = 1440, .refresh = 144000 }));
    try testing.expectEqual(@as(?usize, 0), pickMode(&modes, .{ .width = 2560, .height = 1440, .refresh = 60000 }));
    try testing.expectEqual(@as(?usize, 3), pickMode(&modes, .{ .width = 2560, .height = 1440, .refresh = 110000 }));
    // No rate: the highest.
    try testing.expectEqual(@as(?usize, 2), pickMode(&modes, .{ .width = 2560, .height = 1440 }));
    try testing.expectEqual(@as(?usize, null), pickMode(&modes, .{ .width = 3840, .height = 2160 }));
}
