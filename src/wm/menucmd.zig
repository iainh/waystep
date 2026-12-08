//! Menu command helpers from misc.c and main.c: ExpandOptions (the %-escapes
//! of EXEC and SHEXEC commands), Restart's argument split, and the shortcut
//! labels menus show (GetShortcutString, GetShortcutKey).

const std = @import("std");
const defaults = @import("../config/defaults.zig");
const Allocator = std.mem.Allocator;
const Mod = defaults.Mod;

/// What %a and %A ask for: getuserinput's title, prompt and history name.
pub const UserInput = struct {
    title: ?[]const u8,
    prompt: ?[]const u8,
    name: ?[]const u8,
    /// %A (wAdvancedInputDialog) rather than %a.
    advanced: bool,
};

pub const Context = struct {
    /// The focused window's id for %w, or null when nothing has focus.
    focused_window: ?u32 = null,
    /// scr->current_workspace for %W.
    current_workspace: u32 = 0,
    /// The PRIMARY selection for %s; null when there is none.
    selection: ?[]const u8 = null,
    /// Asks the user for %a and %A; null or a null return cancels the
    /// command. The returned text belongs to `gpa`.
    user_input: ?*const fn (ctx: ?*anyopaque, gpa: Allocator, req: UserInput) ?[]u8 = null,
    user_ctx: ?*anyopaque = null,
};

pub const Failure = enum { cancelled, no_selection };
pub const Result = union(enum) { ok: []u8, failed: Failure };

/// parseuserinputpart: the text after line[ptr] up to one of `endchars`
/// outside parentheses; ptr is left on that character. Null when the line
/// ends first.
fn userInputPart(gpa: Allocator, line: []const u8, ptr: *usize, endchars: []const u8) !?[]u8 {
    var depth: usize = 0;
    ptr.* += 1;
    const begin = ptr.*;
    while (ptr.* < line.len) : (ptr.* += 1) {
        const ch = line[ptr.*];
        if (ch == '(') {
            depth += 1;
        } else if (depth > 0 and ch == ')') {
            depth -= 1;
        } else if (depth == 0 and std.mem.indexOfScalar(u8, endchars, ch) != null) {
            return try gpa.dupe(u8, line[begin..ptr.*]);
        }
    }
    return null;
}

/// ExpandOptions. The caller owns `ok`.
pub fn expandOptions(gpa: Allocator, cmdline: []const u8, ctx: Context) !Result {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const State = enum { normal, escape, option };
    var state: State = .normal;
    var ptr: usize = 0;
    while (ptr < cmdline.len) : (ptr += 1) {
        const ch = cmdline[ptr];
        switch (state) {
            .normal => switch (ch) {
                '\\' => state = .escape,
                '%' => state = .option,
                else => try out.append(gpa, ch),
            },
            .escape => {
                try out.append(gpa, switch (ch) {
                    'n' => 10,
                    'r' => 13,
                    't' => 9,
                    else => ch,
                });
                state = .normal;
            },
            .option => {
                state = .normal;
                switch (ch) {
                    'w' => if (ctx.focused_window) |w| {
                        try out.print(gpa, "0x{x}", .{w});
                    } else try out.append(gpa, ' '),
                    'W' => try out.print(gpa, "0x{x}", .{ctx.current_workspace + 1}),
                    'a', 'A' => {
                        ptr += 1;
                        var title: ?[]u8 = null;
                        var prompt: ?[]u8 = null;
                        var name: ?[]u8 = null;
                        defer inline for (.{ title, prompt, name }) |p| if (p) |s| gpa.free(s);
                        if (ptr < cmdline.len and cmdline[ptr] == '(') title = try userInputPart(gpa, cmdline, &ptr, ",)");
                        if (title != null and ptr < cmdline.len and cmdline[ptr] == ',') prompt = try userInputPart(gpa, cmdline, &ptr, ",)");
                        if (prompt != null and ptr < cmdline.len and cmdline[ptr] == ',') name = try userInputPart(gpa, cmdline, &ptr, ")");
                        const ask = ctx.user_input orelse {
                            out.deinit(gpa);
                            return .{ .failed = .cancelled };
                        };
                        const input = ask(ctx.user_ctx, gpa, .{ .title = title, .prompt = prompt, .name = name, .advanced = ch == 'A' }) orelse {
                            out.deinit(gpa);
                            return .{ .failed = .cancelled };
                        };
                        defer gpa.free(input);
                        try out.appendSlice(gpa, input);
                    },
                    's' => {
                        const sel = ctx.selection orelse {
                            out.deinit(gpa);
                            return .{ .failed = .no_selection };
                        };
                        try out.appendSlice(gpa, sel);
                    },
                    else => try out.appendSlice(gpa, &.{ '%', ch }),
                }
            },
        }
    }
    return .{ .ok = try out.toOwnedSlice(gpa) };
}

/// MAX_RESTART_ARGS.
pub const max_restart_args = 16;

/// Restart's strtok split of the manager command on spaces: at most
/// max_restart_args - 1 words. The words point into `cmd`.
pub fn splitRestart(cmd: []const u8, buf: *[max_restart_args - 1][]const u8) [][]const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, cmd, ' ');
    while (n < buf.len) : (n += 1) buf[n] = it.next() orelse break;
    return buf[0..n];
}

/// wXModifierToShortcutLabel. `map` says which bits Alt and Meta are on.
fn shortcutLabel(map: defaults.ModifierMap, mask: u32) ?[]const u8 {
    if (mask == Mod.shift) return "Sh+";
    if (mask == Mod.control) return "^";
    if (map.alt != 0 and mask == map.alt) return "A+";
    if (mask == Mod.mod1) return "M1+";
    if (mask == Mod.mod2) return "M2+";
    if (mask == Mod.mod3) return "M3+";
    if (mask == Mod.mod4) return "M4+";
    if (mask == Mod.mod5) return "M5+";
    if (map.meta != 0 and mask == map.meta) return "M+";
    return null;
}

/// GetShortcutString: "Mod1+Shift+x" becomes "M1+Sh+x"; an unknown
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
        try out.appendSlice(gpa, shortcutLabel(map, mod) orelse name);
        text = text[k + 1 ..];
    }
    try out.appendSlice(gpa, text);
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

fn expectExpand(expected: []const u8, cmdline: []const u8, ctx: Context) !void {
    const r = try expandOptions(testing.allocator, cmdline, ctx);
    defer if (r == .ok) testing.allocator.free(r.ok);
    try testing.expectEqualStrings(expected, r.ok);
}

test "expandOptions escapes and options" {
    try expectExpand("a\tb\nc\\d", "a\\tb\\nc\\\\d", .{});
    // %w without focus is one space; %W is current + 1 in hex.
    try expectExpand("ws 0x10 win   end", "ws %W win %w end", .{ .current_workspace = 15 });
    try expectExpand("0x2a", "%w", .{ .focused_window = 42 });
    // Unknown options stay; a trailing lone % or \ disappears.
    try expectExpand("100%q x", "100%q x%", .{});
    try expectExpand("x", "x\\", .{});
    try expectExpand("echo 'hi' | wxcopy", "echo '%s' | wxcopy", .{ .selection = "hi" });
    const r = try expandOptions(testing.allocator, "echo %s", .{});
    try testing.expectEqual(Result{ .failed = .no_selection }, r);
}

test "expandOptions user input" {
    const S = struct {
        var last: UserInput = undefined;
        var title: [32]u8 = undefined;
        var prompt: [32]u8 = undefined;
        fn ask(_: ?*anyopaque, gpa: Allocator, req: UserInput) ?[]u8 {
            last = req;
            if (req.title) |t| @memcpy(title[0..t.len], t);
            if (req.prompt) |p| @memcpy(prompt[0..p.len], p);
            return gpa.dupe(u8, "ls -l") catch null;
        }
    };
    try expectExpand("run ls -l now", "run %a(Run,Type (any) command:) now", .{ .user_input = S.ask });
    try testing.expectEqualStrings("Run", S.title[0..S.last.title.?.len]);
    try testing.expectEqualStrings("Type (any) command:", S.prompt[0..S.last.prompt.?.len]);
    try testing.expect(!S.last.advanced);
    // Without parentheses the character after %a is swallowed.
    try expectExpand("xls -l", "x%A!", .{ .user_input = S.ask });
    try testing.expect(S.last.advanced and S.last.title == null);
    const r = try expandOptions(testing.allocator, "x %a(T)", .{});
    try testing.expectEqual(Result{ .failed = .cancelled }, r);
}

test "splitRestart keeps at most 15 words" {
    var buf: [max_restart_args - 1][]const u8 = undefined;
    const w = splitRestart("  blackbox  -rc  file ", &buf);
    try testing.expectEqual(@as(usize, 3), w.len);
    try testing.expectEqualStrings("-rc", w[1]);
    const many = splitRestart("a b c d e f g h i j k l m n o p q", &buf);
    try testing.expectEqual(@as(usize, 15), many.len);
}

test "shortcut labels" {
    const map = defaults.ModifierMap.xwayland;
    const gpa = testing.allocator;
    const s = try shortcutString(gpa, map, "Mod1+Control+Shift+x");
    defer gpa.free(s);
    try testing.expectEqualStrings("M1+^Sh+x", s);
    // Alt is not a modifier on Xwayland's keymap.
    const b = try shortcutString(gpa, map, "Alt+x");
    defer gpa.free(b);
    try testing.expectEqualStrings("bug", b);
    const labels: [7]?[]const u8 = @splat(null);
    const k = (try shortcutKey(gpa, map, labels, Mod.mod1 | Mod.control, "m")).?;
    defer gpa.free(k);
    try testing.expectEqualStrings("^M1+m", k);
    try testing.expectEqual(@as(?[]u8, null), try shortcutKey(gpa, map, labels, 0, null));
}
