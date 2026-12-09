//! Pointer behaviour from event.c: sloppy focus and auto-raise when the
//! pointer enters a window (handleEnterNotify), hot corners
//! (handleMotionNotify), and the root window's wheel and extra-button
//! actions (executeWheelAction, executeButtonAction).

const std = @import("std");
const c = @import("c");
const gpa = @import("alloc.zig").gpa;
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;
const frame_mod = @import("frame.zig");
const config = @import("config/defaults.zig");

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
    const node = c.wlr_scene_node_at(&s.scene.tree.node, s.cursor.x, s.cursor.y, &sx, &sy) orelse return .root;
    const desktop = &s.level(.desktop).node;
    var n: *c.struct_wlr_scene_node = node;
    while (true) {
        if (n == desktop) return .root;
        if (n.data) |d| {
            const tag: *frame_mod.NodeTag = @ptrCast(@alignCast(d));
            return .{ .view = View.fromFrame(tag.frame) };
        }
        const parent = n.parent orelse return .other;
        n = &parent.*.node;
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
    if (c.ws_spawn(z.ptr) != 0) std.log.err("cannot fork a new process", .{});
    return 0;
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
