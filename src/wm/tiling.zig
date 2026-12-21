//! Windows side by side: which sides of a window other windows or the
//! screen's edges cover (those cast no shadow), and the windows along a
//! split line that a resize moves together.
//!
//! Rects are frames with their borders, x and y inclusive and w and h
//! their sizes. Two windows touch when one's edge is where the other's
//! opposite edge starts.

const std = @import("std");
const moveres = @import("moveres.zig");

pub const Rect = moveres.Rect;
pub const Area = moveres.Area;

/// The sides of a window something is against.
pub const Sides = packed struct(u4) { left: bool = false, top: bool = false, right: bool = false, bottom: bool = false };

/// The most windows the searches look at.
pub const max_windows = 64;

/// Thin rects just outside `a`'s edges, for `coveredSides`: a window
/// against the area's edge counts as covered there.
pub fn walls(a: Area) [4]Rect {
    const w = a.x2 - a.x1;
    const h = a.y2 - a.y1;
    return .{
        .{ .x = a.x1 - 1, .y = a.y1, .w = 1, .h = h },
        .{ .x = a.x1, .y = a.y1 - 1, .w = w, .h = 1 },
        .{ .x = a.x2, .y = a.y1, .w = 1, .h = h },
        .{ .x = a.x1, .y = a.y2, .w = w, .h = 1 },
    };
}

/// The sides of `r` whose whole length touches rects in `others`.
pub fn coveredSides(r: Rect, others: []const Rect) Sides {
    return .{
        .left = sideCovered(r, others, .x, r.x, false),
        .top = sideCovered(r, others, .y, r.y, false),
        .right = sideCovered(r, others, .x, r.x + r.w, true),
        .bottom = sideCovered(r, others, .y, r.y + r.h, true),
    };
}

const Axis = enum { x, y };

/// Whether the rects touching the line at `pos` on `axis` from the far
/// (`far`: the right or bottom side of `r`) or near side cover `r`'s span
/// along it.
fn sideCovered(r: Rect, others: []const Rect, axis: Axis, pos: i32, far: bool) bool {
    const lo = if (axis == .x) r.y else r.x;
    const hi = lo + (if (axis == .x) r.h else r.w);
    if (hi <= lo) return false;
    var spans: [max_windows + 16][2]i32 = undefined;
    var n: usize = 0;
    for (others) |o| {
        // The edge of `o` that would be on the line.
        const edge = if (axis == .x) (if (far) o.x else o.x + o.w) else (if (far) o.y else o.y + o.h);
        if (edge != pos) continue;
        const a = if (axis == .x) o.y else o.x;
        const b = a + (if (axis == .x) o.h else o.w);
        if (b <= lo or a >= hi or n == spans.len) continue;
        spans[n] = .{ @max(a, lo), @min(b, hi) };
        n += 1;
    }
    std.mem.sortUnstable([2]i32, spans[0..n], {}, struct {
        fn lt(_: void, p: [2]i32, q: [2]i32) bool {
            return p[0] < q[0];
        }
    }.lt);
    var reached = lo;
    for (spans[0..n]) |s| {
        if (s[0] > reached) return false;
        reached = @max(reached, s[1]);
    }
    return reached >= hi;
}

/// Splits `a` into one cell for each of `out`, row by row: ⌈√n⌉ columns
/// and as many rows as they need, the last row's cells widened to fill
/// it. Neighbouring cells touch, so the windows in them tile.
pub fn grid(a: Area, out: []Rect) void {
    const n: i32 = @intCast(out.len);
    if (n == 0) return;
    const cols: i32 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(n)))));
    const rows = @divTrunc(n + cols - 1, cols);
    const w = a.x2 - a.x1;
    const h = a.y2 - a.y1;
    for (out, 0..) |*r, i_| {
        const i: i32 = @intCast(i_);
        const row = @divTrunc(i, cols);
        const in_row = if (row == rows - 1) n - row * cols else cols;
        const col = i - row * cols;
        const x1 = a.x1 + @divTrunc(w * col, in_row);
        const x2 = a.x1 + @divTrunc(w * (col + 1), in_row);
        const y1 = a.y1 + @divTrunc(h * row, rows);
        const y2 = a.y1 + @divTrunc(h * (row + 1), rows);
        r.* = .{ .x = x1, .y = y1, .w = x2 - x1, .h = y2 - y1 };
    }
}

/// The windows on a split line: `before` have their right (or bottom)
/// edge on it, `after` their left (or top) edge. Bit i is `rects[i]`.
pub const Line = struct {
    vertical: bool,
    pos: i32,
    before: u64 = 0,
    after: u64 = 0,

    pub fn has(l: Line, i: usize) bool {
        return (l.before | l.after) & bit(i) != 0;
    }
};

fn bit(i: usize) u64 {
    return @as(u64, 1) << @intCast(i);
}

/// The split line through `rects[i]`'s right or left edge (`vertical`)
/// or bottom or top edge, `far` choosing the right or bottom one: every
/// window with an edge on it that reaches across it to another, starting
/// from `rects[i]`. Null when nothing is across it.
pub fn splitLine(rects: []const Rect, i: usize, vertical: bool, far: bool) ?Line {
    const n = @min(rects.len, max_windows);
    const r = rects[i];
    var l: Line = .{
        .vertical = vertical,
        .pos = if (vertical) (if (far) r.x + r.w else r.x) else (if (far) r.y + r.h else r.y),
    };
    if (far) l.before = bit(i) else l.after = bit(i);
    var changed = true;
    while (changed) {
        changed = false;
        for (rects[0..n], 0..) |o, j| {
            if (l.has(j)) continue;
            const near_edge = if (vertical) o.x else o.y;
            const far_edge = if (vertical) o.x + o.w else o.y + o.h;
            if (near_edge == l.pos and acrossAny(rects[0..n], o, l.before, vertical)) {
                l.after |= bit(j);
                changed = true;
            } else if (far_edge == l.pos and acrossAny(rects[0..n], o, l.after, vertical)) {
                l.before |= bit(j);
                changed = true;
            }
        }
    }
    if (l.before == 0 or l.after == 0) return null;
    return l;
}

/// Whether `o` overlaps, along the line, any rect in `set`.
fn acrossAny(rects: []const Rect, o: Rect, set: u64, vertical: bool) bool {
    for (rects, 0..) |p, j| {
        if (set & bit(j) == 0) continue;
        const overlap = if (vertical) o.y < p.y + p.h and p.y < o.y + o.h else o.x < p.x + p.w and p.x < o.x + o.w;
        if (overlap) return true;
    }
    return false;
}

/// Moves the line by `delta`, held so every window keeps at least its
/// size in `mins` (w, h) along the line's axis, and returns how far it
/// moved. Windows before it grow by that much, and those after it shrink
/// and move.
pub fn moveLine(l: Line, rects: []Rect, mins: []const [2]i32, delta_: i32) i32 {
    var delta = delta_;
    const ax: usize = if (l.vertical) 0 else 1;
    for (rects, 0..) |r, j| {
        const size = if (l.vertical) r.w else r.h;
        if (l.before & bit(j) != 0) delta = @max(delta, mins[j][ax] - size);
        if (l.after & bit(j) != 0) delta = @min(delta, size - mins[j][ax]);
    }
    for (rects, 0..) |*r, j| {
        if (l.before & bit(j) != 0) {
            if (l.vertical) r.w += delta else r.h += delta;
        } else if (l.after & bit(j) != 0) {
            if (l.vertical) {
                r.x += delta;
                r.w -= delta;
            } else {
                r.y += delta;
                r.h -= delta;
            }
        }
    }
    return delta;
}

const testing = std.testing;

test "a side covered by two windows and a side partly covered" {
    // A left half, with the right half split into a top and bottom
    // quarter, and a short window under the left half's bottom.
    const a: Rect = .{ .x = 0, .y = 0, .w = 500, .h = 700 };
    const others = [_]Rect{
        .{ .x = 500, .y = 0, .w = 500, .h = 350 },
        .{ .x = 500, .y = 350, .w = 500, .h = 350 },
        .{ .x = 100, .y = 700, .w = 200, .h = 50 },
    };
    const s = coveredSides(a, &others);
    try testing.expect(s.right);
    try testing.expect(!s.bottom);
    try testing.expect(!s.left);
    try testing.expect(!s.top);
    // A gap of one pixel between the quarters leaves the side uncovered.
    const gap = [_]Rect{ others[0], .{ .x = 500, .y = 351, .w = 500, .h = 349 } };
    try testing.expect(!coveredSides(a, &gap).right);
    // Overlapping instead of touching does not count.
    const over = [_]Rect{.{ .x = 499, .y = 0, .w = 500, .h = 700 }};
    try testing.expect(!coveredSides(a, &over).right);
}

test "the screen's edges cover a window against them" {
    const area: Area = .{ .x1 = 0, .y1 = 20, .x2 = 1000, .y2 = 700 };
    const w = walls(area);
    const s = coveredSides(.{ .x = 0, .y = 20, .w = 500, .h = 680 }, &w);
    try testing.expectEqual(Sides{ .left = true, .top = true, .right = false, .bottom = true }, s);
    // One pixel in from the edge is not against it.
    try testing.expectEqual(Sides{}, coveredSides(.{ .x = 1, .y = 21, .w = 500, .h = 600 }, &w));
}

test "a split line reaches across to the windows beside it" {
    // Quarters on the left, a half on the right, and a window elsewhere
    // whose left edge is on the same line but below the screen.
    const rects = [_]Rect{
        .{ .x = 0, .y = 0, .w = 500, .h = 350 }, // top left
        .{ .x = 0, .y = 350, .w = 500, .h = 350 }, // bottom left
        .{ .x = 500, .y = 0, .w = 500, .h = 700 }, // right half
        .{ .x = 500, .y = 800, .w = 100, .h = 100 }, // not across
    };
    // From the top left quarter's right edge: the right half, then the
    // bottom left quarter through it.
    const l = splitLine(&rects, 0, true, true).?;
    try testing.expectEqual(@as(u64, 0b0011), l.before);
    try testing.expectEqual(@as(u64, 0b0100), l.after);
    try testing.expectEqual(@as(i32, 500), l.pos);
    // The quarters' shared edge reaches the right half? No: nothing is
    // below the top left quarter on the right, but the bottom left is.
    const h = splitLine(&rects, 0, false, true).?;
    try testing.expectEqual(@as(u64, 0b0001), h.before);
    try testing.expectEqual(@as(u64, 0b0010), h.after);
    // Nothing is left of the left edge.
    try testing.expectEqual(@as(?Line, null), splitLine(&rects, 0, true, false));
}

test "moving a split line keeps each window's minimum size" {
    var rects = [_]Rect{
        .{ .x = 0, .y = 0, .w = 500, .h = 700 },
        .{ .x = 500, .y = 0, .w = 500, .h = 700 },
    };
    const l = splitLine(&rects, 0, true, true).?;
    const mins = [_][2]i32{ .{ 100, 100 }, .{ 300, 100 } };
    // Asked for 250 to the right, the right window stops it at 200.
    try testing.expectEqual(@as(i32, 200), moveLine(l, &rects, &mins, 250));
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 700, .h = 700 }, rects[0]);
    try testing.expectEqual(Rect{ .x = 700, .y = 0, .w = 300, .h = 700 }, rects[1]);
    // Back to the left past the left window's minimum.
    try testing.expectEqual(@as(i32, -600), moveLine(l, &rects, &mins, -650));
    try testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 100, .h = 700 }, rects[0]);
    try testing.expectEqual(Rect{ .x = 100, .y = 0, .w = 900, .h = 700 }, rects[1]);
}

test "tiling every window fills the area with touching cells" {
    const a: Area = .{ .x1 = 10, .y1 = 20, .x2 = 1011, .y2 = 720 };
    // Five: three columns, and the two in the last row share its width.
    var five: [5]Rect = undefined;
    grid(a, &five);
    try testing.expectEqualSlices(Rect, &.{
        .{ .x = 10, .y = 20, .w = 333, .h = 350 },
        .{ .x = 343, .y = 20, .w = 334, .h = 350 },
        .{ .x = 677, .y = 20, .w = 334, .h = 350 },
        .{ .x = 10, .y = 370, .w = 500, .h = 350 },
        .{ .x = 510, .y = 370, .w = 501, .h = 350 },
    }, &five);
    // Two go side by side, one takes the whole area.
    var two: [2]Rect = undefined;
    grid(a, &two);
    try testing.expectEqualSlices(Rect, &.{
        .{ .x = 10, .y = 20, .w = 500, .h = 700 },
        .{ .x = 510, .y = 20, .w = 501, .h = 700 },
    }, &two);
    var one: [1]Rect = undefined;
    grid(a, &one);
    try testing.expectEqual(Rect{ .x = 10, .y = 20, .w = 1001, .h = 700 }, one[0]);
}
