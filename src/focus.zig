//! wWindowFocus and wWindowUnfocus (window.c): the focused window's frame,
//! and the owners of focused transients, which draw as PFOCUSED
//! ("semi-focused") while one of their transients has the focus.

const View = @import("view.zig").View;

/// wWindowFocus: `w` takes the focus from `owin`.
pub fn windowFocus(w: *View, owin: ?*View) void {
    w.semi_focused = false;
    w.setFocused(true);
    const o = owin orelse return;
    if (o == w) return;

    const nowner = w.transientOwner();
    // The new window is a transient of the old one.
    if (nowner == o) {
        o.semi_focused = true;
        windowUnfocus(o);
        return;
    }
    const oowner = o.transientOwner();
    // The new window owns the old one.
    if (oowner == w) return windowUnfocus(o);
    const no = nowner orelse return windowUnfocus(o);
    // Both are transients of the same owner: keep it semi-focused.
    if (oowner == no) {
        no.semi_focused = false;
        windowUnfocus(o);
        no.semi_focused = true;
        return;
    }
    no.semi_focused = true;
    windowUnfocus(no);
    windowUnfocus(o);
}

/// wWindowUnfocus.
pub fn windowUnfocus(w: *View) void {
    w.setFocused(false);
    const owner = w.transientOwner() orelse return;
    if (owner.semi_focused) {
        owner.semi_focused = false;
        if (owner.mapped or owner.shaded) windowUnfocus(owner);
    }
}
