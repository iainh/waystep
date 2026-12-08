//! Root of the unit tests (`zig build test`). Import each module with
//! tests here; this binary does not link wlroots.

test {
    _ = @import("std");
    _ = @import("render/font.zig");
    _ = @import("wm/placement.zig");
}
