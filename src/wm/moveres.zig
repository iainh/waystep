//! Interactive move and resize: the window-independent parts of Window
//! Maker's moveres.c, plus wWindowConstrainSize and wWindowCropSize from
//! window.c.
//!
//! Everything here is plain arithmetic on frame geometry so it can be unit
//! tested without a compositor. src/interact.zig drives these pieces from
//! pointer and key events, as moveres.c's event loops do.

const std = @import("std");
const defaults = @import("wstk").defaults;

pub const Display = defaults.GeometryDisplay;
pub const DragMaximized = defaults.DragMaximized;

// wconfig.h.
pub const MOVE_THRESHOLD = 5;
pub const HRESIZE_THRESHOLD = 3;
pub const KEY_CONTROL_WINDOW_WEIGHT = 1;
pub const DELAY_BETWEEN_MOUSE_SAMPLING = 10;
pub const MIN_WINDOW_SIZE = 5;
pub const MAX_WORKSPACES = 100;
pub const RESIZEBAR_HEIGHT = 8;

/// WIN_RESISTANCE.
pub fn winResistance(edge_resistance: i32) i32 {
    return @divTrunc(edge_resistance * 20, 30);
}

/// Resize directions (LEFT, RIGHT, UP, DOWN in moveres.c).
pub const Dir = struct {
    pub const left: u32 = 1;
    pub const right: u32 = 2;
    pub const up: u32 = 4;
    pub const down: u32 = 8;
};

/// Maximization flags (actions.h).
pub const Max = struct {
    pub const horizontal: u32 = 1 << 0;
    pub const vertical: u32 = 1 << 1;
    pub const lefthalf: u32 = 1 << 2;
    pub const righthalf: u32 = 1 << 3;
    pub const tophalf: u32 = 1 << 4;
    pub const bottomhalf: u32 = 1 << 5;
    pub const maximus: u32 = 1 << 6;
    pub const central: u32 = 1 << 7;
    pub const ignore_xinerama: u32 = 1 << 8;
    pub const keyboard: u32 = 1 << 9;
    /// In a cell of the grid that tiling every window makes. Not a
    /// direction: maximizing to it alone restores the old geometry.
    pub const grid: u32 = 1 << 10;
    pub const directions: u32 = 0xff;
};

/// The wPreferences fields moveres.c and actions.c read.
pub const Prefs = struct {
    edge_resistance: i32 = 30,
    attract: bool = false,
    opaque_move: bool = true,
    opaque_resize: bool = true,
    opaque_move_resize_keyboard: bool = false,
    move_display: Display = .floating,
    size_display: Display = .center,
    /// DontLinkWorkspaces.
    no_autowrap: bool = true,
    ws_cycle: bool = false,
    ws_advance: bool = false,
    window_snapping: bool = true,
    snap_edge_detect: i32 = 1,
    snap_corner_detect: i32 = 10,
    snap_to_top_maximizes_fullscreen: bool = true,
    drag_maximized_window: DragMaximized = .restore_geometry,
    alt_half_maximize: bool = false,
    move_half_max_between_heads: bool = false,
    double_click_fullscreen: bool = false,
    window_placement: defaults.Placement = .auto,
    icon_size: i32 = 64,
    resize_increment: i32 = 0,
    /// How far outside its frame a window's edges can be grabbed to
    /// resize it (0: only the resizebar).
    resize_edge_width: i32 = 8,
    /// How close a resized edge comes to a screen or window edge before it
    /// sticks to it (0: never).
    resize_snap: i32 = 10,

    /// The preferences as read from the Settings domain.
    pub fn fromDefaults(d: *const defaults.Defaults) Prefs {
        return .{
            .edge_resistance = d.int("EdgeResistance"),
            .attract = d.boolean("Attraction"),
            .opaque_move = d.boolean("OpaqueMove"),
            .opaque_resize = d.boolean("OpaqueResize"),
            .opaque_move_resize_keyboard = d.boolean("OpaqueMoveResizeKeyboard"),
            .move_display = d.enumeration("MoveDisplay", Display),
            .size_display = d.enumeration("ResizeDisplay", Display),
            .no_autowrap = d.boolean("DontLinkWorkspaces"),
            .ws_cycle = d.boolean("CycleWorkspaces"),
            .ws_advance = d.boolean("AdvanceToNewWorkspace"),
            .window_snapping = d.boolean("WindowSnapping"),
            .snap_edge_detect = d.int("SnapEdgeDetect"),
            .snap_corner_detect = d.int("SnapCornerDetect"),
            .snap_to_top_maximizes_fullscreen = d.boolean("SnapToTopMaximizesFullscreen"),
            .drag_maximized_window = d.enumeration("DragMaximizedWindow", DragMaximized),
            .alt_half_maximize = d.boolean("AlternativeHalfMaximized"),
            .move_half_max_between_heads = d.boolean("MoveHalfMaximizedWindowsBetweenScreens"),
            .double_click_fullscreen = d.boolean("DbClickFullScreen"),
            .window_placement = d.enumeration("WindowPlacement", defaults.Placement),
            .icon_size = d.int("IconSize"),
            .resize_increment = d.int("ResizeIncrement"),
            .resize_edge_width = d.int("ResizeEdgeWidth"),
            .resize_snap = d.int("ResizeSnapDistance"),
        };
    }
};

pub const Rect = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };

/// WArea: x2 and y2 are exclusive.
pub const Area = struct { x1: i32, y1: i32, x2: i32, y2: i32 };

// ---- size hints (window.c) ----

/// The XSizeHints fields Window Maker uses, after wClientGetNormalHints
/// has validated them (increments of at least 1).
pub const Hints = struct {
    min_w: i32 = 0,
    min_h: i32 = 0,
    /// 0: no maximum.
    max_w: i32 = 0,
    max_h: i32 = 0,
    w_inc: i32 = 1,
    h_inc: i32 = 1,
    base_w: i32 = 0,
    base_h: i32 = 0,
    aspect: ?struct { min_x: i32, min_y: i32, max_x: i32, max_y: i32 } = null,
};

/// The screen facts wWindowConstrainSize reads.
pub const ScreenSize = struct { w: i32, h: i32, icon_size: i32 = 64 };

/// wWindowConstrainSize: the closest size to (width, height) the client
/// accepts. Increments are ignored while the window is maximized.
pub fn constrainSize(hints: Hints, maximized: bool, scr: ScreenSize, width_: *i32, height_: *i32) void {
    var width = width_.*;
    var height = height_.*;
    var winc: i32 = 1;
    var hinc: i32 = 1;
    var minW: i32 = 1;
    var minH: i32 = 1;
    var maxW = scr.w * 2;
    var maxH = scr.h * 2;
    var minAX: i32 = -1;
    var minAY: i32 = -1;
    var maxAX: i32 = -1;
    var maxAY: i32 = -1;

    if (!maximized) {
        winc = hints.w_inc;
        hinc = hints.h_inc;
    }
    if (hints.min_w > minW) minW = hints.min_w;
    if (hints.min_h > minH) minH = hints.min_h;
    if (hints.max_w > 0 and hints.max_w < maxW) maxW = hints.max_w;
    if (hints.max_h > 0 and hints.max_h < maxH) maxH = hints.max_h;
    if (hints.aspect) |a| {
        minAX = a.min_x;
        minAY = a.min_y;
        maxAX = a.max_x;
        maxAY = a.max_y;
    }
    const baseW = hints.base_w;
    const baseH = hints.base_h;

    // Trust the client's minimums but not its maximums.
    if (width < minW) width = minW;
    if (height < minH) height = minH;

    // One dimension over the top: a 4:3 window. Both: almost fullscreen.
    if (width > maxW and height < maxH) {
        width = @divTrunc(height * 4, 3);
    } else if (height > maxH and width < maxW) {
        height = @divTrunc(width * 3, 4);
    } else if (width > maxW and height > maxH) {
        height = scr.h - 2 * scr.icon_size;
        width = scr.w - 2 * scr.icon_size;
    }

    // Aspect ratios, as olwm does them.
    if (minAX > 0) {
        if (!(maxAX == 1 and maxAY == 1) and width * maxAY > height * maxAX) {
            if (maxAX > maxAY) {
                height = @divTrunc(width * maxAY, maxAX);
                if (height > maxH) {
                    height = maxH;
                    width = @divTrunc(height * maxAX, maxAY);
                }
            } else {
                width = @divTrunc(height * maxAX, maxAY);
                if (width > maxW) {
                    width = maxW;
                    height = @divTrunc(width * maxAY, maxAX);
                }
            }
        }
        if (!(minAX == 1 and minAY == 1) and width * minAY < height * minAX) {
            if (minAX > minAY) {
                height = @divTrunc(width * minAY, minAX);
                if (height < minH) {
                    height = minH;
                    width = @divTrunc(height * minAX, minAY);
                }
            } else {
                width = @divTrunc(height * minAX, minAY);
                if (width < minW) {
                    width = minW;
                    height = @divTrunc(width * minAY, minAX);
                }
            }
        }
    }

    if (!maximized) {
        width = if (baseW != 0)
            @divTrunc(width - baseW, winc) * winc + baseW
        else
            @divTrunc(width - minW, winc) * winc + minW;
        height = if (baseH != 0)
            @divTrunc(height - baseH, hinc) * hinc + baseH
        else
            @divTrunc(height - minH, hinc) * hinc + minH;
    }

    // Broken clients can produce nonsense here.
    if (width > 0) width_.* = width;
    if (height > 0) height_.* = height;
}

/// wWindowCropSize. The C code compares and subtracts unsigned ints.
pub fn cropSize(hints: Hints, max_w: i32, max_h: i32, width: *i32, height: *i32) void {
    const mw: u32 = @bitCast(max_w);
    const mh: u32 = @bitCast(max_h);
    if (@as(u32, @bitCast(width.*)) > mw)
        width.* = @bitCast(mw -% (mw -% @as(u32, @bitCast(hints.base_w))) % @as(u32, @bitCast(hints.w_inc)));
    if (@as(u32, @bitCast(height.*)) > mh)
        height.* = @bitCast(mh -% (mh -% @as(u32, @bitCast(hints.base_h))) % @as(u32, @bitCast(hints.h_inc)));
}

// ---- edge resistance and attraction (MoveData) ----

/// A window other windows resist against: its frame position and its size
/// including the border (WTOP, WLEFT, WRIGHT, WBOTTOM).
pub const Edges = struct {
    x: i32,
    y: i32,
    /// frame->core->width + 2 * border (when it has a border).
    w: i32,
    h: i32,

    fn top(e: Edges) i32 {
        return e.y;
    }
    fn left(e: Edges) i32 {
        return e.x;
    }
    fn right(e: Edges) i32 {
        return e.x + e.w - 1;
    }
    fn bottom(e: Edges) i32 {
        return e.y + e.h - 1;
    }
};

pub const Snap = enum { none, left, right, top, bottom, topleft, topright, bottomleft, bottomright };

/// MoveData. Lists hold indexes into `others`, sorted from the window
/// closest to a screen edge to the farthest.
pub const MoveData = struct {
    others: []Edges = &.{},
    top_list: []usize = &.{},
    left_list: []usize = &.{},
    right_list: []usize = &.{},
    bottom_list: []usize = &.{},
    count: usize = 0,
    top_index: i32 = 0,
    left_index: i32 = 0,
    right_index: i32 = 0,
    bottom_index: i32 = 0,
    rub_count: i32 = 0,
    win_width: i32 = 0,
    win_height: i32 = 0,
    real_x: i32 = 0,
    real_y: i32 = 0,
    calc_x: i32 = 0,
    calc_y: i32 = 0,
    omouse_x: i32 = 0,
    omouse_y: i32 = 0,
    mouse_x: i32 = 0,
    mouse_y: i32 = 0,
    snap: Snap = .none,

    /// initMoveData. `win` is the moving window; `others` are the windows
    /// updateMoveData considers, starting from the focused one and going
    /// back through the focus list.
    pub fn init(gpa: std.mem.Allocator, win: Edges, others: []const Edges) !MoveData {
        var d: MoveData = .{};
        d.others = try gpa.dupe(Edges, others);
        errdefer gpa.free(d.others);
        d.top_list = try gpa.alloc(usize, others.len);
        d.left_list = try gpa.alloc(usize, others.len);
        d.right_list = try gpa.alloc(usize, others.len);
        d.bottom_list = try gpa.alloc(usize, others.len);
        d.update(win);
        d.real_x = win.x;
        d.real_y = win.y;
        d.calc_x = win.x;
        d.calc_y = win.y;
        d.win_width = win.w;
        d.win_height = win.h;
        return d;
    }

    pub fn deinit(d: *MoveData, gpa: std.mem.Allocator) void {
        gpa.free(d.others);
        gpa.free(d.top_list);
        gpa.free(d.left_list);
        gpa.free(d.right_list);
        gpa.free(d.bottom_list);
        d.* = undefined;
    }

    /// Replaces the other windows (after a workspace change) and recomputes
    /// the lists. On failure the old ones stay.
    pub fn setOthers(d: *MoveData, gpa: std.mem.Allocator, win: Edges, others: []const Edges) !void {
        const fresh = try init(gpa, win, others);
        gpa.free(d.others);
        gpa.free(d.top_list);
        gpa.free(d.left_list);
        gpa.free(d.right_list);
        gpa.free(d.bottom_list);
        d.others = fresh.others;
        d.top_list = fresh.top_list;
        d.left_list = fresh.left_list;
        d.right_list = fresh.right_list;
        d.bottom_list = fresh.bottom_list;
        d.update(win);
    }

    fn e(d: *const MoveData, list: []const usize, i: usize) Edges {
        return d.others[list[i]];
    }

    /// updateMoveData.
    fn update(d: *MoveData, win: Edges) void {
        d.count = d.others.len;
        if (d.count == 0) {
            d.top_index = 0;
            d.left_index = 0;
            d.right_index = 0;
            d.bottom_index = 0;
            return;
        }
        for (0..d.count) |i| {
            d.top_list[i] = i;
            d.left_list[i] = i;
            d.right_list[i] = i;
            d.bottom_list[i] = i;
        }
        // glibc's qsort is a merge sort for small arrays, so equal keys
        // keep their order.
        const S = struct {
            fn topDesc(o: []const Edges, a: usize, b: usize) bool {
                return o[a].top() > o[b].top();
            }
            fn leftDesc(o: []const Edges, a: usize, b: usize) bool {
                return o[a].left() > o[b].left();
            }
            fn rightAsc(o: []const Edges, a: usize, b: usize) bool {
                return o[a].right() < o[b].right();
            }
            fn bottomAsc(o: []const Edges, a: usize, b: usize) bool {
                return o[a].bottom() < o[b].bottom();
            }
        };
        const o: []const Edges = d.others;
        std.sort.insertion(usize, d.top_list[0..d.count], o, S.topDesc);
        std.sort.insertion(usize, d.left_list[0..d.count], o, S.leftDesc);
        std.sort.insertion(usize, d.right_list[0..d.count], o, S.rightAsc);
        std.sort.insertion(usize, d.bottom_list[0..d.count], o, S.bottomAsc);

        d.top_index = -1;
        d.left_index = -1;
        d.right_index = -1;
        d.bottom_index = -1;
        if (win.top() < d.e(d.bottom_list, 0).bottom()) d.bottom_index = 0;
        if (win.left() < d.e(d.right_list, 0).right()) d.right_index = 0;
        if (win.right() > d.e(d.left_list, 0).left()) d.left_index = 0;
        if (win.bottom() > d.e(d.top_list, 0).top()) d.top_index = 0;
        for (0..d.count) |i| {
            const n: i32 = @intCast(i + 1);
            if (win.top() >= d.e(d.bottom_list, i).bottom()) d.bottom_index = n;
            if (win.left() >= d.e(d.right_list, i).right()) d.right_index = n;
            if (win.right() <= d.e(d.left_list, i).left()) d.left_index = n;
            if (win.bottom() <= d.e(d.top_list, i).top()) d.top_index = n;
        }
    }

    fn at(d: *const MoveData, list: []const usize, i: i32) Edges {
        return d.others[list[@intCast(i)]];
    }

    /// updateResistance.
    fn updateResistance(d: *MoveData, newX: i32, newY: i32) void {
        const newX2 = newX + d.win_width;
        const newY2 = newY + d.win_height;
        const count: i32 = @intCast(d.count);
        var ok = false;

        if (newX < d.real_x) {
            if (d.right_index > 0 and newX < d.at(d.right_list, d.right_index - 1).right()) {
                ok = true;
            } else if (d.left_index <= count - 1 and newX2 <= d.at(d.left_list, d.left_index).left()) {
                ok = true;
            }
        } else if (newX > d.real_x) {
            if (d.left_index > 0 and newX2 > d.at(d.left_list, d.left_index - 1).left()) {
                ok = true;
            } else if (d.right_index <= count - 1 and newX >= d.at(d.right_list, d.right_index).right()) {
                ok = true;
            }
        }
        if (!ok) {
            if (newY < d.real_y) {
                if (d.bottom_index > 0 and newY < d.at(d.bottom_list, d.bottom_index - 1).bottom()) {
                    ok = true;
                } else if (d.top_index <= count - 1 and newY2 <= d.at(d.top_list, d.top_index).top()) {
                    ok = true;
                }
            } else if (newY > d.real_y) {
                if (d.top_index > 0 and newY2 > d.at(d.top_list, d.top_index - 1).top()) {
                    ok = true;
                } else if (d.bottom_index <= count - 1 and newY >= d.at(d.bottom_list, d.bottom_index).bottom()) {
                    ok = true;
                }
            }
        }
        if (!ok) return;

        // The C code reads list[0] even when it is empty; with no other
        // windows `ok` can only come from index 0 <= -1, which is false.
        if (d.real_y < d.at(d.bottom_list, 0).bottom()) d.bottom_index = 0;
        if (d.real_x < d.at(d.right_list, 0).right()) d.right_index = 0;
        if (d.real_x + d.win_width > d.at(d.left_list, 0).left()) d.left_index = 0;
        if (d.real_y + d.win_height > d.at(d.top_list, 0).top()) d.top_index = 0;
        for (0..d.count) |i| {
            const n: i32 = @intCast(i + 1);
            if (d.real_y > d.e(d.bottom_list, i).bottom()) d.bottom_index = n;
            if (d.real_x > d.e(d.right_list, i).right()) d.right_index = n;
            if (d.real_x + d.win_width < d.e(d.left_list, i).left()) d.left_index = n;
            if (d.real_y + d.win_height < d.e(d.top_list, i).top()) d.top_index = n;
        }
    }

    fn overlapsY(d: *const MoveData, w: Edges) bool {
        return !(d.real_y > w.bottom() or d.real_y + d.win_height < w.top());
    }

    fn overlapsX(d: *const MoveData, w: Edges) bool {
        return !(d.real_x > w.right() or d.real_x + d.win_width < w.left());
    }

    /// updateWindowPosition without the drawing: moves the pointer to
    /// (newMouseX, newMouseY) and computes the new real position. `head` is
    /// the head under the pointer and `usable` its usable area. Returns
    /// whether the position changed; the caller redraws from the old
    /// (returned in `old`) to the new real position.
    pub fn updatePosition(d: *MoveData, prefs: Prefs, head: Rect, usable: Area, do_resistance: bool, newMouseX: i32, newMouseY: i32) bool {
        var hresist = false;
        var vresist = false;

        const dx = newMouseX - d.mouse_x;
        const dy = newMouseY - d.mouse_y;
        d.omouse_x = d.mouse_x;
        d.omouse_y = d.mouse_y;
        d.mouse_x = newMouseX;
        d.mouse_y = newMouseY;

        const winL = d.calc_x + dx;
        const winR = d.calc_x + d.win_width + dx;
        const winT = d.calc_y + dy;
        const winB = d.calc_y + d.win_height + dy;

        var newX = d.real_x;
        var newY = d.real_y;
        const count: i32 = @intCast(d.count);

        if (do_resistance and (dx != 0 or dy != 0)) {
            var resist = winResistance(prefs.edge_resistance);
            const attract = prefs.attract;

            var l_edge = @max(usable.x1, head.x);
            var edge_l = l_edge - resist;
            var edge_r = @min(usable.x2, head.x + head.w);
            var r_edge = edge_r + resist;

            if (d.right_index >= 0 and d.right_index <= count) {
                var i = d.right_index - 1;
                while (i >= 0) : (i -= 1) {
                    const w = d.at(d.right_list, i);
                    if (d.overlapsY(w)) {
                        if (attract or (d.real_x < w.right() + 2 and dx < 0)) {
                            l_edge = w.right() + 1;
                            resist = winResistance(prefs.edge_resistance);
                        }
                        break;
                    }
                }
                if (attract) {
                    i = d.right_index;
                    while (i < count) : (i += 1) {
                        const w = d.at(d.right_list, i);
                        if (d.overlapsY(w)) {
                            r_edge = w.right() + 1;
                            resist = winResistance(prefs.edge_resistance);
                            break;
                        }
                    }
                }
            }
            if (d.left_index >= 0 and d.left_index <= count) {
                var i = d.left_index - 1;
                while (i >= 0) : (i -= 1) {
                    const w = d.at(d.left_list, i);
                    if (d.overlapsY(w)) {
                        if (attract or (d.real_x + d.win_width > w.left() - 1 and dx > 0)) {
                            edge_r = w.left();
                            resist = winResistance(prefs.edge_resistance);
                        }
                        break;
                    }
                }
                if (attract) {
                    i = d.left_index;
                    while (i < count) : (i += 1) {
                        const w = d.at(d.left_list, i);
                        if (d.overlapsY(w)) {
                            edge_l = w.left();
                            resist = winResistance(prefs.edge_resistance);
                            break;
                        }
                    }
                }
            }

            if (winL - l_edge < r_edge - winL) {
                if (resist > 0) {
                    if ((attract and winL <= l_edge + resist and winL >= l_edge - resist) or
                        (dx < 0 and winL <= l_edge and winL >= l_edge - resist))
                    {
                        newX = l_edge;
                        hresist = true;
                    }
                }
            } else {
                if (resist > 0 and attract and winL >= r_edge - resist and winL <= r_edge + resist) {
                    newX = r_edge;
                    hresist = true;
                }
            }
            if (winR - edge_l < edge_r - winR) {
                if (resist > 0 and attract and winR <= edge_l + resist and winR >= edge_l - resist) {
                    newX = edge_l - d.win_width;
                    hresist = true;
                }
            } else {
                if (resist > 0) {
                    if ((attract and winR >= edge_r - resist and winR <= edge_r + resist) or
                        (dx > 0 and winR >= edge_r and winR <= edge_r + resist))
                    {
                        newX = edge_r - d.win_width;
                        hresist = true;
                    }
                }
            }

            var t_edge = @max(usable.y1, head.y);
            var edge_t = t_edge - resist;
            var edge_b = @min(usable.y2, head.y + head.h);
            var b_edge = edge_b + resist;

            if (d.bottom_index >= 0 and d.bottom_index <= count) {
                var i = d.bottom_index - 1;
                while (i >= 0) : (i -= 1) {
                    const w = d.at(d.bottom_list, i);
                    if (d.overlapsX(w)) {
                        if (attract or (d.real_y < w.bottom() + 2 and dy < 0)) {
                            t_edge = w.bottom() + 1;
                            resist = winResistance(prefs.edge_resistance);
                        }
                        break;
                    }
                }
                if (attract) {
                    i = d.bottom_index;
                    while (i < count) : (i += 1) {
                        const w = d.at(d.bottom_list, i);
                        if (d.overlapsX(w)) {
                            b_edge = w.bottom() + 1;
                            resist = winResistance(prefs.edge_resistance);
                            break;
                        }
                    }
                }
            }
            if (d.top_index >= 0 and d.top_index <= count) {
                var i = d.top_index - 1;
                while (i >= 0) : (i -= 1) {
                    const w = d.at(d.top_list, i);
                    if (d.overlapsX(w)) {
                        if (attract or (d.real_y + d.win_height > w.top() - 1 and dy > 0)) {
                            edge_b = w.top();
                            resist = winResistance(prefs.edge_resistance);
                        }
                        break;
                    }
                }
                if (attract) {
                    i = d.top_index;
                    while (i < count) : (i += 1) {
                        const w = d.at(d.top_list, i);
                        if (d.overlapsX(w)) {
                            edge_t = w.top();
                            resist = winResistance(prefs.edge_resistance);
                            break;
                        }
                    }
                }
            }

            if (winT - t_edge < b_edge - winT) {
                if (resist > 0) {
                    if ((attract and winT <= t_edge + resist and winT >= t_edge - resist) or
                        (dy < 0 and winT <= t_edge and winT >= t_edge - resist))
                    {
                        newY = t_edge;
                        vresist = true;
                    }
                }
            } else {
                if (resist > 0 and attract and winT >= b_edge - resist and winT <= b_edge + resist) {
                    newY = b_edge;
                    vresist = true;
                }
            }
            if (winB - edge_t < edge_b - winB) {
                if (resist > 0 and attract and winB <= edge_t + resist and winB >= edge_t - resist) {
                    newY = edge_t - d.win_height;
                    vresist = true;
                }
            } else {
                if (resist > 0) {
                    if ((attract and winB >= edge_b - resist and winB <= edge_b + resist) or
                        (dy > 0 and winB >= edge_b and winB <= edge_b + resist))
                    {
                        newY = edge_b - d.win_height;
                        vresist = true;
                    }
                }
            }
        }

        d.calc_x += dx;
        d.calc_y += dy;
        if (((dx > 0 and d.calc_x - d.real_x > 0) or (dx < 0 and d.calc_x - d.real_x < 0)) and !hresist)
            newX = d.calc_x;
        if (((dy > 0 and d.calc_y - d.real_y > 0) or (dy < 0 and d.calc_y - d.real_y < 0)) and !vresist)
            newY = d.calc_y;

        const changed = d.real_x != newX or d.real_y != newY;
        if (do_resistance and changed) d.updateResistance(newX, newY);
        d.real_x = newX;
        d.real_y = newY;
        return changed;
    }
};

// ---- window snapping ----

/// get_snap_direction. (x, y) is the pointer.
pub fn snapDirection(prefs: Prefs, scr_w: i32, scr_h: i32, x: i32, y: i32) Snap {
    const edge = prefs.snap_edge_detect;
    const corner = prefs.snap_corner_detect;
    if (x < corner and y < corner) return .topleft;
    if (x < corner and y >= scr_h - corner) return .bottomleft;
    if (x < edge) return .left;
    if (x >= scr_w - corner and y < corner) return .topright;
    if (x >= scr_w - corner and y >= scr_h - corner) return .bottomright;
    if (x >= scr_w - edge) return .right;
    if (y < edge) return .top;
    if (y >= scr_h - edge) return .bottom;
    return .none;
}

/// The snap direction a motion uses: snapping needs a resizable window,
/// and with linked workspaces only the top and bottom edges snap.
pub fn motionSnap(prefs: Prefs, resizable: bool, scr_w: i32, scr_h: i32, x: i32, y: i32) Snap {
    if (!resizable or !prefs.window_snapping) return .none;
    const s = snapDirection(prefs, scr_w, scr_h, x, y);
    if (!prefs.no_autowrap and s != .top and s != .bottom) return .none;
    return s;
}

/// draw_snap_frame's rectangle on the head `head` (unsigned halving).
pub fn snapRect(prefs: Prefs, head: Rect, dir: Snap) Rect {
    var r = head;
    const hw: i32 = @intCast(@as(u32, @bitCast(head.w)) / 2);
    const hh: i32 = @intCast(@as(u32, @bitCast(head.h)) / 2);
    switch (dir) {
        .none => {},
        .left => r.w = hw,
        .right => {
            r.w = hw;
            r.x += hw;
        },
        .top => if (!prefs.snap_to_top_maximizes_fullscreen) {
            r.h = hh;
        },
        .bottom => {
            r.h = hh;
            r.y += hh;
        },
        .topleft => {
            r.w = hw;
            r.h = hh;
        },
        .topright => {
            r.w = hw;
            r.h = hh;
            r.x += hw;
        },
        .bottomleft => {
            r.w = hw;
            r.h = hh;
            r.y += hh;
        },
        .bottomright => {
            r.w = hw;
            r.h = hh;
            r.x += hw;
            r.y += hh;
        },
    }
    return r;
}

/// do_snap's maximize directions (0 for none).
pub fn snapDirections(prefs: Prefs, dir: Snap) u32 {
    return switch (dir) {
        .none => 0,
        .left => Max.vertical | Max.lefthalf,
        .right => Max.vertical | Max.righthalf,
        .top => if (prefs.snap_to_top_maximizes_fullscreen) Max.horizontal | Max.vertical else Max.horizontal | Max.tophalf,
        .bottom => Max.horizontal | Max.bottomhalf,
        .topleft => Max.tophalf | Max.lefthalf,
        .topright => Max.tophalf | Max.righthalf,
        .bottomleft => Max.bottomhalf | Max.lefthalf,
        .bottomright => Max.bottomhalf | Max.righthalf,
    };
}

// ---- resizing ----

/// getResizeDirection's flags.
pub const RESIZEBAR: u32 = 1;
pub const HCONSTRAIN: u32 = 2;

/// getResizeDirection. (x, y) is the press position relative to the frame
/// core; `dy` is press y minus current y.
pub fn resizeDirection(core_w: i32, corner_w: i32, client_w: i32, client_h: i32, x: i32, y: i32, dy: i32, flags: u32) u32 {
    const w = core_w - 1;
    const cw = corner_w;
    if (flags & RESIZEBAR == 0) {
        var xdir: u32 = if (@abs(x) < @divTrunc(client_w, 2)) Dir.left else Dir.right;
        var ydir: u32 = if (@abs(y) < @divTrunc(client_h, 2)) Dir.up else Dir.down;
        const spacew = @divTrunc(client_w, 3);
        const spaceh = @divTrunc(client_h, 3);
        const ax: i32 = @intCast(@abs(x));
        const ay: i32 = @intCast(@abs(y));
        if (ax > @divTrunc(client_w, 2) - @divTrunc(spacew, 2) and ax < @divTrunc(client_w, 2) + @divTrunc(spacew, 2)) {
            xdir = 0;
        } else if (ay > @divTrunc(client_h, 2) - @divTrunc(spaceh, 2) and ay < @divTrunc(client_h, 2) + @divTrunc(spaceh, 2)) {
            ydir = 0;
        }
        return xdir | ydir;
    }
    // Too narrow: allow diagonal resizing.
    if (cw * 2 >= w) {
        const ydir: u32 = if (flags & HCONSTRAIN != 0) 0 else Dir.down;
        return (if (x < cw) Dir.left else Dir.right) | ydir;
    }
    if (x > cw and x < w - cw) return Dir.down;
    var dir: u32 = if (x < cw) Dir.left else Dir.right;
    if (dy != 0 and flags & HCONSTRAIN == 0) dir |= Dir.down;
    return dir;
}

/// The edges a grab at (x, y) resizes, from the corner of a frame `w` x
/// `h` with its border: the point is on or outside its edge. Within
/// `corner` of a corner, both of its edges.
pub fn edgeDirection(w: i32, h: i32, x: i32, y: i32, corner: i32) u32 {
    const kx = @max(1, @min(corner, @divTrunc(w, 2)));
    const ky = @max(1, @min(corner, @divTrunc(h, 2)));
    var d: u32 = 0;
    if (x < kx) d |= Dir.left else if (x >= w - kx) d |= Dir.right;
    if (y < ky) d |= Dir.up else if (y >= h - ky) d |= Dir.down;
    return d;
}

/// The maximize flags a resize clears when the width or height changed.
pub fn resizeClearsMax(width_changed: bool, height_changed: bool) u32 {
    var m: u32 = 0;
    if (width_changed) m |= Max.horizontal | Max.tophalf | Max.bottomhalf | Max.maximus | Max.central | Max.grid;
    if (height_changed) m |= Max.vertical | Max.lefthalf | Max.righthalf | Max.maximus | Max.central | Max.grid;
    return m;
}

/// One motion step of wMouseResizeWindow while resizing: the new frame
/// position and core size from the running state.
pub const ResizeState = struct {
    res: u32,
    /// The pointer position the last step used.
    orig_x: i32,
    orig_y: i32,
    /// rw, rh: the unconstrained core size.
    rw: i32,
    rh: i32,
    /// The fixed edges: rx1, ry1 (left, top) and rx2, ry2 (right, bottom).
    rx1: i32,
    ry1: i32,
    rx2: i32,
    ry2: i32,
    fx: i32,
    fy: i32,
    fw: i32,
    fh: i32,

    pub fn init(fx: i32, fy: i32, fw: i32, fh: i32, px: i32, py: i32) ResizeState {
        return .{
            .res = 0,
            .orig_x = px,
            .orig_y = py,
            .rw = fw,
            .rh = fh,
            .rx1 = fx,
            .ry1 = fy,
            .rx2 = fx + fw - 1,
            .ry2 = fy + fh - 1,
            .fx = fx,
            .fy = fy,
            .fw = fw,
            .fh = fh,
        };
    }

    /// `vert_border` is top_width + bottom_width.
    pub fn motion(s: *ResizeState, px: i32, py: i32, vert_border: i32, hints: Hints, maximized: bool, scr: ScreenSize) void {
        var dw: i32 = 0;
        var dh: i32 = 0;
        if (s.res & Dir.left != 0) dw = s.orig_x - px else if (s.res & Dir.right != 0) dw = px - s.orig_x;
        if (s.res & Dir.up != 0) dh = s.orig_y - py else if (s.res & Dir.down != 0) dh = py - s.orig_y;
        s.orig_x = px;
        s.orig_y = py;
        s.rw += dw;
        s.rh += dh;
        s.fw = s.rw;
        s.fh = s.rh - vert_border;
        constrainSizeUnsigned(hints, maximized, scr, &s.fw, &s.fh);
        s.fh += vert_border;
        if (s.res & Dir.left != 0) s.fx = s.rx2 - s.fw + 1 else if (s.res & Dir.right != 0) s.fx = s.rx1;
        if (s.res & Dir.up != 0) s.fy = s.ry2 - s.fh + 1 else if (s.res & Dir.down != 0) s.fy = s.ry1;
    }

    /// Where each axis of the frame stays put while it is resized.
    pub const Anchor = enum {
        /// The left or top edge.
        start,
        /// The right or bottom edge.
        end,
        centre,

        /// The frame's start on this axis for a size `size`, between the
        /// edges `lo` and `hi` (inclusive) it had.
        pub fn place(a: Anchor, lo: i32, hi: i32, size: i32) i32 {
            return switch (a) {
                .start => lo,
                .end => hi - size + 1,
                .centre => lo + @divFloor(hi - lo + 1 - size, 2),
            };
        }
    };

    /// The anchors `shape` placed the frame with, given `centre`.
    pub fn anchors(s: *const ResizeState, centre: bool) [2]Anchor {
        if (centre) return .{ .centre, .centre };
        return .{
            if (s.res & Dir.left != 0) .end else .start,
            if (s.res & Dir.up != 0) .end else .start,
        };
    }

    /// After `motion`: with `centre`, the opposite edges move as much the
    /// other way; with `keep_aspect`, the client keeps the shape it had,
    /// following whichever side the pointer changed more. Does nothing
    /// with neither.
    pub fn shape(s: *ResizeState, vert_border: i32, centre: bool, keep_aspect: bool, hints: Hints, maximized: bool, scr: ScreenSize) void {
        if (!centre and !keep_aspect) return;
        const ow = s.rx2 - s.rx1 + 1;
        const oh = s.ry2 - s.ry1 + 1;
        const horiz = s.res & (Dir.left | Dir.right) != 0;
        const vert = s.res & (Dir.up | Dir.down) != 0;
        var gw: i32 = if (horiz) s.rw - ow else 0;
        var gh: i32 = if (vert) s.rh - oh else 0;
        if (centre) {
            gw *= 2;
            gh *= 2;
        }
        var w = ow + gw;
        var h = oh - vert_border + gh;
        const cw = ow;
        const ch = oh - vert_border;
        if (keep_aspect and cw > 0 and ch > 0) {
            if (horiz and (!vert or @abs(gw) * @as(u32, @intCast(ch)) >= @abs(gh) * @as(u32, @intCast(cw))))
                h = @divTrunc(w * ch, cw)
            else
                w = @divTrunc(h * cw, ch);
        }
        constrainSize(hints, maximized, scr, &w, &h);
        s.fw = w;
        s.fh = h + vert_border;
        const a = s.anchors(centre);
        s.fx = a[0].place(s.rx1, s.rx2, s.fw);
        s.fy = a[1].place(s.ry1, s.ry2, s.fh);
    }

    /// Moves each edge being dragged to the nearest line in `xs` (vertical
    /// lines) or `ys` (horizontal ones) within `dist`. Lines are where an
    /// edge's outside starts: a frame `bw` wide border included, its right
    /// edge snaps to x when x is one past its last column.
    pub fn snap(s: *ResizeState, bw: i32, dist: i32, xs: []const i32, ys: []const i32) void {
        if (dist <= 0) return;
        if (s.res & Dir.left != 0) {
            if (nearest(xs, s.fx, dist)) |x| {
                s.fw += s.fx - x;
                s.fx = x;
            }
        } else if (s.res & Dir.right != 0) {
            if (nearest(xs, s.fx + s.fw + 2 * bw, dist)) |x| s.fw = x - s.fx - 2 * bw;
        }
        if (s.res & Dir.up != 0) {
            if (nearest(ys, s.fy, dist)) |y| {
                s.fh += s.fy - y;
                s.fy = y;
            }
        } else if (s.res & Dir.down != 0) {
            if (nearest(ys, s.fy + s.fh + 2 * bw, dist)) |y| s.fh = y - s.fy - 2 * bw;
        }
    }

    fn nearest(lines: []const i32, at: i32, dist: i32) ?i32 {
        var best: ?i32 = null;
        for (lines) |l| {
            const d = @abs(l - at);
            if (d <= dist and (best == null or d < @abs(best.? - at))) best = l;
        }
        return best;
    }
};

/// wWindowConstrainSize called through `(unsigned int *)&fw`: a negative
/// size reads as a huge unsigned value, which becomes a huge (negative)
/// int again inside, so the minimum clamps it.
fn constrainSizeUnsigned(hints: Hints, maximized: bool, scr: ScreenSize, w: *i32, h: *i32) void {
    constrainSize(hints, maximized, scr, w, h);
}

// ---- keyboard move and resize ----

/// The state of wKeyboardMoveResizeWindow between key presses.
pub const KeyboardState = struct {
    /// The frame at the start and its core size.
    src_x: i32,
    src_y: i32,
    w: i32,
    h: i32,
    original_w: i32,
    original_h: i32,
    /// ww, wh: the constrained core size shown.
    ww: i32,
    wh: i32,
    off_x: i32 = 0,
    off_y: i32 = 0,
    kspeed: i32 = KEY_CONTROL_WINDOW_WEIGHT,
    last_time: u32 = 0,
    moment: u32 = 0,
    ctrlmode: bool = false,
    movable: bool,
    resizable: bool,

    pub fn init(frame_x: i32, frame_y: i32, core_w: i32, core_h: i32, movable: bool, resizable: bool) KeyboardState {
        return .{
            .src_x = frame_x,
            .src_y = frame_y,
            .w = core_w,
            .h = core_h,
            .original_w = core_w,
            .original_h = core_h,
            .ww = core_w,
            .wh = core_h,
            .movable = movable,
            .resizable = resizable,
            .ctrlmode = resizable and !movable,
        };
    }

    pub const Key = enum { other, shift, enter, escape, up, down, left, right };

    pub const Outcome = enum { none, cycle_display, cancel, accept };

    /// One KeyPress. `control` is ControlMask in the event state. Returns
    /// what the caller must do besides redrawing. `workspace` is called
    /// with -1 or +1 when CycleWorkspaces wraps the window to another
    /// workspace; it returns false when there is none to change to.
    pub fn key(s: *KeyboardState, k: Key, time: u32, control: bool, shaded: bool, vert_border: i32, hints: Hints, maximized: bool, scr: ScreenSize, prefs: Prefs) Outcome {
        // Accelerate.
        if (time -% s.last_time > 50) {
            s.kspeed = @divTrunc(s.kspeed, @as(i32, @intCast(1 + (time -% s.last_time) / 100)));
        } else if (s.kspeed < 20) {
            s.kspeed += 1;
        }
        if (s.kspeed < KEY_CONTROL_WINDOW_WEIGHT) s.kspeed = KEY_CONTROL_WINDOW_WEIGHT;
        s.last_time = time;
        if (s.movable and s.resizable) s.ctrlmode = control and !shaded;

        if (k == .shift) return .cycle_display;
        var out: Outcome = .none;
        switch (k) {
            .enter => out = .accept,
            .escape => out = .cancel,
            .up => if (s.ctrlmode) {
                if (s.moment != Dir.up) s.h = s.wh;
                s.h -= s.kspeed;
                s.moment = Dir.up;
                if (s.h < 1) s.h = 1;
            } else {
                s.off_y -= s.kspeed;
            },
            .down => if (s.ctrlmode) {
                if (s.moment != Dir.down) s.h = s.wh;
                s.h += s.kspeed;
                s.moment = Dir.down;
            } else {
                s.off_y += s.kspeed;
            },
            .left => if (s.ctrlmode) {
                if (s.moment != Dir.left) s.w = s.ww;
                s.w -= s.kspeed;
                if (s.w < 1) s.w = 1;
                s.moment = Dir.left;
            } else {
                s.off_x -= s.kspeed;
            },
            .right => if (s.ctrlmode) {
                if (s.moment != Dir.right) s.w = s.ww;
                s.w += s.kspeed;
                s.moment = Dir.right;
            } else {
                s.off_x += s.kspeed;
            },
            .other, .shift => {},
        }

        s.ww = s.w;
        s.wh = s.h - vert_border;
        constrainSize(hints, maximized, scr, &s.ww, &s.wh);
        s.wh += vert_border;

        // Keep 20 pixels of the window on the screen. Wrapping to another
        // workspace with CycleWorkspaces is done by the caller.
        if (!prefs.ws_cycle) {
            if (s.src_x + s.off_x + s.ww < 20) {
                s.off_x = 20 - s.ww - s.src_x;
            } else if (s.src_x + s.off_x + 20 > scr.w) {
                s.off_x = scr.w - 20 - s.src_x;
            }
        }
        if (s.src_y + s.off_y + s.wh < 20) {
            s.off_y = 20 - s.wh - s.src_y;
        } else if (s.src_y + s.off_y + 20 > scr.h) {
            s.off_y = scr.h - 20 - s.src_y;
        }
        return out;
    }

    /// The workspace step CycleWorkspaces needs after `key`: -1, +1 or 0.
    /// Applies the matching offset.
    pub fn wrapStep(s: *KeyboardState, scr_w: i32) i32 {
        if (s.src_x + s.off_x + s.ww < 20) {
            s.off_x += scr_w;
            return -1;
        } else if (s.src_x + s.off_x + 20 > scr_w) {
            s.off_x -= scr_w;
            return 1;
        }
        return 0;
    }
};

// ---- group moves ----

/// doWindowMove and drawFrames for selected windows: the frame position
/// that keeps 20 pixels of the window on the screen.
pub fn groupPosition(x_: i32, y_: i32, core_w: i32, core_h: i32, scr_w: i32, scr_h: i32) [2]i32 {
    var x = x_;
    var y = y_;
    if (x + core_w < 20) x = 20 - core_w else if (x + 20 > scr_w) x = scr_w - 20;
    if (y + core_h < 20) y = 20 - core_h else if (y + 20 > scr_h) y = scr_h - 20;
    return .{ x, y };
}

// ---- XOR outlines ----

/// What drawTransparentFrame needs about the window.
pub const OutlineStyle = struct {
    /// scr->frame_border_width when the window has a border (or is
    /// selected), else 0.
    border: i32 = 1,
    /// The titlebar height when the window has a titlebar and is not
    /// shaded, else 0.
    title: i32 = 0,
    /// RESIZEBAR_HEIGHT when the window has a resizebar and is not shaded.
    bottom: i32 = 0,
};

/// A filled rectangle the frame GC XORs onto the screen.
pub const XorRect = Rect;

/// The rectangles XFillRectangle-equivalent X draws for one
/// XDrawRectangle(x, y, w, h) with a 1-pixel wide line and miter joins
/// (miPolyRectangle). Each is XORed on its own, so overlaps cancel.
pub fn drawRectangle(list: *std.ArrayList(XorRect), gpa: std.mem.Allocator, x: i32, y: i32, w: i32, h: i32) !void {
    if (w == 0 and h == 0) {
        try list.append(gpa, .{ .x = x, .y = y, .w = 1, .h = 1 });
    } else if (h < 1 or w < 0) {
        if (h == 0) {
            try list.append(gpa, .{ .x = x, .y = y, .w = w, .h = h + 1 });
        } else {
            try list.append(gpa, .{ .x = x, .y = y, .w = w + 1, .h = h + 1 });
        }
    } else {
        try list.append(gpa, .{ .x = x, .y = y, .w = w + 1, .h = 1 });
        try list.append(gpa, .{ .x = x, .y = y + 1, .w = 1, .h = h - 1 });
        try list.append(gpa, .{ .x = x + w, .y = y + 1, .w = 1, .h = h - 1 });
        try list.append(gpa, .{ .x = x, .y = y + h, .w = w + 1, .h = 1 });
    }
}

/// XDrawLine of a horizontal line with a 1-pixel wide butt-capped line:
/// the pixels from x1 up to (not including) x2.
pub fn drawHLine(list: *std.ArrayList(XorRect), gpa: std.mem.Allocator, x1: i32, x2: i32, y: i32) !void {
    if (x2 > x1) try list.append(gpa, .{ .x = x1, .y = y, .w = x2 - x1, .h = 1 });
}

/// drawTransparentFrame: the outline of a frame at (x, y) whose core is
/// width x height.
pub fn transparentFrame(list: *std.ArrayList(XorRect), gpa: std.mem.Allocator, style: OutlineStyle, x_: i32, y_: i32, width: i32, height: i32) !void {
    const x = x_ + style.border;
    const y = y_ + style.border;
    try drawRectangle(list, gpa, x - 1, y - 1, width + 1, height + 1);
    if (style.title > 0) try drawHLine(list, gpa, x, x + width, y + style.title - 1);
    if (style.bottom > 0) try drawHLine(list, gpa, x, x + width, y + height - style.bottom);
}

/// XORs `rects` with `pattern` into 32-bit pixels (stride in bytes) of a
/// buffer showing the layout area at (ox, oy).
/// `scale` is the buffer's device pixels per layout pixel.
pub fn xorRects(pixels: [*]u8, stride: usize, width: i32, height: i32, ox: i32, oy: i32, scale: f32, rects: []const XorRect, pattern: u32) void {
    for (rects) |r| {
        const b = deviceBox(r, width, height, ox, oy, scale) orelse continue;
        var yy = b.y;
        while (yy < b.y + b.h) : (yy += 1) {
            const row: [*]align(1) u32 = @ptrCast(pixels + @as(usize, @intCast(yy)) * stride);
            var xx = b.x;
            while (xx < b.x + b.w) : (xx += 1) row[@intCast(xx)] ^= pattern;
        }
    }
}

/// The pixels `r` covers in a width x height buffer showing the layout
/// from (ox, oy) at `scale`, or null when it covers none.
pub fn deviceBox(r: XorRect, width: i32, height: i32, ox: i32, oy: i32, scale: f32) ?XorRect {
    const dev = struct {
        fn f(v: i32, s: f32) i32 {
            return if (s == 1) v else @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s));
        }
    }.f;
    const x0 = @max(dev(r.x - ox, scale), 0);
    const y0 = @max(dev(r.y - oy, scale), 0);
    const x1 = @min(dev(r.x - ox + r.w, scale), width);
    const y1 = @min(dev(r.y - oy + r.h, scale), height);
    if (x0 >= x1 or y0 >= y1) return null;
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

// ---- the geometry display (geomview.c) ----

pub const GEOMVIEW_BG = [3]u8{ 0x33, 0x66, 0x99 };

/// WCreateGeometryView's size for a font whose "+0000,  +0000" is
/// `text_w` wide and `font_h` high.
pub fn geomViewSize(text_w: i32, font_h: i32) [2]i32 {
    return .{ text_w + 8, font_h + 6 };
}

/// The text the geometry view paints.
pub fn geomViewText(buf: []u8, show_position: bool, a: i32, b: i32) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    signed5(&w, a) catch return buf[0..0];
    w.writeAll(if (show_position) " , " else " x ") catch return buf[0..0];
    signed5(&w, b) catch return buf[0..0];
    w.writeAll("    ") catch return buf[0..0];
    return w.buffered();
}

/// printf's "%+5i".
fn signed5(w: *std.Io.Writer, v: i32) !void {
    var tmp: [16]u8 = undefined;
    const s = std.fmt.bufPrint(&tmp, "{s}{d}", .{ if (v < 0) "-" else "+", @abs(v) }) catch unreachable;
    if (s.len < 5) try w.splatByteAll(' ', 5 - s.len);
    try w.writeAll(s);
}

/// moveGeometryDisplayCentered: the view's top-left corner when centred on
/// (x, y), clamped to the screen (x2 - w is unsigned in C).
pub fn geomViewCentered(view_w: i32, view_h: i32, scr_w: i32, scr_h: i32, x_: i32, y_: i32) [2]i32 {
    var x = x_ - @as(i32, @intCast(@as(u32, @bitCast(view_w)) / 2));
    var y = y_ - @as(i32, @intCast(@as(u32, @bitCast(view_h)) / 2));
    if (x < 1) {
        x = 1;
    } else if (@as(u32, @bitCast(x)) > @as(u32, @bitCast(scr_w -% view_w))) {
        x = scr_w - view_w;
    }
    if (y < 1) {
        y = 1;
    } else if (@as(u32, @bitCast(y)) > @as(u32, @bitCast(scr_h -% view_h))) {
        y = scr_h - view_h;
    }
    return .{ x, y };
}

/// Where mapPositionDisplay and mapGeometryDisplay put the view for a
/// display type, or null when it is not shown. (x, y, w, h) is the frame;
/// `head` is the window's head.
pub fn geomViewPosition(display: Display, head: Rect, view_w: i32, view_h: i32, scr_w: i32, scr_h: i32, x: i32, y: i32, w: i32, h: i32) ?[2]i32 {
    return switch (display) {
        .center => geomViewCentered(view_w, view_h, scr_w, scr_h, head.x + @divTrunc(head.w, 2), head.y + @divTrunc(head.h, 2)),
        .corner => geomViewCentered(view_w, view_h, scr_w, scr_h, head.x + 1, head.y + 1),
        .floating => geomViewCentered(view_w, view_h, scr_w, scr_h, x + @divTrunc(w, 2), y + @divTrunc(h, 2)),
        else => null,
    };
}

/// cyclePositionDisplay's next move display (it skips the line display).
pub fn nextMoveDisplay(d: Display) Display {
    var n = (@backingInt(d) + 1) % 5;
    if (n == @backingInt(Display.line)) n = (n + 1) % 5;
    return @fromBackingInt(@intCast(n));
}

/// cycleGeometryDisplay's next size display.
pub fn nextSizeDisplay(d: Display) Display {
    return @fromBackingInt(@intCast((@backingInt(d) + 1) % 5));
}

/// showGeometry's size in resize increments for a frame from (x1, y1) to
/// (x2, y2) (exclusive). x1 and x2 are decremented as in the C code, and
/// the border offsets cancel out.
pub fn geometrySize(hints: Hints, top_width: i32, bottom_width: i32, x1: i32, y1: i32, x2: i32, y2: i32) [2]i32 {
    const ty = y1 + top_width;
    const by = y2 - bottom_width;
    const w = (x2 - 1) - (x1 - 1);
    return .{ @divTrunc(w - hints.base_w, hints.w_inc), @divTrunc(by - ty - hints.base_h, hints.h_inc) };
}

/// checkMouseSamplingRate for MotionNotify.
pub fn acceptMotion(previous: *u32, time: u32) bool {
    if (time -% previous.* < DELAY_BETWEEN_MOUSE_SAMPLING) return false;
    previous.* = time;
    return true;
}

// ---- tests ----

const testing = std.testing;
const scr640: ScreenSize = .{ .w = 640, .h = 480 };

test "constrainSize clamps to minimums, steps increments from the base, and skips them when maximized" {
    var w: i32 = 3;
    var h: i32 = 3;
    constrainSize(.{ .min_w = 10, .min_h = 20 }, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 10), w);
    try testing.expectEqual(@as(i32, 20), h);

    // xterm-like: base 4x4, 6x13 cells. 100 -> 4 + 16*6 = 100; 61 -> 4 + 4*13 = 56.
    w = 101;
    h = 61;
    const term: Hints = .{ .base_w = 4, .base_h = 4, .w_inc = 6, .h_inc = 13, .min_w = 10, .min_h = 17 };
    constrainSize(term, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 100), w);
    try testing.expectEqual(@as(i32, 56), h);
    w = 101;
    h = 61;
    constrainSize(term, true, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 101), w);
    try testing.expectEqual(@as(i32, 61), h);

    // Without a base the steps start at the minimum: 10 + 2*6 = 22.
    w = 27;
    h = 30;
    constrainSize(.{ .min_w = 10, .w_inc = 6 }, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 22), w);
}

test "constrainSize replaces oversize requests with 4:3 or almost fullscreen" {
    var w: i32 = 900;
    var h: i32 = 300;
    constrainSize(.{ .max_w = 500, .max_h = 400 }, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 400), w);
    try testing.expectEqual(@as(i32, 300), h);
    w = 300;
    h = 900;
    constrainSize(.{ .max_w = 500, .max_h = 400 }, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 225), h);
    w = 900;
    h = 900;
    constrainSize(.{ .max_w = 500, .max_h = 400 }, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 640 - 128), w);
    try testing.expectEqual(@as(i32, 480 - 128), h);
    // Exactly at the maximum is left alone.
    w = 500;
    h = 900;
    constrainSize(.{ .max_w = 500, .max_h = 400 }, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 500), w);
    try testing.expectEqual(@as(i32, 900), h);
}

test "constrainSize applies aspect ratios but ignores 1:1 bounds" {
    var w: i32 = 400;
    var h: i32 = 100;
    const a: Hints = .{ .aspect = .{ .min_x = 1, .min_y = 2, .max_x = 2, .max_y = 1 } };
    constrainSize(a, false, scr640, &w, &h);
    // max 2:1, max_x > max_y: height = 400 * 1 / 2.
    try testing.expectEqual(@as(i32, 400), w);
    try testing.expectEqual(@as(i32, 200), h);
    w = 400;
    h = 100;
    constrainSize(.{ .aspect = .{ .min_x = 1, .min_y = 1, .max_x = 1, .max_y = 1 } }, false, scr640, &w, &h);
    try testing.expectEqual(@as(i32, 100), h);
}

test "cropSize keeps the increment grid when cropping" {
    var w: i32 = 700;
    var h: i32 = 100;
    cropSize(.{ .base_w = 4, .w_inc = 6 }, 640, 480, &w, &h);
    // 640 - (636 % 6) = 640 - 0 = 640; with base 5: 640 - (635 % 6) = 635.
    try testing.expectEqual(@as(i32, 640), w);
    w = 700;
    cropSize(.{ .base_w = 5, .w_inc = 6 }, 640, 480, &w, &h);
    try testing.expectEqual(@as(i32, 635), w);
    try testing.expectEqual(@as(i32, 100), h);
}

const head640: Rect = .{ .w = 640, .h = 480 };
const area640: Area = .{ .x1 = 0, .y1 = 0, .x2 = 640, .y2 = 480 };

test "edge resistance holds the window at the screen edge until pushed past it" {
    const gpa = testing.allocator;
    // A 302x232 frame at 5,100; the pointer grabbed it at 50,110.
    var d = try MoveData.init(gpa, .{ .x = 5, .y = 100, .w = 302, .h = 232 }, &.{});
    defer d.deinit(gpa);
    d.mouse_x = 50;
    d.mouse_y = 110;
    const p: Prefs = .{};
    // resist = 30 * 20 / 30 = 20. Moving left 10 px reaches x = -5, which
    // is within 20 of the left edge: held at 0.
    try testing.expect(d.updatePosition(p, head640, area640, true, 40, 110));
    try testing.expectEqual(@as(i32, 0), d.real_x);
    // Further left to -15 is still held.
    try testing.expect(!d.updatePosition(p, head640, area640, true, 30, 110));
    try testing.expectEqual(@as(i32, 0), d.real_x);
    // Past the resistance (-25) the window follows the pointer.
    try testing.expect(d.updatePosition(p, head640, area640, true, 20, 110));
    try testing.expectEqual(@as(i32, -25), d.real_x);
    // Without resistance it follows at once.
    var e = try MoveData.init(gpa, .{ .x = 5, .y = 100, .w = 302, .h = 232 }, &.{});
    defer e.deinit(gpa);
    e.mouse_x = 50;
    e.mouse_y = 110;
    _ = e.updatePosition(p, head640, area640, false, 40, 110);
    try testing.expectEqual(@as(i32, -5), e.real_x);
}

test "edge resistance stops a window at a neighbour's edge, attraction pulls it" {
    const gpa = testing.allocator;
    // A neighbour whose right edge is at x = 199 (WRIGHT), overlapping
    // vertically. The window moves left from x = 210 in 5 px steps.
    const other: Edges = .{ .x = 0, .y = 50, .w = 200, .h = 300 };
    var d = try MoveData.init(gpa, .{ .x = 210, .y = 100, .w = 100, .h = 100 }, &.{other});
    defer d.deinit(gpa);
    d.mouse_x = 300;
    d.mouse_y = 150;
    const p: Prefs = .{};
    _ = d.updatePosition(p, head640, area640, true, 295, 150);
    _ = d.updatePosition(p, head640, area640, true, 290, 150);
    try testing.expectEqual(@as(i32, 200), d.real_x);
    // The edge resists only once the window is beside it (realX < 201).
    _ = d.updatePosition(p, head640, area640, true, 285, 150);
    try testing.expectEqual(@as(i32, 200), d.real_x);
    _ = d.updatePosition(p, head640, area640, true, 270, 150);
    try testing.expectEqual(@as(i32, 200), d.real_x);
    _ = d.updatePosition(p, head640, area640, true, 265, 150);
    try testing.expectEqual(@as(i32, 175), d.real_x);
    // Moving right does not resist without attraction...
    var a = try MoveData.init(gpa, .{ .x = 230, .y = 100, .w = 100, .h = 100 }, &.{other});
    defer a.deinit(gpa);
    a.mouse_x = 300;
    a.mouse_y = 150;
    _ = a.updatePosition(p, head640, area640, true, 305, 150);
    try testing.expectEqual(@as(i32, 235), a.real_x);
    // ...but with attraction a window 15 px away snaps to the edge.
    var b = try MoveData.init(gpa, .{ .x = 230, .y = 100, .w = 100, .h = 100 }, &.{other});
    defer b.deinit(gpa);
    b.mouse_x = 300;
    b.mouse_y = 150;
    _ = b.updatePosition(.{ .attract = true }, head640, area640, true, 285, 150);
    try testing.expectEqual(@as(i32, 200), b.real_x);
}

test "snap direction prefers corners and needs DontLinkWorkspaces for the sides" {
    const p: Prefs = .{ .window_snapping = true };
    try testing.expectEqual(Snap.topleft, snapDirection(p, 640, 480, 9, 9));
    try testing.expectEqual(Snap.left, snapDirection(p, 640, 480, 0, 200));
    try testing.expectEqual(Snap.none, snapDirection(p, 640, 480, 1, 200));
    try testing.expectEqual(Snap.right, snapDirection(p, 640, 480, 639, 200));
    try testing.expectEqual(Snap.bottomright, snapDirection(p, 640, 480, 630, 470));
    try testing.expectEqual(Snap.top, snapDirection(p, 640, 480, 300, 0));
    try testing.expectEqual(Snap.none, motionSnap(.{ .window_snapping = true, .no_autowrap = false }, true, 640, 480, 0, 200));
    try testing.expectEqual(Snap.top, motionSnap(.{ .window_snapping = true, .no_autowrap = false }, true, 640, 480, 300, 0));
    try testing.expectEqual(Rect{ .x = 320, .y = 240, .w = 320, .h = 240 }, snapRect(p, head640, .bottomright));
    try testing.expectEqual(Max.horizontal | Max.tophalf, snapDirections(.{ .snap_to_top_maximizes_fullscreen = false }, .top));
    try testing.expectEqual(Max.horizontal | Max.vertical, snapDirections(.{ .snap_to_top_maximizes_fullscreen = true }, .top));
}

test "resize direction from the resizebar and from inside the window" {
    // A 300 wide core: corners 28 wide.
    try testing.expectEqual(Dir.down, resizeDirection(300, 28, 300, 200, 150, 228, 0, RESIZEBAR));
    try testing.expectEqual(Dir.left, resizeDirection(300, 28, 300, 200, 10, 228, 0, RESIZEBAR));
    try testing.expectEqual(Dir.left | Dir.down, resizeDirection(300, 28, 300, 200, 10, 228, -4, RESIZEBAR));
    try testing.expectEqual(Dir.right, resizeDirection(300, 28, 300, 200, 290, 228, -4, RESIZEBAR | HCONSTRAIN));
    // Narrow windows always resize diagonally from the resizebar.
    try testing.expectEqual(Dir.right | Dir.down, resizeDirection(40, 20, 40, 200, 30, 228, 0, RESIZEBAR));
    // Alt+Button3 inside: quadrants, with the middle thirds resizing one
    // axis only.
    try testing.expectEqual(Dir.left | Dir.up, resizeDirection(300, 28, 300, 200, 10, 10, 0, 0));
    try testing.expectEqual(Dir.down, resizeDirection(300, 28, 300, 200, 150, 190, 0, 0));
    try testing.expectEqual(Dir.right, resizeDirection(300, 28, 300, 200, 290, 100, 0, 0));
}

test "resize steps keep the opposite edge fixed" {
    var s = ResizeState.init(100, 100, 302, 230, 110, 325);
    s.res = Dir.left | Dir.down;
    s.motion(90, 345, 30, .{}, false, scr640);
    try testing.expectEqual(@as(i32, 322), s.fw);
    try testing.expectEqual(@as(i32, 250), s.fh);
    try testing.expectEqual(@as(i32, 80), s.fx);
    try testing.expectEqual(@as(i32, 100), s.fy);
    // Shrinking past the minimum stops at one client pixel.
    s.motion(500, 0, 30, .{}, false, scr640);
    try testing.expectEqual(@as(i32, 1), s.fw);
    try testing.expectEqual(@as(i32, 31), s.fh);
    try testing.expectEqual(@as(i32, 100 + 302 - 1), s.fx);
}

test "grabbing a frame's edge resizes that edge, near a corner both" {
    // A 402 x 302 frame with 28 px corners.
    try testing.expectEqual(Dir.up, edgeDirection(402, 302, 200, -4, 28));
    try testing.expectEqual(Dir.left, edgeDirection(402, 302, -3, 150, 28));
    try testing.expectEqual(Dir.up | Dir.left, edgeDirection(402, 302, -3, -3, 28));
    try testing.expectEqual(Dir.up | Dir.left, edgeDirection(402, 302, 10, -4, 28));
    try testing.expectEqual(Dir.right, edgeDirection(402, 302, 404, 100, 28));
    try testing.expectEqual(Dir.right | Dir.down, edgeDirection(402, 302, 404, 290, 28));
    try testing.expectEqual(Dir.down, edgeDirection(402, 302, 200, 305, 28));
    // A frame narrower than two corners splits at its middle.
    try testing.expectEqual(Dir.up | Dir.left, edgeDirection(20, 302, 5, -2, 28));
    try testing.expectEqual(Dir.up | Dir.right, edgeDirection(20, 302, 15, -2, 28));
}

test "resizing from the centre moves both edges, keeping the shape follows the larger change" {
    // A 300 x 230 core (200 high client under 30 of titlebar and
    // resizebar) at (100, 100), its right edge dragged 20 px out.
    var s = ResizeState.init(100, 100, 300, 230, 400, 329);
    s.res = Dir.right;
    s.motion(420, 329, 30, .{}, false, scr640);
    s.shape(30, true, false, .{}, false, scr640);
    try testing.expectEqual(@as(i32, 340), s.fw);
    try testing.expectEqual(@as(i32, 80), s.fx);
    try testing.expectEqual(@as(i32, 230), s.fh);
    try testing.expectEqual(@as(i32, 100), s.fy);

    // A 400 x 200 client (2:1): 100 px wider and 10 taller is mostly
    // wider, so the height follows the width.
    s = ResizeState.init(0, 0, 400, 230, 400, 230);
    s.res = Dir.right | Dir.down;
    s.motion(500, 240, 30, .{}, false, scr640);
    s.shape(30, false, true, .{}, false, scr640);
    try testing.expectEqual(@as(i32, 500), s.fw);
    try testing.expectEqual(@as(i32, 250 + 30), s.fh);
    try testing.expectEqual(@as(i32, 0), s.fx);
    try testing.expectEqual(@as(i32, 0), s.fy);

    // Dragging only the left edge: the right edge stays and the window
    // grows down.
    s = ResizeState.init(0, 0, 400, 230, 0, 100);
    s.res = Dir.left;
    s.motion(-50, 100, 30, .{}, false, scr640);
    s.shape(30, false, true, .{}, false, scr640);
    try testing.expectEqual(@as(i32, 450), s.fw);
    try testing.expectEqual(@as(i32, 225 + 30), s.fh);
    try testing.expectEqual(@as(i32, -50), s.fx);
    try testing.expectEqual(@as(i32, 0), s.fy);
}

test "dragged edges snap to nearby lines, border included" {
    // Right edge: the frame (1 px border) ends at 100 + 305 + 2 = 407,
    // 3 px from the line at 410.
    var s = ResizeState.init(100, 100, 300, 230, 400, 329);
    s.res = Dir.right;
    s.motion(405, 329, 30, .{}, false, scr640);
    s.snap(1, 10, &.{ 300, 410, 420 }, &.{});
    try testing.expectEqual(@as(i32, 308), s.fw);
    try testing.expectEqual(@as(i32, 100), s.fx);
    // Left edge at 95, 5 px from 90: the right edge stays at 100 + 300.
    s = ResizeState.init(100, 100, 300, 230, 100, 200);
    s.res = Dir.left | Dir.up;
    s.motion(95, 200, 30, .{}, false, scr640);
    s.snap(1, 10, &.{90}, &.{80});
    try testing.expectEqual(@as(i32, 90), s.fx);
    try testing.expectEqual(@as(i32, 310), s.fw);
    // The top edge at 100 is 20 px from 80: too far.
    try testing.expectEqual(@as(i32, 100), s.fy);
    // A distance of 0 snaps nothing.
    s = ResizeState.init(100, 100, 300, 230, 400, 329);
    s.res = Dir.right;
    s.motion(405, 329, 30, .{}, false, scr640);
    s.snap(1, 0, &.{410}, &.{});
    try testing.expectEqual(@as(i32, 305), s.fw);
}

test "keyboard moves accelerate and keep 20 px on the screen" {
    var s = KeyboardState.init(100, 100, 300, 230, true, true);
    const p: Prefs = .{};
    _ = s.key(.right, 1000, false, false, 30, .{}, false, scr640, p);
    try testing.expectEqual(@as(i32, 1), s.off_x);
    _ = s.key(.right, 1010, false, false, 30, .{}, false, scr640, p);
    _ = s.key(.right, 1020, false, false, 30, .{}, false, scr640, p);
    try testing.expectEqual(@as(i32, 1 + 2 + 3), s.off_x);
    // A pause of 300 ms divides the speed by 4.
    _ = s.key(.left, 1320, false, false, 30, .{}, false, scr640, p);
    try testing.expectEqual(@as(i32, 5), s.off_x);
    s.off_x = 600;
    _ = s.key(.right, 2000, false, false, 30, .{}, false, scr640, p);
    try testing.expectEqual(@as(i32, 640 - 20 - 100), s.off_x);
    // Ctrl resizes.
    _ = s.key(.down, 2010, true, false, 30, .{}, false, scr640, p);
    try testing.expect(s.ctrlmode);
    try testing.expectEqual(@as(i32, 232), s.wh);
    try testing.expectEqual(KeyboardState.Outcome.accept, s.key(.enter, 2020, false, false, 30, .{}, false, scr640, p));
}

test "outline rectangles cover each pixel once" {
    const gpa = testing.allocator;
    var l: std.ArrayList(XorRect) = .empty;
    defer l.deinit(gpa);
    // A 300x230 core at frame 168,112 with a 1 px border, 22 px titlebar.
    try transparentFrame(&l, gpa, .{ .border = 1, .title = 22, .bottom = 8 }, 168, 112, 300, 230);
    try testing.expectEqualSlices(XorRect, &.{
        .{ .x = 168, .y = 112, .w = 302, .h = 1 },
        .{ .x = 168, .y = 113, .w = 1, .h = 230 },
        .{ .x = 469, .y = 113, .w = 1, .h = 230 },
        .{ .x = 168, .y = 343, .w = 302, .h = 1 },
        .{ .x = 169, .y = 134, .w = 300, .h = 1 },
        .{ .x = 169, .y = 335, .w = 300, .h = 1 },
    }, l.items);
    // Two identical outlines cancel when XORed.
    var px: [8 * 8]u32 = @splat(0x123456);
    l.clearRetainingCapacity();
    try drawRectangle(&l, gpa, 1, 1, 5, 5);
    try drawRectangle(&l, gpa, 1, 1, 5, 5);
    xorRects(@ptrCast(&px), 8 * 4, 8, 8, 0, 0, 1, l.items, 0xffffff);
    for (px) |p| try testing.expectEqual(@as(u32, 0x123456), p);
    // One outline touches the 20 border pixels of a 6x6 square once.
    l.clearRetainingCapacity();
    try drawRectangle(&l, gpa, 1, 1, 5, 5);
    xorRects(@ptrCast(&px), 8 * 4, 8, 8, 0, 0, 1, l.items, 0xffffff);
    var n: usize = 0;
    for (px) |p| n += @intFromBool(p != 0x123456);
    try testing.expectEqual(@as(usize, 20), n);
}

test "geometry view text and placement" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(" +168 ,  +112    ", geomViewText(&buf, true, 168, 112));
    try testing.expectEqualStrings("  -25 ,    +0    ", geomViewText(&buf, true, -25, 0));
    try testing.expectEqualStrings(" +300 x  +230    ", geomViewText(&buf, false, 300, 230));
    try testing.expectEqualStrings("+12345 x +123456    ", geomViewText(&buf, false, 12345, 123456));
    // Centred on 320,240 with an 87x20 view: 320 - 43, 240 - 10.
    try testing.expectEqual([2]i32{ 277, 230 }, geomViewCentered(87, 20, 640, 480, 320, 240));
    try testing.expectEqual([2]i32{ 1, 1 }, geomViewCentered(87, 20, 640, 480, 1, 1));
    try testing.expectEqual([2]i32{ 553, 460 }, geomViewCentered(87, 20, 640, 480, 700, 900));
    try testing.expectEqual(Display.corner, nextMoveDisplay(.center));
    try testing.expectEqual(Display.center, nextMoveDisplay(.none));
    try testing.expectEqual(Display.line, nextSizeDisplay(.none));
}

test "the stock defaults give the stock preferences" {
    var d = try defaults.Defaults.init(testing.allocator, .{ .screen_width = 640, .screen_height = 480 });
    defer d.deinit();
    defer @import("wstk").proplist.setCaseSensitive(true);
    try d.readStatic(null);
    _ = try d.read(null);
    try testing.expectEqual(Prefs{}, Prefs.fromDefaults(&d));
}

test "motion sampling drops events closer than 10 ms" {
    var prev: u32 = 0;
    try testing.expect(acceptMotion(&prev, 100));
    try testing.expect(!acceptMotion(&prev, 105));
    try testing.expect(acceptMotion(&prev, 110));
}

test "the windows a move resists can grow after a workspace change" {
    const gpa = testing.allocator;
    const win: Edges = .{ .x = 200, .y = 100, .w = 100, .h = 100 };
    const head: Rect = .{ .w = 640, .h = 480 };
    const usable: Area = .{ .x1 = 0, .y1 = 0, .x2 = 640, .y2 = 480 };
    const p: Prefs = .{ .attract = true };
    // The only window on its workspace, then the edge warp brings it to
    // one with three.
    var d = try MoveData.init(gpa, win, &.{});
    defer d.deinit(gpa);
    const others = [_]Edges{
        .{ .x = 0, .y = 100, .w = 150, .h = 100 },
        .{ .x = 400, .y = 300, .w = 50, .h = 50 },
        .{ .x = 500, .y = 0, .w = 50, .h = 50 },
    };
    try d.setOthers(gpa, win, &others);
    // 40 px left puts it 10 px from the first one's right edge, where
    // it is drawn to that edge rather than to the screen's.
    _ = d.updatePosition(p, head, usable, true, -40, 0);
    try testing.expectEqual(@as(i32, 150), d.real_x);
    // Back to fewer windows.
    try d.setOthers(gpa, win, others[1..2]);
    try testing.expectEqual(@as(usize, 1), d.count);
}
