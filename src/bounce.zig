//! Application icon bouncing (superfluous.c): wAppBounce when a window
//! of an application is managed, and wAppBounceWhileUrgent while one of
//! its windows asks for attention (an X UrgencyHint, or an xdg-activation
//! request made without user input).

const std = @import("std");
const c = @import("c");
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
    parent: ?*c.struct_wlr_scene_tree = null,
    above: u32 = 0,
};

/// wAppBounce.
pub fn bounce(ic: *Icons, a: *Application) void {
    if (ic.prefs.no_animations or a.bouncing or ic.prefs.no_bounce) return;
    const ai = a.app_icon orelse return;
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
            c.wlr_scene_node_set_position(node, x, y);
            ic.server.anim.captureExternal();
            return;
        }
    }
    stop(b, ai);
}

/// XRaiseWindow: above every level, remembering where it was.
fn raise(b: *Bouncer, node: *c.struct_wlr_scene_node) void {
    const top = b.ic.server.level(.screensaver);
    const parent = node.parent orelse return;
    if (parent == top) return c.wlr_scene_node_raise_to_top(node);
    b.parent = parent;
    b.above = 0;
    var l = node.link.next;
    while (l != &parent.*.children) : (l = l.*.next) b.above += 1;
    c.wlr_scene_node_reparent(node, top);
}

/// The end of doAppBounce: the icon back at its place and in its
/// stacking order, and the application's reference dropped.
fn stop(b: *Bouncer, ai: ?*AppIcon) void {
    const ic = b.ic;
    const a = b.a;
    if (ai) |icon| {
        const node = icon.icon.node();
        c.wlr_scene_node_set_position(node, icon.x_pos, icon.y_pos);
        ic.server.anim.captureExternal();
        // CommitStackingForWindow.
        if (b.parent) |parent| if (node.parent != parent) {
            c.wlr_scene_node_reparent(node, parent);
            // Below the `above`-th icon or window from the top.
            var target = node.link.prev;
            var n = b.above;
            while (n > 1 and target != &parent.*.children) : (n -= 1) target = target.*.prev;
            if (b.above > 0 and target != &parent.*.children) {
                const sib: *c.struct_wlr_scene_node = @alignCast(@fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(target))));
                c.wlr_scene_node_place_below(node, sib);
            }
        };
    }
    if (b.timer) |t| _ = c.wl_event_source_remove(t);
    gpa.destroy(b);
    a.bouncing = false;
    ic.releaseApplication(a);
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
