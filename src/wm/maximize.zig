//! Maximization: a port of wMaximizeWindow, wUnmaximizeWindow,
//! handleMaximize, find_Maximus_geometry and the saved-geometry helpers
//! from Window Maker's actions.c.
//!
//! The functions work on `Win`, the window manager's view of a window, and
//! change it the way wWindowConfigure changes a WWindow: the caller then
//! applies the final frame position and client size to the real window.
//! Heads come from xinerama.zig, as wGetHeadForWindow and the rest.

const std = @import("std");
const moveres = @import("moveres.zig");
const placement = @import("placement.zig");
const xinerama = @import("xinerama.zig");

pub const Max = moveres.Max;
pub const Rect = moveres.Rect;
pub const Area = moveres.Area;

/// TITLEBAR_HEIGHT in wconfig.h: Maximus uses it instead of the real
/// titlebar height.
pub const TITLEBAR_HEIGHT = 18;

const SAVE_X: u32 = 1 << 0;
const SAVE_Y: u32 = 1 << 1;
const SAVE_WIDTH: u32 = 1 << 2;
const SAVE_HEIGHT: u32 = 1 << 3;
const SAVE_ALL = SAVE_X | SAVE_Y | SAVE_WIDTH | SAVE_HEIGHT;

/// wwin->old_geometry: the frame position and client size to restore.
pub const Geometry = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };

/// The maximization state a WWindow keeps.
pub const State = struct {
    maximized: u32 = 0,
    old_maximized: u32 = 0,
    old_geometry: Geometry = .{},
    maximus_x: i32 = 0,
    maximus_y: i32 = 0,
    /// client_flags.no_movable, set while maximized with
    /// DragMaximizedWindow = NoMove.
    no_movable: bool = false,
};

/// A window as maximization sees it.
pub const Win = struct {
    frame_x: i32,
    frame_y: i32,
    client_w: i32,
    client_h: i32,
    top_width: i32,
    bottom_width: i32,
    has_titlebar: bool = true,
    has_resizebar: bool = true,
    has_border: bool = true,
    /// IS_RESIZABLE.
    resizable: bool = true,
    /// WFLAGP(full_maximize).
    full_maximize: bool = false,
    /// Cleared when maximizing or unmaximizing unshades the window.
    shaded: bool = false,
    hints: moveres.Hints = .{},
    st: State = .{},
    /// Set by every wWindowConfigure.
    configured: bool = false,

    /// frame->core->height of the unshaded window.
    pub fn coreH(w: *const Win) i32 {
        return w.top_width + w.client_h + w.bottom_width;
    }

    /// wWindowConfigure's bookkeeping.
    pub fn configure(w: *Win, x: i32, y: i32, width_: i32, height_: i32) void {
        var width = width_;
        var height = height_;
        if (width != w.client_w or height != w.client_h) {
            if (width < moveres.MIN_WINDOW_SIZE) width = moveres.MIN_WINDOW_SIZE;
            if (height < moveres.MIN_WINDOW_SIZE) height = moveres.MIN_WINDOW_SIZE;
            if (w.shaded) w.st.old_geometry.height = height;
            w.client_w = width;
            w.client_h = height;
        }
        w.frame_x = x;
        w.frame_y = y;
        w.configured = true;
    }
};

pub const Env = struct {
    heads: xinerama.Heads,
    /// Each head's area for windows (wGetUsableAreaForHead with noicons
    /// True), in head order.
    areas: []const Area,
    /// wGetHeadForWindow when the action starts.
    win_head: usize = 0,
    /// The whole screen.
    total: Area,
    /// scr->frame_border_width.
    border_width: i32 = 1,
    scr_w: i32,
    scr_h: i32,
    prefs: moveres.Prefs = .{},

    fn screen(e: Env) moveres.ScreenSize {
        return .{ .w = e.scr_w, .h = e.scr_h, .icon_size = e.prefs.icon_size };
    }

    /// wGetUsableAreaForHead(scr, head, &totalArea, True).
    fn usableFor(e: Env, head: usize) Area {
        return if (head < e.areas.len) e.areas[head] else e.total;
    }
};

/// save_old_geometry.
fn saveOldGeometry(w: *Win, directions_: u32) void {
    var directions = directions_;
    if (w.st.old_geometry.width == 0) directions |= SAVE_X | SAVE_WIDTH;
    if (w.st.old_geometry.height == 0) directions |= SAVE_Y | SAVE_HEIGHT;
    if (directions & SAVE_X != 0) w.st.old_geometry.x = w.frame_x;
    if (directions & SAVE_Y != 0) w.st.old_geometry.y = w.frame_y;
    if (directions & SAVE_WIDTH != 0) w.st.old_geometry.width = w.client_w;
    if (directions & SAVE_HEIGHT != 0) w.st.old_geometry.height = w.client_h;
}

/// remember_geometry: the old position counts only while the window is
/// on the head that holds most of the old geometry.
fn rememberGeometry(w: *const Win, env: Env) Geometry {
    const og = w.st.old_geometry;
    const same_head = env.heads.forRect(.{ .x = og.x, .y = og.y, .w = og.width, .h = og.height }) == env.win_head;
    return .{
        .x = if ((og.x != 0 or og.width != 0) and same_head) og.x else w.frame_x,
        .y = if ((og.y != 0 or og.height != 0) and same_head) og.y else w.frame_y,
        .width = if (og.width != 0) og.width else w.client_w,
        .height = if (og.height != 0) og.height else w.client_h,
    };
}

/// update_saved_geometry: after a move of a partly maximized window,
/// remembers the position on the axis it is not maximized on.
pub fn updateSavedGeometry(w: *Win) void {
    const m = w.st.maximized;
    if (m == 0) return;
    if (m & Max.maximus != 0 or (m & Max.horizontal != 0 and m & Max.vertical != 0)) return;
    if (m & Max.horizontal != 0) saveOldGeometry(w, SAVE_Y);
    if (m & Max.vertical != 0) saveOldGeometry(w, SAVE_X);
}

const Coords = struct {
    left: i32,
    top: i32,
    width: i32,
    height: i32,
    bottom: i32,
    right: i32,

    fn of(x: i32, y: i32, width: i32, height: i32) Coords {
        return .{ .left = x, .top = y, .width = width, .height = height, .bottom = y + height, .right = x + width };
    }
};

/// find_Maximus_geometry. `others` are the visible windows on the current
/// workspace that come before `w` in the focus list, as frame positions and
/// core sizes. Returns x, y, width, height.
pub fn maximusGeometry(w: *const Win, env: Env, usable: Area, others: []const Rect) [4]i32 {
    const border_width = env.border_width;
    const orig = if (w.st.maximized != 0) blk: {
        const g = rememberGeometry(w, env);
        break :blk Coords.of(g.x, g.y, g.width, g.height);
    } else Coords.of(w.frame_x, w.frame_y, w.client_w, w.coreH());

    var new: Coords = .{ .left = usable.x1, .right = usable.x2, .top = usable.y1, .bottom = usable.y2, .width = 0, .height = 0 };
    const tbar: i32 = if (w.has_titlebar) TITLEBAR_HEIGHT else 0;
    const rbar: i32 = if (w.has_resizebar) moveres.RESIZEBAR_HEIGHT else 0;
    const bd: i32 = if (w.has_border) border_width else 0;
    const adjust_height = tbar + 2 * bd + rbar;

    for (others) |o| {
        const obs = Coords.of(o.x, o.y, o.w, o.h);
        if (placement.intersectionLength(orig.left, orig.width, obs.left, obs.width) != 0) {
            if (obs.bottom < orig.top and obs.bottom > new.top) new.top = obs.bottom + 1;
            if (orig.bottom < obs.top and obs.top < new.bottom) new.bottom = obs.top - 1;
        }
    }
    for (others) |o| {
        const obs = Coords.of(o.x, o.y, o.w, o.h);
        new.height = new.bottom - new.top - adjust_height;
        if (placement.intersectionLength(new.top, new.height, obs.top, obs.height) != 0) {
            if (obs.right < orig.left and obs.right > new.left) new.left = obs.right + 1;
            if (orig.right < obs.left and obs.left < new.right) new.right = obs.left - 1;
        }
    }
    return .{ new.left, new.top, new.right - new.left, new.bottom - new.top - adjust_height - 1 };
}

/// wMaximizeWindow on `head`, or on the pointer's head unless the
/// keyboard or Max.ignore_xinerama asked.
pub fn maximize(w: *Win, env: Env, others: []const Rect, directions_: u32, head_: usize) void {
    if (!w.resizable) return;
    // A grid cell is not kept across a new output layout or session.
    if (directions_ & Max.directions == 0 and directions_ & Max.grid != 0) return unmaximize(w, env);
    if (env.prefs.drag_maximized_window == .no_move) w.st.no_movable = true;
    const adj: i32 = if (w.has_border) env.border_width * 2 else 0;
    if (w.st.maximized == 0) saveOldGeometry(w, SAVE_ALL);

    const head = if (directions_ & (Max.ignore_xinerama | Max.keyboard) == 0) env.heads.forPointer() else head_;
    const directions = directions_ & Max.directions;
    const usable = if (w.full_maximize) env.total else env.usableFor(head);
    const uw = usable.x2 - usable.x1;
    const uh = usable.y2 - usable.y1;
    const half_w = @divTrunc(uw, 2);
    const half_h = @divTrunc(uh, 2);

    w.shaded = false;
    const og = w.st.old_geometry;
    const core_w = w.client_w;
    const core_h = w.coreH();

    var new_w: i32 = 0;
    var new_h: i32 = 0;
    var new_x: i32 = 0;
    var new_y: i32 = 0;

    if (directions & Max.maximus != 0) {
        const g = maximusGeometry(w, env, usable, others);
        new_w = g[2] - adj;
        new_h = g[3] - adj;
        new_x = g[0];
        new_y = g[1];
        if (w.full_maximize and new_y == 0) {
            new_h += w.bottom_width - 1;
            new_y -= w.top_width;
        }
        w.st.maximus_x = new_x;
        w.st.maximus_y = new_y;
        w.st.old_maximized |= Max.maximus;
    } else {
        // Centre the window if it fits, else stick it to the edges. The
        // centre ignores the usable area's origin, as in the C code.
        if (directions & Max.central != 0) {
            if (core_h > uh) {
                new_y = usable.y1;
                new_h = uh - adj;
            } else {
                new_h = if (og.height != 0) og.height else core_h;
                new_h += w.top_width + w.bottom_width;
                new_y = half_h - @divTrunc(new_h, 2);
            }
            if (core_w > uw) {
                new_x = usable.x1;
                new_w = uw - adj;
            } else {
                new_w = if (og.width != 0) og.width else core_w;
                new_x = half_w - @divTrunc(new_w, 2);
            }
        }
        if (directions & (Max.horizontal | Max.lefthalf | Max.righthalf | Max.maximus | Max.central) == 0) {
            new_w = if (og.width != 0) og.width else core_w;
            new_x = if (og.x != 0) og.x else w.frame_x;
        }
        if (directions & (Max.vertical | Max.tophalf | Max.bottomhalf | Max.maximus | Max.central) == 0) {
            new_h = if (og.height != 0) og.height else core_h;
            new_y = if (og.y != 0) og.y else w.frame_y;
        }
        if (directions & Max.lefthalf != 0) {
            new_w = half_w - adj;
            new_x = usable.x1;
            if (directions & Max.central != 0) new_y = half_h - @divTrunc(og.height, 2);
        } else if (directions & Max.righthalf != 0) {
            new_w = half_w - adj;
            new_x = usable.x1 + half_w;
            if (directions & Max.central != 0) new_y = half_h - @divTrunc(og.height, 2);
        }
        if (directions & Max.tophalf != 0) {
            new_h = half_h - adj;
            new_y = usable.y1;
            if (directions & Max.central != 0) new_x = half_w - @divTrunc(og.width, 2);
        } else if (directions & Max.bottomhalf != 0) {
            new_h = half_h - adj;
            new_y = usable.y1 + half_h;
            if (directions & Max.central != 0) new_x = half_w - @divTrunc(og.width, 2);
        }
        if (directions & Max.horizontal != 0) {
            new_w = uw - adj;
            new_x = usable.x1;
        }
        if (directions & Max.vertical != 0) {
            new_h = uh - adj;
            new_y = usable.y1;
            if (w.full_maximize and new_y == 0) new_y -= w.top_width;
        }
    }

    if (!w.full_maximize and !(directions == Max.maximus or directions == Max.horizontal))
        new_h -= w.top_width + w.bottom_width;

    w.st.maximized = directions;
    if (w.st.old_maximized & Max.maximus != 0 and w.st.maximized == 0) w.st.maximized = Max.maximus;

    moveres.constrainSize(w.hints, w.st.maximized != 0, env.screen(), &new_w, &new_h);
    moveres.cropSize(w.hints, uw, uh, &new_w, &new_h);
    w.configure(new_x, new_y, new_w, new_h);
}

/// Puts the window's frame, with its border, in `cell` of the grid that
/// tiling every window makes, keeping the geometry to restore as
/// maximizing does. A window that cannot resize keeps its size, centred
/// in the cell, or at its top left when bigger than the cell.
pub fn tile(w: *Win, env: Env, cell: Rect) void {
    if (w.st.maximized == 0) saveOldGeometry(w, SAVE_ALL);
    const adj: i32 = if (w.has_border) env.border_width * 2 else 0;
    const chrome_h = adj + w.top_width + w.bottom_width;
    var new_w = if (w.resizable) cell.w - adj else w.client_w;
    var new_h = if (w.resizable) cell.h - chrome_h else w.client_h;
    w.shaded = false;
    w.st.maximized = Max.grid;
    w.st.old_maximized = 0;
    moveres.constrainSize(w.hints, true, env.screen(), &new_w, &new_h);
    var x = cell.x;
    var y = cell.y;
    if (!w.resizable) {
        x += @max(0, @divTrunc(cell.w - new_w - adj, 2));
        y += @max(0, @divTrunc(cell.h - new_h - chrome_h, 2));
    }
    w.configure(x, y, new_w, new_h);
}

/// wUnmaximizeWindow.
pub fn unmaximize(w: *Win, env: Env) void {
    if (w.st.maximized == 0) return;
    w.shaded = false;
    if (env.prefs.drag_maximized_window == .no_move) w.st.no_movable = false;
    var g = rememberGeometry(w, env);
    if (w.st.maximized & Max.maximus != 0) {
        g.x += w.frame_x - w.st.maximus_x;
        g.y += w.frame_y - w.st.maximus_y;
    }
    w.st.maximized = 0;
    w.st.old_maximized = 0;
    w.configure(g.x, g.y, g.width, g.height);
}

/// The titlebar double-click toggle: `dir ^ maximized`, then
/// wMaximizeWindow or wUnmaximizeWindow.
pub fn toggle(w: *Win, env: Env, others: []const Rect, dir: u32) void {
    const ndir = dir ^ w.st.maximized;
    if (ndir != 0) maximize(w, env, others, ndir, env.win_head) else unmaximize(w, env);
}

/// handleMaximize: the window menu's and keyboard's maximize actions.
pub fn handle(w: *Win, env: Env, others: []const Rect, directions: u32) void {
    const H = Max.horizontal;
    const V = Max.vertical;
    const LH = Max.lefthalf;
    const RH = Max.righthalf;
    const TH = Max.tophalf;
    const BH = Max.bottomhalf;
    const current = w.st.maximized;
    const requested = directions & Max.directions;
    var effective = requested ^ current;
    const flags = directions & ~requested;
    const alt = env.prefs.alt_half_maximize;
    const head = env.win_head;

    if (effective == 0) {
        var dest: ?usize = null;
        // Let wMaximizeWindow restore the Maximus size.
        if (w.st.old_maximized & Max.maximus != 0 and requested & Max.maximus == 0) {
            maximize(w, env, others, Max.maximus | flags, head);
        } else if (alt and current & H != 0 and current & V != 0 and requested & H != 0 and requested & V != 0) {
            unmaximize(w, env);
        } else if (env.prefs.move_half_max_between_heads and current & (V | H) != 0) {
            // The same half again moves the window to the opposite half
            // of the next head that way.
            if (requested & LH != 0 and current & LH != 0) {
                dest = env.heads.relative(head, .left);
                if (dest != null) effective = (effective | RH | V) & ~(H | LH);
            } else if (requested & RH != 0 and current & RH != 0) {
                dest = env.heads.relative(head, .right);
                if (dest != null) effective = (effective | LH | V) & ~(H | RH);
            } else if (requested & TH != 0 and current & TH != 0) {
                dest = env.heads.relative(head, .up);
                if (dest != null) effective = (effective | BH | H) & ~(V | TH);
            } else if (requested & BH != 0 and current & BH != 0) {
                dest = env.heads.relative(head, .down);
                if (dest != null) effective = (effective | TH | H) & ~(V | BH);
            }
        }
        if (dest) |d| {
            maximize(w, env, others, effective | flags | Max.keyboard, d);
        } else if (!alt) unmaximize(w, env);
        return;
    }

    const has = struct {
        fn f(v: u32, a: u32, b: u32) bool {
            return v & a != 0 and v & b != 0;
        }
    }.f;

    // These alone toggle vertical or horizontal maximization off.
    if (effective == LH or effective == RH or effective == TH or effective == BH) {
        unmaximize(w, env);
    } else if (alt and ((has(requested, LH, TH) and has(current, RH, TH)) or (has(requested, RH, TH) and has(current, LH, TH)))) {
        maximize(w, env, others, TH | H | Max.keyboard, head);
    } else if (alt and ((has(requested, LH, BH) and has(current, RH, BH)) or (has(requested, RH, BH) and has(current, LH, BH)))) {
        maximize(w, env, others, BH | H | Max.keyboard, head);
    } else if (alt and ((has(requested, LH, BH) and has(current, LH, TH)) or (has(requested, LH, TH) and has(current, LH, BH)))) {
        maximize(w, env, others, LH | V | Max.keyboard, head);
    } else if (alt and ((has(requested, RH, BH) and has(current, RH, TH)) or (has(requested, RH, TH) and has(current, RH, BH)))) {
        maximize(w, env, others, RH | V | Max.keyboard, head);
    } else if (alt and ((has(requested, LH, V) and has(current, RH, V)) or
        (has(requested, RH, V) and has(current, LH, V)) or
        (has(requested, TH, H) and has(current, BH, H)) or
        (has(requested, BH, H) and has(current, TH, H))))
    {
        maximize(w, env, others, H | V | Max.keyboard, head);
    } else {
        if (requested == H | V or requested == Max.maximus) {
            effective = requested;
        } else {
            if (requested & Max.central != 0) {
                effective |= Max.central;
                if (current & (H | V) != 0) {
                    effective &= ~(H | V);
                } else if (has(current, TH, LH)) {
                    effective &= ~(TH | LH);
                } else if (has(current, TH, RH)) {
                    effective &= ~(TH | RH);
                } else if (has(current, BH, LH)) {
                    effective &= ~(BH | LH);
                } else if (has(current, BH, RH)) {
                    effective &= ~(BH | RH);
                }
            } else if (requested & LH != 0) {
                if (requested & (TH | BH) == 0) effective |= V else effective |= requested & (TH | BH);
                effective |= LH;
                effective &= ~(H | RH);
            } else if (requested & RH != 0) {
                if (requested & (TH | BH) == 0) effective |= V else effective |= requested & (TH | BH);
                effective |= RH;
                effective &= ~(H | LH);
            }
            if (requested & TH != 0) {
                if (requested & (LH | RH) == 0) effective |= H else effective |= requested & (LH | RH);
                effective |= TH;
                effective &= ~(V | BH);
            } else if (requested & BH != 0) {
                if (requested & (LH | RH) == 0) effective |= H else effective |= requested & (LH | RH);
                effective |= BH;
                effective &= ~(V | TH);
            }
            if (requested & H != 0) effective &= ~(LH | RH);
            if (requested & V != 0) effective &= ~(TH | BH);
            effective &= ~Max.maximus;
        }
        maximize(w, env, others, effective | flags, head);
    }
}

// ---- tests ----

const testing = std.testing;

const env640: Env = .{
    .heads = .{ .rects = &.{.{ .x = 0, .y = 0, .w = 640, .h = 480 }}, .scr_w = 640, .scr_h = 480 },
    .areas = &.{.{ .x1 = 0, .y1 = 0, .x2 = 640, .y2 = 480 }},
    .total = .{ .x1 = 0, .y1 = 0, .x2 = 640, .y2 = 480 },
    .scr_w = 640,
    .scr_h = 480,
};

fn testWin() Win {
    // A 300x200 client in a frame at 168,112: 22 px titlebar, 8 px resizebar.
    return .{ .frame_x = 168, .frame_y = 112, .client_w = 300, .client_h = 200, .top_width = 22, .bottom_width = 8 };
}

test "halves and quarters fill half the usable area minus the frame" {
    var w = testWin();
    handle(&w, env640, &.{}, Max.vertical | Max.lefthalf | Max.keyboard);
    try testing.expectEqual(Max.vertical | Max.lefthalf, w.st.maximized);
    // 640 / 2 - 2 = 318; 480 - 2 - 30 = 448.
    try testing.expectEqual([4]i32{ 0, 0, 318, 448 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });

    // From the left half, the right half replaces it.
    handle(&w, env640, &.{}, Max.vertical | Max.righthalf | Max.keyboard);
    try testing.expectEqual(Max.vertical | Max.righthalf, w.st.maximized);
    try testing.expectEqual([4]i32{ 320, 0, 318, 448 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });

    // The same request again restores the original geometry.
    handle(&w, env640, &.{}, Max.vertical | Max.righthalf | Max.keyboard);
    try testing.expectEqual(@as(u32, 0), w.st.maximized);
    try testing.expectEqual([4]i32{ 168, 112, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });

    var q = testWin();
    handle(&q, env640, &.{}, Max.righthalf | Max.bottomhalf | Max.keyboard);
    // 240 - 2 - 30 = 208.
    try testing.expectEqual([4]i32{ 320, 240, 318, 208 }, [4]i32{ q.frame_x, q.frame_y, q.client_w, q.client_h });
}

test "a window tiled into a grid cell, and tiled again, restores its first geometry" {
    var w = testWin();
    tile(&w, env640, .{ .x = 0, .y = 0, .w = 213, .h = 240 });
    try testing.expectEqual(Max.grid, w.st.maximized);
    // 213 - 2 = 211; 240 - 2 - 30 = 208.
    try testing.expectEqual([4]i32{ 0, 0, 211, 208 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    tile(&w, env640, .{ .x = 213, .y = 240, .w = 427, .h = 240 });
    try testing.expectEqual([4]i32{ 213, 240, 425, 208 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    // Maximizing from the grid and back still returns to the start.
    handle(&w, env640, &.{}, Max.vertical | Max.horizontal | Max.keyboard);
    try testing.expectEqual([4]i32{ 0, 0, 638, 448 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    unmaximize(&w, env640);
    try testing.expectEqual(@as(u32, 0), w.st.maximized);
    try testing.expectEqual([4]i32{ 168, 112, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    // Maximizing to the grid flag alone, as a new output layout does,
    // restores the old geometry too.
    tile(&w, env640, .{ .x = 0, .y = 0, .w = 320, .h = 480 });
    maximize(&w, env640, &.{}, Max.grid | Max.keyboard, 0);
    try testing.expectEqual(@as(u32, 0), w.st.maximized);
    try testing.expectEqual([4]i32{ 168, 112, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
}

test "horizontal maximization keeps the client height" {
    var w = testWin();
    toggle(&w, env640, &.{}, Max.horizontal);
    try testing.expectEqual([4]i32{ 0, 112, 638, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    // Shift+Ctrl double-click adds vertical: dir ^ maximized.
    toggle(&w, env640, &.{}, Max.horizontal | Max.vertical);
    try testing.expectEqual(Max.vertical, w.st.maximized);
    try testing.expectEqual([4]i32{ 168, 0, 300, 448 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
}

test "central centres the saved size on the screen, ignoring the area's origin" {
    var w = testWin();
    handle(&w, env640, &.{}, Max.central | Max.keyboard);
    try testing.expectEqual(Max.central, w.st.maximized);
    // Core 230 high: 240 - 115 = 125; 320 - 150 = 170.
    try testing.expectEqual([4]i32{ 170, 125, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
}

test "Maximus grows until it meets other windows and unmaximizes relative to its position" {
    var w: Win = .{ .frame_x = 100, .frame_y = 100, .client_w = 300, .client_h = 200, .top_width = 22, .bottom_width = 8 };
    // A window above (bottom 50) overlapping horizontally, and one to the
    // right (left 450) that only overlaps vertically once the top moved.
    const others = [_]Rect{ .{ .x = 0, .y = 0, .w = 200, .h = 50 }, .{ .x = 450, .y = 300, .w = 100, .h = 100 } };
    handle(&w, env640, &others, Max.maximus | Max.keyboard);
    try testing.expectEqual(Max.maximus, w.st.maximized);
    // top 51; right 449; height 480 - 51 - 28 - 1 = 400, minus the border.
    try testing.expectEqual([4]i32{ 0, 51, 447, 398 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    w.frame_x += 10;
    unmaximize(&w, env640);
    try testing.expectEqual([4]i32{ 110, 100, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
}

test "a window that cannot resize keeps its size, centred in its grid cell" {
    var w = testWin();
    w.resizable = false;
    w.hints = .{ .min_w = 300, .min_h = 200, .max_w = 300, .max_h = 200 };
    // Frame 302x232 in a 427x400 cell: (427 - 302) / 2 = 62, (400 - 232) / 2 = 84.
    tile(&w, env640, .{ .x = 213, .y = 40, .w = 427, .h = 400 });
    try testing.expectEqual(Max.grid, w.st.maximized);
    try testing.expectEqual([4]i32{ 275, 124, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    // Bigger than its cell, it starts at the cell's top left.
    tile(&w, env640, .{ .x = 0, .y = 240, .w = 213, .h = 200 });
    try testing.expectEqual([4]i32{ 0, 240, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    unmaximize(&w, env640);
    try testing.expectEqual([4]i32{ 168, 112, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
}

test "maximize respects increments only through cropping and needs a resizable window" {
    var w = testWin();
    w.hints = .{ .base_w = 4, .base_h = 4, .w_inc = 7, .h_inc = 13 };
    handle(&w, env640, &.{}, Max.vertical | Max.horizontal | Max.keyboard);
    // Maximized windows skip increments; the size fits so nothing crops.
    try testing.expectEqual([2]i32{ 638, 448 }, [2]i32{ w.client_w, w.client_h });
    var f = testWin();
    f.resizable = false;
    handle(&f, env640, &.{}, Max.vertical | Max.horizontal | Max.keyboard);
    try testing.expect(!f.configured);
}

test "saved geometry follows moves on the axis that is not maximized" {
    var w = testWin();
    toggle(&w, env640, &.{}, Max.vertical);
    w.frame_x = 40;
    updateSavedGeometry(&w);
    unmaximize(&w, env640);
    try testing.expectEqual([4]i32{ 40, 112, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
}

/// Two 640x480 heads side by side, the pointer on the second.
const two_heads = [_]Rect{ .{ .x = 0, .y = 0, .w = 640, .h = 480 }, .{ .x = 640, .y = 0, .w = 640, .h = 480 } };
const two_areas = [_]Area{ .{ .x1 = 0, .y1 = 0, .x2 = 640, .y2 = 480 }, .{ .x1 = 640, .y1 = 0, .x2 = 1280, .y2 = 450 } };
const env_two: Env = .{
    .heads = .{ .rects = &two_heads, .scr_w = 1280, .scr_h = 480, .pointer = .{ .x = 700, .y = 10 } },
    .areas = &two_areas,
    .total = .{ .x1 = 0, .y1 = 0, .x2 = 1280, .y2 = 480 },
    .scr_w = 1280,
    .scr_h = 480,
};

test "the mouse maximizes on the pointer's head, the keyboard on the window's" {
    var w = testWin();
    toggle(&w, env_two, &.{}, Max.horizontal | Max.vertical);
    // The second head's area: 640 - 2 wide, 450 - 2 - 30 high.
    try testing.expectEqual([4]i32{ 640, 0, 638, 418 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    var k = testWin();
    handle(&k, env_two, &.{}, Max.horizontal | Max.vertical | Max.keyboard);
    try testing.expectEqual([4]i32{ 0, 0, 638, 448 }, [4]i32{ k.frame_x, k.frame_y, k.client_w, k.client_h });
}

test "the same half again moves a half-maximized window to the next head" {
    var e = env_two;
    e.prefs.move_half_max_between_heads = true;
    var w = testWin();
    handle(&w, e, &.{}, Max.vertical | Max.righthalf | Max.keyboard);
    try testing.expectEqual([4]i32{ 320, 0, 318, 448 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    // Right half again: the left half of the head to the right.
    handle(&w, e, &.{}, Max.vertical | Max.righthalf | Max.keyboard);
    try testing.expectEqual(Max.vertical | Max.lefthalf, w.st.maximized);
    try testing.expectEqual([4]i32{ 640, 0, 318, 418 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    // There is no head further right: the window unmaximizes, and the old
    // position on the first head does not count on the second.
    e.win_head = 1;
    handle(&w, e, &.{}, Max.vertical | Max.righthalf | Max.keyboard);
    try testing.expectEqual([4]i32{ 960, 0, 318, 418 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
    try testing.expectEqual(Max.vertical | Max.righthalf, w.st.maximized);
    handle(&w, e, &.{}, Max.vertical | Max.righthalf | Max.keyboard);
    try testing.expectEqual(@as(u32, 0), w.st.maximized);
    try testing.expectEqual([4]i32{ 960, 0, 300, 200 }, [4]i32{ w.frame_x, w.frame_y, w.client_w, w.client_h });
}
