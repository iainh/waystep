
const Rect = @This();

x: i32 = 0,
y: i32 = 0,
w: i32 = 0,
h: i32 = 0,

pub fn contains(r: Rect, x: i32, y: i32) bool {
    return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
}
