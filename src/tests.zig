//! Root of the unit tests (`zig build test`). Import each module with
//! tests here; this binary does not link wlroots.

test {
    _ = @import("std");
    _ = @import("render/font.zig");
    _ = @import("wm/placement.zig");
    _ = @import("wm/moveres.zig");
    _ = @import("wm/maximize.zig");
    _ = @import("wm/xinerama.zig");
    _ = @import("wm/outputscale.zig");
    _ = @import("wm/outputlayout.zig");
    _ = @import("wm/notch.zig");
    _ = @import("cursortheme.zig");
    _ = @import("input.zig");
    _ = @import("wm/client.zig");
    _ = @import("config/proplist.zig");
    _ = @import("config/gnustep_paths.zig");
    _ = @import("config/xdg_paths.zig");
    _ = @import("config/defaults.zig");
    _ = @import("config/defaults/window_attributes.zig");
    _ = @import("render/raster.zig");
    _ = @import("render/xbm.zig");
    _ = @import("wm/pixmaps.zig");
    _ = @import("wm/texture.zig");
    _ = @import("wm/theme.zig");
    _ = @import("wm/workspace.zig");
    _ = @import("wm/wsmap.zig");
    _ = @import("wm/bounce.zig");
    _ = @import("wm/wsback.zig");
    _ = @import("ui/wings.zig");
    _ = @import("ui/complete.zig");
    _ = @import("ui/dialog.zig");
    _ = @import("session.zig");
    _ = @import("wmaker_inst.zig");
    _ = @import("wm/menucmd.zig");
    _ = @import("wm/menuparser.zig");
    _ = @import("wm/menu.zig");
    _ = @import("wm/rootmenu.zig");
    _ = @import("wm/xdgmenu.zig");
    _ = @import("wm/iconyard.zig");
    _ = @import("wm/icon.zig");
    _ = @import("filechooser.zig");
    _ = @import("dockapps.zig");
    _ = @import("clienticon.zig");
    _ = @import("xdnd.zig");
    _ = @import("toplevelicon.zig");
    _ = @import("docks.zig");
    _ = @import("tools/common.zig");
    _ = @import("tools/fontconv.zig");
    _ = @import("tools/setstyle.zig");
    _ = @import("tools/getstyle.zig");
    _ = @import("tools/iconsets.zig");
    _ = @import("tools/wdefaults.zig");
    _ = @import("tools/setbg.zig");
    _ = @import("tools/default.zig");
}
