//! Workspace logic from workspace.c and dock.c that does not touch the
//! scene: which workspace a relative change or a Clip arrow goes to,
//! workspace names, and the workspace name display (showWorkspaceName and
//! hideWorkspaceName): its picture, position and fade.

const std = @import("std");
const font = @import("../render/font.zig");
const Allocator = std.mem.Allocator;

/// MAX_WORKSPACES in wconfig.h.
pub const MAX_WORKSPACES = 100;
/// MAX_WORKSPACENAME_WIDTH in wconfig.h.
pub const MAX_WORKSPACENAME_WIDTH = 64;
/// WORKSPACE_NAME_DELAY and WORKSPACE_NAME_FADE_DELAY (milliseconds).
pub const WORKSPACE_NAME_DELAY = 400;
pub const WORKSPACE_NAME_FADE_DELAY = 30;
/// WORKSPACE_NAME_DISPLAY_PADDING in workspace.c.
pub const WORKSPACE_NAME_DISPLAY_PADDING = 32;
/// WORKSPACE_MAP_RATIO in wsmap.c: miniatures are 1/10 of the screen.
pub const WORKSPACE_MAP_RATIO = 10;
/// CLIP_BUTTON_SIZE and ICON_SIZE in wconfig.h.
pub const CLIP_BUTTON_SIZE = 23;
pub const ICON_SIZE = 64;

/// WorkspaceNameDisplayPosition (WD_*).
pub const DisplayPosition = enum { none, center, top, bottom, top_left, top_right, bottom_left, bottom_right };

/// The WPreferences fields workspace changes read.
pub const Prefs = struct {
    /// CycleWorkspaces.
    ws_cycle: bool = false,
    /// AdvanceToNewWorkspace.
    ws_advance: bool = false,
    /// WorkspaceNameDisplayPosition.
    name_display_position: DisplayPosition = .center,
    /// EnableWorkspacePager.
    enable_pager: bool = false,
};

/// wWorkspaceRelativeChange (and wWindowChangeWorkspaceRelative): the
/// workspace `amount` away from `current`, or null for no change. A target
/// past the last workspace is created by the change.
pub fn relativeTarget(prefs: Prefs, current: u32, count: u32, amount: i32) ?u32 {
    const w = @as(i32, @intCast(current)) + amount;
    const n: i32 = @intCast(count);
    if (amount < 0) {
        if (w >= 0) return @intCast(w);
        if (prefs.ws_cycle and n + w >= 0) return @intCast(n + w);
    } else if (amount > 0) {
        if (w < n) return @intCast(w);
        if (prefs.ws_advance) return @intCast(@min(w, MAX_WORKSPACES - 1));
        if (prefs.ws_cycle) return @intCast(@mod(w, n));
    }
    return null;
}

/// CLIP_IDLE, CLIP_REWIND and CLIP_FORWARD.
pub const ClipButton = enum { idle, rewind, forward };

/// getClipButton: which arrow of the Clip is at (px, py) in the icon.
pub fn clipButton(px: i32, py: i32) ClipButton {
    const pt = @divTrunc((CLIP_BUTTON_SIZE + 2) * ICON_SIZE, 64);
    if (px < 0 or py < 0 or px >= ICON_SIZE or py >= ICON_SIZE) return .idle;
    if (py <= pt - (ICON_SIZE - 1 - px)) return .forward;
    if (px <= pt - (ICON_SIZE - 1 - py)) return .rewind;
    return .idle;
}

/// The end of handleClipChangeWorkspace: where releasing an arrow goes.
/// `new_ws` is AdvanceToNewWorkspace or Control held at the press.
pub fn clipTarget(prefs: Prefs, current: u32, count: u32, button: ClipButton, new_ws: bool) ?u32 {
    switch (button) {
        .forward => {
            if (current < count - 1) return current + 1;
            if (new_ws and current < MAX_WORKSPACES - 1) return current + 1;
            if (prefs.ws_cycle) return 0;
        },
        .rewind => {
            if (current > 0) return current - 1;
            if (prefs.ws_cycle) return count - 1;
        },
        .idle => {},
    }
    return null;
}

/// MOVE_THRESHOLD in wconfig.h.
const MOVE_THRESHOLD = 5;

/// A drag's move to another workspace at the screen edge.
pub const Cross = struct {
    workspace: u32,
    /// Moved to the previous workspace: the pointer warps to the right.
    rewind: bool,
    /// A new workspace is created first (rubbing the last one's edge).
    create: bool = false,
};

/// checkWorkspaceChange (moveres.c) for the pointer at `mouse`, the
/// previous motion at `omouse`, on a screen `screen_width` wide.
/// `rub_count` is MoveData.rubCount, updated as there.
pub fn edgeCheck(prefs: Prefs, current: u32, count: u32, screen_width: i32, mouse: [2]i32, omouse: [2]i32, rub_count: *i32) ?Cross {
    if (mouse[0] <= 1) {
        if (current > 0) {
            rub_count.* = 0;
            return .{ .workspace = current - 1, .rewind = true };
        }
        if (prefs.ws_cycle) {
            rub_count.* = 0;
            return .{ .workspace = count - 1, .rewind = true };
        }
        return null;
    }
    if (mouse[0] < screen_width - 2) {
        rub_count.* = 0;
        return null;
    }
    if (current + 1 < count) {
        rub_count.* = 0;
        return .{ .workspace = current + 1, .rewind = false };
    }
    if (prefs.ws_cycle or count == MAX_WORKSPACES) {
        rub_count.* = 0;
        return .{ .workspace = 0, .rewind = false };
    }
    // Rubbing the window up and down against the edge of the last
    // workspace makes a new one.
    if (omouse[0] == mouse[0] and prefs.ws_advance) {
        if (rub_count.* > 0 and omouse[1] - mouse[1] > MOVE_THRESHOLD) {
            rub_count.* = -(rub_count.* + 1);
        } else if (rub_count.* <= 0 and mouse[1] - omouse[1] > MOVE_THRESHOLD) {
            rub_count.* = -rub_count.* + 1;
        }
    }
    if (@abs(rub_count.*) > 2) {
        rub_count.* = 0;
        return .{ .workspace = current + 1, .rewind = false, .create = true };
    }
    return null;
}

/// The name wWorkspaceNew gives workspace `index` (0-based).
pub fn defaultName(buf: []u8, index: u32) []const u8 {
    return std.fmt.bufPrint(buf, "Workspace {d}", .{index + 1}) catch unreachable;
}

/// wWorkspaceRename's name: trimmed, the default name when empty, and at
/// most MAX_WORKSPACENAME_WIDTH bytes (cut like strncpy, even inside a
/// UTF-8 sequence). The caller owns the result.
pub fn renamedName(gpa: Allocator, index: u32, name: []const u8) ![]u8 {
    const t = std.mem.trim(u8, name, " \t\n\r\x0b\x0c");
    if (t.len == 0) {
        var buf: [32]u8 = undefined;
        return gpa.dupe(u8, defaultName(&buf, index));
    }
    // strncpy stops at a NUL.
    const z = t[0 .. std.mem.indexOfScalar(u8, t, 0) orelse t.len];
    return gpa.dupe(u8, z[0..@min(z.len, MAX_WORKSPACENAME_WIDTH)]);
}

/// sscanf("%i"): an optionally signed decimal, 0x hexadecimal or 0 octal
/// prefix of `s` after leading whitespace.
fn scanI(s_: []const u8) ?i64 {
    var s = std.mem.trimStart(u8, s_, " \t\n\r\x0b\x0c");
    var neg = false;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        neg = s[0] == '-';
        s = s[1..];
    }
    var base: u8 = 10;
    if (s.len >= 2 and s[0] == '0' and (s[1] == 'x' or s[1] == 'X') and s.len > 2 and std.ascii.isHex(s[2])) {
        base = 16;
        s = s[2..];
    } else if (s.len >= 1 and s[0] == '0') {
        base = 8;
    }
    var v: i64 = 0;
    var n: usize = 0;
    for (s) |ch| {
        const d = std.fmt.charToDigit(ch, base) catch break;
        v = v *% base +% d;
        n += 1;
    }
    if (n == 0) return null;
    return if (neg) -%v else v;
}

/// wGetWorkspaceNumber: a 1-based number (read like "%i"), else the index
/// of the workspace with exactly that name, else -1.
pub fn numberFromName(names: []const []const u8, value: []const u8) i64 {
    if (scanI(value)) |w| return w - 1;
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, value)) return @intCast(i);
    return -1;
}

pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };

/// showWorkspaceName's window position for a name picture of w x h (its
/// size includes the 4 pixel margin). Centred positions use the head under
/// the pointer; the corners use the whole screen.
pub fn namePosition(pos: DisplayPosition, screen: Rect, head: Rect, w: i32, h: i32) [2]i32 {
    const xx = head.x + @divTrunc(head.width - w, 2);
    const yy = head.y + @divTrunc(head.height - h, 2);
    const pad = WORKSPACE_NAME_DISPLAY_PADDING;
    return switch (pos) {
        .top => .{ xx, pad },
        .bottom => .{ xx, screen.height - (h + pad) },
        .top_left => .{ pad, pad },
        .top_right => .{ screen.width - (w + pad), pad },
        .bottom_left => .{ pad, screen.height - (h + pad) },
        .bottom_right => .{ screen.width - (w + pad), screen.height - (h + pad) },
        .center, .none => .{ xx, yy },
    };
}

/// The name window's contents: `text` as 0xAARRGGBB pixels (white text on
/// black) and `mask`, its shape, both `dw` x `dh` device pixels for a
/// window of `width` x `height` logical pixels.
pub const NamePicture = struct {
    gpa: Allocator,
    width: u32,
    height: u32,
    dw: u32,
    dh: u32,
    text: []u32,
    mask: []bool,

    pub fn deinit(p: *NamePicture) void {
        p.gpa.free(p.text);
        p.gpa.free(p.mask);
    }
};

/// showWorkspaceName's pixmaps: the name drawn white 25 times at offsets
/// 0..4, the top bit of red of that (XCopyPlane of plane 1 << (depth - 1))
/// as the shape, then the name once at (2, 2) in white on black. At a
/// `scale` other than 1 it is drawn at device pixels, the name with the
/// font at that scale and the shape from every device offset in 0..4.
pub fn renderName(gpa: Allocator, f: *font.WMFont, name: []const u8, scale: f32) !NamePicture {
    const w: u32 = @intCast(try f.widthOfString(name) + 4);
    const h: u32 = f.height + 4;
    const sized: font.Canvas = .{ .width = 0, .height = 0, .pixels = &.{}, .scale = scale };
    const dw: u32 = @intCast(sized.dev(@intCast(w)));
    const dh: u32 = @intCast(sized.dev(@intCast(h)));
    const rgba = try gpa.alloc(u8, @as(usize, dw) * dh * 4);
    defer gpa.free(rgba);
    // Drawn in device pixels with the scaled font.
    const cv: font.Canvas = .{ .width = dw, .height = dh, .pixels = rgba };
    const fnt = if (scale == 1) f.font else try f.scaled(scale);
    const base = sized.dev(f.y);
    const white: font.Color = .{ .red = 0xffff, .green = 0xffff, .blue = 0xffff };

    clearBlack(rgba);
    const spread = sized.dev(4);
    var x: i32 = 0;
    while (x <= spread) : (x += 1) {
        var y: i32 = 0;
        while (y <= spread) : (y += 1) try fnt.drawStringUtf8(cv, white, x, y + base, name);
    }
    const mask = try gpa.alloc(bool, @as(usize, dw) * dh);
    errdefer gpa.free(mask);
    for (mask, 0..) |*m, i| m.* = rgba[i * 4] & 0x80 != 0;

    clearBlack(rgba);
    try fnt.drawStringUtf8(cv, white, sized.dev(2), sized.dev(2) + base, name);
    const text = try gpa.alloc(u32, @as(usize, dw) * dh);
    for (text, 0..) |*t, i| {
        const p = rgba[i * 4 ..][0..4];
        t.* = 0xff000000 | @as(u32, p[0]) << 16 | @as(u32, p[1]) << 8 | p[2];
    }
    return .{ .gpa = gpa, .width = w, .height = h, .dw = dw, .dh = dh, .text = text, .mask = mask };
}

fn clearBlack(rgba: []u8) void {
    var i: usize = 0;
    while (i < rgba.len) : (i += 4) rgba[i..][0..4].* = .{ 0, 0, 0, 0xff };
}

/// The opacity of hideWorkspaceName's step with `count` (10 down to 1).
pub fn fadeOpacity(count: u32) u32 {
    return count * 255 / 10;
}

/// RCombineImagesWithOpaqueness for one RGB pixel (0xRRGGBB parts used):
/// `text` over `back` at `op`, divided by 256 as wrlib does, so even full
/// opacity leaves white at 254.
pub fn combine(back: u32, text: u32, op: u32) u32 {
    var out: u32 = 0xff000000;
    inline for (.{ 16, 8, 0 }) |sh| {
        const d = (back >> sh) & 0xff;
        const s = (text >> sh) & 0xff;
        out |= ((d * (255 - op) + s * op) / 256) << sh;
    }
    return out;
}

const testing = std.testing;

test "relative change" {
    const p: Prefs = .{};
    try testing.expectEqual(@as(?u32, 1), relativeTarget(p, 0, 3, 1));
    try testing.expectEqual(@as(?u32, null), relativeTarget(p, 2, 3, 1));
    try testing.expectEqual(@as(?u32, null), relativeTarget(p, 0, 3, -1));
    const cyc: Prefs = .{ .ws_cycle = true };
    try testing.expectEqual(@as(?u32, 0), relativeTarget(cyc, 2, 3, 1));
    try testing.expectEqual(@as(?u32, 2), relativeTarget(cyc, 0, 3, -1));
    try testing.expectEqual(@as(?u32, 1), relativeTarget(cyc, 2, 3, 2));
    // Advance wins over cycle and creates the workspace.
    const adv: Prefs = .{ .ws_advance = true, .ws_cycle = true };
    try testing.expectEqual(@as(?u32, 3), relativeTarget(adv, 2, 3, 1));
    try testing.expectEqual(@as(?u32, 99), relativeTarget(adv, 99, 100, 1));
    try testing.expectEqual(@as(?u32, null), relativeTarget(p, 1, 3, 0));
}

test "clip arrows" {
    // pt = 25: the corner triangles.
    try testing.expectEqual(ClipButton.forward, clipButton(63, 0));
    try testing.expectEqual(ClipButton.forward, clipButton(38, 0));
    try testing.expectEqual(ClipButton.idle, clipButton(37, 0));
    try testing.expectEqual(ClipButton.forward, clipButton(63, 25));
    try testing.expectEqual(ClipButton.idle, clipButton(63, 26));
    try testing.expectEqual(ClipButton.rewind, clipButton(0, 63));
    try testing.expectEqual(ClipButton.rewind, clipButton(25, 63));
    try testing.expectEqual(ClipButton.idle, clipButton(26, 63));
    try testing.expectEqual(ClipButton.idle, clipButton(32, 32));
    try testing.expectEqual(ClipButton.idle, clipButton(64, 0));

    const p: Prefs = .{};
    try testing.expectEqual(@as(?u32, null), clipTarget(p, 0, 1, .forward, false));
    try testing.expectEqual(@as(?u32, 1), clipTarget(p, 0, 1, .forward, true));
    try testing.expectEqual(@as(?u32, null), clipTarget(p, 99, 100, .forward, true));
    try testing.expectEqual(@as(?u32, 0), clipTarget(.{ .ws_cycle = true }, 1, 2, .forward, false));
    try testing.expectEqual(@as(?u32, null), clipTarget(p, 0, 2, .rewind, true));
    try testing.expectEqual(@as(?u32, 1), clipTarget(.{ .ws_cycle = true }, 0, 2, .rewind, false));
}

test "edge crossing" {
    var rub: i32 = 0;
    const p: Prefs = .{};
    try testing.expectEqual(@as(?Cross, null), edgeCheck(p, 0, 2, 1024, .{ 1, 300 }, .{ 5, 300 }, &rub));
    try testing.expectEqual(@as(?Cross, .{ .workspace = 1, .rewind = false }), edgeCheck(p, 0, 2, 1024, .{ 1022, 300 }, .{ 1000, 300 }, &rub));
    try testing.expectEqual(@as(?Cross, null), edgeCheck(p, 0, 2, 1024, .{ 1021, 300 }, .{ 1000, 300 }, &rub));
    try testing.expectEqual(@as(?Cross, .{ .workspace = 0, .rewind = true }), edgeCheck(p, 1, 2, 1024, .{ 0, 300 }, .{ 9, 300 }, &rub));
    try testing.expectEqual(@as(?Cross, .{ .workspace = 1, .rewind = true }), edgeCheck(.{ .ws_cycle = true }, 0, 2, 1024, .{ 1, 3 }, .{ 9, 3 }, &rub));
    // Down, up, down against the last workspace's right edge: rubCount
    // goes 1, -2, 3 and a workspace is made.
    const adv: Prefs = .{ .ws_advance = true };
    try testing.expectEqual(@as(?Cross, null), edgeCheck(adv, 0, 1, 1024, .{ 1023, 310 }, .{ 1023, 300 }, &rub));
    try testing.expectEqual(@as(i32, 1), rub);
    try testing.expectEqual(@as(?Cross, null), edgeCheck(adv, 0, 1, 1024, .{ 1023, 300 }, .{ 1023, 310 }, &rub));
    try testing.expectEqual(@as(i32, -2), rub);
    // Too small a step changes nothing.
    try testing.expectEqual(@as(?Cross, null), edgeCheck(adv, 0, 1, 1024, .{ 1023, 305 }, .{ 1023, 300 }, &rub));
    try testing.expectEqual(@as(i32, -2), rub);
    try testing.expectEqual(@as(?Cross, .{ .workspace = 1, .rewind = false, .create = true }), edgeCheck(adv, 0, 1, 1024, .{ 1023, 312 }, .{ 1023, 300 }, &rub));
    try testing.expectEqual(@as(i32, 0), rub);
}

test "names" {
    const gpa = testing.allocator;
    const a = try renamedName(gpa, 2, "  Mail \t");
    defer gpa.free(a);
    try testing.expectEqualStrings("Mail", a);
    const b = try renamedName(gpa, 2, "   ");
    defer gpa.free(b);
    try testing.expectEqualStrings("Workspace 3", b);
    const long: [70]u8 = @splat('x');
    const d = try renamedName(gpa, 0, &long);
    defer gpa.free(d);
    try testing.expectEqual(@as(usize, 64), d.len);

    const names = [_][]const u8{ "Workspace 1", "12", "Web" };
    try testing.expectEqual(@as(i64, 0), numberFromName(&names, "1"));
    try testing.expectEqual(@as(i64, 11), numberFromName(&names, "12"));
    try testing.expectEqual(@as(i64, 15), numberFromName(&names, "0x10"));
    try testing.expectEqual(@as(i64, 7), numberFromName(&names, "010"));
    try testing.expectEqual(@as(i64, 2), numberFromName(&names, "Web"));
    try testing.expectEqual(@as(i64, -1), numberFromName(&names, "0"));
    try testing.expectEqual(@as(i64, -1), numberFromName(&names, "Mail"));
    // "%i" reads a prefix.
    try testing.expectEqual(@as(i64, 2), numberFromName(&names, " 3rd"));
}

test "name position" {
    const scr: Rect = .{ .x = 0, .y = 0, .width = 1024, .height = 768 };
    try testing.expectEqual([2]i32{ 440, 368 }, namePosition(.center, scr, scr, 143, 32));
    try testing.expectEqual([2]i32{ 440, 32 }, namePosition(.top, scr, scr, 143, 32));
    try testing.expectEqual([2]i32{ 440, 704 }, namePosition(.bottom, scr, scr, 143, 32));
    try testing.expectEqual([2]i32{ 849, 32 }, namePosition(.top_right, scr, scr, 143, 32));
    try testing.expectEqual([2]i32{ 32, 704 }, namePosition(.bottom_left, scr, scr, 143, 32));
    // Two heads: centred on the right one; corners use the whole screen.
    const wide: Rect = .{ .x = 0, .y = 0, .width = 2048, .height = 768 };
    const right: Rect = .{ .x = 1024, .y = 0, .width = 1024, .height = 768 };
    try testing.expectEqual([2]i32{ 1464, 368 }, namePosition(.center, wide, right, 143, 32));
    try testing.expectEqual([2]i32{ 1873, 32 }, namePosition(.top_right, wide, right, 143, 32));
}

test "fade arithmetic" {
    try testing.expectEqual(@as(u32, 255), fadeOpacity(10));
    try testing.expectEqual(@as(u32, 25), fadeOpacity(1));
    try testing.expectEqual(@as(u32, 0xfffefefe), combine(0x505075, 0xffffff, fadeOpacity(10)));
    // An outline pixel one step later: black over the background.
    try testing.expectEqual(@as(u32, 0xff000000), combine(0x505075, 0x000000, 255));
    try testing.expectEqual(@as(u32, 0xff0f0f17), combine(0x505075, 0x000000, fadeOpacity(8) + 0));
}
