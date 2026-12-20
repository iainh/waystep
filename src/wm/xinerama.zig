//! Heads: a port of Window Maker's xinerama.c and of the per-head usable
//! areas of wScreenUpdateUsableArea (screen.c) and wGetUsableAreaForHead.
//!
//! waystep's heads are the outputs of the wlroots output layout, in layout
//! order, as Xinerama lists its screens; head 0 is the primary head. The
//! functions work on `Heads`, a snapshot of the heads and the pointer, so
//! they can be tested without a compositor.

const std = @import("std");
const moveres = @import("moveres.zig");
const defaults = @import("wstk").defaults;

pub const Rect = moveres.Rect;
pub const Area = moveres.Area;
pub const Point = struct { x: i32, y: i32 };

/// MAXFRAMEBUFFERS in wconfig.h: the most heads a snapshot holds.
pub const max_heads = 16;

/// wGetRectPlacementInfo's flags.
pub const Flags = packed struct(u8) {
    /// XFLAG_DEAD: the rectangle is on no head.
    dead: bool = false,
    /// XFLAG_MULTIPLE: it is on more than one head.
    multiple: bool = false,
    /// XFLAG_PARTIAL: part of it is on no head.
    partial: bool = false,
    _: u5 = 0,
};

/// DIRECTION_LEFT and the rest (wGetHeadRelativeToCurrentHead).
pub const Direction = enum { left, right, up, down };

/// calcIntersectionArea.
pub fn intersectionArea(a: Rect, b: Rect) i64 {
    const length = @import("placement.zig").intersectionLength;
    return @as(i64, length(a.x, a.w, b.x, b.w)) * length(a.y, a.h, b.y, b.h);
}

/// scr->xine_info, the screen size and the pointer.
pub const Heads = struct {
    /// xine_info.screens; empty when no output exists yet.
    rects: []const Rect,
    /// scr_width and scr_height.
    scr_w: i32,
    scr_h: i32,
    /// Where XQueryPointer finds the pointer.
    pointer: Point = .{ .x = 0, .y = 0 },
    /// xine_info.primary_head.
    primary: usize = 0,

    /// wXineramaHeads: at least one.
    pub fn count(h: Heads) usize {
        return @max(h.rects.len, 1);
    }

    /// wGetRectForHead.
    pub fn rectFor(h: Heads, head: usize) Rect {
        if (head < h.rects.len) return h.rects[head];
        return .{ .x = 0, .y = 0, .w = h.scr_w, .h = h.scr_h };
    }

    /// wGetHeadForPoint.
    pub fn forPoint(h: Heads, p: Point) usize {
        for (h.rects, 0..) |r, i| {
            if (p.x >= r.x and p.x - r.x < r.w and p.y >= r.y and p.y - r.y < r.h) return i;
        }
        return h.primary;
    }

    /// wGetHeadForPointerLocation.
    pub fn forPointer(h: Heads) usize {
        if (h.rects.len == 0) return h.primary;
        return h.forPoint(h.pointer);
    }

    /// wGetHeadForRect: the head that covers most of the rectangle, or the
    /// pointer's head when it is on none.
    pub fn forRect(h: Heads, r: Rect) usize {
        if (h.rects.len == 0) return h.primary;
        var best: ?usize = null;
        var area: i64 = 0;
        for (h.rects, 0..) |head, i| {
            const a = intersectionArea(r, head);
            if (a > area) {
                area = a;
                best = i;
            }
        }
        return best orelse h.forPointer();
    }

    /// wGetRectPlacementInfo: the head that covers most of the rectangle
    /// and whether it is on no head, on several or partly off them.
    pub fn placementInfo(h: Heads, r: Rect) struct { head: usize, flags: Flags } {
        var flags: Flags = .{};
        const full = @as(i64, r.w) * r.h;
        if (h.rects.len <= 1) {
            const a = intersectionArea(r, .{ .x = 0, .y = 0, .w = h.scr_w, .h = h.scr_h });
            if (a == 0) {
                flags.dead = true;
            } else if (a != full) flags.partial = true;
            return .{ .head = h.primary, .flags = flags };
        }
        var best: ?usize = null;
        var area: i64 = 0;
        var total: i64 = 0;
        for (h.rects, 0..) |head, i| {
            const a = intersectionArea(r, head);
            total += a;
            if (a > area) {
                if (best != null) flags.multiple = true;
                area = a;
                best = i;
            }
        }
        if (best) |b| {
            if (total != full) flags.partial = true;
            return .{ .head = b, .flags = flags };
        }
        flags.dead = true;
        return .{ .head = h.forPointer(), .flags = flags };
    }

    /// wWindowTouchesHead and wAppIconTouchesHead.
    pub fn touches(h: Heads, r: Rect, head: usize) bool {
        return intersectionArea(r, h.rectFor(head)) != 0;
    }

    /// The y for `tile` moved across to `x`, as the Dock moves to the
    /// screen's edge: where it is when that is wholly on a head, else as
    /// far down the head at x nearest it, in proportion, as it was on the
    /// head it was on, or inside that head when it was on none.
    pub fn sidewaysY(h: Heads, tile: Rect, x: i32) i32 {
        var moved = tile;
        moved.x = x;
        const f = h.placementInfo(moved).flags;
        if (!f.dead and !f.partial) return tile.y;
        var to: ?Rect = null;
        var distance: i32 = std.math.maxInt(i32);
        for (h.rects) |r| {
            if (x < r.x or x + tile.w > r.x + r.w) continue;
            const d = @max(0, @max(r.y - (tile.y + tile.h), tile.y - (r.y + r.h)));
            if (d < distance) {
                distance = d;
                to = r;
            }
        }
        const t = to orelse return tile.y;
        for (h.rects) |r| if (intersectionArea(tile, r) > 0)
            return Follow.proportional(tile.y, tile.h, r.y, r.h, t.y, t.h);
        return std.math.clamp(tile.y, t.y, @max(t.y, t.y + t.h - tile.h));
    }

    /// wGetHeadRelativeToCurrentHead: the nearest head in `dir` from
    /// `current`, or null. Its distances add the other axis' positions
    /// and keep the last distance for heads in other directions, as the C
    /// code does.
    pub fn relative(h: Heads, current: usize, dir: Direction) ?usize {
        var found = false;
        var distance: i32 = 0;
        var smallest: i32 = 0;
        var nearest: usize = h.primary;
        const c = h.rectFor(current);
        for (h.rects, 0..) |r, i| {
            if (i == current) continue;
            switch (dir) {
                .left => if (r.x < c.x) {
                    found = true;
                    distance = absI(r.x + r.w - c.x) + absI(r.y + c.y);
                },
                .right => if (r.x > c.x) {
                    found = true;
                    distance = absI(c.x + c.w - r.x) + absI(r.y + c.y);
                },
                .up => if (r.y < c.y) {
                    found = true;
                    distance = absI(r.y + r.h - c.y) + absI(r.x + c.x);
                },
                .down => if (r.y > c.y) {
                    found = true;
                    distance = absI(c.y + c.h - r.y) + absI(r.x + c.x);
                },
            }
            if (found and distance == 0) return i;
            if (smallest == 0) smallest = distance;
            if (absI(distance) <= smallest) {
                smallest = distance;
                nearest = i;
            }
        }
        if (found and smallest != 0 and nearest != current) return nearest;
        return null;
    }
};

fn absI(v: i32) i32 {
    return if (v < 0) -v else v;
}

/// The preferences wScreenUpdateUsableArea and wGetUsableAreaForHead read.
pub const UsablePrefs = struct {
    no_window_over_icons: bool = false,
    no_window_over_dock: bool = false,
    icon_yard: defaults.IconPosition = .{ .vertical = false, .top = false, .right = false },
    icon_size: i32 = 64,
    /// WorkspaceBorderSize and WorkspaceBorder.
    border_size: i32 = 0,
    border: defaults.WorkspaceBorder = .{ .left_right = false, .top_bottom = false },
};

/// One head's scr->totalUsableArea (for windows) and scr->usableArea (for
/// icons and _NET_WORKAREA).
pub const Usable = struct { windows: Area, icons: Area };

/// wScreenUpdateUsableArea for one head: `strut` is the area panels left
/// on it (wNETWMGetUsableArea), null when they took none.
pub fn usableArea(rect: Rect, strut: ?Area, p: UsablePrefs) Usable {
    var t: Area = .{ .x1 = rect.x, .y1 = rect.y, .x2 = rect.x + rect.w, .y2 = rect.y + rect.h };
    if (strut) |a| {
        t.x1 = @max(t.x1, a.x1);
        t.y1 = @max(t.y1, a.y1);
        t.x2 = @min(t.x2, a.x2);
        t.y2 = @min(t.y2, a.y2);
    }
    const icons = t;
    if (p.no_window_over_icons) {
        if (p.icon_yard.vertical) {
            if (p.icon_yard.right) t.x2 -= p.icon_size else t.x1 += p.icon_size;
        } else {
            if (p.icon_yard.top) t.y1 += p.icon_size else t.y2 -= p.icon_size;
        }
    }
    if (t.x2 - t.x1 < @divTrunc(rect.w, 2)) {
        t.x1 = rect.x;
        t.x2 = rect.x + rect.w;
    }
    if (t.y2 - t.y1 < @divTrunc(rect.h, 2)) {
        t.y1 = rect.y;
        t.y2 = rect.y + rect.h;
    }
    if (p.border_size > 0) {
        if (p.border.left_right) {
            t.x1 += p.border_size;
            t.x2 -= p.border_size;
        }
        if (p.border.top_bottom) {
            t.y1 += p.border_size;
            t.y2 -= p.border_size;
        }
    }
    return .{ .windows = t, .icons = icons };
}

/// The Dock as wGetUsableAreaForHead sees it.
pub const Dock = struct {
    on_right_side: bool,
    /// Its main icon touches the head (wAppIconTouchesHead).
    touches_head: bool,
};

/// wGetUsableAreaForHead(scr, head, NULL, True): the head's area for
/// windows, without the Dock's column with NoWindowOverDock, and without
/// the icon column beside the Dock with NoWindowOverIcons and a vertical
/// icon yard on the Dock's side.
pub fn windowArea(u: Usable, dock: ?Dock, p: UsablePrefs) Area {
    var a = u.windows;
    const d = dock orelse return a;
    // DOCK_EXTRA_SPACE is 0.
    const offset = p.icon_size;
    if (p.no_window_over_dock and d.touches_head) {
        if (d.on_right_side) a.x2 -= offset else a.x1 += offset;
    }
    if (p.no_window_over_icons and !p.no_window_over_dock and p.icon_yard.vertical) {
        if (d.on_right_side and p.icon_yard.right) a.x2 -= offset;
        if (!d.on_right_side and !p.icon_yard.right) a.x1 += offset;
    }
    return a;
}

/// wNETWMUpdateWorkarea: the bounding box of every head's icon area, which
/// _NET_WORKAREA repeats for each workspace.
pub fn workarea(areas: []const Usable, scr_w: i32, scr_h: i32) Area {
    if (areas.len == 0) return .{ .x1 = 0, .y1 = 0, .x2 = scr_w, .y2 = scr_h };
    var t = areas[0].icons;
    for (areas[1..]) |u| {
        t.x1 = @min(t.x1, u.icons.x1);
        t.y1 = @min(t.y1, u.icons.y1);
        t.x2 = @max(t.x2, u.icons.x2);
        t.y2 = @max(t.y2, u.icons.y2);
    }
    return t;
}

/// How the heads changed at a layout change: a window or icon moves with
/// the head that held most of it. One on a head that is gone goes to the
/// head that was nearest that one, at the same place in proportion and
/// inside it. One on no head stays where it is.
pub const Follow = struct {
    /// The heads before the change.
    old: []const Rect,
    /// Where each of them is now; null for one that is gone.
    now: []const ?Rect,
    /// The heads now, for when every old head is gone.
    heads: []const Rect,

    pub const Move = struct {
        x: i32,
        y: i32,
        /// The head it went to from one that is gone.
        rescued: ?Rect = null,
        /// With `rescued`: the old head it was on, an index into `old`.
        from: usize = 0,
    };

    pub fn move(f: Follow, r: Rect) Move {
        var best: ?usize = null;
        var area: i64 = 0;
        for (f.old, 0..) |head, i| {
            const a = intersectionArea(r, head);
            if (a > area) {
                area = a;
                best = i;
            }
        }
        const i = best orelse return .{ .x = r.x, .y = r.y };
        const from = f.old[i];
        if (f.now[i]) |to| return .{ .x = r.x + to.x - from.x, .y = r.y + to.y - from.y };
        const to = f.nearest(from) orelse return .{ .x = r.x, .y = r.y };
        return .{
            .x = proportional(r.x, r.w, from.x, from.w, to.x, to.w),
            .y = proportional(r.y, r.h, from.y, from.h, to.y, to.h),
            .rescued = to,
            .from = i,
        };
    }

    /// Where the head nearest `gone` in the old layout is now.
    fn nearest(f: Follow, gone: Rect) ?Rect {
        var best: ?Rect = null;
        var distance: i64 = std.math.maxInt(i64);
        for (f.old, f.now) |head, now| {
            const to = now orelse continue;
            const dx = @max(0, @max(head.x - (gone.x + gone.w), gone.x - (head.x + head.w)));
            const dy = @max(0, @max(head.y - (gone.y + gone.h), gone.y - (head.y + head.h)));
            const d = @as(i64, dx) + dy;
            if (d < distance) {
                distance = d;
                best = to;
            }
        }
        return best orelse if (f.heads.len > 0) f.heads[0] else null;
    }

    /// The position along one axis that leaves the same share of the room
    /// before it on the new head as on the old one, kept inside the new
    /// head where it fits.
    fn proportional(pos: i32, size: i32, from: i32, from_len: i32, to: i32, to_len: i32) i32 {
        const room_from = from_len - size;
        const room_to = to_len - size;
        if (room_to <= 0 or room_from <= 0) return to;
        const before = std.math.clamp(pos - from, 0, room_from);
        return to + @as(i32, @intCast(@divTrunc(@as(i64, before) * room_to, room_from)));
    }
};

// ---- tests ----

const testing = std.testing;

/// Two 1024x768 heads side by side, the second 600 px high.
const two = [_]Rect{ .{ .x = 0, .y = 0, .w = 1024, .h = 768 }, .{ .x = 1024, .y = 0, .w = 800, .h = 600 } };

test "windows follow the head that held most of them" {
    // The first head is gone; the second moved from x=1024 to 0.
    const now = [_]Rect{.{ .x = 0, .y = 0, .w = 800, .h = 600 }};
    const f: Follow = .{ .old = &two, .now = &.{ null, now[0] }, .heads = &now };
    // Mostly on the second head: moves with it, even the part off it.
    try testing.expectEqual(Follow.Move{ .x = 950 - 1024, .y = 10 }, f.move(.{ .x = 950, .y = 10, .w = 200, .h = 100 }));
    // Mostly on the head that is gone: to the same share of the room on
    // the second head, which has 600 px across for it rather than 824
    // (500 * 600 / 824) and 500 px down rather than 668 (400 * 500 / 668).
    try testing.expectEqual(Follow.Move{ .x = 364, .y = 299, .rescued = now[0] }, f.move(.{ .x = 500, .y = 400, .w = 200, .h = 100 }));
    // Reaching past the gone head's right edge: against the new one's.
    try testing.expectEqual(Follow.Move{ .x = 600, .y = 299, .rescued = now[0] }, f.move(.{ .x = 900, .y = 400, .w = 200, .h = 100 }));
    // Wider than the second head: at its left edge; down, in proportion
    // (50 * 300 / 468).
    try testing.expectEqual(Follow.Move{ .x = 0, .y = 32, .rescued = now[0] }, f.move(.{ .x = 50, .y = 50, .w = 900, .h = 300 }));
    // In dead space below the second head: stays.
    try testing.expectEqual(Follow.Move{ .x = 1100, .y = 650 }, f.move(.{ .x = 1100, .y = 650, .w = 50, .h = 50 }));

    // Of the heads left, the one that was nearest takes it, not the first.
    const far: Rect = .{ .x = 3000, .y = 0, .w = 100, .h = 100 };
    const near: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 100 };
    const gone: Rect = .{ .x = 100, .y = 0, .w = 100, .h = 100 };
    const g: Follow = .{ .old = &.{ far, near, gone }, .now = &.{ far, near, null }, .heads = &.{ far, near } };
    try testing.expectEqual(near, g.move(.{ .x = 110, .y = 10, .w = 20, .h = 20 }).rescued.?);
}

test "the head for a rectangle covers most of it, else the pointer's" {
    const h: Heads = .{ .rects = &two, .scr_w = 1824, .scr_h = 768, .pointer = .{ .x = 1500, .y = 10 } };
    try testing.expectEqual(@as(usize, 0), h.forRect(.{ .x = 900, .y = 0, .w = 200, .h = 100 }));
    try testing.expectEqual(@as(usize, 1), h.forRect(.{ .x = 950, .y = 0, .w = 200, .h = 100 }));
    // Below the second head, in dead space: the pointer's head.
    try testing.expectEqual(@as(usize, 1), h.forRect(.{ .x = 1100, .y = 650, .w = 50, .h = 50 }));
    try testing.expectEqual(@as(usize, 1), h.forPointer());
    // A point in dead space is on the primary head.
    try testing.expectEqual(@as(usize, 0), h.forPoint(.{ .x = 1100, .y = 700 }));
}

test "placement info flags rectangles across, partly off and off the heads" {
    const h: Heads = .{ .rects = &two, .scr_w = 1824, .scr_h = 768, .pointer = .{ .x = 10, .y = 10 } };
    const across = h.placementInfo(.{ .x = 1000, .y = 10, .w = 100, .h = 100 });
    try testing.expectEqual(@as(usize, 1), across.head);
    try testing.expect(across.flags.multiple and !across.flags.partial and !across.flags.dead);
    const partial = h.placementInfo(.{ .x = 1100, .y = 550, .w = 64, .h = 64 });
    try testing.expect(partial.flags.partial and !partial.flags.multiple);
    const dead = h.placementInfo(.{ .x = 1100, .y = 650, .w = 64, .h = 64 });
    try testing.expect(dead.flags.dead);
    try testing.expectEqual(@as(usize, 0), dead.head);
    // One head: measured against the whole screen.
    const one: Heads = .{ .rects = two[0..1], .scr_w = 1024, .scr_h = 768 };
    try testing.expect(one.placementInfo(.{ .x = 1000, .y = 0, .w = 64, .h = 64 }).flags.partial);
}

test "a tile moved across to the screen's edge stays on a head" {
    // A 1920x1080 display above a 1728x1117 laptop panel; the Dock's
    // column at the right edge, x=1856, is beside the panel, on no head.
    const heads = [_]Rect{ .{ .x = 0, .y = 0, .w = 1920, .h = 1080 }, .{ .x = 0, .y = 1080, .w = 1728, .h = 1117 } };
    const h: Heads = .{ .rects = &heads, .scr_w = 1920, .scr_h = 2197 };
    // At the top of the panel: to the top of the display above.
    try testing.expectEqual(@as(i32, 0), h.sidewaysY(.{ .x = 1664, .y = 1080, .w = 64, .h = 64 }, 1856));
    // Partway down it: as far down the display, in proportion
    // (500 * 1016 / 1053).
    try testing.expectEqual(@as(i32, 482), h.sidewaysY(.{ .x = 1664, .y = 1580, .w = 64, .h = 64 }, 1856));
    // Already off every head: inside the display at that edge.
    try testing.expectEqual(@as(i32, 1016), h.sidewaysY(.{ .x = 1856, .y = 1080, .w = 64, .h = 64 }, 1856));
    // On a head at the new x: stays.
    try testing.expectEqual(@as(i32, 1500), h.sidewaysY(.{ .x = 1856, .y = 1500, .w = 64, .h = 64 }, 0));
}

test "relative heads follow the C code's distances" {
    const h: Heads = .{ .rects = &two, .scr_w = 1824, .scr_h = 768 };
    try testing.expectEqual(@as(?usize, 1), h.relative(0, .right));
    try testing.expectEqual(@as(?usize, 0), h.relative(1, .left));
    try testing.expectEqual(@as(?usize, null), h.relative(0, .left));
    try testing.expectEqual(@as(?usize, null), h.relative(0, .down));
    // Stacked heads: the lower one is down from the upper.
    const stacked = [_]Rect{ .{ .x = 0, .y = 0, .w = 800, .h = 600 }, .{ .x = 0, .y = 600, .w = 800, .h = 600 } };
    const s: Heads = .{ .rects = &stacked, .scr_w = 800, .scr_h = 1200 };
    try testing.expectEqual(@as(?usize, 1), s.relative(0, .down));
    try testing.expectEqual(@as(?usize, 0), s.relative(1, .up));
    try testing.expectEqual(@as(?usize, null), s.relative(0, .right));
}

test "usable areas: panels, NoWindowOverIcons, the half-head limit and the border" {
    const r: Rect = .{ .x = 1024, .y = 0, .w = 800, .h = 600 };
    const panel: Area = .{ .x1 = 1024, .y1 = 30, .x2 = 1824, .y2 = 600 };
    var p: UsablePrefs = .{ .no_window_over_icons = true };
    const u = usableArea(r, panel, p);
    try testing.expectEqual(Area{ .x1 = 1024, .y1 = 30, .x2 = 1824, .y2 = 600 }, u.icons);
    // Icons at the bottom: windows stop an icon above them.
    try testing.expectEqual(Area{ .x1 = 1024, .y1 = 30, .x2 = 1824, .y2 = 536 }, u.windows);
    p.icon_yard = .{ .vertical = true, .top = true, .right = true };
    p.border_size = 5;
    p.border = .{ .left_right = true, .top_bottom = false };
    try testing.expectEqual(Area{ .x1 = 1029, .y1 = 30, .x2 = 1755, .y2 = 600 }, usableArea(r, panel, p).windows);
    // Less than half the head left: the whole width again.
    const narrow: Area = .{ .x1 = 1024, .y1 = 0, .x2 = 1400, .y2 = 600 };
    try testing.expectEqual(Area{ .x1 = 1024, .y1 = 0, .x2 = 1824, .y2 = 600 }, usableArea(r, narrow, .{}).windows);
}

test "window areas leave the Dock and the icons beside it" {
    const u = usableArea(.{ .x = 0, .y = 0, .w = 1024, .h = 768 }, null, .{});
    const right: Dock = .{ .on_right_side = true, .touches_head = true };
    try testing.expectEqual(u.windows, windowArea(u, right, .{}));
    try testing.expectEqual(@as(i32, 960), windowArea(u, right, .{ .no_window_over_dock = true }).x2);
    // The Dock on another head leaves this one whole.
    try testing.expectEqual(@as(i32, 1024), windowArea(u, .{ .on_right_side = true, .touches_head = false }, .{ .no_window_over_dock = true }).x2);
    // Vertical icons on the Dock's side take its column; on the other side
    // they do not (their own column comes from wScreenUpdateUsableArea).
    const vr: UsablePrefs = .{ .no_window_over_icons = true, .icon_yard = .{ .vertical = true, .top = true, .right = true } };
    try testing.expectEqual(@as(i32, 960), windowArea(u, right, vr).x2);
    try testing.expectEqual(@as(i32, 0), windowArea(u, .{ .on_right_side = false, .touches_head = true }, vr).x1);
}

test "the work area spans every head's icon area" {
    const a = usableArea(two[0], .{ .x1 = 0, .y1 = 0, .x2 = 1024, .y2 = 740 }, .{});
    const b = usableArea(two[1], .{ .x1 = 1024, .y1 = 20, .x2 = 1824, .y2 = 600 }, .{});
    try testing.expectEqual(Area{ .x1 = 0, .y1 = 0, .x2 = 1824, .y2 = 740 }, workarea(&.{ a, b }, 1824, 768));
}
