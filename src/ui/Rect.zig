//! A rectangle in logical pixels: its top-left corner and its size.

const Rect = @This();

x: i32 = 0,
y: i32 = 0,
w: i32 = 0,
h: i32 = 0,

pub fn contains(r: Rect, x: i32, y: i32) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}

/// The rectangle `n` pixels in from each side.
pub fn inset(r: Rect, n: i32) Rect {
    return .{ .x = r.x + n, .y = r.y + n, .w = r.w - 2 * n, .h = r.h - 2 * n };
}

/// What is left of the rectangle without `n` pixels at its left.
pub fn cutLeft(r: Rect, n: i32) Rect {
    return .{ .x = r.x + n, .y = r.y, .w = r.w - n, .h = r.h };
}
