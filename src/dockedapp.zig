//! The Docked Application Settings panel (dockedapp.c): what it shows for
//! a docked icon, the panel on the WINGs layer, and what OK does with it.
//! `waystepctl icons appsettings` applies the same OK without the panel.
//! Browse uses the desktop's file chooser (filechooser.zig) instead of
//! Window Maker's icon chooser.

const std = @import("std");
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const filechooser = @import("filechooser.zig");
const window_attributes = @import("config/defaults.zig").window_attributes;
const raster = @import("render/raster.zig");
const wings = @import("ui/wings.zig");
const dialog = @import("ui/dialog.zig");
const Dialog = dialog.Dialog;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.dockedapp);

/// The panel's fields.
pub const Fields = struct {
    auto_launch: bool,
    lock: bool,
    command: []const u8,
    paste_command: []const u8,
    drop_command: []const u8,
    icon: []const u8,
};

fn ignoreWarning(_: []const u8) void {}

/// The fields as ShowDockAppSettingsPanel fills them. Borrowed from the
/// icon and the attributes domain.
pub fn fieldsOf(ic: *Icons, ai: *const AppIcon) Fields {
    return .{
        .auto_launch = ai.auto_launch,
        .lock = ai.lock,
        .command = ai.command orelse "",
        .paste_command = ai.paste_command orelse "",
        .drop_command = ai.dnd_command orelse "",
        .icon = window_attributes.iconFile(ic.server.settings.attributes, ai.wm_instance, ai.wm_class, false, ignoreWarning) orelse "",
    };
}

/// What the open panel keeps: the icon it edits and its label's image.
const Panel = struct {
    ai: *AppIcon,
    icon_pix: ?wings.Pixmap = null,
};

/// Indices of the panel's buttons and text fields.
const btn_autolaunch = 0;
const btn_lock = 1;
const btn_browse = 2;
const btn_ok = 3;
const btn_cancel = 4;
const fld_command = 0;
const fld_paste = 1;
const fld_drop = 2;
const fld_icon = 3;

/// ShowDockAppSettingsPanel, for the menus area's "Settings..." entry.
pub fn show(ic: *Icons, ai: *AppIcon) void {
    if (ai.editing) return;
    open(ic, ai) catch |e| log.info("cannot show the Docked Application Settings panel: {s}", .{@errorName(e)});
}

fn open(ic: *Icons, ai: *AppIcon) !void {
    const ui = ic.server.ui;
    const scr = &ui.fonts;
    const sx = struct {
        s: *const wings.Fonts,
        fn x(self: @This(), v: i32) i32 {
            return self.s.scaleX(v);
        }
        fn y(self: @This(), v: i32) i32 {
            return self.s.scaleY(v);
        }
    }{ .s = scr };
    const icon_size = ic.iconSize();
    const pw = sx.x(300);
    const ph = sx.y(10) + icon_size + sx.y(10) + sx.y(20) + sx.y(2) + sx.y(20) + sx.y(5) +
        sx.y(50) + sx.y(5) + sx.y(70) + sx.y(5) + sx.y(70) + sx.y(5) + sx.y(50) + sx.y(10) + sx.y(24) + sx.y(10);

    const d = try Dialog.create(ui, .panel, "Docked Application Settings", false, pw, ph);
    errdefer d.destroy();
    const p = try gpa.create(Panel);
    p.* = .{ .ai = ai };
    d.ctx = p;
    d.on_destroy = onDestroy;
    d.on_button = onButton;

    // The icon label (updateSettingsPanelIcon fills its image) and the name.
    try d.labels.append(gpa, .{
        .rect = .{ .x = sx.x(10), .y = sx.y(10), .w = icon_size, .h = icon_size },
        .image_position = .image_only,
    });
    const bold = try d.keepFont(try scr.boldOfSize(sx.y(14)));
    const name = if (ai.wm_class != null and std.mem.eql(u8, ai.wm_class.?, "DockApp")) ai.wm_instance else ai.wm_class;
    try d.labels.append(gpa, .{
        .rect = .{
            .x = 2 * sx.x(10) + icon_size,
            .y = sx.y(10) + @divTrunc(icon_size - @as(i32, @intCast(bold.height)), 2),
            .w = sx.x(190),
            .h = sx.y(18),
        },
        .text = if (name) |n| d.dupe(n) else null,
        .font = bold,
    });

    // The vertical box.
    const vb: wings.Rect = .{ .x = sx.x(10), .y = icon_size + 2 * sx.y(10), .w = pw - 2 * sx.x(10), .h = ph - icon_size - 3 * sx.y(10) };
    var vr: [7]wings.Rect = @splat(.{});
    wings.boxLayout(vb.w, vb.h, 0, .vertical, &.{
        .{ .min_size = sx.y(20), .space = sx.y(2) },
        .{ .min_size = sx.y(20), .space = sx.y(5) },
        .{ .min_size = sx.y(50), .space = sx.y(5) },
        .{ .min_size = sx.y(70), .space = sx.y(5) },
        .{ .min_size = sx.y(70), .space = sx.y(5) },
        .{ .min_size = sx.y(50), .space = sx.y(10) },
        .{ .min_size = sx.y(24) },
    }, &vr);
    for (&vr) |*r| {
        r.x += vb.x;
        r.y += vb.y;
    }
    const f = fieldsOf(ic, ai);

    var auto: wings.Button = .{ .rect = vr[0], .text = "Start when WayStep is started", .kind = .check };
    auto.state.on = f.auto_launch;
    try d.addButton(auto, .default);
    var lock: wings.Button = .{ .rect = vr[1], .text = "Lock (prevent accidental removal)", .kind = .check };
    lock.state.on = f.lock;
    try d.addButton(lock, .default);

    const titles = [_][]const u8{ "Application path and arguments", "Command for middle-click launch", "Command for dragged and dropped files", "Icon Image" };
    const texts = [_][]const u8{ f.command, f.paste_command, f.drop_command, f.icon };
    const notes = [_]?[]const u8{ null, "%s will be replaced with current selection", "%d will be replaced with the file name", null };
    for (titles, 0..) |t, i| {
        const fr = vr[2 + i];
        try d.frames.append(gpa, .{ .rect = fr, .title = t, .font = scr.bold });
        const fw = if (i == fld_icon) sx.x(180) else sx.x(260);
        // In the panel before its text is set, so the panel frees it
        // if setting the text fails.
        const tf = try d.fields.addOne(gpa);
        tf.* = wings.TextField.init(scr.normal, .{ .x = fr.x + sx.x(10), .y = fr.y + sx.y(20), .w = fw, .h = sx.y(20) });
        try tf.setText(gpa, texts[i]);
        if (notes[i]) |n| try d.labels.append(gpa, .{
            .rect = .{ .x = fr.x + sx.x(10), .y = fr.y + sx.y(45), .w = sx.x(260), .h = sx.y(18) },
            .text = n,
        });
    }
    const ifr = vr[5];
    try d.addButton(.{ .rect = .{ .x = ifr.x + sx.x(200), .y = ifr.y + sx.y(18), .w = sx.x(70), .h = sx.y(24) }, .text = "Browse..." }, .other);

    // The buttons' box, from its right edge.
    const hb = vr[6];
    var hr: [2]wings.Rect = @splat(.{});
    wings.boxLayout(hb.w, hb.h, 0, .horizontal, &.{
        .{ .min_size = sx.x(80), .end = true },
        .{ .min_size = sx.x(80), .end = true, .space = 5 },
    }, &hr);
    for (&hr) |*r| {
        r.x += hb.x;
        r.y += hb.y;
    }
    var ok: wings.Button = .{ .rect = hr[0], .text = "OK" };
    ok.state.default = true;
    try d.addButton(ok, .default);
    try d.addButton(.{ .rect = hr[1], .text = "Cancel" }, .alternate);

    updateIcon(d);

    // Relative to the head: beside a Dock, else centred.
    var y = ai.y_pos;
    if (y < 0) {
        y = 0;
    } else if (y + ph > ic.scr_height) y = ic.scr_height - ph - 3 * sx.y(10);
    const x = if (ai.dock != null and ai.dock.?.kind == .dock)
        (if (ai.dock.?.on_right_side) @divTrunc(ic.scr_width, 2) else @divTrunc(ic.scr_width, 2) - pw - sx.x(2))
    else
        @divTrunc(ic.scr_width - pw, 2);
    d.win.moveTo(x, y);

    ai.panel = d;
    ai.editing = true;
    try ui.openDialog(d);
}

fn panelOf(d: *Dialog) *Panel {
    return @ptrCast(@alignCast(d.ctx.?));
}

/// DestroyDockAppSettingsPanel.
fn onDestroy(d: *Dialog) void {
    const p = panelOf(d);
    if (p.ai.panel == @as(?*anyopaque, d)) {
        p.ai.panel = null;
        p.ai.editing = false;
    }
    if (p.icon_pix) |*px| px.deinit(gpa);
    gpa.destroy(p);
}

/// updateSettingsPanelIcon: the icon field's image, scaled to fit the
/// icon size and blended with the panel's gray.
fn updateIcon(d: *Dialog) void {
    const p = panelOf(d);
    const ic = icons_mod.the_icons orelse return;
    if (p.icon_pix) |*px| px.deinit(gpa);
    p.icon_pix = null;
    d.labels.items[0].image = null;
    const file = d.fields.items[fld_icon].text.items;
    if (file.len == 0) return;
    const img = ic.loadIconFile(file) orelse {
        log.info("could not find icon {s}, used in a docked application", .{file});
        return;
    };
    defer img.release();
    const size: u32 = @intCast(ic.iconSize());
    var scaled = img;
    var owned: ?*raster.Image = null;
    defer if (owned) |o| o.release();
    if (img.width > size or img.height > size) {
        var nw = img.width;
        var nh = img.height;
        if (nw > size) {
            nw = size;
            nh = size * img.height / img.width;
        }
        if (nh > size) {
            nw = size * img.width / img.height;
            nh = size;
        }
        owned = raster.scaleImage(img, nw, nh) catch return;
        scaled = owned.?;
    }
    p.icon_pix = wings.Pixmap.blended(gpa, scaled, wings.gray) catch return;
    d.labels.items[0].image = &p.icon_pix.?;
}

fn fieldsFrom(d: *Dialog) Fields {
    const t = d.fields.items;
    return .{
        .auto_launch = d.buttons.items[btn_autolaunch].state.on,
        .lock = d.buttons.items[btn_lock].state.on,
        .command = t[fld_command].text.items,
        .paste_command = t[fld_paste].text.items,
        .drop_command = t[fld_drop].text.items,
        .icon = t[fld_icon].text.items,
    };
}

/// panelBtnCallback and chooseIconCallback.
fn onButton(d: *Dialog, index: usize) void {
    const p = panelOf(d);
    const ic = icons_mod.the_icons orelse return;
    switch (index) {
        btn_browse => {
            _ = browse(ic, onIconChosen, p.ai) catch log.info("no file chooser", .{});
            d.paint();
        },
        btn_ok => {
            apply(ic, p.ai, fieldsFrom(d)) catch {
                const msg = std.fmt.allocPrint(gpa, "Could not open specified icon file: {s}", .{d.fields.items[fld_icon].text.items}) catch return;
                defer gpa.free(msg);
                d.ui.messageDialog("Error", msg, "OK", "Ignore", null, onIconError, p.ai);
                return d.paint();
            };
            d.ui.closeDialog(d);
        },
        btn_cancel => d.ui.closeDialog(d),
        else => d.paint(),
    }
}

/// The open panel of `ai`, if it and its icon still exist.
fn openPanel(ai: *AppIcon) ?*Dialog {
    const ic = icons_mod.the_icons orelse return null;
    if (!ic.appIconAlive(ai)) return null;
    const d = ai.panel orelse return null;
    return @ptrCast(@alignCast(d));
}

/// "Could not open specified icon file": OK goes back to the panel,
/// Ignore applies the rest and closes it.
fn onIconError(ctx: ?*anyopaque, a: dialog.Answer) void {
    const ai: *AppIcon = @ptrCast(@alignCast(ctx.?));
    const d = openPanel(ai) orelse return;
    if (a.result == .default) return;
    applyIgnoringIcon(icons_mod.the_icons.?, ai, fieldsFrom(d));
    d.ui.closeDialog(d);
}

fn onIconChosen(ctx: ?*anyopaque, path: ?[]const u8) void {
    const ai: *AppIcon = @ptrCast(@alignCast(ctx.?));
    const d = openPanel(ai) orelse return;
    const file = path orelse return;
    d.fields.items[fld_icon].setText(gpa, file) catch return;
    updateIcon(d);
    d.paint();
}

/// updateCommand and friends: "" and "-" clear a command.
/// `text` may be the slot's own string (fields come from the icon), so it
/// is copied before the old one is freed.
fn setCommand(slot: *?[]u8, text: []const u8) void {
    const new = if (text.len == 0 or std.mem.eql(u8, text, "-")) null else gpa.dupe(u8, text) catch null;
    if (slot.*) |old| gpa.free(old);
    slot.* = new;
}

/// panelBtnCallback for OK. Fails with error.IconNotFound when the icon
/// file cannot be loaded; the panel then asks "Could not open specified
/// icon file" and calls `applyIgnoringIcon` for Ignore.
pub fn apply(ic: *Icons, ai: *AppIcon, f: Fields) !void {
    const file: ?[]const u8 = if (f.icon.len == 0) null else f.icon;
    if (file) |name| if (!ic.changeImageFile(ai, name)) return error.IconNotFound;
    // wIconChangeImageFile succeeded (or there was no file): the icon is
    // repainted and the attributes domain records it.
    ic.server.settings.changeIcon(ai.wm_instance, ai.wm_class, file) catch |e|
        log.info("could not save WMWindowAttributes: {s}", .{@errorName(e)});
    applyIgnoringIcon(ic, ai, f);
}

/// The rest of OK, after the icon.
pub fn applyIgnoringIcon(ic: *Icons, ai: *AppIcon, f: Fields) void {
    setCommand(&ai.command, f.command);
    if (ai.wm_class == null and ai.wm_instance == null and ai.command != null) ai.forced_dock = true;
    setCommand(&ai.dnd_command, f.drop_command);
    setCommand(&ai.paste_command, f.paste_command);
    ai.auto_launch = f.auto_launch;
    ai.lock = f.lock;
    ic.paintAppIcon(ai);
}

/// Browse: the chosen file goes to `done` (the panel's icon field).
pub fn browse(ic: *Icons, done: filechooser.Done, ctx: ?*anyopaque) !*filechooser.Request {
    return filechooser.open(ic.server.loop, "Choose Icon", done, ctx);
}
