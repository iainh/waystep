//! Window shortcuts (scr->shortcutWindows): WindowShortcut1Key to
//! WindowShortcut10Key bring back the windows the window menu's "Set
//! Shortcut N" entries, or the same keys, bound to them.

const std = @import("std");
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;

const gpa = @import("alloc.zig").gpa;

/// MAX_WINDOW_SHORTCUTS.
pub const count = 10;

pub const State = struct {
    /// Each shortcut's windows; empty for an unset one.
    lists: [count]std.ArrayList(*View) = @splat(.empty),

    pub fn deinit(st: *State) void {
        for (&st.lists) |*l| l.deinit(gpa);
    }

    /// wWindowDestroy: the window leaves every shortcut.
    pub fn viewGone(st: *State, v: *View) void {
        for (&st.lists) |*l| {
            if (std.mem.indexOfScalar(*View, l.items, v)) |i| _ = l.orderedRemove(i);
        }
    }

    /// The shortcuts that hold the window, one bit each (the session's
    /// ShortcutMask and _WINDOWMAKER_STATE's).
    pub fn mask(st: *const State, v: *View) u32 {
        var m: u32 = 0;
        for (st.lists, 0..) |l, i| {
            if (std.mem.indexOfScalar(*View, l.items, v) != null) m |= @as(u32, 1) << @intCast(i);
        }
        return m;
    }

    /// wManageWindow with a saved ShortcutMask: the window joins those
    /// shortcuts.
    pub fn restore(st: *State, v: *View, m: u32) void {
        for (&st.lists, 0..) |*l, i| {
            if (m & (@as(u32, 1) << @intCast(i)) != 0) l.append(gpa, v) catch {};
        }
    }
};

/// The WindowShortcutNKey action (handleKeyPress, WKBD_WINDOW1 to 10).
pub fn run(s: *Server, index: usize) void {
    const st = &s.shortcuts;
    const list = &st.lists[index];
    const wwin = s.focused;
    if (list.items.len > 0) {
        s.interact.unselectAll();
        const cw = s.workspaces.current;
        const n = list.items.len;
        // A copy: bringing a window back can change the list. The last
        // window comes back first (WM_ETARETI_ARRAY).
        const wins = gpa.dupe(*View, list.items) catch return;
        defer gpa.free(wins);
        std.mem.reverse(*View, wins);
        for (wins) |v| {
            if (n > 1) s.workspaces.moveViewTo(v, cw);
            s.menus.makeWindowVisible(v);
            if (n > 1) s.interact.selectWindow(v, true);
        }
        // Rotate the windows, to cycle through them.
        if (list.items.len > 1) {
            const first = list.orderedRemove(0);
            list.appendAssumeCapacity(first);
        }
    } else if (wwin) |v| {
        if (!v.iconic.miniaturized and (v.isVisible() or v.shaded) and v.focused) {
            bind(s, v, index);
        } else if (s.interact.selected.items.len > 0 and v.selected) {
            setList(s, index, s.interact.selected.items);
        }
    }
}

/// makeShortcutCommand: binds window shortcut `index` to the window, or
/// to the selected windows when it is selected.
pub fn bind(s: *Server, v: *View, index: usize) void {
    if (v.selected and s.interact.selected.items.len > 0) {
        setList(s, index, s.interact.selected.items);
    } else {
        setList(s, index, &.{v});
    }
    // The window flashes selected, too briefly to see.
    s.interact.toggleSelect(v);
    s.interact.toggleSelect(v);
}

/// Whether window shortcut `index` holds windows, and whether one of them
/// is `v` (updateMakeShortcutMenu's indicators).
pub fn state(s: *const Server, v: *View, index: usize) struct { set: bool, has_window: bool } {
    const list = s.shortcuts.lists[index].items;
    return .{ .set = list.len > 0, .has_window = std.mem.indexOfScalar(*View, list, v) != null };
}

fn setList(s: *Server, index: usize, wins: []const *View) void {
    const list = &s.shortcuts.lists[index];
    list.clearRetainingCapacity();
    list.appendSlice(gpa, wins) catch {};
}
