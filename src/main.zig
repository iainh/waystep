//! waystep: a Wayland compositor that reimplements Window Maker 0.96.0.

const c = @import("c");

pub fn main() void {
    c.ws_log_init(c.WLR_INFO);
    c.ws_log(c.WLR_INFO, "waystep: the compositor core is not built yet");
}
