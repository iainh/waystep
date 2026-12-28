//! Application icon bouncing (superfluous.c): wAppBounce when a window
//! of an application is managed, and wAppBounceWhileUrgent while one of
//! its windows asks for attention (an X UrgencyHint, or an xdg-activation
//! request made without user input). A docked icon whose command was
//! started also bounces while it launches, which Window Maker does not.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const buffer = @import("render/buffer.zig");
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const Application = icons_mod.Application;
const AppIcon = icons_mod.AppIcon;

const gpa = @import("alloc.zig").gpa;

const motion = @import("wm/bounce.zig");
const Motion = motion.Motion;
const Dir = motion.Dir;
const delay_ms = motion.delay_ms;
const urgent_delay_ms = motion.urgent_delay_ms;

/// A running wAppBounce (AppBouncerData).
const Bouncer = struct {
    ic: *Icons,
    a: *Application,
    motion: Motion = .{},
    dir: Dir,
    timer: ?*c.struct_wl_event_source = null,
    /// Where RaiseAppIconsWhenBouncing took the icon from, for
    /// CommitStackingForWindow: its level and how many icons were above it.
    parent: ?*scene.Tree = null,
    above: u32 = 0,
};

/// wAppBounce.
pub fn bounce(ic: *Icons, a: *Application) void {
    // Dropping the last reference finishes pending launch callbacks before
    // the application leaves the list. They must not start a new timer.
    if (a.refcount == 0) return;
    if (ic.prefs.no_animations or a.bouncing or ic.prefs.no_bounce) return;
    const ai = a.app_icon orelse return;
    // The application arrived: this bounce takes over from the launch one.
    stopLaunch(ai);
    const b = gpa.create(Bouncer) catch return;
    b.* = .{
        .ic = ic,
        .a = a,
        .dir = motion.direction(ai.x_pos, ai.y_pos, 64, ic.scr_width, ic.scr_height, ai.dock != null, ai.xindex, ai.yindex),
    };
    b.timer = c.wl_event_loop_add_timer(ic.server.loop, onTick, b) orelse {
        gpa.destroy(b);
        return;
    };
    a.refcount += 1;
    a.bouncing = true;
    _ = c.wl_event_source_timer_update(b.timer, delay_ms);
}

fn onTick(data: ?*anyopaque) callconv(.c) c_int {
    const b: *Bouncer = @ptrCast(@alignCast(data));
    _ = c.wl_event_source_timer_update(b.timer, delay_ms);
    step(b);
    return 0;
}

/// doAppBounce.
fn step(b: *Bouncer) void {
    const ic = b.ic;
    const a = b.a;
    // A docked icon whose application went away stays with the Dock.
    const ai = a.app_icon orelse return stop(b, null);
    const node = ai.icon.node();
    if (a.refcount > 1) {
        if (ic.prefs.raise_when_bouncing) raise(b, node);
        if (b.motion.next()) |off| {
            const x, const y = switch (b.dir) {
                .left => .{ ai.x_pos + off, ai.y_pos },
                .right => .{ ai.x_pos - off, ai.y_pos },
                .top => .{ ai.x_pos, ai.y_pos + off },
                .bottom => .{ ai.x_pos, ai.y_pos - off },
            };
            node.setPosition(x, y);
            ic.server.anim.captureExternal();
            return;
        }
    }
    stop(b, ai);
}

/// XRaiseWindow: above every level, remembering where it was.
fn raise(b: *Bouncer, node: *scene.Node) void {
    const top = b.ic.server.level(.screensaver);
    const parent = node.parent() orelse return;
    if (parent == top) return node.raiseToTop();
    b.parent = parent;
    b.above = 0;
    var l = node.above();
    while (l) |sib| : (l = sib.above()) b.above += 1;
    node.reparent(top);
}

/// The end of doAppBounce: the icon back at its place and in its
/// stacking order, and the application's reference dropped.
fn stop(b: *Bouncer, ai: ?*AppIcon) void {
    const ic = b.ic;
    const a = b.a;
    if (ai) |icon| {
        const node = icon.icon.node();
        node.setPosition(icon.x_pos, icon.y_pos);
        ic.server.anim.captureExternal();
        // CommitStackingForWindow.
        if (b.parent) |parent| if (node.parent() != parent) {
            node.reparent(parent);
            // Below the `above`-th icon or window from the top.
            var target = node.below();
            var n = b.above;
            while (n > 1) : (n -= 1) target = (target orelse break).below();
            if (b.above > 0) if (target) |sib| node.placeBelow(sib);
        };
    }
    if (b.timer) |t| _ = c.wl_event_source_remove(t);
    gpa.destroy(b);
    a.bouncing = false;
    ic.releaseApplication(a);
}

/// A docked icon bouncing while its application launches.
pub const Launcher = struct {
    ic: *Icons,
    ai: *AppIcon,
    motion: Motion = .{},
    dir: Dir,
    timer: ?*c.struct_wl_event_source = null,
    ticks: u32 = 0,
    /// Ticks left at rest before the next hop.
    rest: u32 = 0,
};

/// Bounces `ai` in full-height hops while `ai.launching`, for at most
/// launch_cap_ms; the stipple alone shows a launch that takes longer.
pub fn launch(ic: *Icons, ai: *AppIcon) void {
    if (ic.prefs.no_animations or ic.prefs.no_bounce or ai.launch_bounce != null) return;
    if (ai.dock) |d| if (d.collapsed) return;
    const l = gpa.create(Launcher) catch return;
    l.* = .{
        .ic = ic,
        .ai = ai,
        .dir = motion.direction(ai.x_pos, ai.y_pos, 64, ic.scr_width, ic.scr_height, ai.dock != null, ai.xindex, ai.yindex),
    };
    l.timer = c.wl_event_loop_add_timer(ic.server.loop, onLaunchTick, l) orelse {
        gpa.destroy(l);
        return;
    };
    ai.launch_bounce = l;
    _ = c.wl_event_source_timer_update(l.timer, delay_ms);
}

fn onLaunchTick(data: ?*anyopaque) callconv(.c) c_int {
    const l: *Launcher = @ptrCast(@alignCast(data));
    _ = c.wl_event_source_timer_update(l.timer, delay_ms);
    l.ticks += 1;
    // A hop in progress lands before the bounce stops.
    const done = !l.ai.launching or l.ticks * delay_ms >= motion.launch_cap_ms;
    if (l.rest > 0) {
        if (done) return stopLaunchNow(l);
        l.rest -= 1;
        return 0;
    }
    var off = l.motion.next() orelse 0;
    // Only the first, full-height hop of each bounce.
    if (l.motion.pow > 0) {
        l.motion = .{};
        l.rest = motion.launch_rest_ticks;
        off = 0;
    }
    if (off == 0 and done) return stopLaunchNow(l);
    const ai = l.ai;
    const x, const y = switch (l.dir) {
        .left => .{ ai.x_pos + off, ai.y_pos },
        .right => .{ ai.x_pos - off, ai.y_pos },
        .top => .{ ai.x_pos, ai.y_pos + off },
        .bottom => .{ ai.x_pos, ai.y_pos - off },
    };
    buffer.chromeFor(ai.x_pos, ai.y_pos, l.ic.iconSize(), l.ic.iconSize()).place(ai.icon.node(), x, y);
    l.ic.server.anim.captureExternal();
    return 0;
}

fn stopLaunchNow(l: *Launcher) c_int {
    stopLaunch(l.ai);
    return 0;
}

/// Ends `ai`'s launch bounce, if any, with the icon back at its place.
pub fn stopLaunch(ai: *AppIcon) void {
    const l = ai.launch_bounce orelse return;
    buffer.chromeFor(ai.x_pos, ai.y_pos, l.ic.iconSize(), l.ic.iconSize()).place(ai.icon.node(), ai.x_pos, ai.y_pos);
    l.ic.server.anim.captureExternal();
    if (l.timer) |t| _ = c.wl_event_source_remove(t);
    ai.launch_bounce = null;
    gpa.destroy(l);
}

/// appIsUrgent.
fn isUrgent(ic: *Icons, a: *Application) bool {
    for (ic.server.views.items) |v| if (v.iconic.app == a and v.urgent) return true;
    return false;
}

/// wAppBounceWhileUrgent: bounces now and every URGENT_BOUNCE_DELAY while
/// a window of the application is urgent.
pub fn whileUrgent(ic: *Icons, a: *Application) void {
    if (isUrgent(ic, a)) {
        if (a.urgent_timer == null) {
            a.urgent_timer = c.wl_event_loop_add_timer(ic.server.loop, onUrgent, a);
            if (a.urgent_timer) |t| _ = c.wl_event_source_timer_update(t, urgent_delay_ms);
            urgentTick(ic, a);
        }
    } else stopUrgent(a);
}

pub fn stopUrgent(a: *Application) void {
    if (a.urgent_timer) |t| _ = c.wl_event_source_remove(t);
    a.urgent_timer = null;
}

fn onUrgent(data: ?*anyopaque) callconv(.c) c_int {
    const a: *Application = @ptrCast(@alignCast(data));
    const ic = icons_mod.the_icons orelse return 0;
    if (a.urgent_timer) |t| _ = c.wl_event_source_timer_update(t, urgent_delay_ms);
    urgentTick(ic, a);
    return 0;
}

/// doAppUrgentBounce.
fn urgentTick(ic: *Icons, a: *Application) void {
    if (isUrgent(ic, a)) {
        if (ic.prefs.bounce_when_urgent) bounce(ic, a);
    } else stopUrgent(a);
}
