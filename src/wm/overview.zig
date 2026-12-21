//! Where the overview shows each window: a grid of thumbnails in rows,
//! the windows ordered by where they are on the screen, each scaled down
//! (never up) to fit its cell with its shape kept.

const std = @import("std");
const moveres = @import("moveres.zig");

pub const Rect = moveres.Rect;
pub const Area = moveres.Area;

/// The space around and between thumbnails.
pub const gap = 24;

/// The most windows the overview shows on one head.
pub const max_windows = 64;

/// Sets `out[i]` to where `frames[i]` shows in `a`. Of every column
/// count, the one that shows the windows largest in total wins. Windows
/// are sorted into rows by their centres from top to bottom, and each
/// row from left to right; a short last row is centred.
pub fn layout(a: Area, frames: []const Rect, out: []Rect) void {
    const n = @min(frames.len, out.len, max_windows);
    if (n == 0) return;
    const w = a.x2 - a.x1 - 2 * gap;
    const h = a.y2 - a.y1 - 2 * gap;
    var cols: usize = 1;
    var best: f64 = -1;
    for (1..n + 1) |k| {
        const rows = (n + k - 1) / k;
        var total: f64 = 0;
        for (frames[0..n]) |f| {
            const s = scale(f, cellW(w, k), cellH(h, rows));
            total += s * s * @as(f64, @floatFromInt(f.w)) * @as(f64, @floatFromInt(f.h));
        }
        if (total > best) {
            best = total;
            cols = k;
        }
    }
    const rows = (n + cols - 1) / cols;
    const cw = cellW(w, cols);
    const ch = cellH(h, rows);

    // Top to bottom by centre, then each row left to right.
    var order: [max_windows]usize = undefined;
    for (0..n) |i| order[i] = i;
    const Ctx = struct {
        frames: []const Rect,
        fn cy(ctx: @This(), i: usize) i32 {
            return ctx.frames[i].y + @divTrunc(ctx.frames[i].h, 2);
        }
        fn cx(ctx: @This(), i: usize) i32 {
            return ctx.frames[i].x + @divTrunc(ctx.frames[i].w, 2);
        }
        fn byY(ctx: @This(), p: usize, q: usize) bool {
            return ctx.cy(p) < ctx.cy(q) or (ctx.cy(p) == ctx.cy(q) and p < q);
        }
        fn byX(ctx: @This(), p: usize, q: usize) bool {
            return ctx.cx(p) < ctx.cx(q) or (ctx.cx(p) == ctx.cx(q) and p < q);
        }
    };
    const ctx: Ctx = .{ .frames = frames };
    std.mem.sort(usize, order[0..n], ctx, Ctx.byY);
    var row: usize = 0;
    while (row * cols < n) : (row += 1) {
        const first = row * cols;
        const last = @min(n, first + cols);
        std.mem.sort(usize, order[first..last], ctx, Ctx.byX);
        const in_row: i32 = @intCast(last - first);
        const indent = @divTrunc((@as(i32, @intCast(cols)) - in_row) * cw, 2);
        for (order[first..last], 0..) |i, col| {
            const f = frames[i];
            const s = scale(f, cw, ch);
            const tw: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(f.w)) * s));
            const th: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(f.h)) * s));
            const x0 = a.x1 + gap + indent + @as(i32, @intCast(col)) * cw;
            const y0 = a.y1 + gap + @as(i32, @intCast(row)) * ch;
            out[i] = .{ .x = x0 + @divTrunc(cw - tw, 2), .y = y0 + @divTrunc(ch - th, 2), .w = tw, .h = th };
        }
    }
}

fn cellW(w: i32, cols: usize) i32 {
    return @divTrunc(w, @as(i32, @intCast(cols)));
}

fn cellH(h: i32, rows: usize) i32 {
    return @divTrunc(h, @as(i32, @intCast(rows)));
}

/// How much `f` shrinks to fit a cell with `gap` around it, at most 1.
fn scale(f: Rect, cw: i32, ch: i32) f64 {
    if (f.w <= 0 or f.h <= 0) return 0;
    const sx = @as(f64, @floatFromInt(@max(cw - gap, 1))) / @as(f64, @floatFromInt(f.w));
    const sy = @as(f64, @floatFromInt(@max(ch - gap, 1))) / @as(f64, @floatFromInt(f.h));
    return @min(1, sx, sy);
}

const testing = std.testing;

test "one window that fits keeps its size, centred" {
    var out: [1]Rect = undefined;
    layout(.{ .x1 = 0, .y1 = 0, .x2 = 1280, .y2 = 800 }, &.{.{ .x = 10, .y = 10, .w = 800, .h = 600 }}, &out);
    try testing.expectEqual(Rect{ .x = 240, .y = 100, .w = 800, .h = 600 }, out[0]);
}

test "windows go in rows by where they are, a short last row centred" {
    // Given in focus order: A top right (centre just above B's), B top
    // left, C at the bottom.
    const frames = [_]Rect{
        .{ .x = 700, .y = 90, .w = 600, .h = 400 },
        .{ .x = 50, .y = 100, .w = 600, .h = 400 },
        .{ .x = 300, .y = 500, .w = 600, .h = 400 },
    };
    var out: [3]Rect = undefined;
    layout(.{ .x1 = 0, .y1 = 0, .x2 = 1280, .y2 = 800 }, &frames, &out);
    // Two columns of 616 by two rows of 376; 352 / 400 = 0.88 of each.
    try testing.expectEqualSlices(Rect, &.{
        .{ .x = 684, .y = 36, .w = 528, .h = 352 },
        .{ .x = 68, .y = 36, .w = 528, .h = 352 },
        .{ .x = 376, .y = 412, .w = 528, .h = 352 },
    }, &out);
}
