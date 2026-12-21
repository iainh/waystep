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
const scene = @import("scene.zig");
const Server = @import("server.zig").Server;
const iconyard = @import("wm/iconyard.zig");
const moveres = @import("wm/moveres.zig");
const wideline = @import("wm/wideline.zig");
const wsmap = @import("wm/wsmap.zig");

const gpa = @import("alloc.zig").gpa;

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

const After = struct { cb: Done, ctx: ?*anyopaque };

pub const Animator = struct {
    server: *Server,
    timer: ?*c.struct_wl_event_source = null,
    current: ?Player = null,
    /// What runs once the current animation ended: the rest of the code
    /// that started it (`then`).
    after: std.ArrayList(After) = .empty,
    start: i64 = 0,
    capture_dir: ?[]u8 = null,
    capture_n: u32 = 0,
    /// What `anim capture` records, as animcap's modes: the steps of this
    /// animator (sleep), the moves of timer driven ones (move), or both.
    capture_steps: bool = true,
    capture_moves: bool = false,
    /// The window being shaded or unshaded.
    shade_view: ?*View = null,
    delay_ms: ?u32 = null,
    /// `finishNow` runs the current animation's steps left: those that
    /// need not show them end at once.
    finishing: bool = false,
    /// Animations that run beside the current one, on timers of their
    /// own, and outlive what they show (`runDetached`).
    detached: std.ArrayList(*Detached) = .empty,

    pub fn init(a: *Animator, s: *Server) void {
        a.* = .{ .server = s };
        a.timer = c.wl_event_loop_add_timer(s.loop, onTimer, a);
    }

    pub fn deinit(a: *Animator) void {
        a.finishNow();
        while (a.detached.items.len > 0) a.detached.items[0].end();
        a.detached.deinit(gpa);
        if (a.timer) |t| _ = c.wl_event_source_remove(t);
        if (a.capture_dir) |d| gpa.free(d);
        a.after.deinit(gpa);
    }

    /// Starts `p` beside the other animations: `finishNow` leaves it
    /// running, so it must not show anything another animation or the
    /// end of a window would free. Several run at once.
    pub fn runDetached(a: *Animator, p: Player) void {
        a.detached.ensureUnusedCapacity(gpa, 1) catch return p.finish(p.ctx);
        const d = gpa.create(Detached) catch return p.finish(p.ctx);
        const timer = c.wl_event_loop_add_timer(a.server.loop, Detached.onTimer, d) orelse {
            gpa.destroy(d);
            return p.finish(p.ctx);
        };
        d.* = .{ .a = a, .p = p, .timer = timer };
        a.detached.appendAssumeCapacity(d);
        d.advance();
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

    /// Runs `cb` once the current animation and what follows it ended, or
    /// at once when none runs.
    pub fn then(a: *Animator, cb: Done, ctx: ?*anyopaque) void {
        if (a.current == null) return cb(ctx);
        a.after.append(gpa, .{ .cb = cb, .ctx = ctx }) catch cb(ctx);
    }

    /// Runs what waited for the animation that just ended, in order, until
    /// one of them starts another animation: the rest then waits for that
    /// one, after what it is to be followed by.
    fn runAfter(a: *Animator) void {
        if (a.after.items.len == 0) return;
        const pending = a.after.toOwnedSlice(gpa) catch return;
        defer gpa.free(pending);
        for (pending, 0..) |t, i| {
            if (a.current != null) {
                a.after.appendSlice(gpa, pending[i..]) catch {};
                return;
            }
            t.cb(t.ctx);
        }
    }

    /// Runs the current animation, and anything it was to be followed by,
    /// to the end at once.
    pub fn finishNow(a: *Animator) void {
        // Called from an animation's own end: what follows runs after it.
        if (a.current == null) return;
        while (true) {
            if (a.current) |p| {
                a.current = null;
                if (a.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
                a.finishing = true;
                while (p.step(p.ctx) != null) {}
                a.finishing = false;
                p.finish(p.ctx);
                a.server.interact.setAnimRects(&.{});
            }
            if (a.after.items.len == 0) break;
            a.runAfter();
            if (a.current == null and a.after.items.len == 0) break;
        }
    }

    fn end(a: *Animator) void {
        const p = a.current orelse return;
        a.current = null;
        p.finish(p.ctx);
        a.server.interact.setAnimRects(&.{});
        a.runAfter();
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
        if (a.capture_steps) a.captureNow();
    }

    fn captureNow(a: *Animator) void {
        const dir = a.capture_dir orelse return;
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{d:0>4}.png", .{ dir, a.capture_n }, 0) catch return;
        _ = a.server.captureNow(path);
        a.capture_n += 1;
    }

    /// Captures a step of an animation not driven by this animator (the
    /// application icon bounce, which moves from a timer of its own).
    pub fn captureExternal(a: *Animator) void {
        if (a.capture_moves) a.captureNow();
    }

    /// `anim capture DIR [sleep|move|both]|off` and `anim delay MS|default`.
    pub fn command(a: *Animator, it: anytype) []const u8 {
        const sub = it.next() orelse return "error: usage: anim capture DIR [sleep|move|both]|off | delay MS|default";
        const val = it.next() orelse return "error: missing value";
        if (std.mem.eql(u8, sub, "capture")) {
            if (a.capture_dir) |d| gpa.free(d);
            a.capture_dir = null;
            a.capture_n = 0;
            const mode = it.next() orelse "sleep";
            a.capture_steps = !std.mem.eql(u8, mode, "move");
            a.capture_moves = !std.mem.eql(u8, mode, "sleep");
            if (!std.mem.eql(u8, val, "off")) a.capture_dir = gpa.dupe(u8, val) catch return "error: out of memory";
            return "ok";
        } else if (std.mem.eql(u8, sub, "delay")) {
            // A timer takes at most maxInt(c_int) milliseconds.
            a.delay_ms = if (std.mem.eql(u8, val, "default")) null else std.fmt.parseInt(u31, val, 10) catch return "error: bad delay";
            return "ok";
        }
        return "error: usage: anim capture DIR [sleep|move|both]|off | delay MS|default";
    }
};

const Detached = struct {
    a: *Animator,
    p: Player,
    timer: *c.struct_wl_event_source,

    fn advance(d: *Detached) void {
        const us = d.p.step(d.p.ctx) orelse return d.end();
        d.a.captureExternal();
        const ms: u32 = d.a.delay_ms orelse @max(1, (us + 999) / 1000);
        _ = c.wl_event_source_timer_update(d.timer, @intCast(ms));
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const d: *Detached = @ptrCast(@alignCast(data));
        d.advance();
        return 0;
    }

    fn end(d: *Detached) void {
        const list = &d.a.detached;
        for (list.items, 0..) |x, i| if (x == d) {
            _ = list.swapRemove(i);
            break;
        };
        _ = c.wl_event_source_remove(d.timer);
        d.p.finish(d.p.ctx);
        gpa.destroy(d);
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

/// animateResize of `v` from `from` to `to` with `style`, then `done`.
/// Without frames (style none) `done` runs at once. Genie scales the window
/// itself on the GPU (morph.zig).
pub fn animateResize(v: *View, style: iconyard.Style, from: iconyard.Rect, to: iconyard.Rect, done: Done, ctx: ?*anyopaque) void {
    const s = v.server;
    s.anim.finishNow();
    var st = style;
    // WIS_RANDOM: rand() % 3.
    if (st == .random) st = @fromBackingInt(@intCast(@as(u8, @intCast(@mod(c.rand(), 3)))));
    if (st == .genie) return @import("morph.zig").genie(v, from, to, done, ctx);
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
    nodes: [max_nodes]*scene.Node,
    n: usize,
    slide: wsmap.Slide,
    to_x: i32,
    to_y: i32,
    done: ?Done,
    ctx: ?*anyopaque,
    /// Runs before the second step: X repaints a moved window from its
    /// background, losing what was drawn on it directly.
    moved: ?Done = null,
    moved_ctx: ?*anyopaque = null,
    steps: u32 = 0,

    const max_nodes = 64;
    /// ICON_SIZE.
    const icon_size = 64;

    fn place(sl: *Slide, x: i32, y: i32) void {
        for (sl.nodes[0..sl.n], 0..) |nd, i| nd.setPosition(x + @as(i32, @intCast(i)) * icon_size, y);
    }

    fn step(p: *anyopaque) ?u32 {
        const sl: *Slide = @ptrCast(@alignCast(p));
        const pos = sl.slide.next() orelse return null;
        sl.steps += 1;
        if (sl.steps == 2) if (sl.moved) |m| m(sl.moved_ctx);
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
pub fn slideNodes(s: *Server, nodes: []const *scene.Node, from_x: i32, from_y: i32, to_x: i32, to_y: i32, done: ?Done, ctx: ?*anyopaque) void {
    slideNodesMoved(s, nodes, from_x, from_y, to_x, to_y, done, ctx, null);
}

/// slideNodes, with `moved` run once the first step moved them.
pub fn slideNodesMoved(s: *Server, nodes: []const *scene.Node, from_x: i32, from_y: i32, to_x: i32, to_y: i32, done: ?Done, ctx: ?*anyopaque, moved: ?Done) void {
    s.anim.finishNow();
    const sl = gpa.create(Slide) catch {
        for (nodes, 0..) |nd, i| nd.setPosition(to_x + @as(i32, @intCast(i)) * Slide.icon_size, to_y);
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
        .moved = moved,
        .moved_ctx = ctx,
    };
    @memcpy(sl.nodes[0..sl.n], nodes[0..sl.n]);
    s.anim.run(.{ .ctx = sl, .step = Slide.step, .finish = Slide.finish, .timed = true });
}

fn slideSpeed(s: *Server) wsmap.Speed {
    const config = @import("wstk").defaults;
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

// ---- shade_animate ----

/// shadePars: SHADE_STEPS_* and SHADE_DELAY_* (ms) for each ShadeSpeed.
const shade_pars = [_]struct { steps: i32, delay: i32 }{
    .{ .steps = 5, .delay = 0 },
    .{ .steps = 10, .delay = 0 },
    .{ .steps = 15, .delay = 0 },
    .{ .steps = 30, .delay = 0 },
    .{ .steps = 40, .delay = 10 },
};

const View = @import("view.zig").View;

const Shade = struct {
    v: *View,
    shading: bool,
    h: i32,
    y: i32,
    s: i32,
    end_h: i32,
    bar_y: i32,
    delay_us: u32,
    started: bool = false,
    bg: ?*scene.Buffer = null,
    /// The snapshot's size: logical, and in its buffer's pixels.
    bg_h: i32 = 0,
    bg_dw: f64 = 0,
    bg_dh: f64 = 0,
    done: *const fn (*View) void,

    fn step(p: *anyopaque) ?u32 {
        const sh: *Shade = @ptrCast(@alignCast(p));
        if (sh.started) {
            sh.h += if (sh.shading) -sh.s else sh.s;
            sh.y += if (sh.shading) -sh.s else sh.s;
        }
        sh.started = true;
        if (sh.shading and sh.h <= sh.end_h) return null;
        if (!sh.shading and sh.h >= sh.end_h) return null;
        const v = sh.v;
        const srv = v.server;
        // What the screen showed under the core before it was resized:
        // taken once, as tall as the core gets, and cut to its height at
        // each step.
        if (sh.bg == null) {
            const bw = v.frame.borderWidth();
            const tall = @max(sh.h, sh.end_h);
            if (srv.snapshot(v.frame_x + bw, v.frame_y + bw, v.frame.width, tall)) |pb| {
                sh.bg = scene.Buffer.create(v.frame.tree, null);
                if (sh.bg) |b| pb.showOn(b);
                sh.bg_h = tall;
                sh.bg_dw = @floatFromInt(pb.width);
                sh.bg_dh = @floatFromInt(pb.height);
                pb.drop();
            }
        }
        if (sh.bg) |b| {
            const h = std.math.clamp(sh.h, 1, sh.bg_h);
            const src: c.struct_wlr_fbox = .{ .x = 0, .y = 0, .width = sh.bg_dw, .height = sh.bg_dh * @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(sh.bg_h)) };
            b.setSourceBox(&src);
            b.setDestSize(v.frame.width, h);
        }
        v.shadeStep(sh.h, sh.y, sh.bar_y, sh.bg);
        return sh.delay_us;
    }

    fn finish(p: *anyopaque) void {
        const sh: *Shade = @ptrCast(@alignCast(p));
        if (sh.bg) |b| b.node().destroy();
        sh.v.shadeStepsEnd();
        sh.v.server.anim.shade_view = null;
        const v = sh.v;
        const done = sh.done;
        gpa.destroy(sh);
        done(v);
    }
};

/// shade_animate for wShadeWindow (`shading`) or wUnshadeWindow, then
/// `done`, at once when there is no animation.
pub fn shade(v: *View, shading: bool, done: *const fn (*View) void) void {
    const s = v.server;
    if (v.skip_next_animation or disabled(s) or !v.mapped or !v.isVisible() or !s.icons.ready) return done(v);
    const config = @import("wstk").defaults;
    const speed = @backingInt(s.settings.defaults.enumeration("ShadeSpeed", config.Speed));
    const pars = shade_pars[if (speed < shade_pars.len) speed else 1];
    const f = &v.frame;
    const sh = gpa.create(Shade) catch return done(v);
    if (shading) {
        const h = f.height;
        sh.* = .{
            .v = v,
            .shading = true,
            .h = h,
            .y = f.top_width,
            .s = @max(1, @divTrunc(h, pars.steps)),
            .end_h = f.top_width + 1,
            .bar_y = f.height - frame_mod.RESIZEBAR_HEIGHT,
            .delay_us = if (pars.delay > 0) @intCast(pars.delay * 1000) else 10,
            .done = done,
        };
    } else {
        const y = f.top_width - v.client_h;
        sh.* = .{
            .v = v,
            .shading = false,
            .h = f.top_width + f.bottom_width,
            .y = y,
            .s = @max(1, @divTrunc(@as(i32, @intCast(@abs(y))), pars.steps)),
            .end_h = v.client_h + f.top_width + f.bottom_width,
            .bar_y = f.height - frame_mod.RESIZEBAR_HEIGHT,
            .delay_us = if (pars.delay > 0) @intCast(@divTrunc(pars.delay * 2000, 3)) else 10,
            .done = done,
        };
    }
    s.anim.run(.{ .ctx = sh, .step = Shade.step, .finish = Shade.finish, .timed = true });
    if (s.anim.current != null) s.anim.shade_view = v;
}

const frame_mod = @import("frame.zig");
