//! The shortcut labels menus show, from misc.c (GetShortcutString,
//! GetShortcutKey).

const std = @import("std");
const defaults = @import("wstk").defaults;
const Allocator = std.mem.Allocator;
const Mod = defaults.Mod;

/// wXModifierToShortcutLabel, with the names on the keys: Alt is on Mod1
/// and Super on Mod4.
fn shortcutLabel(mask: u32) ?[]const u8 {
    if (mask == Mod.shift) return "Shift+";
    if (mask == Mod.control) return "Ctrl+";
    if (mask == Mod.mod1) return "Alt+";
    if (mask == Mod.mod2) return "Mod2+";
    if (mask == Mod.mod3) return "Mod3+";
    if (mask == Mod.mod4) return "Super+";
    if (mask == Mod.mod5) return "Mod5+";
    return null;
}

/// GetShortcutString: "Mod1+Shift+x" becomes "Alt+Shift+X"; an unknown
/// modifier gives "bug". The caller owns the result.
pub fn shortcutString(gpa: Allocator, map: defaults.ModifierMap, shortcut: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var text = shortcut;
    while (std.mem.indexOfScalar(u8, text, '+')) |k| {
        const name = text[0..k];
        const mod = defaults.modifierFromName(map, name) orelse {
            out.deinit(gpa);
            return gpa.dupe(u8, "bug");
        };
        try out.appendSlice(gpa, shortcutLabel(mod) orelse name);
        text = text[k + 1 ..];
    }
    if (text.len == 1) try out.append(gpa, std.ascii.toUpper(text[0])) else try out.appendSlice(gpa, text);
    return out.toOwnedSlice(gpa);
}

/// GetShortcutKey: the modifier labels (ModifierKeyLabels, or the X names)
/// and the name of the key's unshifted keysym, through shortcutString.
/// `key_name` is null when the binding is None or no key produces it.
pub fn shortcutKey(gpa: Allocator, map: defaults.ModifierMap, labels: [7]?[]const u8, modifiers: u32, key_name: ?[]const u8) !?[]u8 {
    const name = key_name orelse return null;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const order = [_]struct { u32, usize, []const u8 }{
        .{ Mod.control, 1, "Control+" }, .{ Mod.shift, 0, "Shift+" },
        .{ Mod.mod1, 2, "Mod1+" },       .{ Mod.mod2, 3, "Mod2+" },
        .{ Mod.mod3, 4, "Mod3+" },       .{ Mod.mod4, 5, "Mod4+" },
        .{ Mod.mod5, 6, "Mod5+" },
    };
    for (order) |o| if (modifiers & o[0] != 0) try buf.appendSlice(gpa, labels[o[1]] orelse o[2]);
    try buf.appendSlice(gpa, name);
    // The C buffer is 256 bytes.
    if (buf.items.len > 255) buf.shrinkRetainingCapacity(255);
    return try shortcutString(gpa, map, buf.items);
}

const testing = std.testing;

test "shortcut labels" {
    const map = defaults.ModifierMap.xwayland;
    const gpa = testing.allocator;
    const s = try shortcutString(gpa, map, "Mod1+Control+Shift+x");
    defer gpa.free(s);
    try testing.expectEqualStrings("Alt+Ctrl+Shift+X", s);
    // Alt is not a modifier on Xwayland's keymap.
    const b = try shortcutString(gpa, map, "Alt+x");
    defer gpa.free(b);
    try testing.expectEqualStrings("bug", b);
    const labels: [7]?[]const u8 = @splat(null);
    const k = (try shortcutKey(gpa, map, labels, Mod.mod1 | Mod.control, "m")).?;
    defer gpa.free(k);
    try testing.expectEqualStrings("Ctrl+Alt+M", k);
    try testing.expectEqual(@as(?[]u8, null), try shortcutKey(gpa, map, labels, 0, null));
}
