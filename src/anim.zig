//! Window Maker's animations at run time. X runs them in a loop that
//! draws, flushes and sleeps (wusleep) before the next step, with the
//! server's events left waiting; here each step runs from a timer and the
//! end state is applied by the animation's `finish`.
//!
//! One animation runs at a time: starting another, or anything that would
//! free what one animates, first runs the current one to its end
//! (`finishNow`), as the X loop would have.
//!
//! `anim capture DIR` writes each step to DIR/NNNN.png at the point
//! where Window Maker sleeps, as tools/animcap.so does for the reference;
//! `anim delay MS` holds every step MS milliseconds, as
//! tools/slowsleep.so does.

const std = @import("std");
const c = @import("c");
const Server = @import("server.zig").Server;
const iconyard = @import("wm/iconyard.zig");
const moveres = @import("wm/moveres.zig");
const wideline = @import("wm/wideline.zig");
const wsmap = @import("wm/wsmap.zig");

const gpa = std.heap.c_allocator;

/// MAX_ANIMATION_TIME (seconds).
const max_animation_time = wsmap.MAX_ANIMATION_TIME;

/// An animation: `step` shows its next step and returns the wusleep that
/// follows it in microseconds, or null at the end; `finish` applies the
/// end state and frees it. `timed`: it stops after MAX_ANIMATION_TIME.
pub const Player = struct {
    ctx: *anyopaque,
    step: *const fn (ctx: *anyopaque) ?u32,
    finish: *const fn (ctx: *anyopaque) void,
    timed: bool = false,
};

pub const Animator = struct {
    server: *Server,
    timer: ?*c.struct_wl_event_source = null,
    current: ?Player = null,
    start: i64 = 0,
    capture_dir: ?[]u8 = null,
    capture_n: u32 = 0,
    delay_ms: ?u32 = null,

    pub fn init(a: *Animator, s: *Server) void {
        a.* = .{ .server = s };
        a.timer = c.wl_event_loop_add_timer(s.loop, onTimer, a);
    }

    pub fn deinit(a: *Animator) void {
        a.finishNow();
        if (a.timer) |t| _ = c.wl_event_source_remove(t);
        if (a.capture_dir) |d| gpa.free(d);
    }

    pub fn running(a: *const Animator) bool {
        return a.current != null;
    }

    /// Starts `p` after finishing any animation still running.
    pub fn run(a: *Animator, p: Player) void {
        a.finishNow();
        a.current = p;
        a.start = c.time(null);
        a.advance();
    }

    /// Runs the current animation to its end at once.
    pub fn finishNow(a: *Animator) void {
        const p = a.current orelse return;
        a.current = null;
        if (a.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
        while (p.step(p.ctx) != null) {}
        p.finish(p.ctx);
        a.server.interact.setAnimRects(&.{});
    }

    fn end(a: *Animator) void {
        const p = a.current orelse return;
        a.current = null;
        p.finish(p.ctx);
        a.server.interact.setAnimRects(&.{});
    }

    fn advance(a: *Animator) void {
        const p = a.current orelse return;
        const us = p.step(p.ctx) orelse return a.end();
        a.captureStep();
        const ms: u32 = a.delay_ms orelse @max(1, (us + 999) / 1000);
        if (a.timer) |t| _ = c.wl_event_source_timer_update(t, @intCast(ms));
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const a: *Animator = @ptrCast(@alignCast(data));
        const p = a.current orelse return 0;
        if (p.timed and a.capture_dir == null and a.delay_ms == null and c.time(null) - a.start > max_animation_time) {
            a.end();
        } else a.advance();
        return 0;
    }

    fn captureStep(a: *Animator) void {
        const dir = a.capture_dir orelse return;
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{d:0>4}.png", .{ dir, a.capture_n }, 0) catch return;
        _ = a.server.captureNow(path);
        a.capture_n += 1;
    }

    /// Captures a step of an animation not driven by this animator (the
    /// application icon bounce, which moves from a timer of its own).
    pub fn captureExternal(a: *Animator) void {
        a.captureStep();
    }

    /// `anim capture DIR|off` and `anim delay MS|default`.
    pub fn command(a: *Animator, it: anytype) []const u8 {
        const sub = it.next() orelse return "error: usage: anim capture DIR|off | delay MS|default";
        const val = it.next() orelse return "error: missing value";
        if (std.mem.eql(u8, sub, "capture")) {
            if (a.capture_dir) |d| gpa.free(d);
            a.capture_dir = null;
            a.capture_n = 0;
            if (!std.mem.eql(u8, val, "off")) a.capture_dir = gpa.dupe(u8, val) catch return "error: out of memory";
            return "ok";
        } else if (std.mem.eql(u8, sub, "delay")) {
            a.delay_ms = if (std.mem.eql(u8, val, "default")) null else std.fmt.parseInt(u32, val, 10) catch return "error: bad delay";
            return "ok";
        }
        return "error: usage: anim capture DIR|off | delay MS|default";
    }
};

// ---- animateResize ----

pub const Done = *const fn (ctx: ?*anyopaque) void;

/// animateResize: the XOR drawings of IconificationStyle from one
/// rectangle to another, then `done`.
const Resize = struct {
    server: *Server,
    frames: []iconyard.Frame,
    delay_us: u32,
    i: usize = 0,
    done: Done,
    ctx: ?*anyopaque,

    fn step(p: *anyopaque) ?u32 {
        const r: *Resize = @ptrCast(@alignCast(p));
        if (r.i >= r.frames.len) return null;
        var rects: std.ArrayList(moveres.XorRect) = .empty;
        defer rects.deinit(gpa);
        switch (r.frames[r.i]) {
            .rects => |fr| for (fr.r[0..fr.n]) |q| moveres.drawRectangle(&rects, gpa, q.x, q.y, q.w, q.h) catch {},
            .poly => |pts| {
                var wp: [5]wideline.Point = undefined;
                for (pts, 0..) |q, k| wp[k] = .{ .x = q.x, .y = q.y };
                // DEF_FRAME_THICKNESS: a 1-pixel wide line.
                wideline.polyline(gpa, &rects, 1, &wp) catch {};
            },
        }
        r.server.interact.setAnimRects(rects.items);
        r.i += 1;
        return r.delay_us;
    }

    fn finish(p: *anyopaque) void {
        const r: *Resize = @ptrCast(@alignCast(p));
        r.server.interact.setAnimRects(&.{});
        gpa.free(r.frames);
        const done = r.done;
        const ctx = r.ctx;
        gpa.destroy(r);
        done(ctx);
    }
};

/// animateResize from `from` to `to` with `style`, then `done`. Without
/// frames (style none) `done` runs at once.
pub fn animateResize(s: *Server, style: iconyard.Style, from: iconyard.Rect, to: iconyard.Rect, done: Done, ctx: ?*anyopaque) void {
    s.anim.finishNow();
    var st = style;
    // WIS_RANDOM: rand() % 3.
    if (st == .random) st = @enumFromInt(@as(u8, @intCast(@mod(c.rand(), 3))));
    const res = iconyard.animate(gpa, st, from, to) catch return done(ctx);
    if (res.frames.len == 0) {
        gpa.free(res.frames);
        return done(ctx);
    }
    const r = gpa.create(Resize) catch {
        gpa.free(res.frames);
        return done(ctx);
    };
    r.* = .{ .server = s, .frames = res.frames, .delay_us = res.delay_ms * 1000, .done = done, .ctx = ctx };
    s.anim.run(.{ .ctx = r, .step = Resize.step, .finish = Resize.finish });
}

// ---- slide_window and slide_windows ----

/// slide_windows: moves `nodes` from (from_x, from_y) to (to_x, to_y), the
/// i-th offset by i * ICON_SIZE, then `done`.
const Slide = struct {
    server: *Server,
    nodes: [max_nodes]*c.struct_wlr_scene_node,
    n: usize,
    slide: wsmap.Slide,
    to_x: i32,
    to_y: i32,
    done: ?Done,
    ctx: ?*anyopaque,

    const max_nodes = 64;
    /// ICON_SIZE.
    const icon_size = 64;

    fn place(sl: *Slide, x: i32, y: i32) void {
        for (sl.nodes[0..sl.n], 0..) |nd, i| c.wlr_scene_node_set_position(nd, x + @as(i32, @intCast(i)) * icon_size, y);
    }

    fn step(p: *anyopaque) ?u32 {
        const sl: *Slide = @ptrCast(@alignCast(p));
        const pos = sl.slide.next() orelse return null;
        sl.place(pos[0], pos[1]);
        return sl.slide.delay_ms * 1000;
    }

    fn finish(p: *anyopaque) void {
        const sl: *Slide = @ptrCast(@alignCast(p));
        sl.place(sl.to_x, sl.to_y);
        const done = sl.done;
        const ctx = sl.ctx;
        gpa.destroy(sl);
        if (done) |d| d(ctx);
    }
};

/// slide_windows with the IconSlideSpeed preference.
pub fn slideNodes(s: *Server, nodes: []const *c.struct_wlr_scene_node, from_x: i32, from_y: i32, to_x: i32, to_y: i32, done: ?Done, ctx: ?*anyopaque) void {
    s.anim.finishNow();
    const sl = gpa.create(Slide) catch {
        for (nodes, 0..) |nd, i| c.wlr_scene_node_set_position(nd, to_x + @as(i32, @intCast(i)) * Slide.icon_size, to_y);
        if (done) |d| d(ctx);
        return;
    };
    sl.* = .{
        .server = s,
        .nodes = undefined,
        .n = @min(nodes.len, Slide.max_nodes),
        .slide = wsmap.Slide.init(slideSpeed(s), from_x, from_y, to_x, to_y),
        .to_x = to_x,
        .to_y = to_y,
        .done = done,
        .ctx = ctx,
    };
    @memcpy(sl.nodes[0..sl.n], nodes[0..sl.n]);
    s.anim.run(.{ .ctx = sl, .step = Slide.step, .finish = Slide.finish, .timed = true });
}

fn slideSpeed(s: *Server) wsmap.Speed {
    const config = @import("config/defaults.zig");
    const v = s.settings.defaults.enumeration("IconSlideSpeed", config.Speed);
    return switch (v) {
        .ultra_fast => .ultra_fast,
        .medium => .medium,
        .slow => .slow,
        .ultra_slow => .ultra_slow,
        else => .fast,
    };
}

/// DisableAnimations.
pub fn disabled(s: *Server) bool {
    return s.settings.defaults.boolean("DisableAnimations");
}
