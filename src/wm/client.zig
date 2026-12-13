//! Window Maker's handling of X client hints, without X: the parts of
//! client.c (wClientGetNormalHints, wClientGetGravityOffsets), window.c
//! (getFocusMode, transient placement,
//! wWindowSetupInitialAttributes), motif.c (setupMWMHints) and wmspec.c
//! (handleWindowType, getWindowLayer) that decide a window's attributes,
//! size and position from its properties.

const std = @import("std");
const wattr = @import("../config/defaults/window_attributes.zig");

/// MIN_WINDOW_SIZE in wconfig.h.
pub const MIN_WINDOW_SIZE = 5;

/// Window levels (WindowMaker.h).
pub const DESKTOP_LEVEL = -1000;
pub const SUNKEN_LEVEL = -1;
pub const NORMAL_LEVEL = 0;
pub const FLOATING_LEVEL = 3;
pub const DOCK_LEVEL = 5;
pub const SUBMENU_LEVEL = 15;
pub const MAIN_MENU_LEVEL = 20;
pub const FULLSCREEN_LEVEL = 50;
pub const POPUP_LEVEL = 101;

/// WM_SIZE_HINTS flags.
pub const USPosition = 1 << 0;
pub const USSize = 1 << 1;
pub const PPosition = 1 << 2;
pub const PSize = 1 << 3;
pub const PMinSize = 1 << 4;
pub const PMaxSize = 1 << 5;
pub const PResizeInc = 1 << 6;
pub const PAspect = 1 << 7;
pub const PBaseSize = 1 << 8;
pub const PWinGravity = 1 << 9;

pub const Gravity = enum(u32) {
    forget = 0,
    north_west = 1,
    north = 2,
    north_east = 3,
    west = 4,
    center = 5,
    east = 6,
    south_west = 7,
    south = 8,
    south_east = 9,
    static = 10,
    _,
};

/// WM_NORMAL_HINTS as XGetWMNormalHints returns it.
pub const NormalHints = struct {
    flags: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    min_width: i32 = 0,
    min_height: i32 = 0,
    max_width: i32 = 0,
    max_height: i32 = 0,
    width_inc: i32 = 0,
    height_inc: i32 = 0,
    min_aspect_x: i32 = 0,
    min_aspect_y: i32 = 0,
    max_aspect_x: i32 = 0,
    max_aspect_y: i32 = 0,
    base_width: i32 = 0,
    base_height: i32 = 0,
    win_gravity: u32 = 0,
};

/// wClientGetNormalHints: defaults for missing hints and fixes for broken
/// ones. `screen_w` and `screen_h` are the screen size.
pub fn fixNormalHints(h_: NormalHints, screen_w: i32, screen_h: i32) NormalHints {
    var h = h_;
    // X sizes fit 16 bits; the hints are 32-bit and the size arithmetic
    // in moveres (aspect products, base-size differences) overflows on
    // values a client may send.
    const lim = 32767;
    inline for (.{ "min_width", "min_height", "max_width", "max_height", "base_width", "base_height", "width_inc", "height_inc" }) |f|
        @field(h, f) = std.math.clamp(@field(h, f), 0, lim);
    inline for (.{ "min_aspect_x", "min_aspect_y", "max_aspect_x", "max_aspect_y" }) |f|
        @field(h, f) = @min(@field(h, f), lim);
    if (h.flags & PWinGravity == 0) h.win_gravity = @backingInt(Gravity.north_west);
    if (h.flags & PMinSize == 0) {
        h.min_width = MIN_WINDOW_SIZE;
        h.min_height = MIN_WINDOW_SIZE;
    }
    if (h.flags & PBaseSize == 0) {
        h.base_width = 0;
        h.base_height = 0;
    }
    if (h.flags & PMaxSize == 0) {
        h.max_width = screen_w * 2;
        h.max_height = screen_h * 2;
    }
    if (h.min_width <= 0) h.min_width = MIN_WINDOW_SIZE;
    if (h.min_height <= 0) h.min_height = MIN_WINDOW_SIZE;
    if (h.max_width < h.min_width) h.max_width = h.min_width;
    if (h.max_height < h.min_height) h.max_height = h.min_height;
    if (h.flags & PResizeInc == 0) {
        h.width_inc = 1;
        h.height_inc = 1;
    } else {
        if (h.width_inc <= 0) h.width_inc = 1;
        if (h.height_inc <= 0) h.height_inc = 1;
    }
    if (h.flags & PAspect != 0) {
        if (h.min_aspect_x < 1) h.min_aspect_x = 1;
        if (h.min_aspect_y < 1) h.min_aspect_y = 1;
        if (h.max_aspect_x < 1) h.max_aspect_x = 1;
        if (h.max_aspect_y < 1) h.max_aspect_y = 1;
    }
    if (h.min_height > h.max_height) h.min_height = h.max_height;
    if (h.min_width > h.max_width) h.min_width = h.max_width;
    return h;
}

/// wClientGetGravityOffsets: -1, 0 or 1 for each axis.
pub fn gravityOffsets(gravity: u32) struct { x: i32, y: i32 } {
    return switch (@as(Gravity, @fromBackingInt(@intCast(gravity)))) {
        .north_west => .{ .x = -1, .y = -1 },
        .north => .{ .x = 0, .y = -1 },
        .north_east => .{ .x = 1, .y = -1 },
        .west => .{ .x = -1, .y = 0 },
        .east => .{ .x = 1, .y = 0 },
        .south_west => .{ .x = -1, .y = 1 },
        .south => .{ .x = 0, .y = 1 },
        .south_east => .{ .x = 1, .y = 1 },
        else => .{ .x = 0, .y = 0 },
    };
}

/// The client_flags Window Maker derives from a window's hints.
pub const ClientFlags = struct {
    no_titlebar: bool = false,
    no_resizebar: bool = false,
    no_border: bool = false,
    no_close_button: bool = false,
    no_miniaturize_button: bool = false,
    no_miniaturizable: bool = false,
    no_resizable: bool = false,
    no_closable: bool = false,
    no_shadeable: bool = false,
    no_movable: bool = false,
    no_focusable: bool = false,
    no_appicon: bool = false,
    kill_close: bool = false,
    omnipresent: bool = false,
    skip_window_list: bool = false,
    skip_switchpanel: bool = false,
    dont_move_off: bool = false,
    no_hide_others: bool = false,
    floating: bool = false,
    sunken: bool = false,
};

pub const MWM_HINTS_FUNCTIONS = 1 << 0;
pub const MWM_HINTS_DECORATIONS = 1 << 1;
pub const MWM_FUNC_ALL = 1 << 0;
pub const MWM_FUNC_RESIZE = 1 << 1;
pub const MWM_FUNC_MINIMIZE = 1 << 3;
pub const MWM_FUNC_MAXIMIZE = 1 << 4;
pub const MWM_FUNC_CLOSE = 1 << 5;
pub const MWM_DECOR_ALL = 1 << 0;
pub const MWM_DECOR_BORDER = 1 << 1;
pub const MWM_DECOR_RESIZEH = 1 << 2;
pub const MWM_DECOR_TITLE = 1 << 3;
pub const MWM_DECOR_MINIMIZE = 1 << 5;

/// _MOTIF_WM_HINTS as getMWMHints reads it: all zero unless the property
/// has at least four items.
pub const MWMHints = struct { flags: u32 = 0, functions: u32 = 0, decorations: u32 = 0 };

pub fn mwmHintsFromProperty(data: []const u32) MWMHints {
    if (data.len < 4) return .{};
    return .{ .flags = data[0], .functions = data[1], .decorations = data[2] };
}

/// setupMWMHints (motif.c).
pub fn setupMWMHints(f: *ClientFlags, m: MWMHints) void {
    if (m.flags & MWM_HINTS_DECORATIONS != 0) {
        f.no_titlebar = true;
        f.no_close_button = true;
        f.no_miniaturize_button = true;
        f.no_resizebar = true;
        f.no_border = true;
        if (m.decorations & MWM_DECOR_ALL != 0) {
            f.no_titlebar = false;
            f.no_close_button = false;
            f.no_closable = false;
            f.no_miniaturize_button = false;
            f.no_miniaturizable = false;
            f.no_resizebar = false;
            f.no_resizable = false;
            f.no_border = false;
        }
        if (m.decorations & MWM_DECOR_BORDER != 0) f.no_border = false;
        if (m.decorations & MWM_DECOR_RESIZEH != 0) f.no_resizebar = false;
        if (m.decorations & MWM_DECOR_TITLE != 0) {
            f.no_titlebar = false;
            f.no_close_button = false;
            f.no_closable = false;
        }
        if (m.decorations & MWM_DECOR_MINIMIZE != 0) {
            f.no_miniaturize_button = false;
            f.no_miniaturizable = false;
        }
    }
    if (m.flags & MWM_HINTS_FUNCTIONS != 0) {
        f.no_closable = true;
        f.no_miniaturizable = true;
        f.no_resizable = true;
        if (m.functions & MWM_FUNC_ALL != 0) {
            f.no_closable = false;
            f.no_miniaturizable = false;
            f.no_resizable = false;
        }
        if (m.functions & (MWM_FUNC_RESIZE | MWM_FUNC_MAXIMIZE) != 0) f.no_resizable = false;
        if (m.functions & MWM_FUNC_MINIMIZE != 0) f.no_miniaturizable = false;
        if (m.functions & MWM_FUNC_CLOSE != 0) f.no_closable = false;
    }
}

/// _NET_WM_WINDOW_TYPE values Window Maker knows.
pub const WindowType = enum {
    desktop,
    dock,
    toolbar,
    menu,
    utility,
    splash,
    dialog,
    dropdown_menu,
    popup_menu,
    tooltip,
    notification,
    combo,
    dnd,
    normal,

    /// The atom name without the _NET_WM_WINDOW_TYPE_ prefix.
    pub fn atomSuffix(t: WindowType) []const u8 {
        return switch (t) {
            .dropdown_menu => "DROPDOWN_MENU",
            .popup_menu => "POPUP_MENU",
            inline else => |x| comptime upper(@tagName(x)),
        };
    }

    fn upper(comptime s: []const u8) []const u8 {
        var out: [s.len]u8 = undefined;
        for (s, 0..) |ch, i| out[i] = std.ascii.toUpper(ch);
        const final = out;
        return &final;
    }
};

fn undecorated(f: *ClientFlags) void {
    f.no_titlebar = true;
    f.no_resizable = true;
    f.no_miniaturizable = true;
    f.no_resizebar = true;
    f.no_shadeable = true;
    f.skip_window_list = true;
    f.skip_switchpanel = true;
    f.dont_move_off = true;
}

/// handleWindowType and getWindowLayer (wmspec.c): the flags a window type
/// sets and the window's level. `owner_fullscreen` is whether a dialog's
/// owner is fullscreen.
pub fn handleWindowType(f: *ClientFlags, t: WindowType, owner_fullscreen: bool) i32 {
    var layer: i32 = NORMAL_LEVEL;
    switch (t) {
        .desktop, .dock => {
            undecorated(f);
            f.no_border = true;
            f.no_movable = true;
            f.omnipresent = true;
            if (t == .desktop) f.no_appicon = true;
            layer = if (t == .desktop) DESKTOP_LEVEL else DOCK_LEVEL;
        },
        .toolbar, .menu => {
            f.no_resizable = true;
            f.no_miniaturizable = true;
            f.no_resizebar = true;
            f.no_shadeable = true;
            f.skip_window_list = true;
            f.skip_switchpanel = true;
            f.dont_move_off = true;
            f.no_appicon = true;
            layer = if (t == .toolbar) MAIN_MENU_LEVEL else SUBMENU_LEVEL;
        },
        .dropdown_menu, .popup_menu, .combo => {
            undecorated(f);
            f.no_appicon = true;
            layer = SUBMENU_LEVEL;
        },
        .utility => f.no_appicon = true,
        .splash, .tooltip, .dnd => {
            undecorated(f);
            f.no_movable = true;
            f.no_appicon = true;
            if (t == .tooltip) f.no_focusable = true;
            if (t == .dnd) f.no_border = true;
        },
        .notification => {
            undecorated(f);
            f.no_border = true;
            f.no_movable = true;
            f.omnipresent = true;
            f.no_hide_others = true;
            f.no_appicon = true;
            f.no_focusable = true;
            layer = POPUP_LEVEL;
        },
        .dialog => if (owner_fullscreen) {
            layer = FULLSCREEN_LEVEL;
        },
        .normal => {},
    }
    if (f.sunken and SUNKEN_LEVEL < layer) layer = SUNKEN_LEVEL;
    if (f.floating and FLOATING_LEVEL > layer) layer = FLOATING_LEVEL;
    return layer;
}

/// The window state flags wmaker reads at manage time.
pub const InitialState = enum { normal, iconic, withdrawn };

/// getFocusMode == WFM_NO_INPUT: the input hint is false and the client
/// does not take WM_TAKE_FOCUS.
pub fn noInput(has_input_hint: bool, input: bool, take_focus: bool) bool {
    return has_input_hint and !input and !take_focus;
}

/// The part of wWindowSetupInitialAttributes that reads the client's
/// hints (no user attributes or GNUstep hints): its flags and level.
pub const Attributes = struct { flags: ClientFlags, level: i32 };

pub const AttributeInput = struct {
    delete_window: bool,
    transient: bool,
    hints: NormalHints,
    mwm: ?MWMHints,
    window_type: ?WindowType,
    /// _NET_WM_STATE_ABOVE and _BELOW.
    above: bool = false,
    below: bool = false,
    owner_level: ?i32 = null,
    owner_fullscreen: bool = false,
    no_input: bool = false,
    user: UserAttributes = .{},
};

/// The user's WMWindowAttributes for the window: values and which of them
/// are defined.
pub const UserAttributes = struct { attr: wattr.Set = .empty, mask: wattr.Set = .empty };

/// WFLAGP: a defined user attribute overrides the flag the client's hints
/// set. Also IgnoreDecorationChanges and the floating-over-sunken rule.
fn mergeUserAttributes(f: *ClientFlags, u: UserAttributes) void {
    inline for (comptime std.enums.values(wattr.Attribute)) |a| {
        if (@hasField(ClientFlags, @tagName(a)) and u.mask.contains(a)) @field(f, @tagName(a)) = u.attr.contains(a);
    }
    if (u.attr.contains(.ignore_decoration_changes)) {
        inline for (.{ "no_titlebar", "no_resizable", "no_miniaturizable", "no_resizebar", "no_close_button", "no_miniaturize_button", "no_border", "no_movable" }) |n|
            @field(f, n) = false;
    }
    if (f.floating and f.sunken and u.mask.contains(.floating) and u.mask.contains(.sunken)) f.sunken = false;
}

pub fn setupInitialAttributes(in: AttributeInput) Attributes {
    var f: ClientFlags = .{ .kill_close = !in.delete_window };
    if (in.transient) {
        f.no_miniaturizable = true;
        f.no_miniaturize_button = true;
    }
    const h = in.hints;
    if (h.flags & (PMinSize | PMaxSize) != 0 and h.min_width == h.max_width and h.min_height == h.max_height) {
        f.no_resizable = true;
        f.no_resizebar = true;
    }
    if (in.mwm) |m| setupMWMHints(&f, m);
    // wNETWMCheckClientHints reads _NET_WM_STATE before the type.
    if (in.above) f.floating = true;
    if (in.below) f.sunken = true;
    var level: ?i32 = null;
    if (in.window_type) |t| level = handleWindowType(&f, t, in.owner_fullscreen);
    mergeUserAttributes(&f, in.user);
    var lvl: i32 = level orelse if (f.floating) FLOATING_LEVEL else if (f.sunken) SUNKEN_LEVEL else NORMAL_LEVEL;
    if (in.owner_level) |ol| {
        if (ol > lvl) lvl = ol;
    }
    f.no_shadeable = f.no_titlebar;
    if (in.no_input) f.no_focusable = true;
    return .{ .flags = f, .level = lvl };
}

pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };

/// wManageWindow's placement of a transient over its mapped owner:
/// `owner` is its frame position and core size, `head` the owner's head.
pub fn transientPosition(owner: Rect, owner_top_width: i32, head: Rect, width: i32, height: i32) struct { x: i32, y: i32 } {
    const offs = @max(20, 2 * owner_top_width);
    var x = owner.x + @as(i32, @intCast(@abs(@divTrunc(owner.width - width, 2)))) + offs;
    var y = owner.y + @as(i32, @intCast(@abs(@divTrunc(owner.height - height, 3)))) + offs;
    if (x < head.x) {
        x = head.x;
    } else if (x + width > head.x + head.width) x = head.x + head.width - width;
    if (y < head.y) {
        y = head.y;
    } else if (y + height > head.y + head.height) y = head.y + head.height - height;
    return .{ .x = x, .y = y };
}

const testing = std.testing;

test "normal hints: defaults and fixes for broken hints" {
    const h = fixNormalHints(.{ .flags = PMinSize | PMaxSize | PResizeInc, .min_width = -3, .min_height = 50, .max_width = 2, .max_height = 40, .width_inc = 0, .height_inc = 7 }, 800, 600);
    try testing.expectEqual(@as(i32, MIN_WINDOW_SIZE), h.min_width);
    // max < min becomes min; then min > max is clamped (a no-op here).
    try testing.expectEqual(@as(i32, MIN_WINDOW_SIZE), h.max_width);
    try testing.expectEqual(@as(i32, 50), h.max_height);
    try testing.expectEqual(@as(i32, 1), h.width_inc);
    try testing.expectEqual(@as(i32, 7), h.height_inc);
    try testing.expectEqual(@as(u32, 1), h.win_gravity);
    const d = fixNormalHints(.{}, 800, 600);
    try testing.expectEqual(@as(i32, 1600), d.max_width);
}

test "motif decorations: title only keeps the title and close button" {
    var f: ClientFlags = .{};
    setupMWMHints(&f, .{ .flags = MWM_HINTS_DECORATIONS, .decorations = MWM_DECOR_TITLE });
    try testing.expect(!f.no_titlebar and !f.no_close_button);
    try testing.expect(f.no_miniaturize_button and f.no_resizebar and f.no_border);
    // Fewer than four items: no hints at all.
    try testing.expectEqual(MWMHints{}, mwmHintsFromProperty(&.{ 2, 0, 0 }));
}

test "motif functions without close make the window unclosable but keep its buttons" {
    var f: ClientFlags = .{};
    setupMWMHints(&f, .{ .flags = MWM_HINTS_FUNCTIONS, .functions = MWM_FUNC_RESIZE });
    try testing.expect(f.no_closable and f.no_miniaturizable and !f.no_resizable);
    try testing.expect(!f.no_titlebar and !f.no_close_button);
}

test "window types: levels, and dialogs stay decorated" {
    var f: ClientFlags = .{};
    try testing.expectEqual(@as(i32, NORMAL_LEVEL), handleWindowType(&f, .dialog, false));
    try testing.expectEqual(ClientFlags{}, f);
    try testing.expectEqual(@as(i32, MAIN_MENU_LEVEL), handleWindowType(&f, .toolbar, false));
    try testing.expect(f.no_resizebar and !f.no_titlebar);
    var n: ClientFlags = .{};
    try testing.expectEqual(@as(i32, POPUP_LEVEL), handleWindowType(&n, .notification, false));
    try testing.expect(n.no_border and n.no_focusable);
    try testing.expectEqualStrings("DROPDOWN_MENU", WindowType.dropdown_menu.atomSuffix());
    try testing.expectEqualStrings("SPLASH", WindowType.splash.atomSuffix());
}

test "initial attributes: fixed size, transients and owner levels" {
    const fixed = fixNormalHints(.{ .flags = PMinSize | PMaxSize, .min_width = 200, .max_width = 200, .min_height = 100, .max_height = 100 }, 800, 600);
    const a = setupInitialAttributes(.{ .delete_window = false, .transient = true, .hints = fixed, .mwm = null, .window_type = null, .owner_level = FLOATING_LEVEL });
    try testing.expect(a.flags.kill_close and a.flags.no_resizebar and a.flags.no_miniaturize_button);
    try testing.expectEqual(@as(i32, FLOATING_LEVEL), a.level);
    // An owner below the window's own level does not lower it.
    const b = setupInitialAttributes(.{ .delete_window = true, .transient = true, .hints = .{}, .mwm = null, .window_type = .toolbar, .owner_level = NORMAL_LEVEL });
    try testing.expectEqual(@as(i32, MAIN_MENU_LEVEL), b.level);
}

test "initial attributes: defined user attributes override the hints" {
    const no_title: MWMHints = .{ .flags = MWM_HINTS_DECORATIONS, .decorations = MWM_DECOR_BORDER };
    // NoTitlebar = No beats the Motif hint; KeepOnTop sets the level.
    var u: UserAttributes = .{};
    u.mask.insert(.no_titlebar);
    u.attr.insert(.floating);
    u.mask.insert(.floating);
    const a = setupInitialAttributes(.{ .delete_window = true, .transient = false, .hints = .{}, .mwm = no_title, .window_type = null, .user = u });
    try testing.expect(!a.flags.no_titlebar and a.flags.no_resizebar);
    try testing.expectEqual(@as(i32, FLOATING_LEVEL), a.level);
    // Undefined attributes leave the hint alone.
    const b = setupInitialAttributes(.{ .delete_window = true, .transient = false, .hints = .{}, .mwm = no_title, .window_type = null });
    try testing.expect(b.flags.no_titlebar);
    // A level from the window type wins over KeepOnTop.
    const d = setupInitialAttributes(.{ .delete_window = true, .transient = false, .hints = .{}, .mwm = null, .window_type = .dock, .user = u });
    try testing.expectEqual(@as(i32, DOCK_LEVEL), d.level);
}

test "transients sit offset over their owner, inside its head" {
    const head: Rect = .{ .x = 0, .y = 0, .width = 800, .height = 600 };
    // offs = max(20, 2 * 22) = 44; x = 100 + |(400 - 200) / 2| + 44.
    const p = transientPosition(.{ .x = 100, .y = 50, .width = 400, .height = 330 }, 22, head, 200, 100);
    try testing.expectEqual(@as(i32, 244), p.x);
    try testing.expectEqual(@as(i32, 50 + 76 + 44), p.y);
    // A transient wider than its owner uses the absolute difference.
    const q = transientPosition(.{ .x = 700, .y = 500, .width = 100, .height = 50 }, 22, head, 300, 200);
    try testing.expectEqual(@as(i32, 500), q.x);
    try testing.expectEqual(@as(i32, 400), q.y);
}
