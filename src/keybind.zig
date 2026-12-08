//! Window Maker's key bindings: the WKBD actions of keybind.h, bound by the
//! *Key options of the WindowMaker domain, and handleKeyPress (event.c)
//! running them.
//!
//! X delivers a bound key to Window Maker through key grabs on the root
//! window and on the frame of every window without NoKeyBindings; other
//! keys go to the focused client. Here every key comes to the compositor
//! first: a bound key runs its action and neither its press nor its
//! release reaches the client.
//!
//! A binding matches a key when the key produces the binding's keysym on
//! any level (XKeysymToKeycode) and the modifiers held, without Lock and
//! NumLock, are exactly the binding's. The first action in WKBD order wins.
//! Actions owned by other modules go through hooks.zig.

const std = @import("std");
const c = @import("c");
const config = @import("config/defaults.zig");
const Mod = config.Mod;
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const view_mod = @import("view.zig");
const View = view_mod.View;
const hooks = @import("hooks.zig");

const log = std.log.scoped(.keybind);

/// w_global.shortcut.modifiers_mask: CapsLock and NumLock (Mod2 in the
/// default keymap) are ignored.
pub const modifiers_mask: u32 = 0xff & ~(Mod.lock | Mod.mod2);

/// The WKBD actions, in keybind.h's order, with their options.
pub const Action = enum {
    root_menu,
    window_menu,
    window_list,
    miniaturize,
    minimize_all,
    hide,
    hide_others,
    maximize,
    vmaximize,
    hmaximize,
    lhmaximize,
    rhmaximize,
    thmaximize,
    bhmaximize,
    ltcmaximize,
    rtcmaximize,
    lbcmaximize,
    rbcmaximize,
    maximus,
    select,
    keep_on_top,
    keep_at_bottom,
    omnipresent,
    raise,
    lower,
    raise_lower,
    move_resize,
    shade,
    workspace_map,
    focus_next,
    focus_prev,
    group_next,
    group_prev,
    central,
    close,
    dock_raise_lower,
    clip_raise_lower,
    workspace1,
    workspace2,
    workspace3,
    workspace4,
    workspace5,
    workspace6,
    workspace7,
    workspace8,
    workspace9,
    workspace10,
    next_workspace,
    prev_workspace,
    last_workspace,
    next_ws_layer,
    prev_ws_layer,
    move_workspace1,
    move_workspace2,
    move_workspace3,
    move_workspace4,
    move_workspace5,
    move_workspace6,
    move_workspace7,
    move_workspace8,
    move_workspace9,
    move_workspace10,
    move_next_workspace,
    move_prev_workspace,
    move_last_workspace,
    move_next_ws_layer,
    move_prev_ws_layer,
    window1,
    window2,
    window3,
    window4,
    window5,
    window6,
    window7,
    window8,
    window9,
    window10,
    move_12_to_6_head,
    move_6_to_12_head,
    relaunch,
    switch_screen,
    run,
    exit,
    print_screen,
    print_window,
    print_partial,

    /// The WindowMaker option that binds it.
    pub fn option(a: Action) []const u8 {
        return option_names[@intFromEnum(a)];
    }
};

const option_names = [_][]const u8{
    "RootMenuKey",           "WindowMenuKey",          "WindowListKey",          "MiniaturizeKey",
    "MinimizeAllKey",        "HideKey",                "HideOthersKey",          "MaximizeKey",
    "VMaximizeKey",          "HMaximizeKey",           "LHMaximizeKey",          "RHMaximizeKey",
    "THMaximizeKey",         "BHMaximizeKey",          "TLCMaximizeKey",         "TRCMaximizeKey",
    "BLCMaximizeKey",        "BRCMaximizeKey",         "MaximusKey",             "SelectKey",
    "KeepOnTopKey",          "KeepAtBottomKey",        "OmnipresentKey",         "RaiseKey",
    "LowerKey",              "RaiseLowerKey",          "MoveResizeKey",          "ShadeKey",
    "WorkspaceMapKey",       "FocusNextKey",           "FocusPrevKey",           "GroupNextKey",
    "GroupPrevKey",          "CenterKey",              "CloseKey",               "DockRaiseLowerKey",
    "ClipRaiseLowerKey",     "Workspace1Key",          "Workspace2Key",          "Workspace3Key",
    "Workspace4Key",         "Workspace5Key",          "Workspace6Key",          "Workspace7Key",
    "Workspace8Key",         "Workspace9Key",          "Workspace10Key",         "NextWorkspaceKey",
    "PrevWorkspaceKey",      "LastWorkspaceKey",       "NextWorkspaceLayerKey",  "PrevWorkspaceLayerKey",
    "MoveToWorkspace1Key",   "MoveToWorkspace2Key",    "MoveToWorkspace3Key",    "MoveToWorkspace4Key",
    "MoveToWorkspace5Key",   "MoveToWorkspace6Key",    "MoveToWorkspace7Key",    "MoveToWorkspace8Key",
    "MoveToWorkspace9Key",   "MoveToWorkspace10Key",   "MoveToNextWorkspaceKey", "MoveToPrevWorkspaceKey",
    "MoveToLastWorkspaceKey", "MoveToNextWorkspaceLayerKey", "MoveToPrevWorkspaceLayerKey", "WindowShortcut1Key",
    "WindowShortcut2Key",    "WindowShortcut3Key",     "WindowShortcut4Key",     "WindowShortcut5Key",
    "WindowShortcut6Key",    "WindowShortcut7Key",     "WindowShortcut8Key",     "WindowShortcut9Key",
    "WindowShortcut10Key",   "MoveTo12to6Head",        "MoveTo6to12Head",        "WindowRelaunchKey",
    "ScreenSwitchKey",       "RunKey",                 "ExitKey",                "ScreenCaptureKey",
    "WindowCaptureKey",      "PartialCaptureKey",
};

comptime {
    std.debug.assert(option_names.len == std.enums.values(Action).len);
}

/// What the last key did, for the control socket's reply.
pub const Outcome = enum {
    none,
    ran,
    unbound,
    bindings_off,

    pub fn reply(o: Outcome) []const u8 {
        return switch (o) {
            .ran => "ok",
            .none, .unbound => "ok: not bound",
            .bindings_off => "ok: key bindings are off for the focused window",
        };
    }
};

/// Per-server key binding state.
pub const State = struct {
    /// Keys (evdev codes) whose press ran a binding: their release is
    /// kept from the client too.
    consumed: std.StaticBitSet(1024) = .empty,
    outcome: Outcome = .none,
};

/// The binding a key with these modifiers triggers, if any.
pub fn lookup(d: *const config.Defaults, keymap: *c.struct_xkb_keymap, keycode: u32, mods: u32) ?Action {
    inline for (comptime std.enums.values(Action)) |a| {
        const sc = d.keybind(comptime a.option());
        if (sc.keysym != 0 and sc.modifiers == mods and produces(keymap, keycode, sc.keysym)) return a;
    }
    return null;
}

/// Whether the key (an xkb keycode) produces `sym` on any level of the
/// first group.
pub fn produces(keymap: *c.struct_xkb_keymap, keycode: u32, sym: u32) bool {
    const levels = c.xkb_keymap_num_levels_for_key(keymap, keycode, 0);
    var l: u32 = 0;
    while (l < levels) : (l += 1) {
        var syms: [*c]const c.xkb_keysym_t = null;
        const n = c.xkb_keymap_key_get_syms_by_level(keymap, keycode, 0, l, &syms);
        if (n < 1) continue;
        for (syms[0..@intCast(n)]) |x| if (x == sym) return true;
    }
    return false;
}

/// handleKeyPress for a key event of `kb`. Returns true when the event
/// belongs to the window manager and must not reach the client.
pub fn handleKey(s: *Server, kb: *c.struct_wlr_keyboard, ev: *const c.struct_wlr_keyboard_key_event) bool {
    const st = &s.keys;
    const code = ev.keycode;
    if (code >= 1024) return false;
    if (ev.state == c.WL_KEYBOARD_KEY_STATE_RELEASED) {
        if (!st.consumed.isSet(code)) return false;
        st.consumed.unset(code);
        return true;
    }
    if (s.focused) |v| if (v.attributes.contains(.no_bind_keys)) {
        st.outcome = .bindings_off;
        return false;
    };
    const keymap = kb.keymap orelse return false;
    const mods = (c.wlr_keyboard_get_modifiers(kb) | s.ipc_mods) & modifiers_mask;
    const action = lookup(&s.settings.defaults, keymap, code + 8, mods) orelse {
        // A root menu entry's shortcut, else the key goes to the client.
        if (!hooks.rootMenuPerformShortcut(s, code + 8, mods)) {
            st.outcome = .unbound;
            return false;
        }
        st.outcome = .ran;
        st.consumed.set(code);
        return true;
    };
    st.outcome = .ran;
    st.consumed.set(code);
    dispatch(s, action);
    return true;
}

/// ISMAPPED && ISFOCUSED: the focused window, when it is shown.
fn focusedMapped(s: *Server) ?*View {
    const v = s.focused orelse return null;
    if (!v.focused or v.hidden or !(v.mapped or v.shaded)) return null;
    return v;
}

fn headCenter(s: *Server) [2]i32 {
    const a = s.usableArea();
    return .{ a.x1 + @divTrunc(a.x2 - a.x1, 2), a.y1 + @divTrunc(a.y2 - a.y1, 2) };
}

/// Runs one action, as handleKeyPress's switch does.
pub fn dispatch(s: *Server, action: Action) void {
    const d = &s.settings.defaults;
    const wwin = s.focused;
    const fw = focusedMapped(s);
    log.debug("{t}", .{action});
    switch (action) {
        .root_menu => {
            const p = headCenter(s);
            hooks.openRootMenu(s, p[0], p[1]);
        },
        .window_list => {
            const p = headCenter(s);
            hooks.openSwitchMenu(s, p[0], p[1]);
        },
        .window_menu => if (fw) |v| hooks.openWindowMenu(v, v.frame_x, v.frame_y + v.frame.top_width),
        .minimize_all => {
            hooks.closeWindowMenu(s);
            hooks.hideAll(s);
        },
        .miniaturize => if (fw) |v| if (!v.attributes.contains(.no_miniaturizable)) {
            hooks.closeWindowMenu(s);
            v.iconify();
        },
        .hide => if (fw) |v| {
            hooks.closeWindowMenu(s);
            if (!v.attributes.contains(.no_appicon)) hooks.hideApplication(v);
        },
        .hide_others => if (fw) |v| {
            hooks.closeWindowMenu(s);
            hooks.hideOtherApplications(v);
        },
        .maximize, .vmaximize, .maximus, .keep_on_top, .keep_at_bottom, .move_resize, .select => windowAction(s, fw, action, false),
        .hmaximize, .central, .lhmaximize, .rhmaximize, .thmaximize, .bhmaximize, .ltcmaximize, .rtcmaximize, .lbcmaximize, .rbcmaximize => windowAction(s, fw, action, true),
        .omnipresent => if (fw) |v| {
            hooks.closeWindowMenu(s);
            v.omnipresent = !v.omnipresent;
        },
        .raise => if (fw) |v| {
            hooks.closeWindowMenu(s);
            v.raise();
        },
        .lower => if (fw) |v| {
            hooks.closeWindowMenu(s);
            v.lower();
        },
        // The window under the pointer, not the focused one.
        .raise_lower => if (windowUnderPointer(s)) |v| raiseLower(s, v),
        .shade => if (fw) |v| if (v.frame.decorations.titlebar) {
            if (v.shaded) v.unshade() else v.shade();
        },
        .close => if (fw) |v| {
            hooks.closeWindowMenu(s);
            v.close();
        },
        .workspace_map => if (d.boolean("EnableWorkspacePager")) hooks.startWorkspaceMap(s),
        .focus_next => hooks.startWindozeCycle(s, wwin, true, false),
        .focus_prev => hooks.startWindozeCycle(s, wwin, false, false),
        .group_next => hooks.startWindozeCycle(s, wwin, true, true),
        .group_prev => hooks.startWindozeCycle(s, wwin, false, true),
        .workspace1, .workspace2, .workspace3, .workspace4, .workspace5, .workspace6, .workspace7, .workspace8, .workspace9, .workspace10 => {
            const i = layerBase(s) + @as(i32, @intFromEnum(action) - @intFromEnum(Action.workspace1));
            if (d.boolean("AdvanceToNewWorkspace") or i < hooks.workspaceCount(s)) hooks.workspaceChange(s, i);
        },
        .next_workspace => hooks.workspaceRelativeChange(s, 1),
        .prev_workspace => hooks.workspaceRelativeChange(s, -1),
        .last_workspace => hooks.workspaceChange(s, hooks.lastWorkspace(s)),
        .next_ws_layer, .prev_ws_layer => if (layerTarget(s, action == .next_ws_layer)) |i| hooks.workspaceChange(s, i),
        .move_workspace1, .move_workspace2, .move_workspace3, .move_workspace4, .move_workspace5, .move_workspace6, .move_workspace7, .move_workspace8, .move_workspace9, .move_workspace10 => {
            const i = layerBase(s) + @as(i32, @intFromEnum(action) - @intFromEnum(Action.move_workspace1));
            if (wwin) |v| if (d.boolean("AdvanceToNewWorkspace") or i < hooks.workspaceCount(s)) hooks.windowChangeWorkspace(v, i);
        },
        .move_next_workspace => if (wwin) |v| hooks.windowChangeWorkspaceRelative(v, 1),
        .move_prev_workspace => if (wwin) |v| hooks.windowChangeWorkspaceRelative(v, -1),
        .move_last_workspace => if (wwin) |v| hooks.windowChangeWorkspace(v, hooks.lastWorkspace(s)),
        .move_next_ws_layer, .move_prev_ws_layer => if (wwin) |v| if (layerTarget(s, action == .move_next_ws_layer)) |i| hooks.windowChangeWorkspace(v, i),
        .window1, .window2, .window3, .window4, .window5, .window6, .window7, .window8, .window9, .window10 => hooks.windowShortcut(s, @intFromEnum(action) - @intFromEnum(Action.window1)),
        .move_12_to_6_head => if (wwin) |v| hooks.moveBetweenHeads(v, 0),
        .move_6_to_12_head => if (wwin) |v| hooks.moveBetweenHeads(v, 1),
        .relaunch => if (fw) |v| hooks.relaunchWindow(v),
        // One screen: there is no other to switch to.
        .switch_screen => {},
        .run => hooks.runDialog(s),
        .exit => hooks.exitCommand(s),
        .print_screen => hooks.screenCapture(s, .screen),
        .print_window => hooks.screenCapture(s, .window),
        .print_partial => hooks.screenCapture(s, .partial),
        .clip_raise_lower => if (!d.flags.noclip) hooks.clipRaiseLower(s),
        .dock_raise_lower => if (!d.flags.nodock) hooks.dockRaiseLower(s),
    }
}

/// The first workspace of the current row of ten.
fn layerBase(s: *Server) i32 {
    return @divTrunc(hooks.currentWorkspace(s), 10) * 10;
}

/// The same column in the next or previous row of ten, if it exists.
fn layerTarget(s: *Server, next: bool) ?i32 {
    const cur = hooks.currentWorkspace(s);
    const row = @divTrunc(cur, 10);
    const column = @rem(cur, 10);
    if (next) {
        if ((row + 1) * 10 < hooks.workspaceCount(s)) return column + (row + 1) * 10;
    } else if (row > 0) return column + (row - 1) * 10;
    return null;
}

/// The window actions move/resize owns (Interact.windowAction), with
/// movePointerToWindowCenter after the keys that move the pointer.
fn windowAction(s: *Server, fw: ?*View, action: Action, warp: bool) void {
    const v = fw orelse return;
    hooks.closeWindowMenu(s);
    _ = s.interact.windowAction(@tagName(action), v);
    if (warp and s.settings.defaults.boolean("PointerWithHalfMaxWindows")) {
        c.wlr_cursor_warp_closest(s.cursor, null, @floatFromInt(v.frame_x + @divTrunc(v.client_w, 2)), @floatFromInt(v.frame_y + @divTrunc(v.client_h, 2)));
        s.processMotion(0);
    }
}

/// windowUnderPointer.
fn windowUnderPointer(s: *Server) ?*View {
    const hit = s.hitTest(s.cursor.x, s.cursor.y);
    const tag = hit.tag orelse return null;
    return View.fromFrame(tag.frame);
}

/// The frame's position in the stack: its level, then its place there.
fn stackPos(v: *const View) struct { u8, usize } {
    var i: usize = 0;
    const head = &v.tree.node.parent.*.children;
    var link = head.next;
    while (link != head) : (link = link.*.next) {
        if (link == &v.tree.node.link) break;
        i += 1;
    }
    return .{ @intFromEnum(v.level), i };
}

fn above(a: *const View, b: *const View) bool {
    const pa = stackPos(a);
    const pb = stackPos(b);
    return pa[0] > pb[0] or (pa[0] == pb[0] and pa[1] > pb[1]);
}

/// wRaiseLowerFrame: lowers a window that is on top of its level or that
/// no mapped window above it overlaps (wWindowObscuresWindow), else raises
/// it.
fn raiseLower(s: *Server, v: *View) void {
    var top_of_level = true;
    var obscured = false;
    for (s.views.items) |o| {
        if (o == v or !above(o, v)) continue;
        if (o.level == v.level) top_of_level = false;
        if (o.mapped and obscures(o, v)) obscured = true;
    }
    if (!top_of_level and obscured) v.raise() else v.lower();
}

fn obscures(w: *const View, o: *const View) bool {
    return !(w.frame_x + w.frame.width < o.frame_x or w.frame_y + w.frame.height < o.frame_y or
        w.frame_x > o.frame_x + o.frame.width or w.frame_y > o.frame_y + o.frame.height);
}
