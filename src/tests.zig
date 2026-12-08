//! Root of the unit tests (`zig build test`). Import each module with
//! tests here; this binary does not link wlroots.

test {
    _ = @import("std");
    _ = @import("render/font.zig");
    _ = @import("wm/placement.zig");
    _ = @import("config/proplist.zig");
    _ = @import("config/gnustep_paths.zig");
    _ = @import("config/defaults.zig");
    _ = @import("config/defaults/window_attributes.zig");
    _ = @import("render/raster.zig");
}
