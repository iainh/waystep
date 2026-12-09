//! Entry points the key bindings call in parts of Window Maker that live
//! in other modules (menus, application icons, workspaces, move/resize,
//! the switch panel, dialogs). Each is named after the Window Maker
//! function it stands for; until its module provides it, it logs that the
//! action is not available. A module that implements one replaces the
//! body here with a call into itself.

const std = @import("std");
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;
const dialog = @import("ui/dialog.zig");
const docks = @import("docks.zig");
const shortcuts = @import("shortcuts.zig");

const log = std.log.scoped(.hooks);

fn missing(comptime what: []const u8) void {
    log.info("not implemented: " ++ what, .{});
}

// ---- menus ----

/// OpenRootMenu(scr, x, y, keyboard).
pub fn openRootMenu(s: *Server, x: i32, y: i32) void {
    s.menus.openRootMenu(x, y, true);
}

/// OpenSwitchMenu(scr, x, y, keyboard): the window list.
pub fn openSwitchMenu(s: *Server, x: i32, y: i32) void {
    s.menus.openSwitchMenu(x, y, true);
}

/// OpenWindowMenu(wwin, x, y, keyboard).
pub fn openWindowMenu(v: *View, x: i32, y: i32) void {
    v.server.menus.openWindowMenu(v, x, y, true);
}

/// CloseWindowMenu(scr).
pub fn closeWindowMenu(s: *Server) void {
    s.menus.closeWindowMenu();
}

/// wRootMenuPerformShortcut: runs a root menu entry bound to the key (an
/// xkb keycode with modifiers). Returns whether one ran.
pub fn rootMenuPerformShortcut(s: *Server, keycode: u32, mods: u32) bool {
    return s.menus.performShortcut(keycode, mods);
}

// ---- application icons and the Dock ----

/// wHideAll.
pub fn hideAll(s: *Server) void {
    s.icons.hideAll();
}

/// wHideApplication for the window's application, unless it has no
/// application icon.
pub fn hideApplication(v: *View) void {
    const a = v.iconic.app orelse return;
    if (a.app_icon != null) v.server.icons.hideApplication(a);
}

/// wHideOtherApplications.
pub fn hideOtherApplications(v: *View) void {
    v.server.icons.hideOthers(v);
}

/// wArrangeIcons(scr, True).
pub fn arrangeIcons(s: *Server) void {
    s.icons.arrange(true);
}

/// wShowAllWindows.
pub fn showAllWindows(s: *Server) void {
    s.icons.showAll();
}

/// wDeiconifyWindow.
pub fn deiconifyWindow(v: *View) void {
    v.server.icons.deiconify(v);
}

/// RelaunchWindow.
pub fn relaunchWindow(v: *View) void {
    v.server.icons.relaunchWindow(v);
}

/// wDockRaiseLower(scr->dock).
pub fn dockRaiseLower(s: *Server) void {
    if (s.icons.dock) |d| docks.raiseLower(&s.icons, d);
}

/// wDockRaiseLower on the current workspace's Clip.
pub fn clipRaiseLower(s: *Server) void {
    if (s.icons.currentClip()) |d| docks.raiseLower(&s.icons, d);
}

// ---- workspaces ----

/// scr->current_workspace.
pub fn currentWorkspace(s: *Server) i32 {
    return @intCast(s.workspaces.current);
}

/// scr->workspace_count.
pub fn workspaceCount(s: *Server) i32 {
    return @intCast(s.workspaces.count());
}

/// scr->workspaces[i]->name.
pub fn workspaceName(s: *Server, i: i32) []const u8 {
    if (i < 0 or i >= s.workspaces.list.items.len) return "";
    return s.workspaces.list.items[@intCast(i)].name;
}

/// scr->last_workspace.
pub fn lastWorkspace(s: *Server) i32 {
    return @intCast(s.workspaces.last);
}

/// wWorkspaceNew: the new workspace's number, or null when none was made.
pub fn workspaceNew(s: *Server) ?i32 {
    const w = s.workspaces.create() orelse return null;
    return @intCast(w);
}

/// wWorkspaceDelete.
pub fn workspaceDelete(s: *Server, workspace: i32) void {
    if (workspace >= 0) _ = s.workspaces.delete(@intCast(workspace));
}

/// wWorkspaceRename.
pub fn workspaceRename(s: *Server, workspace: i32, name: []const u8) void {
    if (workspace >= 0) s.workspaces.rename(@intCast(workspace), name);
}

/// wwin->frame->workspace.
pub fn windowWorkspace(v: *View) i32 {
    return @intCast(v.workspace);
}

/// IS_OMNIPRESENT(wwin).
pub fn isOmnipresent(v: *View) bool {
    return v.omnipresent;
}

/// wWindowSetOmnipresent.
pub fn setOmnipresent(v: *View, on: bool) void {
    v.omnipresent = on;
}

/// wWorkspaceChange.
pub fn workspaceChange(s: *Server, workspace: i32) void {
    if (workspace >= 0) s.workspaces.switchTo(@intCast(workspace));
}

/// wWorkspaceRelativeChange.
pub fn workspaceRelativeChange(s: *Server, amount: i32) void {
    s.workspaces.relativeChange(amount);
}

/// wWindowChangeWorkspace.
pub fn windowChangeWorkspace(v: *View, workspace: i32) void {
    if (workspace >= 0) v.server.workspaces.moveViewTo(v, @intCast(workspace));
}

/// wWindowChangeWorkspaceRelative.
pub fn windowChangeWorkspaceRelative(v: *View, amount: i32) void {
    v.server.workspaces.moveViewRelative(v, amount);
}

/// StartWorkspaceMap: the workspace pager.
pub fn startWorkspaceMap(s: *Server) void {
    s.pager.start();
}

// ---- window operations ----

/// The WindowShortcutNKey actions (index 0 to 9) on scr->shortcutWindows.
pub fn windowShortcut(s: *Server, index: usize) void {
    shortcuts.run(s, index);
}

/// makeShortcutCommand: binds window shortcut `index` (0 to 9) to the
/// window, or to the selected windows when it is selected.
pub fn setWindowShortcut(v: *View, index: usize) void {
    shortcuts.bind(v.server, v, index);
}

/// Whether window shortcut `index` (0 to 9) holds windows, and whether
/// one of them is `v` (updateMakeShortcutMenu's indicators).
pub fn windowShortcutState(v: *View, index: usize) struct { set: bool, has_window: bool } {
    const list = v.server.shortcuts.lists[index].items;
    return .{ .set = list.len > 0, .has_window = std.mem.indexOfScalar(*View, list, v) != null };
}

/// moveBetweenHeads: 0 moves from the 12 o'clock head to the 6 o'clock
/// one, 1 back.
pub fn moveBetweenHeads(v: *View, direction: u1) void {
    v.moveBetweenHeads(direction);
}

/// StartWindozeCycle: the switch panel.
pub fn startWindozeCycle(s: *Server, v: ?*View, next: bool, class_only: bool) void {
    s.ui.startWindozeCycle(v, next, class_only);
}

// ---- dialogs and commands ----

/// ExecuteInputCommand(scr, "exec %A(Run, Type command:)").
pub fn runDialog(s: *Server) void {
    s.ui.executeInputCommand("exec %A(Run, Type command:)");
}

/// wShowInspectorForWindow.
pub fn showInspector(v: *View) void {
    @import("inspector.zig").show(v);
}

/// ExecuteExitCommand(scr, 0).
pub fn exitCommand(s: *Server) void {
    s.ui.exitCommand(false);
}

/// ExecuteInputCommand: `cmdline` with %a and %A asked for in input
/// dialogs (the root menu's EXEC and SHEXEC entries), run with /bin/sh.
pub fn executeInputCommand(s: *Server, cmdline: []const u8) void {
    s.ui.executeInputCommand(cmdline);
}

/// The root menu's EXIT entry: ExecuteExitCommand(scr, quick).
pub fn exitSession(s: *Server, quick: bool) void {
    s.ui.exitCommand(quick);
}

/// The root menu's SHUTDOWN entry: the "Kill X session" confirmation
/// unless `quick`, then Shutdown(WSKillMode).
pub fn shutdownCommand(s: *Server, quick: bool) void {
    s.ui.shutdownCommand(quick);
}

/// The root menu's RESTART entry: Restart(manager), or waystep itself
/// when `manager` is null or empty.
pub fn restartCommand(s: *Server, manager: ?[]const u8) void {
    @import("session.zig").restart(s, manager);
}

/// The root menu's SAVE_SESSION entry: saves the running applications
/// and the current workspace to WMState.
pub fn saveSession(s: *Server) void {
    @import("session.zig").saveSessionCommand(s);
}

/// The root menu's CLEAR_SESSION entry: removes the saved session from
/// WMState.
pub fn clearSession(s: *Server) void {
    @import("session.zig").clearSessionCommand(s);
}

/// wShowInfoPanel (INFO_PANEL).
pub fn showInfoPanel(s: *Server) void {
    s.ui.showInfoPanel();
}

/// wShowLegalPanel (LEGAL_PANEL).
pub fn showLegalPanel(s: *Server) void {
    s.ui.showLegalPanel();
}

/// The window menu's Kill entry: the "Kill Application" confirmation
/// unless DontConfirmKill, then wClientKill.
pub fn killWindow(v: *View) void {
    v.server.ui.killWindow(v);
}

/// wMessageDialog: an alert panel with up to three buttons; `cb` gets the
/// answer when one is chosen.
pub fn messageDialog(s: *Server, title: []const u8, msg: []const u8, def: ?[]const u8, alt: ?[]const u8, oth: ?[]const u8, cb: dialog.Callback, ctx: ?*anyopaque) void {
    _ = dialog.alertPanel(s.ui, title, msg, def, alt, oth, null, cb, ctx) catch {};
}

/// wInputDialog: a one-line input panel; `cb` gets the text on OK.
pub fn inputDialog(s: *Server, title: []const u8, msg: []const u8, text: []const u8, cb: dialog.Callback, ctx: ?*anyopaque) void {
    _ = dialog.inputPanel(s.ui, title, msg, text, null, cb, ctx) catch {};
}

pub const Capture = enum { screen, window, partial };

/// ScreenCapture.
pub fn screenCapture(_: *Server, _: Capture) void {
    missing("ScreenCapture");
}
