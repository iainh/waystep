//! Window Maker's internal panels: dialog.c (wInputDialog,
//! wAdvancedInputDialog with history and completion, wMessageDialog,
//! wExitDialog, wShowInfoPanel, wShowLegalPanel) on WINGs' wpanel.c
//! (WMCreateScaledInputPanel, WMCreateScaledAlertPanel). WINGs runs the
//! input and alert panels in a modal loop; here they stay open and call
//! back with the answer.

const std = @import("std");
const c = @import("c");
const scene = @import("../scene.zig");
const build_options = @import("build_options");
const font = @import("wstk").font;
const PropList = @import("wstk").proplist.PropList;
const proplist = @import("wstk").proplist;
const gnustep_paths = @import("wstk").gnustep_paths;
const xdg_paths = @import("wstk").xdg_paths;
const wings = @import("wstk").wings;
const look = @import("wstk").ui.look;
const Key = @import("wstk").ui.Key;
const panel = @import("panel.zig");
const Ui = @import("ui.zig").Ui;
const complete = @import("complete.zig");
const buffer = @import("../render/buffer.zig");

const gpa = @import("../alloc.zig").gpa;

/// WAPRDefault, WAPRAlternate, WAPROther.
pub const Result = enum { default, alternate, other };

/// The answer: the button, the text of an input panel when OK was
/// chosen, and the "Save workspace state" switch of an exit panel.
pub const Answer = struct {
    result: Result,
    text: ?[]const u8 = null,
    save_session: bool = false,
};

pub const Callback = *const fn (ctx: ?*anyopaque, answer: Answer) void;

/// The room a default button keeps beside its text, as WINGs kept for
/// its return arrow, so the dialogs keep their layout.
const default_room = 18;

/// CURSOR_BLINK_ON_DELAY and CURSOR_BLINK_OFF_DELAY.
const blink_on_ms = 600;
const blink_off_ms = 300;

/// `panel` is any other internal window built from these widgets, such
/// as the Docked Application Settings panel: its buttons call
/// `on_button`.
pub const Kind = enum { input, alert, info, legal, panel };

pub const Dialog = struct {
    ui: *Ui,
    kind: Kind,
    win: *panel.Window,
    arena: std.heap.ArenaAllocator,
    labels: std.ArrayList(wings.Label) = .empty,
    frames: std.ArrayList(wings.Frame) = .empty,
    buttons: std.ArrayList(wings.Button) = .empty,
    results: std.ArrayList(Result) = .empty,
    fonts: std.ArrayList(*font.WMFont) = .empty,
    switch_index: ?usize = null,
    text: ?wings.TextField = null,
    /// The button the pointer pressed, drawn pushed while over it.
    pressed: ?usize = null,
    callback: ?Callback = null,
    ctx: ?*anyopaque = null,
    blink: ?*c.struct_wl_event_source = null,
    history: ?History = null,
    /// A panel's text fields and the one that has the keyboard.
    fields: std.ArrayList(wings.TextField) = .empty,
    field_focus: ?usize = null,
    /// The active field has the keyboard, and its cursor is showing.
    field_focused: bool = false,
    cursor_on: bool = true,
    on_button: ?*const fn (d: *Dialog, index: usize) void = null,
    /// Runs when the panel is destroyed, however it was closed.
    on_destroy: ?*const fn (d: *Dialog) void = null,
    /// A panel's pop-up buttons; `on_popup` runs when one gets a new
    /// selection from its menu.
    popups: std.ArrayList(wings.PopUpButton) = .empty,
    on_popup: ?*const fn (d: *Dialog, index: usize) void = null,
    /// Return in a panel's text field (WMTextDidEndEditingNotification
    /// with WMReturnTextMovement).
    on_field_return: ?*const fn (d: *Dialog, index: usize) void = null,
    /// The window the panel is a transient of (wManageInternalWindow's
    /// owner): drawn PFOCUSED while the panel has the focus.
    owner: ?*@import("../view.zig").View = null,
    /// The pressed button's selection before the press (prevSelected).
    prev_selected: bool = false,
    /// The pop-up menu that is open: its button, where it is, the item
    /// under the pointer and whether that item is drawn highlighted.
    menu: ?PopUpMenu = null,
    /// Button1 went down on the active text field: motion selects.
    field_drag: bool = false,
    /// The times of the last two releases on a text field, for double
    /// and triple clicks (lastButtonReleasedEvent and
    /// lastButtonReleasedEvent2).
    last_release: u32 = 0,
    last_release2: u32 = 0,

    /// Input and alert panels run a modal loop: nothing else gets input.
    pub fn modal(d: *const Dialog) bool {
        return d.kind == .input or d.kind == .alert;
    }

    pub fn create(ui: *Ui, kind: Kind, title: ?[]const u8, closable: bool, w: i32, h: i32) !*Dialog {
        const d = try gpa.create(Dialog);
        errdefer gpa.destroy(d);
        d.* = .{
            .ui = ui,
            .kind = kind,
            .win = try panel.Window.create(ui.server, title, closable, w, h),
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        return d;
    }

    pub fn destroy(d: *Dialog) void {
        if (d.on_destroy) |f| f(d);
        d.ui.clipboard.cancel(d);
        d.closeMenu();
        for (d.popups.items) |*p| p.deinit(gpa);
        d.popups.deinit(gpa);
        if (d.blink) |b| _ = c.wl_event_source_remove(b);
        if (d.text) |*t| t.deinit(gpa);
        for (d.fields.items) |*t| t.deinit(gpa);
        d.fields.deinit(gpa);
        if (d.history) |*h| h.deinit();
        for (d.fonts.items) |f| f.release();
        d.labels.deinit(gpa);
        d.frames.deinit(gpa);
        d.buttons.deinit(gpa);
        d.results.deinit(gpa);
        d.fonts.deinit(gpa);
        d.win.destroy();
        d.arena.deinit();
        gpa.destroy(d);
    }

    pub fn dupe(d: *Dialog, s: []const u8) []const u8 {
        return d.arena.allocator().dupe(u8, s) catch "";
    }

    /// Keeps `f` until the panel closes; releases it when it cannot.
    pub fn keepFont(d: *Dialog, f: *font.WMFont) !*font.WMFont {
        errdefer f.release();
        try d.fonts.append(gpa, f);
        return f;
    }

    /// Adds a button and what pressing it answers; the two lists stay
    /// the same length.
    pub fn addButton(d: *Dialog, b: wings.Button, r: Result) !void {
        try d.buttons.ensureUnusedCapacity(gpa, 1);
        try d.results.ensureUnusedCapacity(gpa, 1);
        d.buttons.appendAssumeCapacity(b);
        d.results.appendAssumeCapacity(r);
    }

    pub fn moveTo(d: *Dialog, x: i32, y: i32) void {
        d.win.moveTo(x, y);
        if (d.win.last) |last| if (last.scale != d.win.frame.chrome.scale) d.paint();
        if (d.menu != null) d.paintMenu();
    }

    pub fn paint(d: *Dialog) void {
        const pb = d.win.begin() catch return;
        const cv = pb.canvas();
        const scr = &d.ui.fonts;
        for (d.frames.items) |*f| if (!f.hidden) f.paint(&d.ui.palette, cv);
        for (d.labels.items) |*l| if (!l.hidden) l.paint(scr, &d.ui.palette, cv);
        for (d.buttons.items) |*b| if (!b.hidden) b.paint(scr, &d.ui.palette, cv);
        const active = d.activeField();
        if (d.text) |*t| look.textField(cv, &d.ui.palette, t, d.fieldState(t, active));
        for (d.fields.items) |*t| if (!t.hidden) look.textField(cv, &d.ui.palette, t, d.fieldState(t, active));
        for (d.popups.items) |*p| if (!p.hidden) p.paint(scr, &d.ui.palette, cv);
        d.win.show(pb);
    }

    /// The innermost widget at (x, y) in the contents, as the X window
    /// the pointer is in: its address, rectangle and balloon text.
    pub fn widgetAt(d: *const Dialog, x: i32, y: i32) ?Widget {
        for (d.popups.items) |*p| if (!p.hidden and p.rect.contains(.{ .x = x, .y = y })) return .{ .id = p, .rect = p.rect, .balloon = p.balloon };
        for (d.buttons.items) |*b| if (!b.hidden and b.rect.contains(.{ .x = x, .y = y })) return .{ .id = b, .rect = b.rect, .balloon = b.balloon };
        for (d.fields.items) |*t| if (!t.hidden and t.rect.contains(.{ .x = x, .y = y })) return .{ .id = t, .rect = t.rect, .balloon = null };
        for (d.labels.items) |*l| if (!l.hidden and l.rect.contains(.{ .x = x, .y = y })) return .{ .id = l, .rect = l.rect, .balloon = null };
        for (d.frames.items) |*f| if (!f.hidden and f.rect.contains(.{ .x = x, .y = y })) return .{ .id = f, .rect = f.rect, .balloon = f.balloon };
        return null;
    }

    fn fieldState(d: *const Dialog, t: *const wings.TextField, active: ?*const wings.TextField) look.FieldState {
        return .{ .focused = d.field_focused and t == active, .cursor_on = d.cursor_on };
    }

    /// The text field that gets keys.
    pub fn activeField(d: *Dialog) ?*wings.TextField {
        if (d.text) |*t| return t;
        const i = d.field_focus orelse return null;
        return &d.fields.items[i];
    }

    pub fn setFocused(d: *Dialog, focused: bool) void {
        d.win.setFocused(focused);
        if (d.activeField() != null) {
            d.field_focused = focused;
            d.cursor_on = true;
            if (focused) d.startBlink(blink_on_ms) else if (d.blink) |b| {
                _ = c.wl_event_source_remove(b);
                d.blink = null;
            }
        }
        d.paint();
    }

    fn startBlink(d: *Dialog, ms: i32) void {
        if (d.blink == null) d.blink = c.wl_event_loop_add_timer(d.ui.server.loop, onBlink, d);
        if (d.blink) |b| _ = c.wl_event_source_timer_update(b, ms);
    }

    fn onBlink(data: ?*anyopaque) callconv(.c) c_int {
        const d: *Dialog = @ptrCast(@alignCast(data));
        if (d.activeField() == null) return 0;
        // blinkCursor: an on cursor stays off for the short delay.
        d.startBlink(if (d.cursor_on) blink_off_ms else blink_on_ms);
        d.cursor_on = !d.cursor_on;
        d.paintField(d.activeField().?);
        return 0;
    }

    /// Paints only text field `t` over what the dialog shows.
    fn paintField(d: *Dialog, t: *wings.TextField) void {
        const pb = d.win.again() orelse return d.paint();
        look.textField(pb.canvas(), &d.ui.palette, t, d.fieldState(t, d.activeField()));
        d.win.showChanged(pb, t.rect);
    }

    /// Ends the panel with `result` (alertPanelOnClick, inputBoxOnClick).
    fn finish(d: *Dialog, result: Result) void {
        var answer: Answer = .{ .result = result };
        if (d.switch_index) |i| answer.save_session = d.buttons.items[i].state.on;
        var text: ?[]u8 = null;
        defer if (text) |t| gpa.free(t);
        if (d.text) |*t| if (result == .default) {
            text = gpa.dupe(u8, t.text.items) catch null;
            answer.text = text;
            if (d.history) |*h| h.save(d.ui, text orelse "");
        };
        const cb = d.callback;
        const ctx = d.ctx;
        d.ui.closeDialog(d);
        if (cb) |f| f(ctx, answer);
    }

    /// WMPerformButtonClick on the button with `result`.
    fn click(d: *Dialog, result: Result) void {
        for (d.results.items) |r| if (r == result) return d.finish(result);
    }

    /// A key while the panel has the focus; `mods` are WLR_MODIFIER_*
    /// bits.
    pub fn key(d: *Dialog, sym: u32, mods: u32, utf8: []const u8) void {
        const k: Key = .fromKeysym(sym, utf8);
        switch (d.kind) {
            .info, .legal => return,
            .panel => {
                const t = d.activeField() orelse return;
                if (k == .enter) {
                    if (d.on_field_return) |f| f(d, d.field_focus.?);
                    return;
                }
                d.fieldKey(t, k, mods);
            },
            .alert => switch (k) {
                .enter => d.click(.default),
                .escape => {
                    for (d.results.items) |r| if (r == .other) return d.click(.other);
                    for (d.results.items) |r| if (r == .alternate) return d.click(.alternate);
                    d.finish(.default);
                },
                else => {},
            },
            .input => {
                switch (k) {
                    .enter => return d.click(.default),
                    .escape => return d.click(.alternate),
                    else => {},
                }
                const t = &d.text.?;
                if (d.history) |*h| {
                    if (h.key(t, k)) {
                        d.cursor_on = true;
                        return d.paint();
                    }
                }
                d.fieldKey(t, k, mods);
            },
        }
    }

    /// A key in text field `t`: editing, selecting, and the clipboard. A
    /// new selection becomes the primary selection.
    fn fieldKey(d: *Dialog, t: *wings.TextField, k: Key, mods: u32) void {
        const before = t.selection();
        const m: wings.TextField.Mods = .{ .shift = mods & c.WLR_MODIFIER_SHIFT != 0, .ctrl = mods & c.WLR_MODIFIER_CTRL != 0 };
        switch (t.key(gpa, k, m) catch return) {
            .ignored => return,
            .handled => {},
            .copy => {
                if (t.selectedText().len > 0) d.ui.clipboard.set(.clipboard, t.selectedText());
                return;
            },
            .cut => {
                if (t.selectedText().len == 0) return;
                d.ui.clipboard.set(.clipboard, t.selectedText());
                t.replaceSelection(gpa, "") catch return;
            },
            .paste => return d.ui.clipboard.paste(.clipboard, d, onPaste),
        }
        const after = t.selection();
        if (after.end > after.start and (after.start != before.start or after.end != before.end))
            d.ui.clipboard.set(.primary, t.selectedText());
        d.cursor_on = true;
        d.paint();
    }

    /// pasteText: the clipboard's or primary selection's text arrived.
    fn onPaste(ctx: *anyopaque, text: []const u8) void {
        const d: *Dialog = @ptrCast(@alignCast(ctx));
        const t = d.activeField() orelse return;
        t.paste(gpa, text) catch return;
        d.cursor_on = true;
        d.paint();
    }

    /// The text field at (x, y), and its index among `fields` (null for
    /// an input panel's).
    fn fieldAt(d: *Dialog, x: i32, y: i32) ?struct { t: *wings.TextField, index: ?usize } {
        if (d.text) |*t| if (t.rect.contains(.{ .x = x, .y = y })) return .{ .t = t, .index = null };
        for (d.fields.items, 0..) |*t, i| if (!t.hidden and t.rect.contains(.{ .x = x, .y = y })) return .{ .t = t, .index = i };
        return null;
    }

    fn buttonAt(d: *const Dialog, x: i32, y: i32) ?usize {
        for (d.buttons.items, 0..) |b, i| if (!b.hidden and b.rect.contains(.{ .x = x, .y = y })) return i;
        return null;
    }

    /// Pointer button `xb` (X numbering) at `time` on the panel's
    /// contents (x, y) or elsewhere on it (null).
    pub fn button(d: *Dialog, pt: ?[2]i32, pressed: bool, xb: u32, time: u32) void {
        if (pressed) {
            const p = pt orelse return;
            for (d.popups.items, 0..) |*pb, i| if (!pb.hidden and pb.rect.contains(.{ .x = p[0], .y = p[1] })) {
                if (pb.enabled and pb.count() > 0) d.openMenu(i);
                return;
            };
            if (d.fieldAt(p[0], p[1])) |hit| {
                const t = hit.t;
                // WMSetFocusToWidget, then Button1 puts the cursor where
                // it was clicked and starts a selection; Button2 pastes
                // the primary selection at the cursor.
                if (hit.index) |i| {
                    d.field_focus = i;
                    d.field_focused = true;
                }
                switch (xb) {
                    1 => {
                        t.press(p[0] - t.rect.x);
                        d.field_drag = true;
                    },
                    2 => {
                        t.setCursor(t.cursor);
                        d.ui.clipboard.paste(.primary, d, onPaste);
                    },
                    else => {},
                }
                d.cursor_on = true;
                d.startBlink(blink_on_ms);
                return d.paint();
            }
            const i = d.buttonAt(p[0], p[1]) orelse return;
            const b = &d.buttons.items[i];
            if (!b.state.enabled) return;
            d.pressed = i;
            d.prev_selected = b.state.on;
            b.state.pressed = true;
            // handleActionEvents: a radio button is selected at once, a
            // switch changes state while the pointer stays on it.
            switch (b.kind) {
                .radio => b.state.on = true,
                .check => b.state.on = !b.state.on,
                .push => {},
            }
            d.paint();
            return;
        }
        if (d.menu != null) return d.releaseMenu();
        if (d.field_drag) return d.fieldRelease(time);
        const i = d.pressed orelse return;
        d.pressed = null;
        const b = &d.buttons.items[i];
        b.state.pressed = false;
        // A radio button gets the release wherever it is (its implicit
        // grab) and stays selected; the rest of its group is cleared.
        if (b.group()) |g| {
            for (d.buttons.items, 0..) |*o, j| if (j != i and o.group() == g) {
                o.state.on = false;
            };
            d.paint();
            if (d.on_button) |f| f(d, i);
            return;
        }
        const over = if (pt) |p| d.buttonAt(p[0], p[1]) == i else false;
        if (!over or b.kind == .check) return d.paint();
        if (d.on_button) |f| return f(d, i);
        d.finish(d.results.items[i]);
    }

    /// The release of a press on a text field: a double click selects the
    /// word, a triple click everything, and a selection becomes the
    /// primary selection.
    fn fieldRelease(d: *Dialog, time: u32) void {
        d.field_drag = false;
        const t = d.activeField() orelse return;
        const dbl: u32 = @intCast(@max(d.ui.server.settings.defaults.int("DoubleClickTime"), 0));
        if (d.last_release != 0 and time -% d.last_release <= dbl) {
            t.selectClicks(if (d.last_release2 != 0 and time -% d.last_release2 <= 2 * dbl) 3 else 2);
        }
        d.last_release2 = d.last_release;
        d.last_release = time;
        if (t.selectedText().len > 0) d.ui.clipboard.set(.primary, t.selectedText());
        d.paint();
    }

    pub fn motion(d: *Dialog, pt: ?[2]i32) void {
        if (d.menu != null) return d.menuMotion();
        if (d.field_drag) {
            // Button1 motion, also outside the field and the panel.
            const t = d.activeField() orelse return;
            const o = d.origin();
            const x: i32 = @intFromFloat(@floor(d.ui.server.cursor.x));
            t.drag(x - o[0] - t.rect.x);
            d.cursor_on = true;
            return d.paint();
        }
        const i = d.pressed orelse return;
        const b = &d.buttons.items[i];
        if (b.kind == .radio) return;
        const over = if (pt) |p| d.buttonAt(p[0], p[1]) == i else false;
        if (b.state.pressed != over) {
            // EnterNotify and LeaveNotify while pressed.
            b.state.pressed = over;
            if (b.kind == .check) b.state.on = if (over) !d.prev_selected else d.prev_selected;
            d.paint();
        }
    }

    // ---- pop-up menus (wpopupbutton.c) ----

    /// The content origin on the screen.
    fn origin(d: *const Dialog) [2]i32 {
        const bw = d.ui.server.style.borderWidth();
        return .{ d.win.x + bw, d.win.y + bw + d.win.frame.top_width };
    }

    /// popUpMenu, then the press's highlight of the selected item.
    fn openMenu(d: *Dialog, index: usize) void {
        const pb = &d.popups.items[index];
        const node: *scene.Buffer = scene.Buffer.create(d.ui.server.level(.popup), null) orelse return;
        d.menu = .{
            .popup = index,
            .node = node,
            .x = 0,
            .y = 0,
            .highlighted = pb.selected,
            .inside = true,
            .lit = true,
        };
        d.paintMenu();
    }

    fn paintMenu(d: *Dialog) void {
        const m = &d.menu.?;
        const pb = &d.popups.items[m.popup];
        const o = d.origin();
        const x = o[0] + pb.rect.x;
        const y = o[1] + pb.rect.y - pb.rect.h * @as(i32, @intCast(pb.selected orelse 0));
        const chrome = buffer.chromeFor(x, y, pb.rect.w, pb.menuHeight());
        const buf = chrome.create(@intCast(pb.rect.w), @intCast(pb.menuHeight())) catch return;
        defer buf.drop();
        m.x, m.y = chrome.snap(.{ m.x, m.y }, x, y);
        m.node.node().setPosition(m.x, m.y);
        pb.paintMenu(&d.ui.fonts, &d.ui.palette, buf.canvas(), if (m.lit) m.highlighted else null);
        buf.present(m.node);
    }

    fn closeMenu(d: *Dialog) void {
        const m = d.menu orelse return;
        m.node.node().destroy();
        d.menu = null;
    }

    /// The menu's EnterNotify, LeaveNotify and MotionNotify.
    fn menuMotion(d: *Dialog) void {
        const m = &d.menu.?;
        const pb = &d.popups.items[m.popup];
        const s = d.ui.server;
        const x: i32 = @intFromFloat(@floor(s.cursor.x));
        const y: i32 = @intFromFloat(@floor(s.cursor.y));
        const inside = x >= m.x and x < m.x + pb.rect.w and y >= m.y and y < m.y + pb.menuHeight();
        if (!inside) {
            if (m.inside) {
                m.inside = false;
                m.highlighted = null;
                m.lit = false;
                d.paintMenu();
            }
            return;
        }
        m.inside = true;
        const item: usize = @intCast(@divTrunc(y - m.y, pb.rect.h));
        if (item == m.highlighted) return;
        m.highlighted = item;
        m.lit = pb.items.items[item].enabled;
        d.paintMenu();
    }

    /// The ButtonRelease: the menu goes away and an enabled item under
    /// the pointer becomes the selection.
    fn releaseMenu(d: *Dialog) void {
        const m = d.menu.?;
        d.closeMenu();
        const pb = &d.popups.items[m.popup];
        const item = m.highlighted orelse return;
        if (!m.inside or item >= pb.items.items.len) return;
        if (!pb.items.items[item].enabled) return;
        pb.selected = item;
        d.paint();
        if (d.on_popup) |f| f(d, m.popup);
    }
};

pub const Widget = struct { id: *const anyopaque, rect: wings.Rect, balloon: ?[]const u8 };

const PopUpMenu = struct {
    popup: usize,
    node: *scene.Buffer,
    x: i32,
    y: i32,
    highlighted: ?usize,
    inside: bool,
    lit: bool,
};

// ---- WMCreateScaledInputPanel ----

/// wInputDialog, or wAdvancedInputDialog when `history_name` is given
/// (\"\" is the unnamed history).
pub fn inputPanel(ui: *Ui, title: ?[]const u8, msg: ?[]const u8, default_text: []const u8, history_name: ?[]const u8, cb: Callback, ctx: ?*anyopaque) !*Dialog {
    const scr = &ui.fonts;
    const sx = struct {
        fn f(s: *const wings.Fonts, v: i32) i32 {
            return s.scaleX(v);
        }
    }.f;
    const pw = sx(scr, 320);
    const d = try Dialog.create(ui, .input, null, false, pw, scr.scaleY(160));
    errdefer d.destroy();
    d.callback = cb;
    d.ctx = ctx;

    // A label draws its text 4 pixels in; it goes on the field's edge.
    const lx = sx(scr, 20) - 4;
    if (title) |t| {
        const large = try d.keepFont(try scr.boldOfSize(scr.scaleY(24)));
        try d.labels.append(gpa, .{
            .rect = .{ .x = lx, .y = scr.scaleY(16), .w = pw - 2 * sx(scr, 20), .h = @as(i32, @intCast(large.height)) + scr.scaleY(4) },
            .text = d.dupe(t),
            .font = large,
        });
    }
    if (msg) |m| try d.labels.append(gpa, .{
        .rect = .{ .x = lx, .y = scr.scaleY(50), .w = pw - 2 * sx(scr, 20), .h = @as(i32, @intCast(scr.normal.height)) * 2 },
        .text = d.dupe(m),
    });
    d.text = wings.TextField.init(scr.normal, .{ .x = sx(scr, 20), .y = scr.scaleY(85), .w = pw - 2 * sx(scr, 20), .h = scr.scaleY(20) });
    try d.text.?.setText(gpa, default_text);

    const aw = wings.textWidth(scr.normal, "Cancel");
    const dw = wings.textWidth(scr.normal, "OK");
    var w = dw + default_room;
    if (aw > w) w = aw;
    w += sx(scr, 30);
    var x = sx(scr, 310);
    x -= w + sx(scr, 10);
    var ok: wings.Button = .{ .rect = .{ .x = x, .y = scr.scaleY(124), .w = w, .h = scr.scaleY(24) }, .text = "OK" };
    ok.state.default = true;
    try d.addButton(ok, .default);
    x -= w + sx(scr, 10);
    try d.addButton(.{ .rect = .{ .x = x, .y = scr.scaleY(124), .w = w, .h = scr.scaleY(24) }, .text = "Cancel" }, .alternate);

    if (history_name) |name| d.history = History.load(ui, name);
    try ui.openDialog(d);
    return d;
}

// ---- WMCreateScaledAlertPanel ----

/// wMessageDialog, or wExitDialog with `save_session` set to the switch's
/// initial state.
pub fn alertPanel(ui: *Ui, title: ?[]const u8, msg: ?[]const u8, def: ?[]const u8, alt: ?[]const u8, oth: ?[]const u8, save_session: ?bool, cb: Callback, ctx: ?*anyopaque) !*Dialog {
    const scr = &ui.fonts;
    const fh: i32 = @intCast(scr.normal.height);
    const pw = scr.scaleX(400);
    var ph = scr.scaleY(5) + 64 + scr.scaleY(5) + 2 + scr.scaleY(5);
    if (msg != null) ph += fh * 4 + scr.scaleY(5);
    ph += scr.scaleY(44);
    const d = try Dialog.create(ui, .alert, null, false, pw, ph);
    errdefer d.destroy();
    d.callback = cb;
    d.ctx = ctx;

    // The vertical box: icon and title, divider, message, buttons.
    var vitems: [4]wings.BoxItem = undefined;
    var n: usize = 0;
    vitems[n] = .{ .min_size = 64 + 2 * scr.scaleY(5), .space = scr.scaleY(5) };
    n += 1;
    vitems[n] = .{ .min_size = 2, .space = scr.scaleY(5) };
    n += 1;
    if (msg != null) {
        vitems[n] = .{ .min_size = fh * 4, .expand = true, .space = scr.scaleY(5) };
        n += 1;
    }
    vitems[n] = .{ .min_size = scr.scaleY(44) };
    n += 1;
    var vr: [4]wings.Rect = @splat(.{});
    wings.boxLayout(pw, ph, 0, .vertical, vitems[0..n], vr[0..n]);

    // The icon and title box.
    const hb = vr[0];
    var hr: [2]wings.Rect = @splat(.{});
    wings.boxLayout(hb.w, hb.h, scr.scaleX(5), .horizontal, &.{
        .{ .min_size = 64, .space = 10 },
        .{ .min_size = 64, .expand = true },
    }, &hr);
    try d.labels.append(gpa, .{
        .rect = .{ .x = hb.x + hr[0].x, .y = hb.y + hr[0].y, .w = hr[0].w, .h = hr[0].h },
        .image = if (ui.logo) |*l| l else null,
        .image_position = .image_only,
    });
    if (title) |t| try d.labels.append(gpa, .{
        .rect = .{ .x = hb.x + hr[1].x, .y = hb.y + hr[1].y, .w = hr[1].w, .h = hr[1].h },
        .text = d.dupe(t),
        .font = try d.keepFont(try scr.boldOfSize(scr.scaleY(24))),
    });
    try d.frames.append(gpa, .{ .rect = vr[1], .relief = .groove });
    if (msg) |m| try d.labels.append(gpa, .{
        .rect = vr[2],
        .text = d.dupe(m),
        .wrap = true,
        .alignment = .center,
    });

    // The buttons, from the right edge, then the session switch.
    const bb = vr[n - 1];
    var ow = if (oth) |s| wings.textWidth(scr.normal, s) else 0;
    var aw = if (alt) |s| wings.textWidth(scr.normal, s) else 0;
    var dw = if (def) |s| wings.textWidth(scr.normal, s) else 0;
    dw += default_room;
    aw += scr.scaleX(30);
    ow += scr.scaleX(30);
    dw += scr.scaleX(30);
    const w = @max(dw, @max(aw, ow));
    if ((w + scr.scaleX(10)) * 3 < pw) {
        aw = w;
        ow = w;
        dw = w;
    } else {
        const t = @divTrunc(pw - 4 * scr.scaleX(10) - aw - ow - dw, 3);
        aw += t;
        ow += t;
        dw += t;
    }
    var bitems: [4]wings.BoxItem = undefined;
    var which: [4]u8 = undefined;
    var m: usize = 0;
    if (def != null) {
        bitems[m] = .{ .min_size = dw, .end = true };
        which[m] = 'd';
        m += 1;
    }
    if (alt != null) {
        bitems[m] = .{ .min_size = aw, .end = true, .space = scr.scaleX(5) };
        which[m] = 'a';
        m += 1;
    }
    if (oth != null) {
        bitems[m] = .{ .min_size = ow, .end = true, .space = scr.scaleX(5) };
        which[m] = 'o';
        m += 1;
    }
    if (save_session != null) {
        bitems[m] = .{ .min_size = @divTrunc(pw, 2) };
        which[m] = 's';
        m += 1;
    }
    var br: [4]wings.Rect = @splat(.{});
    wings.boxLayout(bb.w, bb.h, scr.scaleX(10), .horizontal, bitems[0..m], br[0..m]);
    for (which[0..m], br[0..m]) |k, r_| {
        const r: wings.Rect = .{ .x = bb.x + r_.x, .y = bb.y + r_.y, .w = r_.w, .h = r_.h };
        switch (k) {
            'd' => {
                var b: wings.Button = .{ .rect = r, .text = d.dupe(def.?) };
                b.state.default = true;
                try d.addButton(b, .default);
            },
            'a' => try d.addButton(.{ .rect = r, .text = d.dupe(alt.?) }, .alternate),
            'o' => try d.addButton(.{ .rect = r, .text = d.dupe(oth.?) }, .other),
            else => {
                var b: wings.Button = .{ .rect = r, .text = "Save workspace state", .kind = .check };
                b.state.on = save_session.?;
                d.switch_index = d.buttons.items.len;
                try d.addButton(b, .default);
            },
        }
    }
    try ui.openDialog(d);
    return d;
}

// ---- Info and Legal panels ----

/// getPrettyOSName: PRETTY_NAME from os-release, unquoted.
fn prettyOsName(buf: []u8) ?[]const u8 {
    const files = [_][:0]const u8{ "/etc/os-release", "/usr/lib/os-release" };
    for (files) |path| {
        const fp = c.fopen(path.ptr, "r") orelse continue;
        defer _ = c.fclose(fp);
        var line: [200]u8 = undefined;
        while (c.fgets(&line, line.len, fp) != null) {
            const l = std.mem.trimEnd(u8, std.mem.sliceTo(&line, 0), "\r\n");
            if (!std.mem.startsWith(u8, l, "PRETTY_NAME")) continue;
            var it = std.mem.tokenizeScalar(u8, l, '=');
            _ = it.next();
            const v = it.next() orelse return null;
            var n: usize = 0;
            var i: usize = 0;
            while (i < v.len and n < buf.len) : (i += 1) {
                const ch = v[i];
                if (ch == '\\') {
                    buf[n] = ch;
                    n += 1;
                    i += 1;
                    if (i >= v.len or n >= buf.len) break;
                    buf[n] = v[i];
                    n += 1;
                } else if (ch != '"' and ch != '\'') {
                    buf[n] = ch;
                    n += 1;
                }
            }
            return buf[0..n];
        }
        return null;
    }
    return null;
}

// The copyright notices both panels show. WayStep is derived from Window
// Maker 0.96.0, whose notices the GPL requires keeping; its team's years
// end with that release.
const waystep_holder = "Iain H";
const waystep_first_year = 2026;
const wm_copyrights = [_][]const u8{
    "1997-2006 Alfredo K. Kojima",
    "1998-2006 Dan Pascu",
    "2013-2023 Window Maker Developers Team",
};

/// WayStep's copyright years: its first year through `year`.
fn waystepYears(buf: []u8, year: i32) []const u8 {
    if (year <= waystep_first_year) return std.fmt.bufPrint(buf, "{d}", .{waystep_first_year}) catch "";
    return std.fmt.bufPrint(buf, "{d}-{d}", .{ waystep_first_year, year }) catch "";
}

fn currentYear() i32 {
    const now = c.time(null);
    var tm: c.struct_tm = undefined;
    if (now <= 0 or c.localtime_r(&now, &tm) == null) return waystep_first_year;
    return tm.tm_year + 1900;
}

/// `hundredths` / 100 with at most two decimals and no trailing zeros:
/// 6000 is "60", 150 is "1.5", 5994 is "59.94".
fn fixed2(buf: []u8, hundredths: u32) []const u8 {
    const whole = hundredths / 100;
    const frac = hundredths % 100;
    if (frac == 0) return std.fmt.bufPrint(buf, "{d}", .{whole}) catch "";
    if (frac % 10 == 0) return std.fmt.bufPrint(buf, "{d}.{d}", .{ whole, frac / 10 }) catch "";
    return std.fmt.bufPrint(buf, "{d}.{d:0>2}", .{ whole, frac }) catch "";
}

/// An output's line: its name, mode in pixels, refresh rate (mHz, 0 when
/// unknown) and scale.
fn outputLine(a: std.mem.Allocator, name: []const u8, enabled: bool, w: i32, h: i32, refresh_mhz: i32, scale: f32) ![]const u8 {
    if (!enabled) return std.fmt.allocPrint(a, "{s}: off", .{name});
    var rb: [16]u8 = undefined;
    var sb: [16]u8 = undefined;
    const sc = fixed2(&sb, @intFromFloat(@round(@max(scale, 0) * 100)));
    if (refresh_mhz <= 0) return std.fmt.allocPrint(a, "{s}: {d}\xc3\x97{d}, scale {s}", .{ name, w, h, sc });
    const hz = fixed2(&rb, @intCast(@divTrunc(refresh_mhz + 5, 10)));
    return std.fmt.allocPrint(a, "{s}: {d}\xc3\x97{d} @ {s} Hz, scale {s}", .{ name, w, h, hz, sc });
}

extern fn wlr_renderer_is_pixman(r: *c.struct_wlr_renderer) bool;
extern fn wlr_renderer_is_gles2(r: *c.struct_wlr_renderer) bool;

/// The renderer wlr_renderer_autocreate chose: Pixman, GLES2 or Vulkan.
fn rendererName(r: *c.struct_wlr_renderer) []const u8 {
    if (wlr_renderer_is_pixman(r)) return "Pixman (software)";
    if (wlr_renderer_is_gles2(r)) return "OpenGL ES 2";
    return "Vulkan";
}

/// The Info panel's facts about this session: a column of names and a
/// column of values, one line each.
const Facts = struct {
    a: std.mem.Allocator,
    keys: std.ArrayList(u8) = .empty,
    values: std.ArrayList(u8) = .empty,
    lines: i32 = 0,

    fn add(f: *Facts, key: []const u8, value: []const u8) !void {
        if (f.lines > 0) {
            try f.keys.append(f.a, '\n');
            try f.values.append(f.a, '\n');
        }
        try f.keys.appendSlice(f.a, key);
        try f.values.appendSlice(f.a, value);
        f.lines += 1;
    }
};

fn infoFacts(a: std.mem.Allocator, ui: *Ui) !Facts {
    const s = ui.server;
    var f: Facts = .{ .a = a };
    var uts: c.struct_utsname = undefined;
    if (c.uname(&uts) != -1) {
        var buf: [200]u8 = undefined;
        const name = prettyOsName(&buf) orelse std.mem.sliceTo(&uts.sysname, 0);
        try f.add("System:", try std.fmt.allocPrint(a, "{s} ({s})", .{ name, std.mem.sliceTo(&uts.machine, 0) }));
    }
    try f.add("wlroots:", c.WLR_VERSION_STR);
    try f.add("Renderer:", rendererName(s.renderer));
    try f.add("Display:", s.socket_name);
    try f.add("Xwayland:", if (s.xwayland) |x|
        try std.fmt.allocPrint(a, "running on DISPLAY {s}", .{std.mem.span(x.wlr.display_name)})
    else
        "off");
    for (s.outputs.items, 0..) |o, i| {
        const wo = o.wlr_output;
        try f.add(if (i == 0) "Outputs:" else "", try outputLine(a, std.mem.span(wo.name), wo.enabled, wo.width, wo.height, wo.refresh, wo.scale));
    }
    if (s.outputs.items.len == 0) try f.add("Outputs:", "none");
    const ma = c.mallinfo2();
    try f.add("Memory:", try std.fmt.allocPrint(a, "{d} kB in use", .{(ma.uordblks + ma.hblkhd) / 1024}));
    return f;
}

/// The Info panel's copyright lines: WayStep's, then Window Maker's.
fn infoCopyright(d: *Dialog) []const u8 {
    var yb: [16]u8 = undefined;
    const wm = comptime blk: {
        var s: []const u8 = "";
        for (wm_copyrights) |l| s = s ++ "\nCopyright \xc2\xa9 " ++ l;
        break :blk s;
    };
    return std.fmt.allocPrint(d.arena.allocator(), "Copyright \xc2\xa9 {s} {s}" ++ wm, .{ waystepYears(&yb, currentYear()), waystep_holder }) catch "";
}

/// wShowInfoPanel, laid out for WayStep: the logo, name and version, a
/// "Session" box of facts about this compositor, then the copyright
/// notices. The box has a line per output, so the panel grows with them.
pub fn showInfoPanel(ui: *Ui) !*Dialog {
    const scr = &ui.fonts;
    const pw = scr.scaleX(382);
    var facts_arena = std.heap.ArenaAllocator.init(gpa);
    defer facts_arena.deinit();
    const facts = try infoFacts(facts_arena.allocator(), ui);

    const small = try scr.ofSize(scr.scaleY(11));
    var small_kept = false;
    errdefer if (!small_kept) small.release();
    const lh: i32 = @intCast(small.height);
    const title_h: i32 = @intCast(scr.normal.height);
    const box: wings.Rect = .{
        .x = scr.scaleX(15),
        .y = scr.scaleY(118),
        .w = pw - 2 * scr.scaleX(15),
        .h = title_h + scr.scaleY(4) + facts.lines * lh + scr.scaleY(8),
    };
    const copyright_y = box.y + box.h + scr.scaleY(8);
    const ph = copyright_y + (1 + @as(i32, wm_copyrights.len)) * lh + scr.scaleY(12);

    const d = try Dialog.create(ui, .info, "Info", true, pw, ph);
    errdefer d.destroy();
    small_kept = true;
    _ = try d.keepFont(small);

    if (ui.logo) |*logo| try d.labels.append(gpa, .{
        .rect = .{ .x = scr.scaleX(30), .y = scr.scaleY(20), .w = scr.scaleX(64), .h = scr.scaleY(64) },
        .image = logo,
        .image_position = .image_only,
    });

    const sep = scr.scaleY(3);
    var name_buf: [160]u8 = undefined;
    const name1_font = scr.createFont(std.fmt.bufPrint(&name_buf, "Lucida Sans,Comic Sans MS,URW Gothic L,Trebuchet MS:italic:pixelsize={d}:antialias=true", .{scr.scaleY(24)}) catch "") catch null;
    var width: i32 = 50;
    if (name1_font) |f| {
        _ = try d.keepFont(f);
        width = wings.textWidth(f, "WayStep");
    }
    try d.labels.append(gpa, .{
        .rect = .{ .x = scr.scaleX(100), .y = scr.scaleY(30) - scr.scaleY(2) - sep, .w = scr.scaleX(240), .h = scr.scaleY(30) + scr.scaleY(2) },
        .text = "WayStep",
        .font = name1_font,
        .alignment = .center,
    });
    // The line under the name: a black frame with a black (simple) relief.
    try d.labels.append(gpa, .{
        .rect = .{ .x = scr.scaleX(100) + @divTrunc(scr.scaleX(240) - width, 2), .y = scr.scaleY(60) - sep, .w = width, .h = sep },
        .back = wings.black,
        .relief = .simple,
    });
    const name2_font = scr.createFont(std.fmt.bufPrint(&name_buf, "URW Gothic L,Nimbus Sans L:pixelsize={d}:antialias=true", .{scr.scaleY(16)}) catch "") catch null;
    if (name2_font) |f| _ = try d.keepFont(f);
    try d.labels.append(gpa, .{
        .rect = .{ .x = scr.scaleX(100), .y = scr.scaleY(60), .w = scr.scaleX(240), .h = scr.scaleY(24) },
        .text = "Compositor for Wayland",
        .font = name2_font,
        .alignment = .center,
    });
    try d.labels.append(gpa, .{
        .rect = .{ .x = scr.scaleX(30), .y = scr.scaleY(95), .w = scr.scaleX(310), .h = scr.scaleY(16) },
        .text = "Version " ++ build_options.version ++ ", based on Window Maker 0.96.0",
        .alignment = .right,
    });

    try d.frames.append(gpa, .{ .rect = box, .relief = .groove, .title = "Session", .font = scr.bold });
    var key_w: i32 = 0;
    var keys = std.mem.splitScalar(u8, facts.keys.items, '\n');
    while (keys.next()) |k| key_w = @max(key_w, wings.textWidth(small, k));
    // A label pads its text by 4 pixels on each side.
    const facts_y = box.y + title_h + scr.scaleY(4);
    const key_x = box.x + scr.scaleX(6);
    const value_x = key_x + key_w + 8;
    try d.labels.append(gpa, .{
        .rect = .{ .x = key_x, .y = facts_y, .w = key_w + 8, .h = facts.lines * lh },
        .text = d.dupe(facts.keys.items),
        .font = small,
        .alignment = .right,
    });
    try d.labels.append(gpa, .{
        .rect = .{ .x = value_x, .y = facts_y, .w = box.x + box.w - scr.scaleX(8) - value_x, .h = facts.lines * lh },
        .text = d.dupe(facts.values.items),
        .font = small,
    });
    try d.labels.append(gpa, .{
        .rect = .{ .x = box.x, .y = copyright_y, .w = pw - box.x, .h = (1 + @as(i32, wm_copyrights.len)) * lh },
        .text = infoCopyright(d),
        .font = small,
    });
    try ui.openDialog(d);
    return d;
}

/// Window Maker's notices in one sentence: "Copyright © A, © B and © C".
const wm_copyright_sentence = blk: {
    var s: []const u8 = "";
    for (wm_copyrights, 0..) |l, i| {
        const sep = if (i == 0) "Copyright \xc2\xa9 " else if (i + 1 == wm_copyrights.len) " and \xc2\xa9 " else ", \xc2\xa9 ";
        s = s ++ sep ++ l;
    }
    break :blk s;
};

/// The Legal panel's licence paragraphs, which follow the copyright.
const license_text =
    "    WayStep is free software; you can redistribute it and/or " ++
    "modify it under the terms of the GNU General Public License as " ++
    "published by the Free Software Foundation; either version 2 of the " ++
    "License, or (at your option) any later version.\n\n" ++
    "    WayStep is distributed in the hope that it will be useful, " ++
    "but WITHOUT ANY WARRANTY; without even the implied warranty " ++
    "of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. " ++
    "See the GNU General Public License for more details.\n\n" ++
    "    You should have received a copy of the GNU General Public " ++
    "License along with this program; if not, see " ++
    "https://www.gnu.org/licenses/.";

fn legalText(d: *Dialog) []const u8 {
    var yb: [16]u8 = undefined;
    return std.fmt.allocPrint(d.arena.allocator(), "    WayStep is Copyright \xc2\xa9 {s} {s}. It is derived from Window Maker, " ++
        wm_copyright_sentence ++ ".\n\n" ++ license_text, .{ waystepYears(&yb, currentYear()), waystep_holder }) catch license_text;
}

/// `text` with a newline wherever a line `width` wide ends.
fn wrapText(a: std.mem.Allocator, f: *font.WMFont, text: []const u8, width: i32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (rest.len > 0) {
        const n = wings.fitText(rest, f, width, true);
        try out.appendSlice(a, rest[0..n]);
        rest = rest[n..];
        if (rest.len > 0 and rest[0] != '\n') try out.append(a, '\n');
        while (rest.len > 0 and rest[0] == '\n') : (rest = rest[1..]) try out.append(a, '\n');
    }
    return out.items;
}

/// wShowLegalPanel.
pub fn showLegalPanel(ui: *Ui) !*Dialog {
    const scr = &ui.fonts;
    const pw = scr.scaleX(460);
    const ph = scr.scaleY(330);
    const d = try Dialog.create(ui, .legal, "Legal", true, pw, ph);
    errdefer d.destroy();
    const fr: wings.Rect = .{ .x = scr.scaleX(10), .y = scr.scaleY(10), .w = pw - 2 * scr.scaleX(10), .h = ph - 2 * scr.scaleY(10) };
    try d.frames.append(gpa, .{ .rect = fr, .relief = .groove });
    const lw = fr.w - 2 * scr.scaleX(8);
    try d.labels.append(gpa, .{
        .rect = .{ .x = fr.x + scr.scaleX(8), .y = fr.y + scr.scaleY(8), .w = lw, .h = ph - 4 * scr.scaleY(10) },
        // A label draws its text 4 pixels in, and a line can be drawn up
        // to a few hundredths wider than it was measured.
        .text = try wrapText(d.arena.allocator(), scr.normal, legalText(d), lw - 8 - @divTrunc(lw, 32)),
    });
    try ui.openDialog(d);
    return d;
}

// ---- input history and completion (WMInputPanelWithHistory) ----

pub const History = struct {
    file: [:0]u8,
    /// Entry 0 is the text being edited.
    items: std.ArrayList([]u8) = .empty,
    pos: usize = 0,
    prefix: ?[]u8 = null,
    suffix: ?[]u8 = null,
    variants: ?std.ArrayList([]u8) = null,
    varpos: usize = 0,

    /// HistoryFileName: $XDG_STATE_HOME/waystep/History[.name].
    pub fn fileName(ui: *Ui, name: []const u8) ![:0]u8 {
        const env = ui.server.opts.env;
        const state = try xdg_paths.userDir(gpa, env, gnustep_paths.homeDir(env), .state);
        defer gpa.free(state);
        const base = try std.mem.concat(gpa, u8, &.{ state, "/History" });
        defer gpa.free(base);
        if (name.len > 0) return std.mem.concatWithSentinel(gpa, u8, &.{ base, ".", name }, 0);
        return gpa.dupeSentinel(u8, base, 0);
    }

    /// LoadHistory with DialogHistoryLines.
    pub fn load(ui: *Ui, name: []const u8) ?History {
        var h: History = .{ .file = fileName(ui, name) catch return null };
        h.items.append(gpa, gpa.dupe(u8, "") catch return null) catch return null;
        var max = ui.prefs.history_lines;
        const pl = proplist.parseFile(gpa, ui.server.opts.io, std.Io.Dir.cwd(), h.file, null) catch return h;
        defer pl.release();
        if (!pl.isArray()) return h;
        for (pl.items()) |it| {
            const s = it.getString() orelse continue;
            const dup = for (h.items.items) |e| {
                if (std.mem.eql(u8, e, s)) break true;
            } else false;
            if (dup) continue;
            h.items.append(gpa, gpa.dupe(u8, s) catch break) catch break;
            max -= 1;
            if (max <= 0) break;
        }
        return h;
    }

    fn clearVariants(h: *History) void {
        if (h.prefix) |p| gpa.free(p);
        if (h.suffix) |s| gpa.free(s);
        h.prefix = null;
        h.suffix = null;
        if (h.variants) |*v| {
            for (v.items) |s| gpa.free(s);
            v.deinit(gpa);
        }
        h.variants = null;
    }

    pub fn deinit(h: *History) void {
        h.clearVariants();
        for (h.items.items) |s| gpa.free(s);
        h.items.deinit(gpa);
        gpa.free(h.file);
    }

    /// SaveHistory, with `text` as the first entry.
    fn save(h: *History, ui: *Ui, text: []const u8) void {
        gpa.free(h.items.items[0]);
        h.items.items[0] = gpa.dupe(u8, text) catch return;
        const arr = PropList.createArray(gpa) catch return;
        defer arr.release();
        for (h.items.items) |s| {
            const ps = PropList.createString(gpa, s) catch return;
            arr.append(ps) catch {
                ps.release();
                return;
            };
            ps.release();
        }
        if (std.fs.path.dirname(h.file)) |dir| std.Io.Dir.cwd().createDirPath(ui.server.opts.io, dir) catch {};
        arr.writeToFile(ui.server.opts.io, std.Io.Dir.cwd(), h.file) catch
            std.log.warn("could not save the input history to {s}", .{h.file});
    }

    /// handleHistoryKeyPress: Up and Down browse, Tab completes.
    fn key(h: *History, t: *wings.TextField, k: Key) bool {
        var used = true;
        switch (k) {
            .up => if (h.pos + 1 < h.items.items.len) {
                if (h.pos == 0) {
                    if (gpa.dupe(u8, t.text.items)) |cur| {
                        gpa.free(h.items.items[0]);
                        h.items.items[0] = cur;
                    } else |_| {}
                }
                h.pos += 1;
                t.setText(gpa, h.items.items[h.pos]) catch return true;
            },
            .down => if (h.pos > 0) {
                h.pos -= 1;
                t.setText(gpa, h.items.items[h.pos]) catch return true;
            },
            .tab => {
                if (h.variants == null) {
                    h.prefix = gpa.dupe(u8, t.text.items[0..t.cursor]) catch null;
                    h.suffix = gpa.dupe(u8, t.text.items[t.cursor..]) catch null;
                    h.variants = complete.generateVariants(h.prefix orelse "") catch null;
                    h.varpos = 0;
                }
                if (h.variants) |v| if (h.prefix != null and h.suffix != null) {
                    h.varpos += 1;
                    if (h.varpos > v.items.len) h.varpos = 0;
                    const added = if (h.varpos > 0) v.items[h.varpos - 1] else "";
                    const text = std.mem.concat(gpa, u8, &.{ h.prefix.?, added, h.suffix.? }) catch return true;
                    defer gpa.free(text);
                    t.setText(gpa, text) catch return true;
                    t.setCursor(h.prefix.?.len + added.len);
                };
                return true;
            },
            else => used = false,
        }
        h.clearVariants();
        return used;
    }
};

test "the Info panel's output lines round the refresh rate and scale" {
    const a = std.testing.allocator;
    const cases = [_]struct { enabled: bool, refresh: i32, scale: f32, want: []const u8 }{
        .{ .enabled = true, .refresh = 59940, .scale = 1.5, .want = "DP-1: 1920\xc3\x971080 @ 59.94 Hz, scale 1.5" },
        .{ .enabled = true, .refresh = 143998, .scale = 1, .want = "DP-1: 1920\xc3\x971080 @ 144 Hz, scale 1" },
        .{ .enabled = true, .refresh = 0, .scale = 1.3333334, .want = "DP-1: 1920\xc3\x971080, scale 1.33" },
        .{ .enabled = false, .refresh = 60000, .scale = 2, .want = "DP-1: off" },
    };
    for (cases) |t| {
        const got = try outputLine(a, "DP-1", t.enabled, 1920, 1080, t.refresh, t.scale);
        defer a.free(got);
        try std.testing.expectEqualStrings(t.want, got);
    }
}

test "WayStep's copyright years run from its first year to this one" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("2026", waystepYears(&buf, 2026));
    try std.testing.expectEqualStrings("2026-2028", waystepYears(&buf, 2028));
}
