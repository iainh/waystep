//! The window inspector (winspector.c): the Inspector panel a window's
//! Attributes... entry opens, with its five pages, Reload, Apply and Save,
//! and Select window. It edits the window's WindowAttributes the way
//! Window Maker does and saves them to the user domain. Browse uses the
//! desktop's file chooser (filechooser.zig) instead of Window Maker's icon
//! chooser.

const std = @import("std");
const c = @import("c");
const View = @import("view.zig").View;
const Server = @import("server.zig").Server;
const client = @import("wm/client.zig");
const wattr = @import("wstk").defaults.window_attributes;
const proplist = @import("wstk").proplist;
const PropList = proplist.PropList;
const dock = @import("dock.zig");
const raster = @import("wstk").raster;
const filechooser = @import("filechooser.zig");
const session = @import("session.zig");
const cursors = @import("cursors.zig");
const wings = @import("wstk").wings;
const dialog = @import("ui/dialog.zig");
const Dialog = dialog.Dialog;
const Ui = @import("ui/ui.zig").Ui;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.inspector);

const pwidth = 290;
const pheight = 360;

const Spec = struct { a: wattr.Attribute, caption: []const u8, description: []const u8 };

const window_attribute = [_]Spec{
    .{ .a = .no_titlebar, .caption = "Disable titlebar", .description = "Remove the titlebar of this window.\nTo access the window commands menu of a window\nwithout its titlebar, press Control+Esc (or the\nequivalent shortcut, if you changed the default\nsettings)." },
    .{ .a = .no_resizebar, .caption = "Disable resizebar", .description = "Remove the resizebar of this window." },
    .{ .a = .no_close_button, .caption = "Disable close button", .description = "Remove the `close window' button of this window." },
    .{ .a = .no_miniaturize_button, .caption = "Disable miniaturize button", .description = "Remove the `miniaturize window' button of the window." },
    .{ .a = .no_border, .caption = "Disable border", .description = "Remove the 1 pixel black border around the window." },
    .{ .a = .floating, .caption = "Keep on top (floating)", .description = "Keep the window over other windows, not allowing\nthem to cover it." },
    .{ .a = .sunken, .caption = "Keep at bottom (sunken)", .description = "Keep the window under all other windows." },
    .{ .a = .omnipresent, .caption = "Omnipresent", .description = "Make window present in all workspaces." },
    .{ .a = .start_miniaturized, .caption = "Start miniaturized", .description = "Make the window be automatically miniaturized when it's\nfirst shown." },
    .{ .a = .start_maximized, .caption = "Start maximized", .description = "Make the window be automatically maximized when it's\nfirst shown." },
    .{ .a = .full_maximize, .caption = "Full screen maximization", .description = "Make the window use the whole screen space when it's\nmaximized. The titlebar and resizebar will be moved\nto outside the screen." },
};

const advanced_option = [_]Spec{
    .{ .a = .no_bind_keys, .caption = "Do not bind keyboard shortcuts", .description = "Do not bind keyboard shortcuts from WayStep\nwhen this window is focused. This will allow the\nwindow to receive all key combinations regardless\nof your shortcut configuration." },
    .{ .a = .no_bind_mouse, .caption = "Do not bind mouse clicks", .description = "Do not bind mouse actions, such as `Alt'+drag\nin the window (when Alt is the modifier you have\nconfigured)." },
    .{ .a = .skip_window_list, .caption = "Do not show in the window list", .description = "Do not list the window in the window list menu." },
    .{ .a = .skip_switchpanel, .caption = "Do not show in the switch panel", .description = "Do not include in switch panel while cycling windows." },
    .{ .a = .no_focusable, .caption = "Do not let it take focus", .description = "Do not let the window take keyboard focus when you\nclick on it." },
    .{ .a = .dont_move_off, .caption = "Keep inside screen", .description = "Do not allow the window to move itself completely\noutside the screen. For bug compatibility.\n" },
    .{ .a = .no_hide_others, .caption = "Ignore 'Hide Others'", .description = "Do not hide the window when issuing the\n`HideOthers' command." },
    .{ .a = .dont_save_session, .caption = "Ignore 'Save Session'", .description = "Do not save the associated application in the\nsession's state, so that it won't be restarted\ntogether with other applications when WayStep\nstarts." },
    .{ .a = .emulate_appicon, .caption = "Emulate application icon", .description = "Make this window act as an application that provides\nenough information to WayStep for a dockable\napplication icon to be created." },
    .{ .a = .focus_across_wksp, .caption = "Focus across workspaces", .description = "Allow WayStep to switch workspace to satisfy\na focus request (annoying)." },
    .{ .a = .no_miniaturizable, .caption = "Do not let it be minimized", .description = "Do not let the window of this application be\nminimized.\n" },
    .{ .a = .ignore_decoration_changes, .caption = "Ignore decoration changes", .description = "Ignore any request from the application to change\nwindow decorations (like hiding the titlebar).\n" },
};

const application_attr = [_]Spec{
    .{ .a = .start_hidden, .caption = "Start hidden", .description = "Automatically hide application when it's started." },
    .{ .a = .no_appicon, .caption = "No application icon", .description = "Disable the application icon for the application.\nNote that you won't be able to dock it anymore,\nand any icons that are already docked will stop\nworking correctly." },
    .{ .a = .shared_appicon, .caption = "Shared application icon", .description = "Use a single shared application icon for all of\nthe instances of this application.\n" },
};

const spec_text = "The configuration will apply to all\nwindows that have their WM_CLASS\nproperty set to the above selected\nname, when saved.";
const page_names = [_][]const u8{ "Window Specification", "Window Attributes", "Advanced Options", "Icon and Initial Workspace", "Application Specific" };

/// The open inspectors (panelList).
var panels: std.ArrayList(*Inspector) = .empty;

const Inspector = struct {
    view: *View,
    d: *Dialog,
    /// The window's application, when it has one (wApplicationOf the
    /// main window).
    has_app: bool,
    /// wwin->fake_group: the window shares its application's icon.
    fake_group: bool,
    icon_pix: ?wings.Pixmap = null,
    chooser: ?*filechooser.Request = null,

    // Button indices.
    save: usize = 0,
    apply: usize = 0,
    revert: usize = 0,
    default_rb: usize = 0,
    both_rb: ?usize = null,
    inst_rb: ?usize = null,
    cls_rb: ?usize = null,
    sel_win: usize = 0,
    attr0: usize = 0,
    more0: usize = 0,
    browse: usize = 0,
    alw: usize = 0,
    app0: ?usize = null,
    // Labels, frames and pop-up buttons.
    spec_lbl: usize = 0,
    icon_lbl: usize = 0,
    file_lbl: usize = 0,
    frm_spec: usize = 0,
    frm_attr: usize = 0,
    frm_more: usize = 0,
    frm_icon: usize = 0,
    frm_ws: usize = 0,
    frm_app: ?usize = null,
    const pop_page = 0;
    const pop_ws = 1;
    const fld_file = 0;

    fn btn(p: *Inspector, i: usize) *wings.Button {
        return &p.d.buttons.items[i];
    }

    fn selected(p: *Inspector, i: ?usize) bool {
        return if (i) |x| p.btn(x).state.on else false;
    }

    fn server(p: *const Inspector) *Server {
        return p.view.server;
    }

    fn fileText(p: *Inspector) []const u8 {
        return p.d.fields.items[fld_file].text.items;
    }
};

fn instance(v: *const View) ?[]const u8 {
    return @import("icons.zig").Icons.instanceClass(v)[0];
}

fn class(v: *const View) ?[]const u8 {
    return @import("icons.zig").Icons.instanceClass(v)[1];
}

/// The flag the client's hints set, for the attributes client_flags has.
fn hintFlag(f: client.ClientFlags, a: wattr.Attribute) bool {
    inline for (comptime std.enums.values(wattr.Attribute)) |x| {
        if (x == a) {
            if (@hasField(client.ClientFlags, @tagName(x))) return @field(f, @tagName(x));
            return false;
        }
    }
    return false;
}

/// WFLAGP: the user's attribute when defined, else the client's.
fn flagp(v: *const View, a: wattr.Attribute) bool {
    if (v.user.mask.contains(a)) return v.user.attr.contains(a);
    return hintFlag(v.hint_flags, a);
}

fn setUser(u: *client.UserAttributes, a: wattr.Attribute, on: bool) void {
    u.attr.setPresent(a, on);
    u.mask.insert(a);
}

/// wWindowSetupInitialAttributes' sanity checks, and at manage time
/// (`managing`) the attributes a shared application icon resets.
fn sanitize(v: *View, managing: bool) void {
    const u = &v.user;
    const app = v.iconic.app;
    if (u.attr.contains(.no_appicon) and u.mask.contains(.no_appicon)) u.attr.remove(.emulate_appicon);
    // An application that exists is not emulated; at manage time the
    // window's own application does not exist yet.
    if (app) |a| if (!managing or a.leader != v) u.attr.remove(.emulate_appicon);
    if (v.transientOwner() != null) u.attr.remove(.emulate_appicon);
    if (u.attr.contains(.sunken) and u.mask.contains(.sunken) and u.attr.contains(.floating) and u.mask.contains(.floating))
        u.attr.remove(.sunken);
    if (managing and app != null and flagp(v, .shared_appicon)) {
        for ([_]wattr.Attribute{ .no_miniaturizable, .no_resizebar, .no_close_button, .no_miniaturize_button, .no_border }) |a|
            setUser(u, a, false);
    }
}

fn panelOf(d: *Dialog) *Inspector {
    return @ptrCast(@alignCast(d.ctx.?));
}

fn find(v: *const View) ?*Inspector {
    for (panels.items) |p| if (p.view == v) return p;
    return null;
}

/// flags.inspector_open.
pub fn isOpen(v: *const View) bool {
    return find(v) != null;
}

/// wShowInspectorForWindow.
pub fn show(v: *View) void {
    if (isOpen(v)) return;
    const ui = v.server.ui;
    ui.help.setEnabled(ui.prefs.help_balloon);
    const fv = v.frame;
    var x = v.frame_x + @divTrunc(fv.width, 2);
    var y = v.frame_y + fv.top_width * 2;
    const scr_w = v.server.icons.scr_width;
    const scr_h = v.server.icons.scr_height;
    if (y + pheight > scr_h) y = scr_h - pheight - 30;
    if (x + pwidth > scr_w) x = scr_w - pwidth;
    sanitize(v, true);
    create(v, x, y, false) catch |e| log.err("cannot show the inspector: {t}", .{e});
}

/// wCloseInspectorForWindow.
pub fn close(v: *View) void {
    const p = find(v) orelse return;
    p.d.ui.closeDialog(p.d);
}

/// The window is unmanaged: its inspector closes.
pub fn viewGone(v: *View) void {
    const p = find(v) orelse return;
    // The window is going: nothing repaints it.
    p.d.owner = null;
    close(v);
}

fn create(v: *View, x: i32, y: i32, show_select: bool) !void {
    const ui = v.server.ui;
    const scr = &ui.fonts;
    const d = try Dialog.create(ui, .panel, "Inspector", true, pwidth, pheight);
    errdefer d.destroy();
    const p = try gpa.create(Inspector);
    p.* = .{
        .view = v,
        .d = d,
        .has_app = v.iconic.app != null,
        .fake_group = v.iconic.app != null and flagp(v, .shared_appicon),
    };
    d.ctx = p;
    d.owner = v;
    d.on_destroy = onDestroy;
    d.on_button = onButton;
    d.on_popup = onPopup;
    d.on_field_return = onFieldReturn;
    try panels.append(gpa, p);

    const inst = instance(v);
    const cls = class(v);
    const nf = scr.normal;
    // Group titles are bold.
    const bf = scr.bold;

    // The command buttons.
    const bw = (pwidth - 2 * 15 - 2 * 10) / 3;
    p.save = d.buttons.items.len;
    var save: wings.Button = .{ .rect = .{ .x = 2 * (bw + 10) + 15, .y = pheight - 40, .w = bw, .h = 28 }, .text = "Save" };
    if (session.flags.no_updates or (inst == null and cls == null)) save.state.enabled = false;
    try d.addButton(save, .other);
    p.apply = d.buttons.items.len;
    try d.addButton(.{ .rect = .{ .x = bw + 10 + 15, .y = pheight - 40, .w = bw, .h = 28 }, .text = "Apply" }, .other);
    p.revert = d.buttons.items.len;
    try d.addButton(.{ .rect = .{ .x = 15, .y = pheight - 40, .w = bw, .h = 28 }, .text = "Reload" }, .other);

    // The page selection.
    // Each widget goes into the panel before it is filled in, so the
    // panel frees it if filling it in fails.
    const page = try d.popups.addOne(gpa);
    page.* = .{ .rect = .{ .x = 25, .y = 15, .w = pwidth - 50, .h = 20 } };
    for (page_names) |n| try page.add(gpa, n);

    // Window Specification.
    const fw = pwidth - 2 * 15;
    p.frm_spec = d.frames.items.len;
    try d.frames.append(gpa, .{ .rect = .{ .x = 15, .y = 65, .w = fw, .h = 145 }, .title = "Window Specification", .font = bf });
    const sx = 15;
    const sy = 65;
    p.default_rb = d.buttons.items.len;
    try d.addButton(.{ .rect = .{ .x = sx + 10, .y = sy + 78, .w = fw - 20, .h = 20 }, .text = "Defaults for all windows", .kind = .{ .radio = 1 } }, .other);
    if (inst != null and cls != null) {
        p.both_rb = d.buttons.items.len;
        try d.addButton(.{ .rect = .{ .x = sx + 10, .y = sy + 18, .w = fw - 20, .h = 20 }, .text = try std.fmt.allocPrint(d.arena.allocator(), "{s}.{s}", .{ inst.?, cls.? }), .kind = .{ .radio = 1 } }, .other);
    }
    if (inst) |i| {
        p.inst_rb = d.buttons.items.len;
        try d.addButton(.{ .rect = .{ .x = sx + 10, .y = sy + 38, .w = fw - 20, .h = 20 }, .text = d.dupe(i), .kind = .{ .radio = 1 } }, .other);
    }
    if (cls) |cl| {
        p.cls_rb = d.buttons.items.len;
        try d.addButton(.{ .rect = .{ .x = sx + 10, .y = sy + 58, .w = fw - 20, .h = 20 }, .text = d.dupe(cl), .kind = .{ .radio = 1 } }, .other);
    }
    p.sel_win = d.buttons.items.len;
    try d.addButton(.{ .rect = .{ .x = sx + 20, .y = sy + 145 - 24 - 10, .w = fw - 2 * 10 - 20, .h = 24 }, .text = "Select window" }, .other);
    p.spec_lbl = d.labels.items.len;
    try d.labels.append(gpa, .{ .rect = .{ .x = 15, .y = 210, .w = fw, .h = 100 }, .text = spec_text, .wrap = true });

    // Window Attributes.
    p.frm_attr = d.frames.items.len;
    try d.frames.append(gpa, .{ .rect = .{ .x = 15, .y = 45, .w = fw, .h = 250 }, .title = "Attributes", .font = bf });
    p.attr0 = d.buttons.items.len;
    for (window_attribute, 0..) |a, i_| {
        const i: i32 = @intCast(i_);
        var b: wings.Button = .{ .rect = .{ .x = 15 + 10, .y = 45 + 20 * (i + 1), .w = fw - 15, .h = 20 }, .text = a.caption, .kind = .check };
        b.state.on = flagp(v, a.a);
        b.balloon = a.description;
        try d.addButton(b, .other);
    }

    // Advanced Options.
    p.frm_more = d.frames.items.len;
    try d.frames.append(gpa, .{ .rect = .{ .x = 15, .y = 45, .w = fw, .h = 265 }, .title = "Advanced", .font = bf });
    p.more0 = d.buttons.items.len;
    for (advanced_option, 0..) |a, i_| {
        const i: i32 = @intCast(i_);
        var b: wings.Button = .{ .rect = .{ .x = 15 + 10, .y = 45 + 20 * (i + 1) - 4, .w = fw - 15, .h = 20 }, .text = a.caption, .kind = .check };
        b.state.on = flagp(v, a.a);
        b.balloon = a.description;
        try d.addButton(b, .other);
    }

    // Icon and Initial Workspace.
    const ix = 15;
    const iy = 50;
    p.frm_icon = d.frames.items.len;
    try d.frames.append(gpa, .{ .rect = .{ .x = ix, .y = iy, .w = pwidth - 2 * 15, .h = 170 }, .title = "Miniwindow Image", .font = bf });
    p.icon_lbl = d.labels.items.len;
    try d.labels.append(gpa, .{ .rect = .{ .x = ix + pwidth - 2 * 15 - 22 - 64, .y = iy + 20, .w = 64, .h = 64 }, .relief = .groove, .image_position = .image_only });
    p.browse = d.buttons.items.len;
    try d.addButton(.{ .rect = .{ .x = ix + 22, .y = iy + 32, .w = 120, .h = 26 }, .text = "Browse..." }, .other);
    p.file_lbl = d.labels.items.len;
    try d.labels.append(gpa, .{ .rect = .{ .x = ix + 20, .y = iy + 85, .w = pwidth - 2 * 15 - 2 * 20, .h = 14 }, .text = "Icon filename:" });
    const tf = try d.fields.addOne(gpa);
    tf.* = wings.TextField.init(nf, .{ .x = ix + 20, .y = iy + 105, .w = pwidth - 2 * 20 - 2 * 15, .h = 20 });
    try tf.setText(gpa, wattr.iconFile(v.server.settings.attributes, inst, cls, false, ignoreWarning) orelse "");
    p.alw = d.buttons.items.len;
    var alw: wings.Button = .{ .rect = .{ .x = ix + 20, .y = iy + 130, .w = pwidth - 2 * 15 - 2 * 15, .h = 30 }, .text = "Ignore client supplied icon", .kind = .check };
    alw.state.on = flagp(v, .always_user_icon);
    try d.addButton(alw, .other);

    p.frm_ws = d.frames.items.len;
    try d.frames.append(gpa, .{ .rect = .{ .x = 15, .y = 225, .w = pwidth - 2 * 15, .h = 70 }, .title = "Initial Workspace", .font = bf, .balloon = "The workspace to place the window when it's first shown." });
    const wsp = try d.popups.addOne(gpa);
    wsp.* = .{ .rect = .{ .x = 15 + 20, .y = 225 + 30, .w = pwidth - 2 * 15 - 2 * 20, .h = 20 } };
    try wsp.add(gpa, "Nowhere in particular");
    const wss = v.server.workspaces.list.items;
    for (wss) |w| try wsp.add(gpa, d.dupe(w.name));
    const n = startWorkspace(v, inst, cls);
    wsp.selected = if (n >= 0 and n < wss.len) @intCast(n + 1) else 0;

    // Application Specific.
    const more_emulate = p.more0 + 7;
    if (p.has_app) {
        const app = v.iconic.app.?;
        const desc = app.leader orelse v;
        p.frm_app = d.frames.items.len;
        try d.frames.append(gpa, .{ .rect = .{ .x = 15, .y = 50, .w = fw, .h = 240 }, .title = "Application Attributes", .font = bf });
        p.app0 = d.buttons.items.len;
        for (application_attr, 0..) |a, i_| {
            const i: i32 = @intCast(i_);
            var b: wings.Button = .{ .rect = .{ .x = 15 + 10, .y = 50 + 20 * (i + 1), .w = 205, .h = 20 }, .text = a.caption, .kind = .check };
            b.state.on = flagp(desc, a.a);
            b.balloon = a.description;
            try d.addButton(b, .other);
        }
        const emulate = flagp(v, .emulate_appicon);
        p.btn(p.app0.? + 1).state.enabled = !emulate;
        p.btn(more_emulate).state.enabled = emulate;
    } else {
        p.btn(more_emulate).state.enabled = v.transientOwner() == null and inst != null and cls != null;
        d.popups.items[Inspector.pop_page].items.items[4].enabled = false;
    }

    // A transient has no miniaturize button.
    p.btn(p.attr0 + 3).state.enabled = v.transientOwner() == null;
    if (inst == null and cls == null) d.popups.items[Inspector.pop_page].items.items[0].enabled = false;

    d.popups.items[Inspector.pop_page].selected = if (show_select) 0 else 1;
    changePage(p);

    d.win.moveTo(x, y);
    const sel = p.both_rb orelse p.inst_rb orelse p.cls_rb orelse p.default_rb;
    p.btn(sel).state.on = true;
    selectSpecification(p, sel);
    try ui.openDialog(d);
    _ = showIconFor(p, inst, cls, .revert_to_default);
    d.paint();
}

fn ignoreWarning(_: []const u8) void {}

fn startWorkspace(v: *const View, inst: ?[]const u8, cls: ?[]const u8) i32 {
    var names: [64][]const u8 = undefined;
    const wss = v.server.workspaces.list.items;
    const count = @min(wss.len, names.len);
    for (wss[0..count], 0..) |w, i| names[i] = w.name;
    return wattr.startWorkspace(v.server.settings.attributes, inst, cls, names[0..count], ignoreWarning);
}

/// changePage: the selected page's widgets are shown, the others hidden.
fn changePage(p: *Inspector) void {
    const d = p.d;
    const page = d.popups.items[Inspector.pop_page].selected;
    const B = struct {
        fn range(q: *Inspector, from: usize, count: usize, on: bool) void {
            for (q.d.buttons.items[from..][0..count]) |*b| b.hidden = !on;
        }
    };
    const on0 = page == 0;
    d.frames.items[p.frm_spec].hidden = !on0;
    d.labels.items[p.spec_lbl].hidden = !on0;
    B.range(p, p.default_rb, p.sel_win - p.default_rb + 1, on0);
    d.frames.items[p.frm_attr].hidden = page != 1;
    B.range(p, p.attr0, window_attribute.len, page == 1);
    d.frames.items[p.frm_more].hidden = page != 2;
    B.range(p, p.more0, advanced_option.len, page == 2);
    const on3 = page == 3;
    d.frames.items[p.frm_icon].hidden = !on3;
    d.frames.items[p.frm_ws].hidden = !on3;
    d.labels.items[p.icon_lbl].hidden = !on3;
    d.labels.items[p.file_lbl].hidden = !on3;
    d.buttons.items[p.browse].hidden = !on3;
    d.buttons.items[p.alw].hidden = !on3;
    d.fields.items[Inspector.fld_file].hidden = !on3;
    d.popups.items[Inspector.pop_ws].hidden = !on3;
    if (p.frm_app) |f| {
        d.frames.items[f].hidden = page != 4;
        B.range(p, p.app0.?, application_attr.len, page == 4);
    }
}

/// selectSpecification.
fn selectSpecification(p: *Inspector, b: usize) void {
    const v = p.view;
    const inst = instance(v);
    const cls = class(v);
    p.btn(p.apply).state.enabled = !(b == p.default_rb and (inst != null or cls != null));
    var buf: [256]u8 = undefined;
    const t = std.fmt.bufPrintSentinel(&buf, "Inspecting  {s}.{s}", .{ inst orelse "?", cls orelse "?" }, 0) catch return;
    p.d.win.frame.setTitle(t.ptr);
}

const IconFlags = enum { use_text_field, revert_to_default };

fn ignoreAnswer(_: ?*anyopaque, _: dialog.Answer) void {}

fn errorDialog(p: *Inspector, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(gpa, fmt, args) catch return;
    defer gpa.free(msg);
    p.d.ui.messageDialog("Error", msg, "OK", null, null, ignoreAnswer, null);
}

/// showIconFor: the icon label shows the text field's file, or with
/// `revert_to_default` the database's (which goes into the field).
/// Returns false when the file cannot be found or loaded.
fn showIconFor(p: *Inspector, inst: ?[]const u8, cls: ?[]const u8, flags: IconFlags) bool {
    const d = p.d;
    var owned: ?[]u8 = null;
    defer if (owned) |o| gpa.free(o);
    var file: ?[]const u8 = null;
    switch (flags) {
        .use_text_field => {
            const t = p.fileText();
            if (t.len > 0) file = t;
        },
        .revert_to_default => if (wattr.iconFile(p.server().settings.attributes, inst, cls, false, ignoreWarning)) |db| {
            owned = gpa.dupe(u8, db) catch return false;
            file = owned;
            d.fields.items[Inspector.fld_file].setText(gpa, db) catch return false;
        },
    }
    var pix: ?wings.Pixmap = null;
    if (file) |f| {
        const path = dock.findFile(p.server().settings.iconSource(), f) orelse {
            errorDialog(p, "Could not find icon \"{s}\" specified for this window", .{f});
            return false;
        };
        defer gpa.free(path);
        const img = raster.loadImage(gpa, path, .{}) catch |e| {
            errorDialog(p, "Could not open specified icon \"{s}\":{t}", .{ f, e });
            return false;
        };
        defer img.release();
        pix = wings.Pixmap.of(img, null);
    }
    if (p.icon_pix) |*old| old.deinit();
    p.icon_pix = pix;
    d.labels.items[p.icon_lbl].image = if (p.icon_pix) |*x| x else null;
    return true;
}

fn onDestroy(d: *Dialog) void {
    const p = panelOf(d);
    for (panels.items, 0..) |x, i| if (x == p) {
        _ = panels.swapRemove(i);
        break;
    };
    d.ui.cancelSelect(p);
    if (p.chooser) |r| filechooser.cancel(r);
    if (p.icon_pix) |*x| x.deinit();
    gpa.destroy(p);
}

fn onButton(d: *Dialog, i: usize) void {
    const p = panelOf(d);
    if (i == p.save) {
        saveSettings(p);
    } else if (i == p.apply) {
        applySettings(p);
    } else if (i == p.revert) {
        revertSettings(p);
    } else if (i == p.sel_win) {
        selectWindow(p);
    } else if (i == p.browse) {
        chooseIcon(p);
    } else if (i == p.default_rb or i == p.both_rb or i == p.inst_rb or i == p.cls_rb) {
        selectSpecification(p, i);
    }
    // The panel may be gone (Select window replaced it).
    for (panels.items) |x| if (x == p) return d.paint();
}

fn onPopup(d: *Dialog, index: usize) void {
    if (index == Inspector.pop_page) changePage(panelOf(d));
    d.paint();
}

/// textEditedObserver: Return in the icon file name.
fn onFieldReturn(d: *Dialog, _: usize) void {
    _ = showIconFor(panelOf(d), null, null, .use_text_field);
    d.paint();
}

// ---- Select window ----

/// selectWindow: the next click picks the window to inspect instead.
fn selectWindow(p: *Inspector) void {
    p.d.labels.items[p.spec_lbl].text = "Click in the window you wish to inspect.";
    p.d.ui.startSelect(p, onSelected);
}

fn onSelected(ctx: *anyopaque, picked: ?*View) void {
    const p: *Inspector = @ptrCast(@alignCast(ctx));
    if (picked) |w| if (w != p.view and !isOpen(w)) {
        const x = p.d.win.x;
        const y = p.d.win.y;
        sanitize(w, true);
        create(w, x, y, true) catch |e| log.err("cannot show the inspector: {t}", .{e});
        p.d.ui.closeDialog(p.d);
        return;
    };
    p.d.labels.items[p.spec_lbl].text = spec_text;
    p.d.paint();
}

// ---- Browse ----

fn chooseIcon(p: *Inspector) void {
    p.btn(p.browse).state.enabled = false;
    p.chooser = filechooser.open(p.server().loop, "Choose Icon", onIconChosen, p) catch {
        log.warn("no file chooser", .{});
        p.btn(p.browse).state.enabled = true;
        return;
    };
}

fn onIconChosen(ctx: ?*anyopaque, path: ?[]const u8) void {
    const p: *Inspector = @ptrCast(@alignCast(ctx.?));
    p.chooser = null;
    if (path) |f| {
        p.d.fields.items[Inspector.fld_file].setText(gpa, f) catch return;
        _ = showIconFor(p, null, null, .use_text_field);
    }
    p.btn(p.browse).state.enabled = true;
    p.d.paint();
}

// ---- Apply, Reload and Save ----

/// applySettings.
fn applySettings(p: *Inspector) void {
    const v = p.view;
    const s = v.server;
    const old_skip = flagp(v, .skip_window_list);
    _ = showIconFor(p, null, null, .use_text_field);
    for (window_attribute, 0..) |a, i| setUser(&v.user, a.a, p.btn(p.attr0 + i).state.on);
    for (advanced_option, 0..) |a, i| setUser(&v.user, a.a, p.btn(p.more0 + i).state.on);
    setUser(&v.user, .always_user_icon, p.btn(p.alw).state.on);
    if (flagp(v, .no_titlebar) and v.shaded) v.unshade();
    syncFlags(v);

    const level: @TypeOf(v.level) = if (flagp(v, .floating)) .floating else if (flagp(v, .sunken)) .sunken else .normal;
    if (level != v.level) v.changeLevel(level);
    v.omnipresent = flagp(v, .omnipresent);
    const skip = flagp(v, .skip_window_list);
    if (skip != old_skip) s.menus.updateSwitchMenu(v, !skip) else s.menus.sync();
    if (v.mapped) v.configureBorders();

    const app = v.iconic.app orelse return;
    const desc = app.leader orelse v;
    for (application_attr, 0..) |a, i| setUser(&desc.user, a.a, p.btn(p.app0.? + i).state.on);
    syncFlags(desc);
    s.icons.showAppIcon(app, !flagp(desc, .no_appicon));
    const file = p.fileText();
    if (flagp(v, .always_user_icon) and file.len == 0) {
        p.d.ui.messageDialog("Warning", "Ignore client supplied icon is set, but icon filename textbox is empty. Using client supplied icon", "OK", null, null, ignoreAnswer, null);
        setUser(&v.user, .always_user_icon, false);
        syncFlags(v);
        p.btn(p.alw).state.on = false;
    }
    if (flagp(v, .always_user_icon)) {
        if (app.app_icon) |ai| _ = s.icons.changeImageFile(ai, file);
    }
}

/// The window's flags after its user attributes changed: the attribute
/// set the frame and bindings read, and client_flags merged with them.
fn syncFlags(v: *View) void {
    var set: wattr.Set = .empty;
    for (std.enums.values(wattr.Attribute)) |a| if (flagp(v, a)) set.insert(a);
    if (set.contains(.floating) and set.contains(.sunken)) set.remove(.sunken);
    v.attributes = set;
    inline for (comptime std.enums.values(wattr.Attribute)) |a| {
        if (@hasField(client.ClientFlags, @tagName(a))) @field(v.flags, @tagName(a)) = flagp(v, a);
    }
    v.flags.no_shadeable = flagp(v, .no_titlebar);
}

/// revertSettings.
fn revertSettings(p: *Inspector) void {
    const v = p.view;
    var inst: ?[]const u8 = null;
    var cls: ?[]const u8 = null;
    if (p.selected(p.inst_rb)) {
        inst = instance(v);
    } else if (p.selected(p.cls_rb)) {
        cls = class(v);
    } else if (p.selected(p.both_rb)) {
        inst = instance(v);
        cls = class(v);
    }
    v.user = v.server.settings.userAttributes(instance(v), class(v));
    sanitize(v, false);
    for (window_attribute, 0..) |a, i| p.btn(p.attr0 + i).state.on = flagp(v, a.a);
    for (advanced_option, 0..) |a, i| p.btn(p.more0 + i).state.on = flagp(v, a.a);
    if (p.app0) |a0| if (v.iconic.app) |app| {
        const desc = app.leader orelse v;
        for (application_attr, 0..) |a, i| p.btn(a0 + i).state.on = flagp(desc, a.a);
    };
    p.btn(p.alw).state.on = flagp(v, .always_user_icon);
    _ = showIconFor(p, inst, cls, .revert_to_default);
    const n = startWorkspace(v, inst, cls);
    const wsp = &p.d.popups.items[Inspector.pop_ws];
    wsp.selected = if (n >= 0 and n < v.server.workspaces.list.items.len) @intCast(n + 1) else 0;
    applySettings(p);
}

/// insertAttribute: puts attr = value in `window` when it differs from
/// the "*" default (or, saving the defaults, from No or "").
fn insertAttribute(dict: *PropList, window: *PropList, attr: []const u8, value: []const u8, update_defaults: bool, boolean: bool) bool {
    var def: ?*PropList = null;
    if (!update_defaults) if (dict.getStr("*")) |any| if (any.isDictionary()) {
        def = any.getStr(attr);
    };
    const def_text: ?[]const u8 = if (def) |x| x.getString() else (if (boolean) "No" else "");
    const update = if (boolean)
        getBool(value) != (if (def_text) |t| getBool(t) else false)
    else if (def_text) |t| !std.mem.eql(u8, value, t) else true;
    if (!update) return false;
    const pv = PropList.createString(gpa, value) catch return false;
    defer pv.release();
    window.putStr(attr, pv) catch return false;
    return true;
}

fn getBool(s: []const u8) bool {
    if (s.len == 0) return false;
    return wattr.attributeBool(s, warnBool);
}

fn warnBool(msg: []const u8) void {
    log.warn("{s}", .{msg});
}

/// saveSettings.
fn saveSettings(p: *Inspector) void {
    const v = p.view;
    const s = v.server;
    const settings = s.settings;
    applySettings(p);
    const inst = instance(v);
    const cls = class(v);
    var update_defaults = false;
    var key_buf: [1024]u8 = undefined;
    // The client may have dropped its names since the panel opened.
    const key: []const u8 = if (p.selected(p.inst_rb))
        inst orelse return
    else if (p.selected(p.cls_rb))
        cls orelse return
    else if (p.selected(p.both_rb))
        std.fmt.bufPrint(&key_buf, "{s}.{s}", .{ inst orelse return, cls orelse return }) catch return
    else if (p.btn(p.default_rb).state.on) blk: {
        update_defaults = true;
        break :blk "*";
    } else return;

    const dict = settings.attributes orelse blk: {
        settings.attributes = PropList.createDictionary(gpa) catch return;
        break :blk settings.attributes.?;
    };
    if (!showIconFor(p, null, null, .use_text_field)) return;

    const saved = proplist.case_sensitive;
    proplist.setCaseSensitive(true);
    defer proplist.setCaseSensitive(saved);
    const win_dic = PropList.createDictionary(gpa) catch return;
    defer win_dic.release();
    const app_dic = PropList.createDictionary(gpa) catch return;
    defer app_dic.release();
    var different = false;
    var different2 = false;

    different = insertAttribute(dict, win_dic, "AlwaysUserIcon", if (p.btn(p.alw).state.on) "Yes" else "No", update_defaults, false) or different;
    const icon_file = p.fileText();
    if (icon_file.len > 0) {
        different = insertAttribute(dict, win_dic, "Icon", icon_file, update_defaults, false) or different;
        different2 = insertAttribute(dict, app_dic, "Icon", icon_file, update_defaults, false) or different2;
    }
    const wss = s.workspaces.list.items;
    // The first item is "Nowhere in particular".
    if (p.d.popups.items[Inspector.pop_ws].selected) |sel| {
        if (sel >= 1 and sel - 1 < wss.len)
            different = insertAttribute(dict, win_dic, "StartWorkspace", wss[sel - 1].name, update_defaults, false) or different;
    }

    for (window_attribute, 0..) |a, i|
        different = insertAttribute(dict, win_dic, a.a.key(), if (p.btn(p.attr0 + i).state.on) "Yes" else "No", update_defaults, true) or different;
    for (advanced_option, 0..) |a, i|
        different = insertAttribute(dict, win_dic, a.a.key(), if (p.btn(p.more0 + i).state.on) "Yes" else "No", update_defaults, true) or different;
    if (p.app0) |a0| if (v.iconic.app != null) {
        for (application_attr, 0..) |a, i|
            different2 = insertAttribute(dict, app_dic, a.a.key(), if (p.btn(a0 + i).state.on) "Yes" else "No", update_defaults, true) or different2;
    };

    if (v.iconic.app) |app| {
        // The application's dictionary: its main window's instance.class
        // (or the fake group's identifier, the same here).
        var key2_buf: [1024]u8 = undefined;
        const key2 = std.fmt.bufPrint(&key2_buf, "{s}.{s}", .{ app.instance orelse "", app.class orelse "" }) catch return;
        const own_leader = !p.fake_group and app.leader == v;
        if (own_leader or std.mem.eql(u8, key, key2)) {
            win_dic.merge(app_dic, true) catch return;
            different = different or different2;
        } else {
            dict.removeStr(key2);
            if (different2) dict.putStr(key2, app_dic) catch return;
        }
    }

    dict.removeStr(key);
    if (different) dict.putStr(key, win_dic) catch return;
    settings.writeUserWindowAttributes() catch |e| log.err("could not save WindowAttributes: {t}", .{e});
}
