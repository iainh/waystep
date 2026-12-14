//! The motion of an application icon bounce (superfluous.c): the
//! offsets doAppBounce moves the icon by, and bounceDirection.

const std = @import("std");

/// BOUNCE_HZ, BOUNCE_DELAY, BOUNCE_HEIGHT, BOUNCE_LENGTH, BOUNCE_DAMP and
/// URGENT_BOUNCE_DELAY.
const hz = 25;
pub const delay_ms = 1000 / hz;
const height = 24.0;
const length = 0.3;
const damp = 0.6;
pub const urgent_delay_ms = 3000;
/// The launch bounce: full-height hops with a rest of this many ticks
/// between them, until the launch ends or for at most launch_cap_ms.
pub const launch_rest_ticks = 6;
pub const launch_cap_ms = 15000;

pub const Dir = enum { left, right, top, bottom };

/// The state doAppBounce keeps between ticks: `count` and `pow`.
pub const Motion = struct {
    count: u32 = 0,
    pow: u32 = 0,

    /// One tick of doAppBounce: the offset of the icon from its place,
    /// or null once the bounces have died down.
    pub fn next(m: *Motion) ?i32 {
        const ticks = hz * length;
        const s = @sqrt(height) / (ticks / 2.0);
        while (true) {
            const h = height * std.math.pow(f64, damp, @floatFromInt(m.pow));
            const sqrt_h = @sqrt(h);
            if (h <= 3) return null;
            const x = s * @as(f64, @floatFromInt(m.count)) - sqrt_h;
            if (x > sqrt_h) {
                m.pow += 1;
                m.count = 0;
                continue;
            }
            m.count += 1;
            return @intFromFloat(h - x * x);
        }
    }
};

/// bounceDirection: away from the nearest screen edge, or for a docked
/// icon from the edge its Dock or Clip runs along.
pub fn direction(x: i32, y: i32, size: i32, scr_w: i32, scr_h: i32, docked: bool, xindex: i32, yindex: i32) Dir {
    const l = x;
    const r = scr_w - x - size;
    const t = y;
    const b = scr_h - y - size;
    const horiz: Dir, const h = if (l < r) .{ .left, l } else .{ .right, r };
    const vert: Dir, const v = if (t < b) .{ .top, t } else .{ .bottom, b };
    const ax = @abs(xindex);
    const ay = @abs(yindex);
    if (docked and ax != ay) return if (ax < ay) horiz else vert;
    return if (h < v) horiz else vert;
}

test "doAppBounce offsets" {
    var m: Motion = .{};
    var offs: [32]i32 = undefined;
    var n: usize = 0;
    while (m.next()) |o| : (n += 1) offs[n] = o;
    // Five bounces of 8, 6, 5, 4 and 3 ticks, each damped by 0.6.
    try std.testing.expectEqualSlices(i32, &.{
        0, 11, 18, 23, 23, 21, 15, 5,
        0, 8,  13, 14, 12, 6,  0,  5,
        8, 7,  3,  0,  4,  5,  2,  0,
        2, 2,
    }, offs[0..n]);
}

test "bounceDirection" {
    // The Dock's tile on the right edge bounces to the left.
    try std.testing.expectEqual(Dir.right, direction(960, 64, 64, 1024, 768, true, 0, 1));
    // An icon in the bottom-left corner bounces up.
    try std.testing.expectEqual(Dir.bottom, direction(0, 704, 64, 1024, 768, false, 0, 0));
}
