//! The Docked Application Settings panel (dockedapp.c): what it shows for
//! a docked icon and what OK does with it. Drawing the panel needs the
//! WINGs layer of the panels area; until that is merged, `show` logs and
//! the settings are applied through `waystepctl icons appsettings`.
//! Browse uses the desktop's file chooser (filechooser.zig) instead of
//! Window Maker's icon chooser.

const std = @import("std");
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const filechooser = @import("filechooser.zig");
const window_attributes = @import("config/defaults.zig").window_attributes;

const gpa = std.heap.c_allocator;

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

/// ShowDockAppSettingsPanel, for the menus area's "Settings..." entry.
pub fn show(ic: *Icons, ai: *AppIcon) void {
    _ = ic;
    if (ai.editing) return;
    icons_mod.log("the Docked Application Settings panel is drawn by the panels area, which is not merged yet", .{});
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
        icons_mod.log("could not save WMWindowAttributes: {s}", .{@errorName(e)});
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
