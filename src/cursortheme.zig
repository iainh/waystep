//! The xcursor theme and size the pointer uses and clients are told to
//! use (XCURSOR_THEME and XCURSOR_SIZE). Each comes from the first of
//! these that sets it: the CursorTheme and CursorSize defaults, the
//! environment, the GNOME interface settings (cursor-theme and
//! cursor-size, which GTK uses and Plasma keeps in step, read with
//! `dconf read` so only values the user set count), the theme the
//! default theme inherits (~/.icons/default/index.theme, then
//! ~/.local/share/icons and /usr/share/icons), and last "default" at 24
//! pixels.

const std = @import("std");

pub const default_theme = "default";
pub const default_size: u32 = 24;

/// One place a theme and a size may come from; null where it sets none.
pub const Source = struct {
    theme: ?[]const u8 = null,
    size: ?u32 = null,
};

pub const Choice = struct {
    theme: []const u8,
    size: u32,
};

/// The first theme and the first size `sources` set, in order.
pub fn choose(sources: []const Source) Choice {
    var ch: Choice = .{ .theme = default_theme, .size = default_size };
    for (0..sources.len) |j| {
        const i = sources.len - 1 - j;
        if (sources[i].theme) |t| ch.theme = t;
        if (sources[i].size) |n| ch.size = n;
    }
    return ch;
}

/// A theme name: null when empty or not a plain name.
pub fn themeName(text: ?[]const u8) ?[]const u8 {
    const t = std.mem.trim(u8, text orelse return null, " \t\r\n");
    if (t.len == 0 or t.len > 255) return null;
    if (std.mem.indexOfAny(u8, t, "/\x00") != null) return null;
    return t;
}

/// A size in pixels: null when not a number from 1 to 512.
pub fn sizeValue(text: ?[]const u8) ?u32 {
    const t = std.mem.trim(u8, text orelse return null, " \t\r\n");
    const n = std.fmt.parseInt(u32, t, 10) catch return null;
    return if (n >= 1 and n <= 512) n else null;
}

/// What `dconf read` prints for a string ('Adwaita') or an integer (24 or
/// "uint32 24"), as the bare value; null for nothing (the key is unset).
pub fn dconfValue(out: []const u8) ?[]const u8 {
    var t = std.mem.trim(u8, out, " \t\r\n");
    if (t.len == 0) return null;
    if (t.len >= 2 and (t[0] == '\'' or t[0] == '"') and t[t.len - 1] == t[0]) return t[1 .. t.len - 1];
    if (std.mem.lastIndexOfScalar(u8, t, ' ')) |sp| t = t[sp + 1 ..];
    return t;
}

/// The theme a default theme's index.theme names in its [Icon Theme]
/// group's Inherits key (the first, when it lists several).
pub fn inherits(index_theme: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.splitScalar(u8, index_theme, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            in_group = std.mem.eql(u8, line, "[Icon Theme]");
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), "Inherits")) continue;
        var names = std.mem.splitScalar(u8, line[eq + 1 ..], ',');
        return themeName(names.first());
    }
    return null;
}

const testing = std.testing;

test "the default theme's Inherits" {
    try testing.expectEqualStrings("Breeze_Light", inherits("[Icon Theme]\nName=Default\nInherits = Breeze_Light, hicolor\n").?);
    try testing.expectEqual(@as(?[]const u8, null), inherits("[Other]\nInherits=X\n[Icon Theme]\nName=Default\n"));
    try testing.expectEqual(@as(?[]const u8, null), inherits("[Icon Theme]\nInherits=\n"));
}

test "the first source that sets each value wins" {
    // Defaults set only the size, the environment both, GNOME the theme.
    const ch = choose(&.{
        .{ .theme = null, .size = 48 },
        .{ .theme = "Breeze", .size = 32 },
        .{ .theme = "GoogleOS", .size = null },
    });
    try testing.expectEqualStrings("Breeze", ch.theme);
    try testing.expectEqual(@as(u32, 48), ch.size);
    const none = choose(&.{ .{}, .{} });
    try testing.expectEqualStrings("default", none.theme);
    try testing.expectEqual(@as(u32, 24), none.size);
}

test "parsing the environment and dconf" {
    try testing.expectEqualStrings("Adwaita", themeName(" Adwaita\n").?);
    try testing.expectEqual(@as(?[]const u8, null), themeName(""));
    try testing.expectEqual(@as(?[]const u8, null), themeName("../x/y"));
    try testing.expectEqual(@as(?[]const u8, null), themeName(null));
    try testing.expectEqual(@as(?u32, 32), sizeValue("32"));
    try testing.expectEqual(@as(?u32, null), sizeValue("0"));
    try testing.expectEqual(@as(?u32, null), sizeValue("big"));
    try testing.expectEqual(@as(?u32, null), sizeValue("9999"));
    try testing.expectEqualStrings("GoogleOS", dconfValue("'GoogleOS'\n").?);
    try testing.expectEqualStrings("24", dconfValue("24\n").?);
    try testing.expectEqualStrings("24", dconfValue("uint32 24\n").?);
    try testing.expectEqual(@as(?[]const u8, null), dconfValue("\n"));
}
