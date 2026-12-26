//! The Dock, Clip, drawer and application icon menus (dockMenuCreate,
//! openDockMenu and their callbacks in dock.c; createApplicationMenu and
//! openApplicationMenu in appicon.c). The menus area draws and tracks
//! them (Menus.context, Menus.openIconMenu); the miniwindow menu is its
//! window menu.

const std = @import("std");
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const Application = icons_mod.Application;
const docks = @import("docks.zig");
const Dock = docks.Dock;
const drawers = @import("drawers.zig");
const dockedapp = @import("dockedapp.zig");
const session = @import("session.zig");
const dialog = @import("ui/dialog.zig");

const log = std.log.scoped(.iconmenus);
const menu = @import("wm/menu.zig");
const Menu = menu.Menu;
const Entry = menu.Entry;

const gpa = @import("alloc.zig").gpa;

/// scr->dock_pos_menu, scr->clip_options, scr->clip_menu,
/// scr->clip_submenu, scr->drawer_menu, the Dock's menu and
/// scr->icon_menu.
pub const State = struct {
    dock_menu: ?*Menu = null,
    dock_pos_menu: ?*Menu = null,
    clip_menu: ?*Menu = null,
    clip_options: ?*Menu = null,
    clip_submenu: ?*Menu = null,
    drawer_menu: ?*Menu = null,
    icon_menu: ?*Menu = null,
};

fn icons() *Icons {
    return icons_mod.the_icons.?;
}

fn ctxOf(ic: *Icons) *menu.Context {
    return ic.server.menus.context();
}

fn ptr(comptime T: type, data: usize) *T {
    return @ptrFromInt(data);
}

/// Destroys the menus; their submenus are shared, so each goes once.
pub fn deinit(ic: *Icons) void {
    const st = &ic.menu_state;
    inline for (.{ "dock_menu", "clip_menu", "drawer_menu", "icon_menu", "dock_pos_menu", "clip_options", "clip_submenu" }) |f| {
        if (@field(st, f)) |m| m.destroy(false);
        @field(st, f) = null;
    }
}

fn check(m: *Menu, text: []const u8, cb: menu.Callback) !*Entry {
    const e = try m.addCallback(text, cb, 0);
    e.indicator = true;
    e.indicator_on = true;
    e.indicator_type = .check;
    return e;
}

/// makeDockPositionMenu.
fn makeDockPositionMenu(ctx: *menu.Context) !*Menu {
    const m = try Menu.create(ctx, null, false);
    inline for (.{ .{ "Normal", posNormal }, .{ "Auto raise & lower", posAutoRaiseLower }, .{ "Keep on Top", posKeepOnTop } }) |x| {
        const e = try m.addCallback(x[0], x[1], 0);
        e.indicator = true;
        e.indicator_type = .diamond;
    }
    try m.realize();
    return m;
}

/// makeClipOptionsMenu.
fn makeClipOptionsMenu(ctx: *menu.Context) !*Menu {
    const m = try Menu.create(ctx, null, false);
    _ = try check(m, "Keep on Top", toggleLoweredCb);
    _ = try check(m, "Collapsed", toggleCollapsedCb);
    _ = try check(m, "Autocollapse", toggleAutoCollapseCb);
    _ = try check(m, "Autoraise", toggleAutoRaiseLowerCb);
    _ = try check(m, "Autoattract Icons", toggleAutoAttractCb);
    try m.realize();
    return m;
}

/// makeWorkspaceMenu.
fn makeWorkspaceMenu(ic: *Icons) !*Menu {
    const m = try Menu.create(ctxOf(ic), null, false);
    _ = try m.addCallback("", switchWSCb, if (ic.clip_icon) |c| @intFromPtr(c) else 0);
    try m.realize();
    return m;
}

/// dockMenuCreate.
fn dockMenuCreate(ic: *Icons, kind: docks.Kind) !*Menu {
    const st = &ic.menu_state;
    const ctx = ctxOf(ic);
    const m = try Menu.create(ctx, null, false);
    if (kind == .dock) {
        const e = try m.addCallback("Dock position", null, 0);
        if (st.dock_pos_menu == null) st.dock_pos_menu = try makeDockPositionMenu(ctx);
        try m.setCascade(e, st.dock_pos_menu.?);
        if (!ic.prefs.no_drawer) _ = try m.addCallback("Add a drawer", addDrawerCb, 0);
    } else {
        const e = try m.addCallback(if (kind == .clip) "Clip Options" else "Drawer options", null, 0);
        if (st.clip_options == null) st.clip_options = try makeClipOptionsMenu(ctx);
        try m.setCascade(e, st.clip_options.?);
        if (kind == .clip) _ = try m.addCallback("Rename Workspace", renameCb, 0);
        _ = try check(m, "Selected", selectCb);
        _ = try m.addCallback("Select All Icons", selectIconsCb, 0);
        _ = try m.addCallback("Keep Icon", keepIconsCb, 0);
        if (kind == .clip) {
            const mv = try m.addCallback("Move Icon To", null, 0);
            st.clip_submenu = try makeWorkspaceMenu(ic);
            try m.setCascade(mv, st.clip_submenu.?);
        }
        _ = try m.addCallback("Remove Icon", removeIconsCb, 0);
        _ = try m.addCallback("Attract Icons", attractIconsCb, 0);
    }
    _ = try m.addCallback("Launch", launchCb, 0);
    _ = try m.addCallback("Unhide Here", unhideHereCb, 0);
    _ = try m.addCallback("Hide", hideCb, 0);
    _ = try m.addCallback("Settings...", settingsCb, 0);
    _ = try m.addCallback("Kill", killCb, 0);
    return m;
}

/// The menu of a dock, made in the order Window Maker makes them (the
/// Dock, the Clip, then drawers), which decides the parent of the shared
/// options submenu.
fn menuFor(ic: *Icons, d: *Dock) ?*Menu {
    const st = &ic.menu_state;
    switch (d.kind) {
        .dock => {
            if (st.dock_menu == null) st.dock_menu = dockMenuCreate(ic, .dock) catch return null;
            return st.dock_menu;
        },
        .clip => {
            if (st.clip_menu == null) {
                st.clip_menu = dockMenuCreate(ic, .clip) catch return null;
                if (ic.drawers.items.len > 0 and st.drawer_menu == null) st.drawer_menu = dockMenuCreate(ic, .drawer) catch null;
            }
            return st.clip_menu;
        },
        .drawer => {
            if (!ic.prefs.no_clip and ic.clips.items.len > 0 and st.clip_menu == null) st.clip_menu = dockMenuCreate(ic, .clip) catch null;
            if (st.drawer_menu == null) st.drawer_menu = dockMenuCreate(ic, .drawer) catch return null;
            return st.drawer_menu;
        },
    }
}

fn setText(e: *Entry, text: []const u8) void {
    if (std.mem.eql(u8, e.text, text)) return;
    e.setText(gpa, text) catch {};
}

fn invalidate(m: *Menu) void {
    m.realized = false;
    m.brother.realized = false;
    m.changed();
    m.brother.changed();
}

fn numberOfSelected(d: *const Dock) usize {
    var n: usize = 0;
    for (d.icon_array[1..]) |slot| if (slot) |ai| {
        if (ai.icon.p.selected) n += 1;
    };
    return n;
}

fn isDrawer(ai: *const AppIcon) bool {
    return ai.kind == .drawer_main;
}

/// updateDockPositionMenu.
fn updateDockPositionMenu(m: *Menu, d: *Dock) void {
    const on = [_]bool{ d.lowered and !d.auto_raise_lower, d.auto_raise_lower, !d.lowered };
    for (on, 0..) |v, i| {
        const e = m.entry(@intCast(i));
        e.indicator_on = v;
        e.data = @intFromPtr(d);
    }
    invalidate(m);
}

/// updateClipOptionsMenu.
fn updateClipOptionsMenu(m: *Menu, d: *Dock) void {
    const on = [_]bool{ !d.lowered, d.collapsed, d.auto_collapse, d.auto_raise_lower, d.attract_icons };
    for (on, 0..) |v, i| {
        const e = m.entry(@intCast(i));
        e.indicator_on = v;
        e.data = @intFromPtr(d);
    }
    m.setEnabled(0, d.kind == .clip);
    m.setEnabled(3, d.lowered and d.kind == .clip);
    invalidate(m);
}

/// updateWorkspaceMenu (the Clip's Move Icon To).
fn updateWorkspaceMenu(ic: *Icons, m: *Menu, ai: *AppIcon) void {
    const wss = &ic.server.workspaces;
    var i: u32 = 0;
    while (i < wss.count()) : (i += 1) {
        const idx: i32 = @intCast(i);
        if (idx < m.count()) {
            setText(m.entry(idx), wss.name(i));
            m.entry(idx).data = @intFromPtr(ai);
        } else {
            _ = m.addCallback(wss.name(i), switchWSCb, @intFromPtr(ai)) catch {};
        }
        m.setEnabled(idx, i != wss.current);
    }
    invalidate(m);
    m.ensureRealized();
}

/// openDockMenu.
pub fn openDockMenu(ic: *Icons, ai: *AppIcon, x_root: i32, y_root: i32, button: u32) void {
    const d = ai.dock orelse return;
    const m = menuFor(ic, d) orelse return;
    const st = &ic.menu_state;
    const data = @intFromPtr(ai);
    const running = ai.running and ai.hasOwner();
    var index: i32 = 0;
    if (d.kind == .dock) {
        if (st.dock_pos_menu) |p| updateDockPositionMenu(p, d);
        if (!ic.prefs.no_drawer) {
            index += 1;
            m.entry(index).data = data;
            m.setEnabled(index, true);
        }
    } else {
        if (st.clip_options) |o| updateClipOptionsMenu(o, d);
        const n_selected = numberOfSelected(d);
        if (d.kind == .clip) {
            index += 1;
            const e = m.entry(index);
            if (ai == ic.clip_icon) {
                e.callback = renameCb;
                e.data = @intFromPtr(d);
                e.indicator = false;
                setText(e, "Rename Workspace");
            } else {
                e.callback = omnipresentCb;
                e.data = data;
                if (n_selected > 0) {
                    e.indicator = false;
                    setText(e, "Toggle Omnipresent");
                } else {
                    e.indicator = true;
                    e.indicator_on = ai.omnipresent;
                    e.indicator_type = .check;
                    setText(e, "Omnipresent");
                }
            }
        }
        // Selected
        index += 1;
        m.entry(index).data = data;
        m.entry(index).indicator_on = ai.icon.p.selected;
        m.setEnabled(index, ai != ic.clip_icon and !isDrawer(ai));
        // Select All Icons
        index += 1;
        m.entry(index).data = data;
        setText(m.entry(index), if (n_selected > 0) "Unselect All Icons" else "Select All Icons");
        m.setEnabled(index, d.icon_count > 1);
        // Keep Icon(s)
        index += 1;
        m.entry(index).data = data;
        setText(m.entry(index), if (n_selected > 1) "Keep Icons" else "Keep Icon");
        m.setEnabled(index, d.icon_count > 1);
        if (d.kind == .clip) {
            index += 1;
            setText(m.entry(index), if (n_selected > 1) "Move Icons To" else "Move Icon To");
            if (st.clip_submenu) |sm| updateWorkspaceMenu(ic, sm, ai);
            m.setEnabled(index, !ai.omnipresent);
        }
        // Remove Icon(s)
        index += 1;
        m.entry(index).data = data;
        setText(m.entry(index), if (n_selected > 1) "Remove Icons" else "Remove Icon");
        m.setEnabled(index, d.icon_count > 1);
        // Attract Icons
        index += 1;
        m.entry(index).data = data;
    }
    const app: ?*Application = if (ai.hasOwner()) ai.app else null;
    const hidden = if (app) |a| a.hidden else false;
    // Launch
    index += 1;
    m.entry(index).data = data;
    m.setEnabled(index, ai.command != null);
    // Unhide Here
    index += 1;
    m.entry(index).data = data;
    setText(m.entry(index), if (hidden) "Unhide Here" else "Bring Here");
    m.setEnabled(index, running);
    // Hide
    index += 1;
    m.entry(index).data = data;
    setText(m.entry(index), if (hidden) "Unhide" else "Hide");
    m.setEnabled(index, running);
    // Settings...
    index += 1;
    m.entry(index).data = data;
    m.setEnabled(index, !ai.editing and !session.flags.no_updates);
    // Kill or Remove drawer
    index += 1;
    const k = m.entry(index);
    k.data = data;
    if (isDrawer(ai)) {
        k.callback = removeDrawerCb;
        setText(k, "Remove drawer");
        m.setEnabled(index, true);
    } else {
        k.callback = killCb;
        setText(k, "Kill");
        m.setEnabled(index, running);
    }
    invalidate(m);
    m.ensureRealized();

    var x: i32 = undefined;
    if (d.kind == .clip or d.kind == .drawer) {
        x = x_root - @divTrunc(m.width, 2) - 1;
        if (x < 0) {
            x = 0;
        } else if (x + m.width > ic.scr_width - 2) {
            x = ic.scr_width - m.width - 4;
        }
    } else {
        x = d.x_pos;
        if (d.on_right_side) x += ic.iconSize() - m.width - 3;
    }
    ic.server.menus.openIconMenu(.{ .menu = m, .x = x, .y = y_root + 2, .button = button });
}

/// openApplicationMenu.
pub fn openApplicationMenu(ic: *Icons, a: *Application, x_root: i32, y_root: i32, button: u32) void {
    const st = &ic.menu_state;
    if (st.icon_menu == null) {
        const m = Menu.create(ctxOf(ic), null, false) catch return;
        inline for (.{ .{ "Unhide Here", appUnhideHereCb }, .{ "Hide", appHideCb }, .{ "Launch", appRelaunchCb }, .{ "Set Icon...", appSetIconCb }, .{ "Kill", appKillCb } }) |x| {
            _ = m.addCallback(x[0], x[1], 0) catch {};
        }
        st.icon_menu = m;
    }
    const m = st.icon_menu.?;
    setText(m.entry(1), if (a.hidden) "Unhide" else "Hide");
    invalidate(m);
    m.ensureRealized();
    var x = x_root - @divTrunc(m.width, 2);
    if (x + m.width > ic.scr_width) x = ic.scr_width - m.width;
    if (x < 0) x = 0;
    for (m.entries()) |e| e.data = @intFromPtr(a);
    ic.server.menus.openIconMenu(.{ .menu = m, .x = x, .y = y_root, .button = button });
}

/// Whether `ai` still exists, for answers that come after it may have
/// gone.
fn alive(ic: *Icons, ai: *AppIcon) bool {
    return std.mem.indexOfScalar(*AppIcon, ic.appicons.items, ai) != null;
}

fn appAlive(ic: *Icons, a: *Application) bool {
    return std.mem.indexOfScalar(*Application, ic.apps.items, a) != null;
}

/// The icon an entry is for, unless it went while the menu was open, as
/// when its application quits or its drawer is removed.
fn iconOf(e: *const Entry) ?*AppIcon {
    if (e.data == 0) return null;
    const ai = ptr(AppIcon, e.data);
    return if (alive(icons(), ai)) ai else null;
}

/// The Dock, Clip or drawer an entry is for, unless it went while the
/// menu was open, as when its workspace is deleted.
fn dockOf(e: *const Entry) ?*Dock {
    if (e.data == 0) return null;
    const d = ptr(Dock, e.data);
    return if (dockAlive(icons(), d)) d else null;
}

// ---- Dock position ----

fn posNormal(m: *Menu, e: *Entry) void {
    setPosition(m, e, .normal);
}
fn posAutoRaiseLower(m: *Menu, e: *Entry) void {
    setPosition(m, e, .auto_raise_lower);
}
fn posKeepOnTop(m: *Menu, e: *Entry) void {
    setPosition(m, e, .keep_on_top);
}

fn setPosition(m: *Menu, e: *Entry, mode: anytype) void {
    if (e.indicator_on) return;
    docks.setPositionMode(icons(), dockOf(e) orelse return, mode);
    e.indicator_on = true;
    invalidate(m);
}

fn addDrawerCb(_: *Menu, _: *Entry) void {
    _ = drawers.add(icons());
}

// ---- Clip and drawer options ----

fn toggleLoweredCb(m: *Menu, e: *Entry) void {
    const d = dockOf(e) orelse return;
    docks.toggleLowered(icons(), d);
    e.indicator_on = !d.lowered;
    invalidate(m);
}

fn toggleCollapsedCb(m: *Menu, e: *Entry) void {
    const d = dockOf(e) orelse return;
    docks.toggleCollapsed(icons(), d);
    e.indicator_on = d.collapsed;
    invalidate(m);
}

fn toggleAutoCollapseCb(m: *Menu, e: *Entry) void {
    const d = dockOf(e) orelse return;
    d.auto_collapse = !d.auto_collapse;
    e.indicator_on = d.auto_collapse;
    invalidate(m);
}

/// toggleAutoRaiseLower.
fn toggleAutoRaiseLower(ic: *Icons, d: *Dock) void {
    d.auto_raise_lower = !d.auto_raise_lower;
    if (d.kind == .dock) for (ic.drawers.items) |dr| toggleAutoRaiseLower(ic, dr);
}

fn toggleAutoRaiseLowerCb(m: *Menu, e: *Entry) void {
    const d = dockOf(e) orelse return;
    toggleAutoRaiseLower(icons(), d);
    e.indicator_on = d.auto_raise_lower;
    invalidate(m);
}

fn toggleAutoAttractCb(m: *Menu, e: *Entry) void {
    const ic = icons();
    const d = dockOf(e) orelse return;
    d.attract_icons = !d.attract_icons;
    e.indicator_on = d.attract_icons;
    invalidate(m);
    if (!d.attract_icons) return;
    if (d.kind == .drawer) {
        // Only one dock attracts icons.
        if (!ic.prefs.no_clip) for (ic.clips.items) |cl| {
            cl.attract_icons = false;
        };
        if (ic.attracting_drawer) |old| old.attract_icons = false;
        ic.attracting_drawer = d;
    } else if (ic.attracting_drawer) |old| {
        old.attract_icons = false;
        ic.attracting_drawer = null;
    }
}

// ---- Clip and drawer icons ----

fn renameCb(_: *Menu, _: *Entry) void {
    const ic = icons();
    const s = ic.server;
    const ws = s.workspaces.current;
    var buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "Type the name for workspace {d}:", .{ws + 1}) catch return;
    s.ui.inputDialog("Rename Workspace", msg, s.workspaces.name(ws), onRename, @ptrFromInt(ws + 1));
}

fn onRename(ctx: ?*anyopaque, a: dialog.Answer) void {
    if (a.result != .default) return;
    const text = a.text orelse return;
    const ws: u32 = @intCast(@intFromPtr(ctx) - 1);
    icons().server.workspaces.rename(ws, text);
}

/// getSelected, or the clicked icon when none is.
fn selectedOr(ic: *Icons, d: *Dock, clicked: ?*AppIcon) std.ArrayList(*AppIcon) {
    _ = ic;
    var list: std.ArrayList(*AppIcon) = .empty;
    for (d.icon_array[1..]) |slot| if (slot) |ai| if (ai.icon.p.selected) list.append(gpa, ai) catch {};
    if (list.items.len == 0) if (clicked) |c| list.append(gpa, c) catch {};
    return list;
}

/// wIconSelect.
fn toggleSelected(ic: *Icons, ai: *AppIcon) void {
    ai.icon.p.selected = !ai.icon.p.selected;
    ic.paintAppIcon(ai);
}

fn omnipresentCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const clicked = iconOf(e) orelse return;
    const d = clicked.dock orelse return;
    var list = selectedOr(ic, d, clicked);
    defer list.deinit(gpa);
    for (list.items) |ai| {
        ic.makeOmnipresent(ai, !ai.omnipresent);
        if (ai.icon.p.selected) toggleSelected(ic, ai);
    }
}

fn selectCb(m: *Menu, e: *Entry) void {
    toggleSelected(icons(), iconOf(e) orelse return);
    invalidate(m);
}

fn selectIconsCb(m: *Menu, e: *Entry) void {
    const ic = icons();
    const d = (iconOf(e) orelse return).dock orelse return;
    const any = numberOfSelected(d) > 0;
    for (d.icon_array[1..]) |slot| if (slot) |ai| {
        if (ai.icon.p.selected == any) toggleSelected(ic, ai);
    };
    invalidate(m);
}

fn keepIconsCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const clicked = iconOf(e) orelse return;
    const d = clicked.dock orelse return;
    if (numberOfSelected(d) == 0 and clicked != ic.clip_icon and clicked.command == null) {
        if (clicked.editing) return;
        clicked.editing = true;
        ic.server.ui.inputDialog("Keep Icon", "Type the command used to launch the application", "", onKeepCommand, clicked);
        return;
    }
    keepIcons(ic, d, if (clicked != ic.clip_icon) clicked else null);
}

fn onKeepCommand(ctx: ?*anyopaque, a: dialog.Answer) void {
    const ic = icons();
    const clicked: *AppIcon = @ptrCast(@alignCast(ctx.?));
    if (!alive(ic, clicked)) return;
    clicked.editing = false;
    if (a.result != .default) return;
    const text = a.text orelse "";
    if (text.len > 0 and !std.mem.eql(u8, text, "-")) clicked.command = gpa.dupe(u8, text) catch null;
    const d = clicked.dock orelse return;
    keepIcons(ic, d, clicked);
}

fn keepIcons(ic: *Icons, d: *Dock, clicked: ?*AppIcon) void {
    var list = selectedOr(ic, d, clicked);
    defer list.deinit(gpa);
    for (list.items) |ai| {
        if (ai.icon.p.selected) toggleSelected(ic, ai);
        if (ai.attracted and ai.command != null) {
            ai.attracted = false;
            if (ai.icon.p.shadowed) {
                ai.icon.p.shadowed = false;
                ic.paintAppIcon(ai);
            }
        }
        ic.saveAppIcon(ai);
    }
}

/// switchWSCommand: Move Icon To.
fn switchWSCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const wss = &ic.server.workspaces;
    if (e.order == wss.current) return;
    const icon = iconOf(e) orelse return;
    const src = icon.dock orelse return;
    if (e.order < 0 or e.order >= ic.clips.items.len) return;
    const dest = ic.clips.items[@intCast(e.order)];
    var list: std.ArrayList(*AppIcon) = .empty;
    defer list.deinit(gpa);
    for (src.icon_array[1..]) |slot| if (slot) |ai| if (ai.icon.p.selected) list.append(gpa, ai) catch {};
    if (list.items.len == 0 and icon != ic.clip_icon) list.append(gpa, icon) catch {};
    for (list.items) |ai| {
        const slot = docks.findFreeSlot(ic, dest) orelse continue;
        _ = docks.moveIconBetweenDocks(ic, src, dest, ai, slot[0], slot[1]);
        ic.setIconMapped(ai, false);
    }
}

/// removeIcons.
fn removeIcons(ic: *Icons, d: *Dock, list: []const *AppIcon) void {
    for (list) |ai| {
        const keep = ai.running and ai.app != null;
        docks.detach(ic, d, ai);
        if (keep) {
            const p = ic.placeIcon();
            ic.moveAppIcon(ai, p.x, p.y);
            if (!d.mapped or d.collapsed) ic.setIconMapped(ai, true);
        }
    }
    if (ic.prefs.auto_arrange) ic.arrange(true);
    if (d.kind == .drawer) drawers.consolidate(ic, d);
}

fn removeIconsCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const clicked = iconOf(e) orelse return;
    const d = clicked.dock orelse return;
    if (numberOfSelected(d) > 0) {
        ic.server.ui.messageDialog(if (d.kind == .clip) "Workspace Clip" else "Drawer", "All selected icons will be removed!", "OK", "Cancel", null, onRemoveSelected, d);
        return;
    }
    if (clicked.xindex == 0 and clicked.yindex == 0) return;
    removeIcons(ic, d, &.{clicked});
}

fn onRemoveSelected(ctx: ?*anyopaque, a: dialog.Answer) void {
    if (a.result != .default) return;
    const ic = icons();
    const d: *Dock = @ptrCast(@alignCast(ctx.?));
    if (!dockAlive(ic, d)) return;
    var list = selectedOr(ic, d, null);
    defer list.deinit(gpa);
    removeIcons(ic, d, list.items);
}

fn dockAlive(ic: *Icons, d: *Dock) bool {
    if (ic.dock == d) return true;
    for (ic.clips.items) |x| if (x == d) return true;
    for (ic.drawers.items) |x| if (x == d) return true;
    return false;
}

fn attractIconsCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const clip = (iconOf(e) orelse return).dock orelse return;
    const list = gpa.dupe(*AppIcon, ic.app_icon_list.items) catch return;
    defer gpa.free(list);
    for (list) |ai| {
        if (ai.docked) continue;
        const slot = docks.findFreeSlot(ic, clip) orelse continue;
        ic.moveAppIcon(ai, clip.x_pos + slot[0] * ic.iconSize(), clip.y_pos + slot[1] * ic.iconSize());
        ai.attracted = true;
        var update = false;
        if (!ai.icon.p.shadowed) {
            ai.icon.p.shadowed = true;
            update = true;
        }
        _ = docks.attachIcon(ic, clip, ai, slot[0], slot[1], update);
        if (clip.collapsed or !clip.mapped) ic.setIconMapped(ai, false);
    }
}

// ---- every dock icon ----

fn launchCb(_: *Menu, e: *Entry) void {
    icons().launch(iconOf(e) orelse return, false);
}

fn unhideHereCb(_: *Menu, e: *Entry) void {
    const a = (iconOf(e) orelse return).app orelse return;
    icons().unhideApplication(a, false, true);
}

fn hideCb(_: *Menu, e: *Entry) void {
    const a = (iconOf(e) orelse return).app orelse return;
    hideOrUnhide(a);
}

fn hideOrUnhide(a: *Application) void {
    const ic = icons();
    if (a.hidden) {
        ic.server.workspaces.switchTo(@intCast(a.last_workspace));
        ic.unhideApplication(a, false, false);
    } else ic.hideApplication(a);
}

fn settingsCb(_: *Menu, e: *Entry) void {
    const ai = iconOf(e) orelse return;
    if (ai.editing) return;
    dockedapp.show(icons(), ai);
}

/// The \" will be forcibly closed\" question for `name`.
fn confirmKill(ic: *Icons, name: []const u8, cb: dialog.Callback, ctx: ?*anyopaque) void {
    if (ic.server.ui.prefs.dont_confirm_kill) return cb(ctx, .{ .result = .default });
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s} will be forcibly closed.\nAny unsaved changes will be lost.\nPlease confirm.", .{name}) catch return;
    ic.server.ui.messageDialog("Kill Application", msg, "Yes", "No", null, cb, ctx);
}

/// wClientKill for every window of the application.
fn killApplication(ic: *Icons, a: *Application) void {
    const c = @import("c");
    // A dock item has its own application, with no ordinary windows.
    if (a.dock_item) |d| return d.kill();
    // X kills only queue requests. A Wayland disconnect synchronously
    // destroys every view of that client and may free `a` too.
    var clients: std.ArrayList(*c.struct_wl_client) = .empty;
    defer clients.deinit(gpa);
    for (ic.server.views.items) |v| {
        if (v.iconic.app != a) continue;
        switch (v.shell) {
            .xwayland => |xv| xv.kill(),
            .xdg => |t| {
                const client = c.wl_resource_get_client(t.resource) orelse continue;
                if (std.mem.indexOfScalar(*c.struct_wl_client, clients.items, client) == null)
                    clients.append(gpa, client) catch return;
            },
        }
    }
    if (a.dockapp) |d| d.kill();
    for (clients.items) |client| c.wl_client_destroy(client);
}

fn killCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const ai = iconOf(e) orelse return;
    ai.editing = true;
    // basename(command), then its first word.
    const cmd = ai.command orelse "";
    const base = std.fs.path.basename(cmd);
    const first = if (std.mem.indexOfAny(u8, base, " \t")) |i| base[0..i] else base;
    confirmKill(ic, first, onKillDocked, ai);
}

fn onKillDocked(ctx: ?*anyopaque, a: dialog.Answer) void {
    const ic = icons();
    const ai: *AppIcon = @ptrCast(@alignCast(ctx.?));
    if (!alive(ic, ai)) return;
    ai.editing = false;
    if (a.result != .default) return;
    if (ai.hasOwner()) if (ai.app) |app| killApplication(ic, app);
}

fn removeDrawerCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const d = (iconOf(e) orelse return).dock orelse return;
    if (drawers.needsConfirmation(d)) {
        ic.server.ui.messageDialog("Drawer", "All icons in this drawer will be detached!", "OK", "Cancel", null, onRemoveDrawer, d);
        return;
    }
    drawers.remove(ic, d);
}

fn onRemoveDrawer(ctx: ?*anyopaque, a: dialog.Answer) void {
    if (a.result != .default) return;
    const ic = icons();
    const d: *Dock = @ptrCast(@alignCast(ctx.?));
    if (dockAlive(ic, d) and d.kind == .drawer) drawers.remove(ic, d);
}

// ---- application icons ----

fn appOf(e: *Entry) ?*Application {
    const a = ptr(Application, e.data);
    return if (appAlive(icons(), a)) a else null;
}

fn appUnhideHereCb(_: *Menu, e: *Entry) void {
    const a = appOf(e) orelse return;
    icons().unhideApplication(a, false, true);
}

fn appHideCb(_: *Menu, e: *Entry) void {
    hideOrUnhide(appOf(e) orelse return);
}

fn appRelaunchCb(_: *Menu, e: *Entry) void {
    icons().relaunch(appOf(e) orelse return);
}

/// setIconCallback, with the desktop's file chooser for the icon chooser.
fn appSetIconCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const a = appOf(e) orelse return;
    const ai = a.app_icon orelse return;
    if (ai.editing) return;
    ai.editing = true;
    _ = dockedapp.browse(ic, onIconChosen, ai) catch {
        ai.editing = false;
    };
}

fn onIconChosen(ctx: ?*anyopaque, path: ?[]const u8) void {
    const ic = icons();
    const ai: *AppIcon = @ptrCast(@alignCast(ctx.?));
    if (!alive(ic, ai)) return;
    ai.editing = false;
    const file = path orelse return;
    if (!ic.changeImageFile(ai, file)) {
        ic.server.ui.messageDialog("Error", "Could not open specified icon file", "OK", null, null, ignoreAnswer, null);
        return;
    }
    ic.server.settings.changeIcon(ai.wm_instance, ai.wm_class, file) catch |e|
        log.err("cannot save the icon setting: {t}", .{e});
    ic.paintAppIcon(ai);
}

fn ignoreAnswer(_: ?*anyopaque, _: dialog.Answer) void {}

fn appKillCb(_: *Menu, e: *Entry) void {
    const ic = icons();
    const a = appOf(e) orelse return;
    const inst: []const u8 = if (a.app_icon) |ai| (ai.wm_instance orelse "") else "";
    confirmKill(ic, std.fs.path.basename(inst), onKillApp, a);
}

fn onKillApp(ctx: ?*anyopaque, ans: dialog.Answer) void {
    const ic = icons();
    const a: *Application = @ptrCast(@alignCast(ctx.?));
    if (ans.result != .default or !appAlive(ic, a)) return;
    killApplication(ic, a);
}
