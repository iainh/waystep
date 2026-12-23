//! Window placement: a port of PlaceWindow and its helpers from Window
//! Maker's placement.c, including its quirks:
//!
//! - New windows have no frame yet, so their frame size comes from the fixed
//!   TITLEBAR_HEIGHT (18) and RESIZEBAR_HEIGHT (8), not the real titlebar.
//! - Every helper adds the frame size to its own copy of the size, so auto
//!   placement adds it once and its centre test adds it a second time.
//! - The final clamp uses the size the caller passed (the client size).

const std = @import("std");

pub const TITLEBAR_HEIGHT = 18;
pub const RESIZEBAR_HEIGHT = 8;
pub const PLACETEST_HSTEP = 8;
pub const PLACETEST_VSTEP = 8;

pub const Mode = enum { manual, cascade, smart, auto, random, center };

/// WArea: x2 and y2 are exclusive.
pub const Area = struct { x1: i32, y1: i32, x2: i32, y2: i32 };

/// Another managed window, as placement sees it.
pub const Other = struct {
    /// frame_x, frame_y: the outer corner of the frame's border.
    x: i32,
    y: i32,
    /// frame->core->width and height (without the border).
    width: i32,
    height: i32,
    /// Its stacking level is below WMNormalLevel.
    sunken: bool = false,
    /// flags.mapped, or shaded on the current workspace and neither
    /// miniaturized nor hidden.
    visible: bool = true,
};

/// The window being placed.
pub const NewWindow = struct {
    has_titlebar: bool = true,
    has_resizebar: bool = true,
    has_border: bool = true,
    /// frame->top_width and bottom_width when the window already has a frame.
    frame: ?struct { top: i32, bottom: i32 } = null,
};

pub const Params = struct {
    mode: Mode = .auto,
    /// WindowPlaceOrigin.
    origin_x: i32 = 64,
    origin_y: i32 = 0,
    /// The usable area of the head under the pointer.
    area: Area,
    /// scr->frame_border_width.
    border_width: i32 = 1,
    /// WMFontHeight(title_font) + (clearance + TITLEBAR_EXTEND_SPACE) * 2,
    /// clamped to the title min and max heights: the cascade step.
    title_height: i32,
    /// scr->cascade_index, updated in place.
    cascade_index: *i32,
    /// rand() for random placement.
    rand: ?*const fn () i32 = null,
};

pub const Point = struct { x: i32, y: i32 };

/// Sizes are C `unsigned int`; this mirrors set_width_height on a copy.
const Size = struct { w: i64, h: i64 };

fn frameSize(win: NewWindow, p: Params, s: Size) Size {
    var r = s;
    if (win.frame) |f| {
        r.h += f.top + f.bottom;
    } else {
        if (win.has_titlebar) r.h += TITLEBAR_HEIGHT;
        if (win.has_resizebar) r.h += RESIZEBAR_HEIGHT;
    }
    if (win.has_border) {
        r.h += 2 * p.border_width;
        r.w += 2 * p.border_width;
    }
    return r;
}

fn xOrigin(p: Params) i32 {
    return @max(p.area.x1, p.origin_x);
}

fn yOrigin(p: Params) i32 {
    return @max(p.area.y1, p.origin_y);
}

/// calcIntersectionLength.
pub fn intersectionLength(p1_: i32, l1_: i32, p2_: i32, l2_: i32) i32 {
    var p1 = p1_;
    var l1 = l1_;
    var p2 = p2_;
    var l2 = l2_;
    if (p1 > p2) {
        std.mem.swap(i32, &p1, &p2);
        std.mem.swap(i32, &l1, &l2);
    }
    if (p1 + l1 < p2) return 0;
    if (p2 + l2 < p1 + l1) return l2;
    return p1 + l1 - p2;
}

/// calcIntersectionArea.
pub fn intersectionArea(x1: i32, y1: i32, w1: i32, h1: i32, x2: i32, y2: i32, w2: i32, h2: i32) i32 {
    return intersectionLength(x1, w1, x2, w2) * intersectionLength(y1, h1, y2, h2);
}

fn sumOfCoveredAreas(others: []const Other, x: i32, y: i32, w: i32, h: i32) i32 {
    var sum: i32 = 0;
    for (others) |o| {
        if (o.sunken) continue;
        // Saturating: a thousand windows each covering the head add up
        // past an i32.
        if (o.visible) sum +|= intersectionArea(o.x, o.y, o.width, o.height, x, y, w, h);
    }
    return sum;
}

fn overlaps(o: Other, x: i64, y: i64, w: i64, h: i64, ignore_sunken: bool) bool {
    if (ignore_sunken and o.sunken) return false;
    return o.x < x + w and o.x + o.width > x and o.y < y + h and o.y + o.height > y and o.visible;
}

fn hasSpace(others: []const Other, x: i64, y: i64, w: i64, h: i64, ignore_sunken: bool) bool {
    for (others) |o| {
        if (overlaps(o, x, y, w, h, ignore_sunken)) return false;
    }
    return true;
}

fn smartPlace(win: NewWindow, p: Params, others: []const Other, size: Size) Point {
    const s = frameSize(win, p, size);
    const w: i32 = @intCast(s.w);
    const h: i32 = @intCast(s.h);
    const a = p.area;
    const sx = xOrigin(p);
    var test_y: i32 = yOrigin(p);
    var min_isect: i32 = std.math.maxInt(i32);
    var min_x = sx;
    var min_y = test_y;

    while (test_y + s.h < a.y2) : (test_y += PLACETEST_VSTEP) {
        var test_x = sx;
        while (test_x + s.w < a.x2) : (test_x += PLACETEST_HSTEP) {
            const sum = sumOfCoveredAreas(others, test_x, test_y, w, h);
            if (sum < min_isect) {
                min_isect = sum;
                min_x = test_x;
                min_y = test_y;
            }
        }
    }

    const from_x = @max(min_x - PLACETEST_HSTEP + 1, xOrigin(p));
    var to_x = min_x + PLACETEST_HSTEP;
    if (to_x + w > a.x2) to_x = a.x2 - w;
    const from_y = @max(min_y - PLACETEST_VSTEP + 1, yOrigin(p));
    var to_y = min_y + PLACETEST_VSTEP;
    if (to_y + h > a.y2) to_y = a.y2 - h;

    var tx = from_x;
    while (tx < to_x) : (tx += 1) {
        var ty = from_y;
        while (ty < to_y) : (ty += 1) {
            const sum = sumOfCoveredAreas(others, tx, ty, w, h);
            if (sum < min_isect) {
                min_isect = sum;
                min_x = tx;
                min_y = ty;
            }
        }
    }
    return .{ .x = min_x, .y = min_y };
}

fn centerPlace(win: NewWindow, p: Params, size: Size) ?Point {
    const s = frameSize(win, p, size);
    const a = p.area;
    if (s.w > a.x2 - a.x1 or s.h > a.y2 - a.y1) return null;
    return .{
        .x = @intCast(@divTrunc(a.x1 + a.x2 - s.w, 2)),
        .y = @intCast(@divTrunc(a.y1 + a.y2 - s.h, 2)),
    };
}

fn autoPlace(win: NewWindow, p: Params, others: []const Other, size: Size, ignore_sunken: bool) ?Point {
    const s = frameSize(win, p, size);
    const sw = p.area.x2 - p.area.x1;
    const sh = p.area.y2 - p.area.y1;

    // Centre first. The centre test adds the frame size a second time.
    if (centerPlace(win, p, s)) |pt| {
        if (hasSpace(others, pt.x, pt.y, s.w, s.h, false)) return pt;
    }

    // fvwm2's smart placement. Compares against the area's size, not its
    // far edge, as the original does.
    var y: i64 = yOrigin(p);
    while (y + s.h < sh) : (y += PLACETEST_VSTEP) {
        var x: i64 = xOrigin(p);
        while (x + s.w < sw) : (x += PLACETEST_HSTEP) {
            if (hasSpace(others, x, y, s.w, s.h, ignore_sunken))
                return .{ .x = @intCast(x), .y = @intCast(y) };
        }
    }
    return null;
}

fn cascadePlace(win: NewWindow, p: Params, size: Size) Point {
    const s = frameSize(win, p, size);
    const idx = p.cascade_index.*;
    var pt: Point = .{ .x = p.title_height * idx + xOrigin(p), .y = p.title_height * idx + yOrigin(p) };
    if (s.w + pt.x > p.area.x2 or s.h + pt.y > p.area.y2) {
        p.cascade_index.* = 0;
        pt = .{ .x = xOrigin(p), .y = yOrigin(p) };
    }
    return pt;
}

fn randomPlace(win: NewWindow, p: Params, size: Size) Point {
    const s = frameSize(win, p, size);
    var w: i64 = (p.area.x2 - xOrigin(p)) - s.w;
    var h: i64 = (p.area.y2 - yOrigin(p)) - s.h;
    if (w < 1) w = 1;
    if (h < 1) h = 1;
    const r = p.rand orelse return .{ .x = xOrigin(p), .y = yOrigin(p) };
    return .{
        .x = xOrigin(p) + @as(i32, @intCast(@mod(@as(i64, r()), w))),
        .y = yOrigin(p) + @as(i32, @intCast(@mod(@as(i64, r()), h))),
    };
}

/// PlaceWindow: returns the frame position for a client of the given size.
/// `others` are the other managed windows. Manual placement is interactive
/// in Window Maker; until it exists it behaves as auto placement.
pub fn place(p: Params, others: []const Other, win: NewWindow, width: i32, height: i32) Point {
    const size: Size = .{ .w = width, .h = height };
    var pt: Point = .{ .x = 0, .y = 0 };
    switch (p.mode) {
        .smart => pt = smartPlace(win, p, others, size),
        .random => pt = randomPlace(win, p, size),
        .center, .auto, .manual, .cascade => blk: {
            if (p.mode == .center) {
                if (centerPlace(win, p, size)) |c| {
                    pt = c;
                    break :blk;
                }
            }
            if (p.mode != .cascade) {
                if (autoPlace(win, p, others, size, false)) |c| {
                    pt = c;
                    break :blk;
                }
                if (autoPlace(win, p, others, size, true)) |c| {
                    pt = c;
                    break :blk;
                }
                p.cascade_index.* += 1;
            }
            pt = cascadePlace(win, p, size);
            if (p.mode == .cascade) p.cascade_index.* += 1;
        },
    }

    // Clip to the usable area using the client size.
    if (pt.x + width > p.area.x2) pt.x = p.area.x2 - width;
    if (pt.x < p.area.x1) pt.x = p.area.x1;
    if (pt.y + height > p.area.y2) pt.y = p.area.y2 - height;
    if (pt.y < p.area.y1) pt.y = p.area.y1;
    return pt;
}

const testing = std.testing;

test "auto placement centres a lone window with the doubled frame size" {
    var idx: i32 = 0;
    const p: Params = .{ .area = .{ .x1 = 0, .y1 = 0, .x2 = 1024, .y2 = 768 }, .title_height = 22, .cascade_index = &idx };
    // 300x200 becomes 302x228, then 304x256 in the centre test:
    // ((1024 - 304) / 2, (768 - 256) / 2). Measured in real Window Maker.
    try testing.expectEqual(Point{ .x = 360, .y = 256 }, place(p, &.{}, .{}, 300, 200));
    var idx2: i32 = 0;
    const p2: Params = .{ .area = .{ .x1 = 0, .y1 = 0, .x2 = 800, .y2 = 600 }, .title_height = 22, .cascade_index = &idx2 };
    try testing.expectEqual(Point{ .x = 248, .y = 172 }, place(p2, &.{}, .{}, 300, 200));
}

test "auto placement scans from the origin when the centre is taken" {
    var idx: i32 = 0;
    const p: Params = .{ .area = .{ .x1 = 0, .y1 = 0, .x2 = 800, .y2 = 600 }, .title_height = 22, .cascade_index = &idx };
    // A full-height window over the centre and the left side: the scan
    // steps 8 px from x=64 to the first x clear of it, 64 + 37 * 8 = 360.
    const left: Other = .{ .x = 0, .y = 0, .width = 360, .height = 600 };
    try testing.expectEqual(Point{ .x = 360, .y = 0 }, place(p, &.{left}, .{}, 300, 200));
    // A sunken window is ignored only on the second pass.
    const sunken: Other = .{ .x = 0, .y = 0, .width = 800, .height = 600, .sunken = true };
    try testing.expectEqual(Point{ .x = 64, .y = 0 }, place(p, &.{sunken}, .{}, 300, 200));
    try testing.expectEqual(@as(i32, 0), idx);
}

test "auto placement falls back to cascade and bumps the index first" {
    var idx: i32 = 0;
    const p: Params = .{ .area = .{ .x1 = 0, .y1 = 0, .x2 = 800, .y2 = 600 }, .title_height = 22, .cascade_index = &idx };
    const full: Other = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    try testing.expectEqual(Point{ .x = 64 + 22, .y = 22 }, place(p, &.{full}, .{}, 300, 200));
    try testing.expectEqual(@as(i32, 1), idx);
    try testing.expectEqual(Point{ .x = 64 + 44, .y = 44 }, place(p, &.{full}, .{}, 300, 200));
}

test "cascade wraps and the final clamp uses the client size" {
    var idx: i32 = 0;
    const p: Params = .{ .mode = .cascade, .area = .{ .x1 = 0, .y1 = 0, .x2 = 400, .y2 = 300 }, .title_height = 22, .cascade_index = &idx };
    // 300 wide + 64 origin + 2 border = 366 <= 400 fits at index 0.
    try testing.expectEqual(Point{ .x = 64, .y = 0 }, place(p, &.{}, .{}, 300, 200));
    try testing.expectEqual(@as(i32, 1), idx);
    // Index 1: 86 + 302 = 388 fits; 22 + 228 = 250 fits.
    try testing.expectEqual(Point{ .x = 86, .y = 22 }, place(p, &.{}, .{}, 300, 200));
    // Index 2: 108 + 302 > 400 wraps to the origin.
    try testing.expectEqual(Point{ .x = 64, .y = 0 }, place(p, &.{}, .{}, 300, 200));
    try testing.expectEqual(@as(i32, 1), idx);
    // A client wider than the area is clamped to x1 after x2 - width < 0.
    var idx2: i32 = 0;
    const q: Params = .{ .mode = .cascade, .area = .{ .x1 = 0, .y1 = 0, .x2 = 200, .y2 = 300 }, .title_height = 22, .cascade_index = &idx2 };
    try testing.expectEqual(Point{ .x = 0, .y = 0 }, place(q, &.{}, .{}, 250, 100));
}

test "intersection length handles containment and order" {
    try testing.expectEqual(@as(i32, 0), intersectionLength(0, 10, 11, 5));
    try testing.expectEqual(@as(i32, 0), intersectionLength(0, 10, 10, 5));
    try testing.expectEqual(@as(i32, 3), intersectionLength(0, 10, 2, 3));
    try testing.expectEqual(@as(i32, 4), intersectionLength(6, 5, 0, 10));
    try testing.expectEqual(@as(i32, 12), intersectionArea(0, 0, 10, 10, 6, 7, 5, 5));
}
