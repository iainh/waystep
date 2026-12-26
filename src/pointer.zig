//! Pointer behaviour from event.c: sloppy focus and auto-raise when the
//! pointer enters a window (handleEnterNotify), hot corners
//! (handleMotionNotify), and the root window's wheel and extra-button
//! actions (executeWheelAction, executeButtonAction).

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const gpa = @import("alloc.zig").gpa;
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;
const config = @import("wstk").defaults;
const morph = @import("morph.zig");
const tiling = @import("wm/tiling.zig");
const Max = @import("wm/moveres.zig").Max;

/// What the pointer is in, as X crossing events see it: the root window,
/// a window's frame, or another of Window Maker's windows (menus, icons,
/// the Dock) or a surface without a frame.
pub const Over = union(enum) {
    root,
    other,
    view: *View,

    fn eql(a: Over, b: Over) bool {
        return switch (a) {
            .view => |v| b == .view and b.view == v,
            else => std.meta.activeTag(a) == std.meta.activeTag(b),
        };
    }
};

const Corner = enum { none, top_left, top_right, bottom_left, bottom_right };

pub const State = struct {
    over: Over = .root,
    /// scr->autoRaiseTimer and scr->autoRaiseWindow.
    raise_timer: ?*c.struct_wl_event_source = null,
    raise_view: ?*View = null,
    /// scr->flags.in_hot_corner and scr->hot_corner_timer.
    corner: Corner = .none,
    corner_timer: ?*c.struct_wl_event_source = null,
    corner_armed: bool = false,
    swipe: ?Swipe = null,

    pub fn deinit(st: *State) void {
        if (st.raise_timer) |t| _ = c.wl_event_source_remove(t);
        if (st.corner_timer) |t| _ = c.wl_event_source_remove(t);
        st.* = .{};
    }

    /// The window is going away.
    pub fn viewGone(st: *State, v: *View) void {
        if (st.over == .view and st.over.view == v) st.over = .other;
        if (st.raise_view == v) st.raise_view = null;
    }
};

pub fn focusMode(s: *Server) config.FocusMode {
    return s.settings.defaults.enumeration("FocusMode", config.FocusMode);
}

/// What is under the pointer.
pub fn over(s: *Server) Over {
    var sx: f64 = 0;
    var sy: f64 = 0;
    const node = s.scene.tree().node().at(s.cursor.x, s.cursor.y, &sx, &sy) orelse return .root;
    const desktop = s.level(.desktop).node();
    var n: *scene.Node = node;
    while (true) {
        if (n == desktop) return .root;
        if (n.tag()) |tag| return .{ .view = View.fromFrame(tag.frame) };
        const parent = n.parent() orelse return .other;
        n = parent.node();
    }
}

/// The window whose frame is under the pointer, other than `except`
/// (XQueryPointer and wWindowFor).
pub fn viewUnderPointer(s: *Server, except: ?*View) ?*View {
    return switch (over(s)) {
        .view => |v| if (v == except) null else v,
        else => null,
    };
}

/// Crossing events: called after the pointer moved and after the scene
/// changed under it. Nothing crosses while the pointer is grabbed; the
/// window under it when the grab ends gets its EnterNotify then.
pub fn crossing(s: *Server) void {
    if (focusMode(s) != .sloppy or s.pointerGrabbed()) return;
    const st = &s.pointer;
    const now = over(s);
    if (now.eql(st.over)) return;
    st.over = now;
    switch (now) {
        .view => |v| enterWindow(s, v),
        .root => cancelRaise(s),
        .other => {},
    }
}

/// handleEnterNotify on a frame in sloppy focus mode.
fn enterWindow(s: *Server, v: *View) void {
    if (s.ui.cycle.active) return;
    if (!v.focused and !v.flags.no_focusable) s.focusView(v);
    cancelRaise(s);
    const delay = s.settings.defaults.int("RaiseDelay");
    if (delay > 0 and !v.flags.no_focusable) {
        const st = &s.pointer;
        if (st.raise_timer == null) st.raise_timer = c.wl_event_loop_add_timer(s.loop, onRaiseTimer, s);
        const t = st.raise_timer orelse return;
        st.raise_view = v;
        _ = c.wl_event_source_timer_update(t, delay);
    }
}

fn cancelRaise(s: *Server) void {
    const st = &s.pointer;
    st.raise_view = null;
    if (st.raise_timer) |t| _ = c.wl_event_source_timer_update(t, 0);
}

/// raiseWindow: the window is raised if it still has the focus.
fn onRaiseTimer(data: ?*anyopaque) callconv(.c) c_int {
    const s: *Server = @ptrCast(@alignCast(data));
    const v = s.pointer.raise_view orelse return 0;
    s.pointer.raise_view = null;
    if (v.focused) v.raise();
    return 0;
}

// ---- hot corners ----

/// handleMotionNotify's hot corners: entering a corner of the head starts
/// HotCornerDelay; when it runs out with the pointer still there, the
/// corner's HotCornerActions command runs.
pub fn motion(s: *Server) void {
    const d = &s.settings.defaults;
    if (!d.boolean("HotCorners")) return;
    const st = &s.pointer;
    var head: c.struct_wlr_box = .{};
    const out = c.wlr_output_layout_output_at(s.output_layout, s.cursor.x, s.cursor.y);
    c.wlr_output_layout_get_box(s.output_layout, out, &head);
    const edge = d.int("HotCornerEdge");
    const x: i32 = @intFromFloat(@floor(s.cursor.x));
    const y: i32 = @intFromFloat(@floor(s.cursor.y));
    const left = x <= head.x + edge;
    const right = x >= head.x + head.width - edge;
    const top = y <= head.y + edge;
    const bottom = y >= head.y + head.height - edge;
    if (st.corner == .none) {
        st.corner = if (left and top) .top_left else if (right and top) .top_right else if (left and bottom) .bottom_left else if (right and bottom) .bottom_right else .none;
        if (st.corner != .none and !st.corner_armed) {
            if (st.corner_timer == null) st.corner_timer = c.wl_event_loop_add_timer(s.loop, onCornerTimer, s);
            const t = st.corner_timer orelse return;
            st.corner_armed = true;
            _ = c.wl_event_source_timer_update(t, @max(d.int("HotCornerDelay"), 1));
        }
        return;
    }
    const still = switch (st.corner) {
        .top_left => left and top,
        .top_right => right and top,
        .bottom_left => left and bottom,
        .bottom_right => right and bottom,
        .none => unreachable,
    };
    if (still) return;
    st.corner = .none;
    if (st.corner_armed) {
        st.corner_armed = false;
        if (st.corner_timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    }
}

/// hotCornerDelay.
fn onCornerTimer(data: ?*anyopaque) callconv(.c) c_int {
    const s: *Server = @ptrCast(@alignCast(data));
    const st = &s.pointer;
    st.corner_armed = false;
    if (st.corner == .none) return 0;
    const cmd = s.settings.defaults.hot_corner_actions[@backingInt(st.corner) - 1] orelse return 0;
    const z = gpa.dupeSentinel(u8, cmd, 0) catch return 0;
    defer gpa.free(z);
    if (!@import("child.zig").shell(z, .detach)) std.log.err("cannot fork a new process", .{});
    return 0;
}

// ---- touchpad gestures ----

/// Swipes with this many fingers are WayStep's; clients get the others.
const own_fingers = 4;
/// How far a swipe must go along its axis, in pointer units, to act.
const swipe_distance = 30;

/// The swipe in progress: `own` when WayStep acts on it, with how far it
/// went, else the client under the pointer gets it.
pub const Swipe = struct { own: bool, dx: f64 = 0, dy: f64 = 0 };

pub fn swipeBegin(s: *Server, time: u32, fingers: u32) void {
    const own = fingers == own_fingers and !s.protocols.locked;
    s.pointer.swipe = .{ .own = own };
    if (!own) c.wlr_pointer_gestures_v1_send_swipe_begin(s.gestures, s.seat, time, fingers);
}

pub fn swipeUpdate(s: *Server, time: u32, dx: f64, dy: f64) void {
    if (s.pointer.swipe) |*sw| if (sw.own) {
        sw.dx += dx;
        sw.dy += dy;
        return;
    };
    c.wlr_pointer_gestures_v1_send_swipe_update(s.gestures, s.seat, time, dx, dy);
}

/// A four-finger swipe does what its direction's option says
/// (SwipeUpAction and the others): by default up opens the overview, down
/// tiles the windows, and left and right go to the next and previous
/// workspace. A swipe that opens the overview puts tiled windows back
/// instead; one that tiles them puts them back when they are tiled. While
/// the overview shows, a swipe that does something else closes it.
pub fn swipeEnd(s: *Server, time: u32, cancelled: bool) void {
    const sw = s.pointer.swipe orelse Swipe{ .own = false };
    s.pointer.swipe = null;
    if (!sw.own) return c.wlr_pointer_gestures_v1_send_swipe_end(s.gestures, s.seat, time, cancelled);
    if (cancelled) return;
    const d = &s.settings.defaults;
    const action = if (@abs(sw.dy) > @abs(sw.dx)) blk: {
        if (@abs(sw.dy) < swipe_distance) return;
        break :blk if (sw.dy < 0) d.enumeration("SwipeUpAction", config.SwipeAction) else d.enumeration("SwipeDownAction", config.SwipeAction);
    } else blk: {
        if (@abs(sw.dx) < swipe_distance) return;
        break :blk if (sw.dx < 0) d.enumeration("SwipeLeftAction", config.SwipeAction) else d.enumeration("SwipeRightAction", config.SwipeAction);
    };
    if (action == .none) return;
    if (s.overview.active()) return if (action != .overview) s.overview.close(null);
    if (s.pointerGrabbed() or s.ui.cycle.active) return;
    switch (action) {
        .overview => if (!tileWindows(s, false)) s.overview.open(),
        .tile_windows => _ = tileWindows(s, true),
        .next_workspace => s.workspaces.relativeChange(1),
        .previous_workspace => s.workspaces.relativeChange(-1),
        else => {},
    }
}

/// Tiles the windows on the current workspace and the pointer's head in
/// a grid, the most recently focused first, when `may_tile`. When some
/// are tiled that way already, they go back where they were instead.
/// False when it did neither.
pub fn tileWindows(s: *Server, may_tile: bool) bool {
    const head = s.heads().forPointer();
    var views: [tiling.max_windows]*View = undefined;
    var n: usize = 0;
    var tiled = false;
    var i = s.views.items.len;
    while (i > 0 and n < views.len) {
        i -= 1;
        const v = s.views.items[i];
        if (!v.isVisible() or v.fullscreen or v.shaded or v.transientOwner() != null or s.viewHead(v) != head) continue;
        if (v.max.maximized & Max.grid != 0) tiled = true;
        views[n] = v;
        n += 1;
    }
    if (!tiled and !may_tile) return false;
    var cells: [tiling.max_windows]tiling.Rect = undefined;
    const a = s.windowArea(head);
    tiling.grid(.{ .x1 = a.x1, .y1 = a.y1, .x2 = a.x2, .y2 = a.y2 }, cells[0..n]);
    var morphs: [tiling.max_windows]*morph.Morph = undefined;
    var k: usize = 0;
    for (views[0..n], cells[0..n]) |v, cell| {
        if (tiled and v.max.maximized & Max.grid == 0) continue;
        if (v.tileTo(if (tiled) null else cell)) |m| {
            morphs[k] = m;
            k += 1;
        }
    }
    morph.runAll(s, morphs[0..k]);
    return true;
}

// ---- root window actions ----

/// The X button for one wheel event: 4 and 5 scroll up and down, 6 and 7
/// left and right. 0 for an event without a direction.
pub fn wheelButton(ev: *const c.struct_wlr_pointer_axis_event) u32 {
    if (ev.delta == 0) return 0;
    if (ev.orientation == c.WL_POINTER_AXIS_VERTICAL_SCROLL) return if (ev.delta < 0) 4 else 5;
    return if (ev.delta < 0) 6 else 7;
}

/// handleButtonPress on the root window for the buttons other than 1 to
/// 3: MouseBackwardButtonAction (8), MouseForwardButtonAction (9),
/// MouseWheelAction (4, 5) and MouseWheelTiltAction (6, 7). True when an
/// action ran.
pub fn rootButton(s: *Server, xb: u32) bool {
    const d = &s.settings.defaults;
    if (d.boolean("DisableWSMouseActions")) return false;
    const action = switch (xb) {
        4, 5 => d.enumeration("MouseWheelAction", config.MouseAction),
        6, 7 => d.enumeration("MouseWheelTiltAction", config.MouseAction),
        8 => d.enumeration("MouseBackwardButtonAction", config.MouseAction),
        9 => d.enumeration("MouseForwardButtonAction", config.MouseAction),
        else => return false,
    };
    if (action == .none) return false;
    if (xb >= 4 and xb <= 7) {
        // executeWheelAction: buttons 5 and 6 go back.
        const next = !(xb == 5 or xb == 6);
        switch (action) {
            .switch_workspaces => s.workspaces.relativeChange(if (next) 1 else -1),
            .switch_windows => if (next) focusNext(s) else focusPrev(s),
            else => {},
        }
        return true;
    }
    // executeButtonAction.
    switch (action) {
        .move_to_prev_workspace => s.workspaces.relativeChange(-1),
        .move_to_next_workspace => s.workspaces.relativeChange(1),
        .move_to_prev_window => focusPrev(s),
        .move_to_next_window => focusNext(s),
        else => return false,
    }
    return true;
}

/// wWindowFocusNext(scr->focused_window, True): the window focused before
/// the current one, on its workspace.
pub fn focusNext(s: *Server) void {
    const list = s.views.items;
    if (list.len < 2) return;
    const head = list[list.len - 1];
    var i = list.len - 1;
    while (i > 0) {
        i -= 1;
        if (list[i].workspace == head.workspace) return singleFocus(s, list[i]);
    }
}

/// wWindowFocusPrev(scr->focused_window, True): the window focused least
/// recently, on the current one's workspace.
pub fn focusPrev(s: *Server) void {
    const list = s.views.items;
    if (list.len < 2) return;
    const head = list[list.len - 1];
    for (list) |v| if (v.workspace == head.workspace) return singleFocus(s, v);
}

/// wWindowSingleFocus.
fn singleFocus(s: *Server, v: *View) void {
    s.menus.makeWindowVisible(v);
    var x = v.frame_x;
    var y = v.frame_y;
    if (bringInside(s, &x, &y, v.frame.width, v.frame.height)) v.moveTo(x, y);
}

/// wScreenBringInside: keeps part of a window of the given size on the
/// head that holds its middle.
pub fn bringInside(s: *Server, x: *i32, y: *i32, width: i32, height: i32) bool {
    var head: c.struct_wlr_box = .{};
    const cx: f64 = @floatFromInt(x.* + @divTrunc(width, 2));
    const cy: f64 = @floatFromInt(y.* + @divTrunc(height, 2));
    var out = c.wlr_output_layout_output_at(s.output_layout, cx, cy);
    if (out == null) out = c.wlr_output_layout_output_at(s.output_layout, s.cursor.x, s.cursor.y);
    c.wlr_output_layout_get_box(s.output_layout, out, &head);
    const sx1 = head.x;
    const sy1 = head.y;
    const sx2 = sx1 + head.width;
    const sy2 = sy1 + head.height;
    const tol_w = if (width > 20) @divTrunc(width, 2) else 20;
    const tol_h = if (height > 20) @divTrunc(height, 2) else 20;
    var moved = false;
    if (x.* + width < sx1 + 10) {
        x.* = sx1 - tol_w;
        moved = true;
    } else if (x.* >= sx2 - 10) {
        x.* = sx2 - tol_w - 1;
        moved = true;
    }
    if (y.* < sy1 - height + 10) {
        y.* = sy1 - tol_h;
        moved = true;
    } else if (y.* >= sy2 - 10) {
        y.* = sy2 - tol_h - 1;
        moved = true;
    }
    return moved;
}
