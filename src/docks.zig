//! The Dock, the workspace Clips and drawers at run time (dock.c): their
//! slots, stacking level (Lowered, AutoRaiseLower), collapsing, WMState
//! restore and save, snapping and attaching icons, and launching docked
//! applications. Icons and applications are in icons.zig.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const PropList = @import("wstk").proplist.PropList;
const iconyard = @import("wm/iconyard.zig");
const dialog = @import("ui/dialog.zig");

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.docks);

/// DOCK_MAX_ICONS, DOCK_DETTACH_THRESHOLD, CLIP_ATTACH_VICINITY.
pub const dock_max_icons = 32;
pub const detach_threshold = 3;
pub const attach_vicinity = 1;

pub const Kind = enum { dock, clip, drawer };

pub const Dock = struct {
    kind: Kind,
    x_pos: i32 = 0,
    y_pos: i32 = 0,
    on_right_side: bool = true,
    /// icon_array: slot 0 is the main tile.
    icon_array: []?*AppIcon,
    icon_count: i32 = 1,
    collapsed: bool = false,
    auto_collapse: bool = false,
    auto_raise_lower: bool = false,
    attract_icons: bool = false,
    lowered: bool = true,
    mapped: bool = true,
    auto_raise_timer: ?*c.struct_wl_event_source = null,
    auto_lower_timer: ?*c.struct_wl_event_source = null,
    auto_expand_timer: ?*c.struct_wl_event_source = null,
    auto_collapse_timer: ?*c.struct_wl_event_source = null,

    pub fn maxIcons(d: *const Dock) usize {
        return d.icon_array.len;
    }

    pub fn main(d: *const Dock) ?*AppIcon {
        return d.icon_array[0];
    }
};

fn level(icons: *Icons, d: *const Dock) *scene.Tree {
    return icons.server.level(if (d.lowered) .normal else .dock);
}

/// wDockCreate with mainIconCreate.
pub fn create(icons: *Icons, kind: Kind, name: ?[]const u8) !*Dock {
    const max: usize = switch (kind) {
        .clip => dock_max_icons,
        .drawer => @intCast(@divTrunc(icons.scr_width, icons.iconSize())),
        .dock => @intCast(@divTrunc(icons.scr_height, icons.iconSize())),
    };
    const d = try gpa.create(Dock);
    errdefer gpa.destroy(d);
    const arr = try gpa.alloc(?*AppIcon, @max(max, 1));
    @memset(arr, null);
    d.* = .{ .kind = kind, .icon_array = arr };
    d.on_right_side = if (kind == .drawer) (if (icons.dock) |dk| dk.on_right_side else true) else true;
    const btn = try icons.mainIconCreate(d, kind, name);
    btn.dock = d;
    d.x_pos = btn.x_pos;
    d.y_pos = btn.y_pos;
    d.icon_array[0] = btn;
    icons.placeOnLevel(btn, level(icons, d));
    icons.raiseIcon(btn);
    icons.moveAppIcon(btn, btn.x_pos, btn.y_pos);
    if (kind == .drawer) {
        try icons.drawers.append(gpa, d);
        d.auto_collapse = true;
    }
    return d;
}

/// wDockDestroy.
pub fn destroy(icons: *Icons, d: *Dock) void {
    var i: usize = if (d.kind == .clip) 1 else 0;
    while (i < d.maxIcons()) : (i += 1) {
        const ai = d.icon_array[i] orelse continue;
        const keep = ai.running and ai.app != null;
        detach(icons, d, ai);
        if (keep) {
            const p = icons.placeIcon();
            icons.moveAppIcon(ai, p.x, p.y);
            icons.setIconMapped(ai, true);
        }
    }
    if (icons.prefs.auto_arrange) icons.arrange(true);
    // After the icons: detaching one starts the collapse and lower timers.
    stopTimers(d);
    if (icons.last_dock == d) icons.last_dock = null;
    gpa.free(d.icon_array);
    gpa.destroy(d);
}

pub fn stopTimers(d: *Dock) void {
    inline for (.{ "auto_raise_timer", "auto_lower_timer", "auto_expand_timer", "auto_collapse_timer" }) |f| {
        if (@field(d, f)) |t| _ = c.wl_event_source_remove(t);
        @field(d, f) = null;
    }
}

/// getDockXPosition: the screen's side, or the primary head's with
/// KeepDockOnPrimaryHead.
pub fn dockXPosition(icons: *Icons, on_right_side: bool) i32 {
    const size = icons.iconSize();
    if (icons.server.settings.defaults.boolean("KeepDockOnPrimaryHead")) {
        const h = icons.server.heads();
        const r = h.rectFor(h.primary);
        return if (on_right_side) r.x + r.w - size else r.x;
    }
    return if (on_right_side) icons.scr_width - size else 0;
}

/// onScreen: the icon-sized rectangle is fully on a head.
pub fn onScreen(icons: *Icons, x: i32, y: i32) bool {
    const s = icons.iconSize();
    const f = icons.server.heads().placementInfo(.{ .x = x, .y = y, .w = s, .h = s }).flags;
    return !f.dead and !f.partial;
}

/// wScreenKeepInside: inside the head that holds most of the rectangle.
pub fn keepInside(icons: *Icons, x: *i32, y: *i32, w: i32, h: i32) void {
    const heads = icons.server.heads();
    const r = heads.rectFor(heads.forRect(.{ .x = x.*, .y = y.*, .w = w, .h = h }));
    if (x.* < r.x) {
        x.* = r.x;
    } else if (x.* + w > r.x + r.w) x.* = r.x + r.w - w;
    if (y.* < r.y) {
        y.* = r.y;
    } else if (y.* + h > r.y + r.h) y.* = r.y + r.h - h;
}

// ---- stacking ----

/// ChangeStackingLevel for every icon of the dock: Lowered docks live on
/// the normal level, where windows cover them; others on the dock level.
fn applyLevel(icons: *Icons, d: *Dock) void {
    const tree = level(icons, d);
    for (d.icon_array) |slot| if (slot) |ai| {
        icons.placeOnLevel(ai, tree);
        if (d.lowered) icons.lowerIcon(ai);
    };
}

/// wDockLower.
pub fn lower(icons: *Icons, d: *Dock) void {
    if (d.kind == .dock) for (icons.drawers.items) |dr| lower(icons, dr);
    for (d.icon_array) |slot| if (slot) |ai| icons.lowerIcon(ai);
}

/// wDockRaise.
pub fn raise(icons: *Icons, d: *Dock) void {
    var i = d.maxIcons();
    while (i > 0) {
        i -= 1;
        if (d.icon_array[i]) |ai| icons.raiseIcon(ai);
    }
    if (d.kind == .dock) for (icons.drawers.items) |dr| raise(icons, dr);
}

/// wDockRaiseLower: lowers the dock when its main tile is the topmost
/// window of its level, else raises it.
pub fn raiseLower(icons: *Icons, d: *Dock) void {
    const btn = d.main() orelse return;
    const n = btn.icon.buf.node();
    if (n.parent() == null) return;
    if (n.above() == null) lower(icons, d) else raise(icons, d);
}

/// toggleLowered: between "normal" and "keep on top".
pub fn toggleLowered(icons: *Icons, d: *Dock) void {
    d.lowered = !d.lowered;
    applyLevel(icons, d);
    if (d.kind == .dock) for (icons.drawers.items) |dr| toggleLowered(icons, dr);
}

/// setDockPosition*Callback: Normal, AutoRaiseLower or KeepOnTop.
pub fn setPositionMode(icons: *Icons, d: *Dock, mode: enum { normal, auto_raise_lower, keep_on_top }) void {
    switch (mode) {
        .normal => {
            if (!d.lowered) toggleLowered(icons, d);
            setAutoRaiseLower(icons, d, false);
        },
        .auto_raise_lower => {
            if (!d.lowered) toggleLowered(icons, d);
            setAutoRaiseLower(icons, d, true);
        },
        .keep_on_top => {
            if (d.lowered) toggleLowered(icons, d);
            setAutoRaiseLower(icons, d, false);
        },
    }
}

fn setAutoRaiseLower(icons: *Icons, d: *Dock, on: bool) void {
    d.auto_raise_lower = on;
    if (d.kind == .dock) for (icons.drawers.items) |dr| {
        dr.auto_raise_lower = on;
    };
}

// ---- hiding and moving ----

/// wDockHideIcons.
pub fn hideIcons(icons: *Icons, d: *Dock) void {
    for (d.icon_array[1..]) |slot| if (slot) |ai| icons.setIconMapped(ai, false);
    d.mapped = false;
    if (d.main()) |m| icons.paintAppIcon(m);
}

/// wDockShowIcons.
pub fn showIcons(icons: *Icons, d: *Dock) void {
    const btn = d.main() orelse return;
    moveDock(icons, d, btn.x_pos, btn.y_pos);
    if (!d.collapsed) for (d.icon_array[1..]) |slot| if (slot) |ai| icons.setIconMapped(ai, true);
    d.mapped = true;
    icons.paintAppIcon(btn);
}

/// toggleCollapsed.
pub fn toggleCollapsed(icons: *Icons, d: *Dock) void {
    d.collapsed = !d.collapsed;
    if (d.collapsed) hideIcons(icons, d) else showIcons(icons, d);
    icons.clipCollapsedChanged(d);
}

/// moveDock.
pub fn moveDock(icons: *Icons, d: *Dock, new_x: i32, new_y: i32) void {
    if (d.kind == .dock) for (icons.drawers.items) |dr|
        moveDock(icons, dr, new_x, dr.y_pos - d.y_pos + new_y);
    d.x_pos = new_x;
    d.y_pos = new_y;
    for (d.icon_array) |slot| if (slot) |ai| {
        icons.moveAppIcon(ai, new_x + ai.xindex * icons.iconSize(), new_y + ai.yindex * icons.iconSize());
    };
}

/// handleDockMove's WrapAppiconsInDock: after the Dock moved, an icon or
/// drawer pushed off the screen goes round to the free slot as far down
/// the Dock's height from the top, when that slot is on the screen. The
/// icons take their new slots on the next moveDock, as in wmaker.
pub fn wrapIcons(icons: *Icons, d: *Dock) void {
    const size = icons.iconSize();
    const span = size * @as(i32, @intCast(d.icon_array.len));
    for (d.icon_array) |slot| {
        const ai = slot orelse continue;
        const new_index = wrapIndex(icons, d, ai, span) orelse continue;
        reattachIcon(icons, d, ai, ai.xindex, new_index);
    }
    for (icons.drawers.items) |dr| {
        const ai = dr.icon_array[0] orelse continue;
        const new_index = wrapIndex(icons, d, ai, span) orelse continue;
        moveDock(icons, dr, ai.x_pos, d.y_pos + new_index * size);
    }
}

/// The wrapped slot for an icon off the screen, or null when it stays.
fn wrapIndex(icons: *Icons, d: *const Dock, ai: *const AppIcon, span: i32) ?i32 {
    if (onScreen(icons, ai.x_pos, ai.y_pos)) return null;
    const new_y = @rem(ai.y_pos + span, span);
    const new_index = @divTrunc(new_y - d.y_pos, icons.iconSize());
    if (!onScreen(icons, ai.x_pos, new_y)) return null;
    if (occupant(d, 0, new_index) != null) return null;
    if (icons.drawerAt(new_index) != null) return null;
    return new_index;
}

/// wDockSwap: the Dock moved to the other side of the screen.
pub fn swap(icons: *Icons, d: *Dock) void {
    const x = dockXPosition(icons, d.on_right_side);
    // A display that does not reach the edge would leave it on none.
    const size = icons.iconSize();
    const dy = icons.server.heads().sidewaysY(.{ .x = d.x_pos, .y = d.y_pos, .w = size, .h = size }, x) - d.y_pos;
    icons.look.setDockSide(d.on_right_side) catch {};
    for (icons.drawers.items) |dr| swapDrawer(icons, dr, x, dy);
    d.x_pos = x;
    d.y_pos += dy;
    for (d.icon_array) |slot| if (slot) |ai| icons.moveAppIcon(ai, x, ai.y_pos + dy);
}

fn swapDrawer(icons: *Icons, dr: *Dock, new_x: i32, dy: i32) void {
    dr.on_right_side = icons.dock.?.on_right_side;
    dr.x_pos = new_x;
    dr.y_pos += dy;
    for (dr.icon_array, 0..) |slot, i| if (slot) |ai| {
        ai.xindex = if (dr.on_right_side) -@as(i32, @intCast(@abs(ai.xindex))) else @intCast(@abs(ai.xindex));
        if (i == 0) icons.paintAppIcon(ai);
        icons.moveAppIcon(ai, new_x + ai.xindex * icons.iconSize(), ai.y_pos + dy);
    };
}

// ---- attaching ----

/// wDockAttachIcon for an icon whose command is known, or that need not
/// have one. Returns false when the dock is full.
pub fn attachIcon(icons: *Icons, d: *Dock, ai: *AppIcon, x: i32, y: i32, update_icon: bool) bool {
    _ = update_icon; // the icon is always repainted
    ai.editing = false;
    if (ai.command == null) {
        ai.command = icons.ownerCommand(ai);
        if (ai.command == null and (d.kind != .clip or !ai.attracted)) {
            // Without the dialog the input counts as cancelled.
            if (d.kind != .clip) return false;
            ai.attracted = true;
            ai.icon.p.shadowed = true;
        }
    }
    return place(icons, d, ai, x, y);
}

/// What wDockAttachIcon and wDockMoveIconBetweenDocks report when they
/// had to ask for a command first.
pub const Attached = *const fn (ctx: ?*anyopaque, docked: bool) void;

/// The "Dock Icon" wInputDialog the dock asks with: the command it gets,
/// then whether the icon was docked, to `done`.
const Ask = struct {
    icons: *Icons,
    d: *Dock,
    src: ?*Dock,
    ai: *AppIcon,
    x: i32,
    y: i32,
    done: Attached,
    ctx: ?*anyopaque,
};

fn ask(a: Ask) void {
    const t = gpa.create(Ask) catch return a.done(a.ctx, false);
    t.* = a;
    a.ai.editing = true;
    a.icons.server.ui.inputDialog("Dock Icon", "Type the command used to launch the application", "", onAnswer, t);
}

fn onAnswer(ctx: ?*anyopaque, ans: dialog.Answer) void {
    const t: *Ask = @ptrCast(@alignCast(ctx.?));
    const a = t.*;
    gpa.destroy(t);
    const ai = a.ai;
    if (!a.icons.appIconAlive(ai) or !a.icons.dockAlive(a.d)) return a.done(a.ctx, false);
    if (a.src) |src| if (!a.icons.dockAlive(src)) return a.done(a.ctx, false);
    ai.editing = false;
    if (ans.result == .default) {
        const text = ans.text orelse "";
        if (text.len > 0 and !std.mem.eql(u8, text, "-")) ai.command = gpa.dupe(u8, text) catch null;
    } else if (a.src == null and a.d.kind == .clip) {
        // The Clip makes it an attracted icon.
        ai.attracted = true;
        ai.icon.p.shadowed = true;
    } else return a.done(a.ctx, false);
    const ok = if (a.src) |src| moveBetween(a.icons, src, a.d, ai, a.x, a.y) else place(a.icons, a.d, ai, a.x, a.y);
    a.done(a.ctx, ok);
}

/// wDockAttachIcon: asks for the command with the "Dock Icon" dialog
/// when it is not known, then tells `done` whether the icon was docked.
pub fn attachIconAsking(icons: *Icons, d: *Dock, ai: *AppIcon, x: i32, y: i32, done: Attached, ctx: ?*anyopaque) void {
    ai.editing = false;
    if (ai.command == null) {
        ai.command = icons.ownerCommand(ai);
        if (ai.command == null and (d.kind != .clip or !ai.attracted))
            return ask(.{ .icons = icons, .d = d, .src = null, .ai = ai, .x = x, .y = y, .done = done, .ctx = ctx });
    }
    done(ctx, place(icons, d, ai, x, y));
}

/// The rest of wDockAttachIcon: the icon takes the first free slot.
fn place(icons: *Icons, d: *Dock, ai: *AppIcon, x: i32, y: i32) bool {
    var index: usize = 1;
    while (index < d.maxIcons()) : (index += 1) if (d.icon_array[index] == null) break;
    if (index >= d.maxIcons()) return false;
    d.icon_array[index] = ai;
    ai.yindex = y;
    ai.xindex = x;
    ai.omnipresent = false;
    d.icon_count += 1;
    ai.running = true;
    ai.launching = false;
    ai.docked = true;
    ai.dock = d;
    icons.placeOnLevel(ai, level(icons, d));
    icons.moveAppIcon(ai, d.x_pos + x * icons.iconSize(), d.y_pos + y * icons.iconSize());
    icons.paintAppIcon(ai);
    icons.saveAppIcon(ai);
    if (icons.prefs.auto_arrange) icons.arrange(true);
    if (ai.command) |cmd| {
        if (ai.dnd_command == null) ai.dnd_command = std.fmt.allocPrint(gpa, "{s} %d", .{cmd}) catch null;
        if (ai.paste_command == null) ai.paste_command = std.fmt.allocPrint(gpa, "{s} %s", .{cmd}) catch null;
    }
    return true;
}

/// wDockReattachIcon.
pub fn reattachIcon(icons: *Icons, d: *Dock, ai: *AppIcon, x: i32, y: i32) void {
    ai.yindex = y;
    ai.xindex = x;
    ai.x_pos = d.x_pos + x * icons.iconSize();
    ai.y_pos = d.y_pos + y * icons.iconSize();
}

fn slotOf(d: *const Dock, ai: *const AppIcon) ?usize {
    for (d.icon_array, 0..) |slot, i| if (slot == ai) return i;
    return null;
}

/// wDockMoveIconBetweenDocks for an icon whose command is known, or that
/// need not have one.
pub fn moveIconBetweenDocks(icons: *Icons, src: *Dock, dest: *Dock, ai: *AppIcon, x: i32, y: i32) bool {
    if (src == dest) return true;
    if (dest.kind == .dock and ai.command == null) {
        ai.command = icons.ownerCommand(ai);
        if (ai.command == null) return false;
    }
    return moveBetween(icons, src, dest, ai, x, y);
}

/// wDockMoveIconBetweenDocks, asking for the command with the "Dock Icon"
/// dialog when the Dock gets an icon without one.
pub fn moveIconBetweenDocksAsking(icons: *Icons, src: *Dock, dest: *Dock, ai: *AppIcon, x: i32, y: i32, done: Attached, ctx: ?*anyopaque) void {
    if (src == dest) return done(ctx, true);
    if (dest.kind == .dock and ai.command == null) {
        ai.command = icons.ownerCommand(ai);
        if (ai.command == null)
            return ask(.{ .icons = icons, .d = dest, .src = src, .ai = ai, .x = x, .y = y, .done = done, .ctx = ctx });
    }
    done(ctx, moveBetween(icons, src, dest, ai, x, y));
}

fn moveBetween(icons: *Icons, src: *Dock, dest: *Dock, ai: *AppIcon, x: i32, y: i32) bool {
    if (dest.kind != .clip) icons.makeOmnipresent(ai, false);
    const si = slotOf(src, ai) orelse return false;
    var index: usize = 1;
    while (index < dest.maxIcons()) : (index += 1) if (dest.icon_array[index] == null) break;
    if (index >= dest.maxIcons()) return false;
    src.icon_array[si] = null;
    src.icon_count -= 1;
    dest.icon_array[index] = ai;
    ai.dock = dest;
    if (ai.icon.p.selected) ai.icon.p.selected = false;
    if (ai.command != null and dest.kind != .clip) {
        ai.attracted = false;
        ai.icon.p.shadowed = false;
    }
    if (src.auto_collapse or src.auto_raise_lower) leave(icons, src);
    ai.yindex = y;
    ai.xindex = x;
    dest.icon_count += 1;
    icons.placeOnLevel(ai, level(icons, dest));
    icons.moveAppIcon(ai, dest.x_pos + x * icons.iconSize(), dest.y_pos + y * icons.iconSize());
    icons.paintAppIcon(ai);
    return true;
}

/// wDockDetach.
pub fn detach(icons: *Icons, d: *Dock, ai: *AppIcon) void {
    icons.closeSettingsPanel(ai);
    icons.makeOmnipresent(ai, false);
    ai.docked = false;
    ai.dock = null;
    ai.attracted = false;
    ai.auto_launch = false;
    ai.icon.p.shadowed = false;
    ai.icon.p.selected = false;
    inline for (.{ "command", "dnd_command", "paste_command" }) |f| {
        if (@field(ai, f)) |s| gpa.free(s);
        @field(ai, f) = null;
    }
    if (slotOf(d, ai)) |i| d.icon_array[i] = null;
    ai.yindex = -1;
    ai.xindex = -1;
    d.icon_count -= 1;
    icons.removeCacheIcon(ai);
    if (!ai.running or ai.app == null) {
        icons.destroyAppIcon(ai);
    } else {
        icons.placeOnLevel(ai, icons.server.level(.normal));
        icons.paintAppIcon(ai);
        if (icons.prefs.auto_arrange) icons.arrange(true);
    }
    if (d.auto_collapse or d.auto_raise_lower) leave(icons, d);
}

/// wDockSnapIcon for the Dock and the Clip: the slot the icon would go in
/// when dropped at (req_x, req_y), or null.
pub fn snapIcon(icons: *Icons, d: *Dock, ai: *AppIcon, req_x: i32, req_y: i32, redocking: bool) ?[2]i32 {
    const size = icons.iconSize();
    const offset = @divTrunc(size, 2);
    const dx = d.x_pos;
    const dy = d.y_pos;
    if (!redocking and d.icon_count >= d.maxIcons()) return null;
    const ex_y = if (req_y < dy) @divTrunc(req_y - offset - dy, size) else @divTrunc(req_y + offset - dy, size);
    const ex_x = if (req_x < dx) @divTrunc(req_x - offset - dx, size) else @divTrunc(req_x + offset - dx, size);
    if (!onScreen(icons, dx + ex_x * size, dy + ex_y * size)) return null;
    switch (d.kind) {
        .dock => {
            const from_drawer_main = if (ai.dock) |ad| ad.kind == .drawer and ad.icon_array[0] == ai else false;
            if (ai.dock != d and ex_x != 0 and !from_drawer_main) return null;
            if (!redocking and ex_x != 0) return null;
            if (icons.drawerAt(ex_y) != null) return null;
            const at = occupant(d, 0, ex_y);
            if (redocking) {
                if (@abs(ex_x) > detach_threshold) return null;
                if (at == ai or at == null) return .{ 0, ex_y };
                var sig: i32 = if (ex_y * size < req_y + offset - dy) 1 else -1;
                var done = false;
                var closest: i32 = ex_y;
                var i: i32 = 0;
                while (i < (detach_threshold + 1) * 2 and !done) : (i += 1) {
                    done = true;
                    closest = sig * @divTrunc(i, 2) + ex_y;
                    if (onScreen(icons, dx, dy + closest * size)) {
                        if (occupant(d, 0, closest)) |n| if (n != ai) {
                            done = false;
                        };
                        done = done and icons.drawerAt(closest) == null;
                    } else done = false;
                    sig = -sig;
                }
                if (done and ((ex_y >= closest and ex_y - closest < detach_threshold + 1) or
                    (ex_y < closest and closest - ex_y <= detach_threshold + 1)))
                    return .{ 0, closest };
            } else if (at == null and ex_x == 0) return .{ 0, ex_y };
            return null;
        },
        .clip => {
            const clips: []const *Dock = if (ai.omnipresent) icons.clips.items else icons.clips.items[icons.clip_ws..][0..1];
            var at: ?*AppIcon = null;
            outer: for (clips) |cl| for (cl.icon_array) |slot| if (slot) |n| if (n.xindex == ex_x and n.yindex == ex_y) {
                at = n;
                break :outer;
            };
            var neighbours = false;
            outer: for (clips) |cl| for (cl.icon_array) |slot| if (slot) |n| if (n != ai and
                @abs(n.xindex - ex_x) <= attach_vicinity and @abs(n.yindex - ex_y) <= attach_vicinity)
            {
                neighbours = true;
                break :outer;
            };
            if (neighbours and (at == null or (redocking and at == ai))) return .{ ex_x, ex_y };
            return null;
        },
        .drawer => return icons_mod.drawers.snap(icons, d, ai, ex_x, ex_y, redocking),
    }
}

/// Whether `ai` takes slot (x, y) of its dock: a dock item takes the
/// slots below its own for the further tiles it was granted.
pub fn covers(ai: *const AppIcon, x: i32, y: i32) bool {
    return ai.xindex == x and y >= ai.yindex and y < ai.yindex + ai.span();
}

/// The icon in slot (x, y) of `d`.
pub fn occupant(d: *const Dock, x: i32, y: i32) ?*AppIcon {
    for (d.icon_array) |slot| if (slot) |n| if (covers(n, x, y)) return n;
    return null;
}

/// The tiles a dock item at `ai`'s slot gets of the `wanted`: in the
/// Dock, as many free slots below it as are on the screen; elsewhere
/// one.
pub fn grantTiles(icons: *Icons, ai: *const AppIcon, wanted: i32) i32 {
    const d = ai.dock orelse return 1;
    if (d.kind != .dock or !ai.docked) return 1;
    const size = icons.iconSize();
    var n: i32 = 1;
    while (n < wanted) : (n += 1) {
        const y = ai.yindex + n;
        if (!onScreen(icons, d.x_pos, d.y_pos + y * size) or icons.drawerAt(y) != null) break;
        if (occupant(d, 0, y)) |o| if (o != ai) break;
    }
    return n;
}

/// The first free Dock slot below its tile, else above it, with `tiles`
/// free slots from it down; else the first free slot.
pub fn freeDockSlot(icons: *Icons, d: *const Dock, tiles: i32) ?i32 {
    const size = icons.iconSize();
    const max: i32 = @intCast(d.maxIcons());
    const free = struct {
        fn f(ic: *Icons, dk: *const Dock, y: i32, sz: i32) bool {
            return onScreen(ic, dk.x_pos, dk.y_pos + y * sz) and occupant(dk, 0, y) == null and ic.drawerAt(y) == null;
        }
    }.f;
    for ([_]i32{ tiles, 1 }) |want| {
        for ([_]i32{ 1, -1 }) |dir| {
            var y: i32 = dir;
            while (@abs(y) < max) : (y += dir) {
                var k: i32 = 0;
                while (k < want and free(icons, d, y + k, size)) k += 1;
                if (k == want) return y;
            }
        }
    }
    return null;
}

/// wDockFindFreeSlot.
pub fn findFreeSlot(icons: *Icons, d: *Dock) ?[2]i32 {
    const size = icons.iconSize();
    if (d.kind == .drawer) {
        if (d.icon_count >= d.maxIcons()) return null;
        return .{ d.icon_count * @as(i32, if (d.on_right_side) -1 else 1), 0 };
    }
    var extra: i32 = 0;
    if (d.kind == .clip and d != icons.currentClip()) extra = @intCast(icons.globalIconCount());
    if (d.icon_count + extra >= d.maxIcons()) return null;
    var ex = icons.scr_width;
    const ey = icons.scr_height;
    if (icons.dock) |dk| if (dk.on_right_side) {
        ex -= size;
    };
    if (ex < d.x_pos) ex = d.x_pos;
    const Corner = enum { none, nw, ne, sw, se };
    var corner: Corner = .none;
    if (d.kind == .clip) {
        if (d.x_pos < 1 and d.y_pos < 1) corner = .ne else if (d.x_pos < 1 and d.y_pos >= ey - size) corner = .se else if (d.x_pos >= ex - size and d.y_pos >= ey - size) corner = .sw else if (d.x_pos >= ex - size and d.y_pos < 1) corner = .nw;
    }
    if (corner != .none) {
        const hcount: usize = @min(d.maxIcons(), @as(usize, @intCast(@divTrunc(icons.scr_width, size))));
        const vcount: usize = @min(d.maxIcons(), @as(usize, @intCast(@divTrunc(icons.scr_height, size))));
        var hmap: [256]bool = @splat(false);
        var vmap: [256]bool = @splat(false);
        const xs: i32 = if (corner == .ne or corner == .se) 1 else -1;
        const ys: i32 = if (corner == .nw or corner == .ne) 1 else -1;
        const Mark = struct {
            fn f(btn: *const AppIcon, sx: i32, sy: i32, hc: usize, vc: usize, hm: *[256]bool, vm: *[256]bool) void {
                const xi = btn.xindex * sx;
                const yi = btn.yindex * sy;
                if (btn.xindex == 0 and yi > 0 and yi < vc) vm[@intCast(yi)] = true else if (btn.yindex == 0 and xi > 0 and xi < hc) hm[@intCast(xi)] = true;
            }
        };
        for (d.icon_array) |slot| if (slot) |b| Mark.f(b, xs, ys, hcount, vcount, &hmap, &vmap);
        for (icons.global_icons.items) |b| Mark.f(b, xs, ys, hcount, vcount, &hmap, &vmap);
        var i: usize = 1;
        while (i < @max(vcount, hcount)) : (i += 1) {
            if (i < vcount and !vmap[i]) return .{ 0, @as(i32, @intCast(i)) * ys };
            if (i < hcount and !hmap[i]) return .{ @as(i32, @intCast(i)) * xs, 0 };
        }
    }
    var mwidth: i32 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(d.maxIcons())))));
    mwidth += mwidth;
    const r = @divTrunc(mwidth - 1, 2);
    var map: [64 * 64]bool = @splat(false);
    const ofs = struct {
        fn f(x: i32, y: i32, rr: i32, mw: i32) usize {
            if (@max(@abs(x), @abs(y)) > rr) return 0;
            return @intCast((y + rr) * mw + x + rr);
        }
    }.f;
    for (d.icon_array) |slot| if (slot) |b| {
        map[ofs(b.xindex, b.yindex, r, mwidth)] = true;
    };
    for (icons.global_icons.items) |b| map[ofs(b.xindex, b.yindex, r, mwidth)] = true;
    var i: i32 = 1;
    while (i <= r) : (i += 1) {
        var x: i32 = -i;
        while (x <= i) : (x += 1) {
            const tx = d.x_pos + x * size;
            for ([_]i32{ -i, i }) |y| {
                if (!map[ofs(x, y, r, mwidth)] and onScreen(icons, tx, d.y_pos + y * size)) return .{ x, y };
            }
        }
        var y: i32 = -i + 1;
        while (y <= i - 1) : (y += 1) {
            const ty = d.y_pos + y * size;
            for ([_]i32{ -i, i }) |xx| {
                if (!map[ofs(xx, y, r, mwidth)] and onScreen(icons, d.x_pos + xx * size, ty)) return .{ xx, y };
            }
        }
    }
    return null;
}

// ---- auto raise/lower and collapse (clipEnterNotify, clipLeave) ----

fn timer(icons: *Icons, slot: *?*c.struct_wl_event_source, ms: i32, comptime cb: fn (*Icons, *Dock) void, d: *Dock) void {
    const Ctx = struct {
        fn f(data: ?*anyopaque) callconv(.c) c_int {
            const dd: *Dock = @ptrCast(@alignCast(data));
            icons_mod.the_icons.?.timerFired(dd, cb);
            return 0;
        }
    };
    if (slot.*) |t| _ = c.wl_event_source_remove(t);
    slot.* = c.wl_event_loop_add_timer(icons.server.loop, Ctx.f, d);
    if (slot.*) |t| _ = c.wl_event_source_timer_update(t, @max(ms, 1));
}

fn cancel(slot: *?*c.struct_wl_event_source) void {
    if (slot.*) |t| _ = c.wl_event_source_remove(t);
    slot.* = null;
}

fn raiseOwner(icons: *Icons, d: *Dock) *Dock {
    return if (d.kind == .drawer) icons.dock orelse d else d;
}

/// clipEnterNotify.
pub fn enter(icons: *Icons, d: *Dock) void {
    const t = raiseOwner(icons, d);
    cancel(&t.auto_lower_timer);
    if (t.auto_raise_lower and t.auto_raise_timer == null)
        timer(icons, &t.auto_raise_timer, icons.prefs.auto_raise_delay, autoRaise, t);
    if (d.kind == .dock) return;
    cancel(&d.auto_collapse_timer);
    if (d.auto_collapse and d.auto_expand_timer == null)
        timer(icons, &d.auto_expand_timer, icons.prefs.auto_expand_delay, autoExpand, d);
}

/// clipLeave.
pub fn leave(icons: *Icons, d: *Dock) void {
    const t = raiseOwner(icons, d);
    cancel(&t.auto_raise_timer);
    if (t.auto_raise_lower and t.auto_lower_timer == null)
        timer(icons, &t.auto_lower_timer, icons.prefs.auto_lower_delay, autoLower, t);
    if (d.kind == .dock) return;
    cancel(&d.auto_expand_timer);
    if (d.auto_collapse and d.auto_collapse_timer == null)
        timer(icons, &d.auto_collapse_timer, icons.prefs.auto_collapse_delay, autoCollapse, d);
}

fn autoRaise(icons: *Icons, d: *Dock) void {
    d.auto_raise_timer = null;
    if (d.auto_raise_lower) raise(icons, d);
}
fn autoLower(icons: *Icons, d: *Dock) void {
    d.auto_lower_timer = null;
    if (d.auto_raise_lower) lower(icons, d);
}
fn autoExpand(icons: *Icons, d: *Dock) void {
    d.auto_expand_timer = null;
    if (d.auto_collapse) {
        d.collapsed = false;
        showIcons(icons, d);
    }
}
fn autoCollapse(icons: *Icons, d: *Dock) void {
    d.auto_collapse_timer = null;
    if (d.auto_collapse) {
        d.collapsed = true;
        hideIcons(icons, d);
    }
}

// ---- WMState ----

fn yes(v: ?*PropList) bool {
    const s = (v orelse return false).getString() orelse return false;
    return std.ascii.eqlIgnoreCase(s, "YES");
}

pub fn scan2(s: []const u8) ?[2]i32 {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, s, " "), ',');
    const a = std.fmt.parseInt(i32, std.mem.trim(u8, it.next() orelse return null, " "), 10) catch return null;
    const b = std.fmt.parseInt(i32, std.mem.trim(u8, it.next() orelse return null, " "), 10) catch return null;
    return .{ a, b };
}

/// restore_icon_state.
pub fn restoreIconState(icons: *Icons, info: *PropList, kind: Kind, index: i32) ?*AppIcon {
    if (!info.isDictionary()) return null;
    const cmd = info.getStr("Command") orelse return null;
    const cmd_s = cmd.getString() orelse return null;
    const name = (info.getStr("Name") orelse return null).getString() orelse return null;
    if (name.len == 0) return null;
    const wc = iconyard.unescapeWMClass(gpa, name) catch return null;
    defer wc.deinit(gpa);
    if (wc.instance == null and wc.class == null) return null;
    if (std.mem.eql(u8, cmd_s, "-")) return null;
    const ai = icons.appIconForDock(cmd_s, wc.instance, wc.class) catch return null;
    if (info.getStr("DropCommand")) |v| if (v.getString()) |s| {
        ai.dnd_command = gpa.dupe(u8, s) catch null;
    };
    if (info.getStr("PasteCommand")) |v| if (v.getString()) |s| {
        ai.paste_command = gpa.dupe(u8, s) catch null;
    };
    ai.auto_launch = yes(info.getStr("AutoLaunch"));
    ai.lock = yes(info.getStr("Lock"));
    ai.forced_dock = yes(info.getStr("Forced"));
    ai.buggy_app = yes(info.getStr("BuggyApplication"));
    if (info.getStr("Position")) |v| {
        if (v.getString()) |s| if (scan2(s)) |p| {
            ai.xindex = @as(i16, @truncate(p[0]));
            ai.yindex = @as(i16, @truncate(p[1]));
        };
        if (kind == .dock) ai.xindex = 0;
    } else {
        ai.yindex = index;
        ai.xindex = 0;
    }
    ai.omnipresent = yes(info.getStr("Omnipresent"));
    ai.running = false;
    ai.docked = true;
    return ai;
}

/// wDockRestoreState.
pub fn restoreState(icons: *Icons, state: ?*PropList, kind: Kind) !*Dock {
    const d = try create(icons, kind, null);
    const st = state orelse return d;
    if (!st.isDictionary()) return d;
    if (st.getStr("Position")) |v| if (v.getString()) |s| if (scan2(s)) |p| {
        d.x_pos = p[0];
        d.y_pos = p[1];
        if (!onScreen(icons, d.x_pos, d.y_pos)) {
            var x = d.x_pos;
            keepInside(icons, &x, &d.y_pos, icons.iconSize(), icons.iconSize());
        }
        if (kind == .clip) {
            d.x_pos = std.math.clamp(d.x_pos, 0, icons.scr_width - icons.iconSize());
        } else {
            const left = dockXPosition(icons, false);
            const right = dockXPosition(icons, true);
            if (d.x_pos < @divTrunc(left + right, 2)) {
                d.x_pos = left;
                d.on_right_side = false;
            } else {
                d.x_pos = right;
                d.on_right_side = true;
            }
        }
    };
    d.lowered = yes(st.getStr("Lowered"));
    d.collapsed = yes(st.getStr("Collapsed"));
    if (yes(st.getStr("AutoCollapse"))) {
        d.auto_collapse = true;
        d.collapsed = true;
    }
    if (yes(st.getStr("AutoRaiseLower"))) d.auto_raise_lower = true;
    d.attract_icons = yes(st.getStr("AutoAttractIcons"));

    var buf: [64]u8 = undefined;
    const key = std.fmt.bufPrint(&buf, "Applications{d}", .{icons.scr_height}) catch "Applications";
    const apps = st.getStr(key) orelse st.getStr("Applications");
    const old_top = d.icon_array[0].?;
    if (apps) |list| if (list.isArray() and list.count() > 0) {
        if (kind == .dock) d.icon_count = 0;
        for (list.items()) |info| {
            if (d.icon_count >= d.maxIcons()) {
                log.info("there are too many icons stored in dock. Ignoring what doesn't fit", .{});
                break;
            }
            const idx: usize = @intCast(d.icon_count);
            const ai = restoreIconState(icons, info, kind, d.icon_count);
            d.icon_array[idx] = ai;
            if (ai) |a| {
                a.dock = d;
                icons.placeOnLevel(a, level(icons, d));
                icons.moveAppIcon(a, d.x_pos + a.xindex * icons.iconSize(), d.y_pos + a.yindex * icons.iconSize());
                icons.setIconMapped(a, !d.collapsed);
                icons.raiseIcon(a);
                // Painted as docked when it is first exposed.
                icons.paintAppIcon(a);
                d.icon_count += 1;
            } else if (d.icon_count == 0 and kind == .dock) d.icon_count += 1;
        }
    };
    if (d.icon_array[0] == null) {
        d.icon_array[0] = old_top;
        icons.placeOnLevel(old_top, level(icons, d));
        icons.moveAppIcon(old_top, d.x_pos, d.y_pos);
    } else if (d.icon_array[0] != old_top) {
        // A restored main tile with a command (Logo.WMDock = WPrefs).
        const top = d.icon_array[0].?;
        top.kind = old_top.kind;
        icons.destroyAppIcon(old_top);
        icons.paintAppIcon(top);
    }
    applyLevel(icons, d);
    return d;
}

/// wClipRestoreState: the Clip's main icon.
pub fn clipRestoreState(icons: *Icons, state: ?*PropList) void {
    const ci = icons.clip_icon orelse return;
    const st = state orelse return;
    if (!st.isDictionary()) return;
    if (st.getStr("Position")) |v| if (v.getString()) |s| if (scan2(s)) |p| {
        var x = p[0];
        var y = p[1];
        if (!onScreen(icons, x, y)) keepInside(icons, &x, &y, icons.iconSize(), icons.iconSize());
        icons.moveAppIcon(ci, x, y);
    };
    if (st.getStr("DropCommand")) |v| if (v.getString()) |s| {
        ci.dnd_command = gpa.dupe(u8, s) catch null;
    };
    if (st.getStr("PasteCommand")) |v| if (v.getString()) |s| {
        ci.paste_command = gpa.dupe(u8, s) catch null;
    };
}

fn str(s: []const u8) !*PropList {
    return PropList.createString(gpa, s);
}

fn putYesNo(dict: *PropList, key: []const u8, v: bool) !void {
    const val = try str(if (v) "Yes" else "No");
    defer val.release();
    try dict.putStr(key, val);
}

fn putString(dict: *PropList, key: []const u8, v: []const u8) !void {
    const val = try str(v);
    defer val.release();
    try dict.putStr(key, val);
}

/// make_icon_state, inserting keys in Window Maker's order so the
/// dictionary writes out identically.
pub fn iconState(icons: *Icons, btn: *AppIcon) !*PropList {
    const node = try PropList.createDictionary(gpa);
    errdefer node.release();
    try putString(node, "Command", btn.command orelse "-");
    const name = try iconyard.escapeWMClass(gpa, btn.wm_instance, btn.wm_class);
    defer if (name) |n| gpa.free(n);
    try putString(node, "Name", name orelse "");
    try putYesNo(node, "AutoLaunch", btn.auto_launch);
    try putYesNo(node, "Lock", btn.lock);
    try putYesNo(node, "Forced", btn.forced_dock);
    try putYesNo(node, "BuggyApplication", btn.buggy_app);
    var buf: [64]u8 = undefined;
    const pos = if (btn == icons.clip_icon)
        try std.fmt.bufPrint(&buf, "{d},{d}", .{ btn.x_pos, btn.y_pos })
    else
        try std.fmt.bufPrint(&buf, "{d},{d}", .{ @as(i16, @truncate(btn.xindex)), @as(i16, @truncate(btn.yindex)) });
    try putString(node, "Position", pos);
    if (btn.dock != icons.dock and (btn.xindex != 0 or btn.yindex != 0))
        try putYesNo(node, "Omnipresent", btn.omnipresent);
    if (btn.dnd_command) |s| try putString(node, "DropCommand", s);
    if (btn.paste_command) |s| try putString(node, "PasteCommand", s);
    return node;
}

/// dockSaveState.
pub fn saveState(icons: *Icons, d: *Dock) !*PropList {
    const list = try PropList.createArray(gpa);
    defer list.release();
    var i: usize = if (d.kind == .dock) 0 else 1;
    while (i < d.maxIcons()) : (i += 1) {
        const btn = d.icon_array[i] orelse continue;
        if (btn.attracted) continue;
        const info = try iconState(icons, btn);
        defer info.release();
        try list.append(info);
    }
    const st = try PropList.createDictionary(gpa);
    errdefer st.release();
    try st.putStr("Applications", list);
    if (d.kind == .dock) {
        var buf: [64]u8 = undefined;
        try st.putStr(try std.fmt.bufPrint(&buf, "Applications{d}", .{icons.scr_height}), list);
        try putString(st, "Position", try std.fmt.bufPrint(&buf, "{d},{d}", .{ d.x_pos, d.y_pos }));
    }
    if (d.kind == .clip or d.kind == .drawer) {
        try putYesNo(st, "Collapsed", d.collapsed);
        try putYesNo(st, "AutoCollapse", d.auto_collapse);
        try putYesNo(st, "AutoAttractIcons", d.attract_icons);
    }
    if (d.kind == .dock or d.kind == .clip) {
        try putYesNo(st, "Lowered", d.lowered);
        try putYesNo(st, "AutoRaiseLower", d.auto_raise_lower);
    }
    return st;
}

/// wDockSaveState: the Dock, with the old Applications<height> lists of
/// other screen sizes carried over.
pub fn dockSaveState(icons: *Icons, old: ?*PropList) !*PropList {
    const st = try saveState(icons, icons.dock.?);
    if (old) |o| if (o.isDictionary()) {
        var it = o.iterator();
        var keys: std.ArrayList(*PropList) = .empty;
        defer keys.deinit(gpa);
        while (it.next()) |e| try keys.append(gpa, e.key);
        // WMGetPLDictionaryKeys lists keys in iteration order.
        for (keys.items) |k| {
            const s = k.getString() orelse continue;
            if (s.len >= 12 and std.ascii.eqlIgnoreCase(s[0..12], "applications") and st.get(k) == null)
                try st.put(k, o.get(k).?);
        }
    };
    return st;
}

// ---- launching ----

/// execCommand: forks and runs the command line in a new session. `drop`
/// replaces ExpandOptions' %d; without it, a command using %d does not
/// run. Its other escapes are not expanded yet.
pub fn execCommand(command: []const u8, drop: ?[]const u8) c.pid_t {
    const line = expandDrop(command, drop) orelse return 0;
    defer gpa.free(line);
    const argv = iconyard.tokenSplit(gpa, line) catch return 0;
    defer iconyard.freeTokens(gpa, argv);
    if (argv.len == 0) return 0;
    var cargs = gpa.alloc(?[*:0]u8, argv.len + 1) catch return 0;
    defer gpa.free(cargs);
    var made: usize = 0;
    defer for (cargs[0..made]) |a| gpa.free(std.mem.span(a.?));
    for (argv, 0..) |a, i| {
        cargs[i] = (gpa.dupeSentinel(u8, a, 0) catch return 0).ptr;
        made += 1;
    }
    cargs[argv.len] = null;
    // Without the signals the event loop blocks, which exec would keep.
    const pid = c.ws_spawn_argv(@ptrCast(cargs.ptr));
    return if (pid < 0) 0 else pid;
}

/// ExpandOptions' %d (after a backslash, % is literal).
fn expandDrop(command: []const u8, drop: ?[]const u8) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = command[i];
        if ((ch == '\\' or ch == '%') and i + 1 < command.len) {
            if (ch == '%' and command[i + 1] == 'd') {
                const d = drop orelse {
                    out.deinit(gpa);
                    return null;
                };
                out.appendSlice(gpa, d) catch return null;
            } else out.appendSlice(gpa, command[i .. i + 2]) catch return null;
            i += 1;
        } else out.append(gpa, ch) catch return null;
    }
    return out.toOwnedSlice(gpa) catch null;
}

test "expandDrop" {
    const t = expandDrop("cat %d \\%d", " \"/a b\"").?;
    defer gpa.free(t);
    try std.testing.expectEqualStrings("cat  \"/a b\" \\%d", t);
    try std.testing.expect(expandDrop("cat %d", null) == null);
}
