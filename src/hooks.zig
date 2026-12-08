//! Entry points the key bindings call in parts of Window Maker that live
//! in other modules (menus, application icons, workspaces, move/resize,
//! the switch panel, dialogs). Each is named after the Window Maker
//! function it stands for; until its module provides it, it logs that the
//! action is not available. A module that implements one replaces the
//! body here with a call into itself.

const std = @import("std");
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;

const log = std.log.scoped(.hooks);

fn missing(comptime what: []const u8) void {
    log.info("not implemented: " ++ what, .{});
}

// ---- menus ----

/// OpenRootMenu(scr, x, y, keyboard).
pub fn openRootMenu(_: *Server, _: i32, _: i32) void {
    missing("OpenRootMenu");
}

/// OpenSwitchMenu(scr, x, y, keyboard): the window list.
pub fn openSwitchMenu(_: *Server, _: i32, _: i32) void {
    missing("OpenSwitchMenu");
}

/// OpenWindowMenu(wwin, x, y, keyboard).
pub fn openWindowMenu(_: *View, _: i32, _: i32) void {
    missing("OpenWindowMenu");
}

/// CloseWindowMenu(scr).
pub fn closeWindowMenu(_: *Server) void {}

/// wRootMenuPerformShortcut: runs a root menu entry bound to the key.
/// Returns whether one ran.
pub fn rootMenuPerformShortcut(_: *Server, _: u32, _: u32) bool {
    return false;
}

// ---- application icons and the Dock ----

/// wHideAll.
pub fn hideAll(_: *Server) void {
    missing("wHideAll");
}

/// wHideApplication for the window's application, unless it has no
/// application icon.
pub fn hideApplication(_: *View) void {
    missing("wHideApplication");
}

/// wHideOtherApplications.
pub fn hideOtherApplications(_: *View) void {
    missing("wHideOtherApplications");
}

/// RelaunchWindow.
pub fn relaunchWindow(_: *View) void {
    missing("RelaunchWindow");
}

/// wDockRaiseLower(scr->dock).
pub fn dockRaiseLower(_: *Server) void {
    missing("wDockRaiseLower (Dock)");
}

/// wDockRaiseLower on the current workspace's Clip.
pub fn clipRaiseLower(_: *Server) void {
    missing("wDockRaiseLower (Clip)");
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

/// scr->last_workspace.
pub fn lastWorkspace(s: *Server) i32 {
    return @intCast(s.workspaces.last);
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
pub fn startWorkspaceMap(_: *Server) void {
    missing("StartWorkspaceMap");
}

// ---- window operations ----




/// The WindowShortcutNKey actions (index 0 to 9) on scr->shortcutWindows.
pub fn windowShortcut(_: *Server, _: usize) void {
    missing("window shortcuts");
}

/// moveBetweenHeads: 0 moves from the 12 o'clock head to the 6 o'clock
/// one, 1 back.
pub fn moveBetweenHeads(_: *View, _: u1) void {
    missing("moveBetweenHeads");
}

/// StartWindozeCycle: the switch panel.
pub fn startWindozeCycle(_: *Server, _: ?*View, _: bool, _: bool) void {
    missing("StartWindozeCycle");
}

// ---- dialogs and commands ----

/// ExecuteInputCommand(scr, "exec %A(Run, Type command:)").
pub fn runDialog(_: *Server) void {
    missing("the Run dialog");
}

/// ExecuteExitCommand(scr, 0).
pub fn exitCommand(_: *Server) void {
    missing("ExecuteExitCommand");
}

pub const Capture = enum { screen, window, partial };

/// ScreenCapture.
pub fn screenCapture(_: *Server, _: Capture) void {
    missing("ScreenCapture");
}
