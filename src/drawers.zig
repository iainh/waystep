//! Drawers (the drawer parts of dock.c): a row of docked icons that opens
//! sideways from a Dock slot. Adding and removing them, their tile and
//! arrow, sliding icons over to fill gaps, snapping icons into them,
//! moving them along the Dock, and their State entry. A drawer is a
//! docks.Dock of kind .drawer kept in Icons.drawers in creation order.
//!
//! Entry points for other areas: `add` (the Dock menu's "Add a drawer"),
//! `remove` (the drawer menu's "Remove drawer", after the menus area asked
//! "All icons in this drawer will be detached!" when `needsConfirmation`).

const std = @import("std");
const c = @import("c");
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const docks = @import("docks.zig");
const Dock = docks.Dock;
const PropList = @import("wstk").proplist.PropList;
const PixelBuffer = @import("render/buffer.zig").PixelBuffer;
const icon_paint = @import("wm/icon.zig");
const font = @import("wstk").font;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.drawers);

fn size(ic: *const Icons) i32 {
    return ic.iconSize();
}

/// wDrawerIconPaint: the icon on the drawer tile, then the arrow pointing
/// away from the Dock, in the Clip title colour (CClipTitleColor while
/// collapsed).
pub fn paint(ic: *Icons, ai: *AppIcon) void {
    const sz: u32 = @intCast(size(ic));
    const pb = PixelBuffer.createChrome(sz, sz) catch return;
    defer pb.drop();
    var p = ai.icon.p;
    p.image = ai.icon.image;
    p.title = ai.icon.title;
    icon_paint.render(&ic.look, p, pb.canvas()) catch {};
    if (ai.dock) |d| {
        const theme = &ic.server.theme;
        const col = if (d.collapsed) theme.cclip_title_color else theme.clip_title_color;
        const ink: font.Rgb = .{ .r = @intCast(col.red >> 8), .g = @intCast(col.green >> 8), .b = @intCast(col.blue >> 8) };
        // The filled and outlined polygon (10,h-5) (10,h+5) (5,h), the
        // pixels it covers as one antialiased triangle, mirrored on the
        // left.
        const h: f32 = @floatFromInt(@divTrunc(size(ic), 2));
        const right: f32 = if (d.on_right_side) 11 else @as(f32, @floatFromInt(size(ic))) - 11;
        const tip: f32 = if (d.on_right_side) 5 else @as(f32, @floatFromInt(size(ic))) - 5;
        pb.canvas().triangle(.{ .{ right, h - 5 }, .{ right, h + 6 }, .{ tip, h + 0.5 } }, ink);
    }
    pb.present(ai.icon.buf);
}

/// getDrawer: the drawer in Dock slot `y_index`.
pub fn at(ic: *Icons, y_index: i32) ?*Dock {
    const dk = ic.dock orelse return null;
    for (ic.drawers.items) |dr| if (dr.y_pos - dk.y_pos == y_index * size(ic)) return dr;
    return null;
}

/// addADrawer: a new drawer in the first free Dock slot below the Dock's
/// tile, else above it. Returns false when the Dock has no room.
pub fn add(ic: *Icons) bool {
    const dock = ic.dock orelse return false;
    const max: i32 = @intCast(dock.maxIcons());
    if (dock.icon_count + @as(i32, @intCast(ic.drawers.items.len)) >= max) return false;
    var can_be_here = gpa.alloc(bool, @intCast(2 * max - 1)) catch return false;
    defer gpa.free(can_be_here);
    @memset(can_be_here, true);
    for (dock.icon_array) |slot| if (slot) |ai| {
        var y = ai.yindex;
        while (y < ai.yindex + ai.span()) : (y += 1) {
            if (y + max - 1 >= 0 and y + max - 1 < can_be_here.len) can_be_here[@intCast(y + max - 1)] = false;
        }
    };
    // A drawer can be past either end, when the screen was taller.
    for (ic.drawers.items) |dr| {
        const i = @divTrunc(dr.y_pos - dock.y_pos, size(ic)) + max - 1;
        if (i >= 0 and i < can_be_here.len) can_be_here[@intCast(i)] = false;
    }
    var found: ?i32 = null;
    var sig: i32 = 1;
    outer: while (sig > -2) : (sig -= 2) {
        var y: i32 = sig;
        while (sig * y < max) : (y += sig) {
            if (can_be_here[@intCast(y + max - 1)] and docks.onScreen(ic, dock.x_pos, dock.y_pos + y * size(ic))) {
                found = y;
                break :outer;
            }
        }
    }
    const y = found orelse return false;
    const dr = docks.create(ic, .drawer, null) catch return false;
    dr.lowered = dock.lowered;
    const btn = dr.main().?;
    ic.placeOnLevel(btn, ic.server.level(if (dr.lowered) .normal else .dock));
    dr.auto_raise_lower = dock.auto_raise_lower;
    dr.x_pos = dock.x_pos;
    dr.y_pos = dock.y_pos + size(ic) * y;
    btn.xindex = 0;
    btn.yindex = 0;
    ic.moveAppIcon(btn, dr.x_pos, dr.y_pos);
    ic.paintAppIcon(btn);
    return true;
}

/// removeDrawerCallback asks before removing a drawer with more than one
/// icon.
pub fn needsConfirmation(d: *const Dock) bool {
    return d.icon_count > 2;
}

/// drawerDestroy: a lone icon takes the drawer's Dock slot; several are
/// detached and placed like undocked icons.
pub fn remove(ic: *Icons, drawer: *Dock) void {
    ic.dockGoingAway(drawer);
    const main = drawer.main().?;
    purgeInfo(ic, main.wm_instance, main.wm_class);
    if (drawer.icon_count == 2) {
        for (drawer.icon_array[1..]) |slot| if (slot) |ai| {
            const dk = ic.dock.?;
            if (docks.moveIconBetweenDocks(ic, drawer, dk, ai, 0, @divTrunc(drawer.y_pos - dk.y_pos, size(ic)))) {
                ic.moveAppIcon(ai, drawer.x_pos, drawer.y_pos);
                ic.setIconMapped(ai, true);
            } else {
                // The Dock is full, or the icon has no command to dock
                // with: it leaves the drawer as the icons of a bigger one do.
                undock(ic, drawer, ai);
                if (ic.prefs.auto_arrange) ic.arrange(true);
            }
            break;
        };
    } else if (drawer.icon_count > 2) {
        var list: std.ArrayList(*AppIcon) = .empty;
        defer list.deinit(gpa);
        for (drawer.icon_array[1..]) |slot| if (slot) |ai| list.append(gpa, ai) catch {};
        // removeIcons
        for (list.items) |ai| undock(ic, drawer, ai);
        if (ic.prefs.auto_arrange) ic.arrange(true);
    }
    docks.stopTimers(drawer);
    drawer.icon_array[0] = null;
    ic.destroyAppIcon(main);
    for (ic.drawers.items, 0..) |x, i| if (x == drawer) {
        _ = ic.drawers.orderedRemove(i);
        break;
    };
    if (ic.last_dock == drawer) ic.last_dock = null;
    if (ic.attracting_drawer == drawer) ic.attracting_drawer = null;
    if (ic.hover_dock == drawer) ic.hover_dock = null;
    gpa.free(drawer.icon_array);
    gpa.destroy(drawer);
}

/// removeIcons for one icon: detached, and placed like an undocked icon
/// while its application runs.
fn undock(ic: *Icons, drawer: *Dock, ai: *AppIcon) void {
    const keep = ai.running and ai.app != null;
    docks.detach(ic, drawer, ai);
    if (keep) {
        const p = ic.placeIcon();
        ic.moveAppIcon(ai, p.x, p.y);
        ic.setIconMapped(ai, true);
    }
}

/// wDefaultPurgeInfo: forgets the drawer's WindowAttributes entry,
/// saving the domain only when there was one.
fn purgeInfo(ic: *Icons, instance: ?[]const u8, class: ?[]const u8) void {
    const st = ic.server.settings;
    const dict = st.attributes orelse return;
    var buf: [512]u8 = undefined;
    const key = if (instance != null and class != null)
        std.fmt.bufPrint(&buf, "{s}.{s}", .{ instance.?, class.? }) catch return
    else
        instance orelse class orelse return;
    if (dict.getStr(key) == null) return;
    dict.removeStr(key);
    st.writeUserWindowAttributes() catch |e| log.info("could not save WindowAttributes: {s}", .{@errorName(e)});
}

// ---- sliding icons ----

/// wSlideAppicons, without the animation.
fn slide(ic: *Icons, list: []const *AppIcon, to_the_left: bool) void {
    for (list) |ai| {
        ai.xindex += if (to_the_left) -1 else 1;
        ic.moveAppIcon(ai, ai.x_pos + if (to_the_left) -size(ic) else size(ic), ai.y_pos);
    }
}

/// indexOfHole: where the moving icon's ghost is, from the sum of the
/// other icons' indexes.
fn indexOfHole(d: *const Dock, moving: *const AppIcon, redocking: bool) i32 {
    var hole: i32 = if (redocking) @divTrunc((d.icon_count - 1) * d.icon_count, 2) else @divTrunc(d.icon_count * (d.icon_count + 1), 2);
    if (d.on_right_side) hole = -hole;
    for (d.icon_array[1..]) |slot| if (slot) |ai| if (ai != moving) {
        hole -= ai.xindex;
    };
    return hole;
}

/// drawerConsolidateIcons: closes the holes removed icons left.
pub fn consolidate(ic: *Icons, d: *Dock) void {
    var max_remaining: i32 = 0;
    var sum: i32 = 0;
    for (d.icon_array) |slot| if (slot) |ai| {
        const x: i32 = @intCast(@abs(ai.xindex));
        sum += x;
        if (x > max_remaining) max_remaining = x;
    };
    var list: std.ArrayList(*AppIcon) = .empty;
    defer list.deinit(gpa);
    while (sum != @divTrunc(max_remaining * (max_remaining + 1), 2)) {
        var max_deleted = max_remaining - 1;
        while (max_deleted > 0) : (max_deleted -= 1) {
            var found = false;
            for (d.icon_array) |slot| if (slot) |ai| if (@abs(ai.xindex) == max_deleted) {
                found = true;
            };
            if (!found) break;
        }
        if (max_deleted <= 0) return;
        list.clearRetainingCapacity();
        for (d.icon_array) |slot| if (slot) |ai| if (@abs(ai.xindex) > max_deleted) list.append(gpa, ai) catch return;
        slide(ic, list.items, !d.on_right_side);
        max_remaining -= 1;
        sum -= @intCast(list.items.len);
    }
}

/// wDrawerFillTheGap: the icons past the one leaving slide over.
pub fn fillTheGap(ic: *Icons, d: *Dock, ai: *AppIcon, redocking: bool) void {
    const hole = indexOfHole(d, ai, redocking);
    var list: std.ArrayList(*AppIcon) = .empty;
    defer list.deinit(gpa);
    for (d.icon_array) |slot| if (slot) |x| if (x != ai and @abs(x.xindex) > @abs(hole)) list.append(gpa, x) catch {};
    slide(ic, list.items, !d.on_right_side);
}

/// The WM_DRAWER case of wDockSnapIcon: the drawer slot an icon dropped
/// at (ex_x, ex_y) goes in, sliding the icons in between over.
pub fn snap(ic: *Icons, d: *Dock, ai: *AppIcon, ex_x_in: i32, ex_y: i32, redocking: bool) ?[2]i32 {
    var ex_x = ex_x_in;
    if (ex_y != 0 or @as(i32, @intCast(@abs(ex_x))) - d.icon_count > docks.detach_threshold or
        (ex_x < 0 and !d.on_right_side) or (ex_x > 0 and d.on_right_side)) return null;
    if (ex_x == 0) ex_x = if (d.on_right_side) -1 else 1;
    const ax: i32 = @intCast(@abs(ex_x));
    if (redocking) {
        if (ax > d.icon_count - 1) ex_x = @divTrunc(ex_x * (d.icon_count - 1), ax);
    } else if (ax > d.icon_count) ex_x = @divTrunc(ex_x * d.icon_count, ax);
    const hole = indexOfHole(d, ai, redocking);
    var list: std.ArrayList(*AppIcon) = .empty;
    defer list.deinit(gpa);
    for (d.icon_array[1..]) |slot| if (slot) |x| if (x != ai and
        ((ex_x <= x.xindex and x.xindex < hole) or (hole < x.xindex and x.xindex <= ex_x)))
        list.append(gpa, x) catch {};
    slide(ic, list.items, hole < ex_x);
    return .{ ex_x, ex_y };
}

// ---- moving a drawer along the Dock (handleDockMove) ----

/// Motion: the drawer follows the pointer; its shadow shows the Dock slot
/// it would go to.
pub fn moveMotion(ic: *Icons, d: *Dock, ai: *AppIcon, x: i32, y: i32, shad: *[2]i32) void {
    if (ic.dock) |dk| if (docks.snapIcon(ic, dk, ai, x, y, true)) |slot| {
        shad.* = .{ dk.x_pos + slot[0] * size(ic), dk.y_pos + slot[1] * size(ic) };
        ic.moveShadow(shad[0], shad[1]);
    };
    docks.moveDock(ic, d, x, y);
}

/// Release: the drawer goes to its shadow's slot.
pub fn moveRelease(ic: *Icons, d: *Dock, shad: [2]i32) void {
    ic.hideShadow();
    docks.moveDock(ic, d, shad[0], shad[1]);
}

// ---- State ----

fn yes(v: ?*PropList) bool {
    const s = (v orelse return false).getString() orelse return false;
    return std.ascii.eqlIgnoreCase(s, "YES");
}

/// drawerRestoreState.
fn restoreOne(ic: *Icons, state: *PropList) void {
    if (!state.isDictionary()) return;
    const dk = ic.dock orelse return;
    const name = if (state.getStr("Name")) |n| n.getString() else null;
    const d = docks.create(ic, .drawer, name) catch return;
    const main = d.main().?;
    if (state.getStr("DropCommand")) |v| if (v.getString()) |s| {
        main.dnd_command = gpa.dupe(u8, s) catch null;
    };
    if (state.getStr("PasteCommand")) |v| if (v.getString()) |s| {
        main.paste_command = gpa.dupe(u8, s) catch null;
    };
    if (state.getStr("Position")) |v| if (v.getString()) |s| if (docks.scan2(s)) |p| {
        var y_index = @divTrunc(p[1] - dk.y_pos, size(ic));
        if (y_index >= dk.maxIcons()) y_index = @as(i32, @intCast(dk.maxIcons())) - 1;
        docks.moveDock(ic, d, dk.x_pos, dk.y_pos + y_index * size(ic));
    };
    const ds = state.getStr("Dock");
    d.lowered = dk.lowered;
    ic.placeOnLevel(main, ic.server.level(if (d.lowered) .normal else .dock));
    ic.raiseIcon(main);
    d.collapsed = false;
    if (ds) |st| if (st.isDictionary()) {
        d.collapsed = yes(st.getStr("Collapsed"));
        if (yes(st.getStr("AutoCollapse"))) {
            d.auto_collapse = true;
            d.collapsed = true;
        } else d.auto_collapse = false;
    };
    d.auto_raise_lower = dk.auto_raise_lower;
    d.attract_icons = false;
    if (ds) |st| if (st.isDictionary() and yes(st.getStr("AutoAttractIcons"))) {
        d.attract_icons = true;
        ic.attracting_drawer = d;
    };
    if (ds) |st| if (st.isDictionary()) if (st.getStr("Applications")) |apps| if (apps.isArray()) {
        for (apps.items()) |info| {
            if (d.icon_count >= d.maxIcons()) {
                log.info("there are too many icons stored in drawer. Ignoring what doesn't fit", .{});
                break;
            }
            const idx: usize = @intCast(d.icon_count);
            const ai = docks.restoreIconState(ic, info, .drawer, d.icon_count) orelse continue;
            d.icon_array[idx] = ai;
            ai.xindex = if (dk.on_right_side) -@as(i32, @intCast(@abs(ai.xindex))) else @intCast(@abs(ai.xindex));
            ai.dock = d;
            ic.placeOnLevel(ai, ic.server.level(if (d.lowered) .normal else .dock));
            ic.moveAppIcon(ai, d.x_pos + ai.xindex * size(ic), d.y_pos + ai.yindex * size(ic));
            ic.setIconMapped(ai, !d.collapsed);
            ic.raiseIcon(ai);
            ic.paintAppIcon(ai);
            d.icon_count += 1;
        }
    };
    ic.paintAppIcon(main);
}

/// wDrawersRestoreState.
pub fn restoreState(ic: *Icons, session: *PropList) void {
    const all = session.getStr("Drawers") orelse return;
    if (!all.isArray()) return;
    for (all.items()) |st| restoreOne(ic, st);
}

/// wDrawersSaveState's array, in chain order.
pub fn saveState(ic: *Icons, all: *PropList) !void {
    for (ic.drawers.items) |d| {
        const ai = d.main().?;
        const st = try PropList.createDictionary(gpa);
        defer st.release();
        const name = try PropList.createString(gpa, ai.wm_instance orelse "");
        defer name.release();
        try st.putStr("Name", name);
        var buf: [64]u8 = undefined;
        const pos = try PropList.createString(gpa, try std.fmt.bufPrint(&buf, "{d},{d}", .{ ai.x_pos, ai.y_pos }));
        defer pos.release();
        try st.putStr("Position", pos);
        inline for (.{ .{ "dnd_command", "DropCommand" }, .{ "paste_command", "PasteCommand" } }) |kv| {
            if (@field(ai, kv[0])) |s| {
                const v = try PropList.createString(gpa, s);
                defer v.release();
                try st.putStr(kv[1], v);
            }
        }
        const ds = try docks.saveState(ic, d);
        defer ds.release();
        try st.putStr("Dock", ds);
        try all.append(st);
    }
}
