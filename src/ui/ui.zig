//! The window manager's own panels: the switch panel (cycling.c), the
//! balloons (balloon.c), the dialogs of dialog.c and the commands that
//! open them (ExecuteInputCommand, ExecuteExitCommand, the Kill
//! confirmation). The server owns one `Ui` and calls its hooks for keys,
//! pointer events and windows that go away.

const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig").Server;
const View = @import("../view.zig").View;
const font = @import("wstk").font;
const raster = @import("wstk").raster;
const config = @import("wstk").defaults;
const PropList = @import("wstk").proplist.PropList;
const gnustep_paths = @import("wstk").gnustep_paths;
const xdg_paths = @import("wstk").xdg_paths;
const gtk_settings = @import("wstk").gtk_settings;
const dock = @import("../dock.zig");
const keybind = @import("../keybind.zig");
const session = @import("../session.zig");
const wings = @import("wstk").wings;
const widgets = @import("wstk").widgets;
const dialog = @import("dialog.zig");
const Dialog = dialog.Dialog;
const clipboard = @import("clipboard.zig");
const wl = @import("../wl.zig");
const switchpanel = @import("switchpanel.zig");
const Balloon = @import("balloon.zig").Balloon;
const HelpBalloon = @import("balloon.zig").HelpBalloon;
const inspector = @import("../inspector.zig");
const cursors = @import("../cursors.zig");

const gpa = @import("../alloc.zig").gpa;
const log = std.log.scoped(.ui);

/// The wPreferences fields the panels read.
pub const Prefs = struct {
    switch_panel_icon_size: i32 = 64,
    cycle_ignore_minimized: bool = false,
    circ_raise: bool = false,
    panel_only_open: bool = false,
    strict_windoze_cycle: bool = true,
    window_balloon: bool = true,
    appicon_balloon: bool = false,
    miniwin_title_balloon: bool = false,
    miniwin_preview_balloon: bool = false,
    minipreview_size: i32 = 128,
    history_lines: i32 = 500,
    save_session_on_exit: bool = false,
    dont_confirm_kill: bool = false,
    help_balloon: bool = false,

    pub fn fromDefaults(d: *const config.Defaults) Prefs {
        return .{
            .switch_panel_icon_size = @max(d.int("SwitchPanelIconSize"), 1),
            .cycle_ignore_minimized = d.boolean("CycleIgnoreMinimized"),
            .circ_raise = d.boolean("CirculateRaise"),
            .panel_only_open = d.boolean("SwitchPanelOnlyOpen"),
            .strict_windoze_cycle = d.boolean("StrictWindozeCycle"),
            .window_balloon = d.boolean("WindowTitleBalloons"),
            .appicon_balloon = d.boolean("AppIconBalloons"),
            .miniwin_title_balloon = d.boolean("MiniwindowTitleBalloons"),
            .miniwin_preview_balloon = d.boolean("MiniwindowPreviewBalloons"),
            .minipreview_size = d.int("MiniPreviewSize"),
            .history_lines = d.int("DialogHistoryLines"),
            .save_session_on_exit = d.boolean("SaveSessionOnExit"),
            .dont_confirm_kill = d.boolean("DontConfirmKill"),
            .help_balloon = d.boolean("HelpBalloons"),
        };
    }
};

/// WINGs' fonts: the desktop's font from GTK's settings, as GTK and Qt
/// programs draw with; else SystemFont, BoldSystemFont and
/// DefaultFontSize from the application's domain, then Global
/// (W_ReadConfigurations).
fn fontConfig(s: *Server, arena: std.mem.Allocator) wings.FontConfig {
    const home = gnustep_paths.homeDir(s.opts.env);
    if (gtk_settings.fontConfig(arena, s.opts.io, s.opts.env, home)) |g| return g;
    var cfg: wings.FontConfig = .{};
    var global: ?*PropList = null;
    if (xdg_paths.userDefaultsPath(arena, s.opts.env, home, "Global")) |path| {
        global = config.readDomainFile(gpa, s.opts.io, path, ignoreWarning) catch null;
    } else |_| {}
    defer if (global) |g| g.release();
    const dicts = [_]?*const PropList{ s.settings.defaults.dictionary, global };
    inline for (.{ .{ "SystemFont", "system_font" }, .{ "BoldSystemFont", "bold_system_font" } }) |kv| {
        for (dicts) |d| if (stringIn(d, kv[0])) |v| {
            @field(cfg, kv[1]) = arena.dupe(u8, v) catch break;
            break;
        };
    }
    for (dicts) |d| {
        const v = stringIn(d, "DefaultFontSize") orelse continue;
        const n = std.fmt.parseInt(i32, v, 10) catch continue;
        if (n > 0) {
            cfg.default_font_size = n;
            break;
        }
    }
    return cfg;
}

fn stringIn(dict: ?*const PropList, key: []const u8) ?[]const u8 {
    const d = dict orelse return null;
    if (!d.isDictionary()) return null;
    const v = d.getStr(key) orelse return null;
    return v.getString();
}

fn ignoreWarning(_: []const u8) void {}

pub const Ui = struct {
    server: *Server,
    arena: std.heap.ArenaAllocator,
    fonts: wings.Fonts,
    /// The application icon, Logo.WMPanel, blended with the panel colour
    /// (WMCreateApplicationIconBlendedPixmap).
    logo: ?wings.Pixmap = null,
    /// scr->info_text_font: bold system font at 12, scaled.
    info_font: *font.WMFont,
    /// GTK's settings, watched to follow a change to the font.
    gtk: gtk_settings.Watcher = .{},
    gtk_source: ?*c.struct_wl_event_source = null,
    /// Fonts replaced by a change to the font, kept until exit for the
    /// dialogs and fields still drawing with them.
    retired: std.ArrayList(*font.WMFont) = .empty,
    prefs: Prefs,
    /// What the panels are drawn in: the default palette with the
    /// user's accent colour.
    palette: wings.Palette = .default,
    /// SwitchPanelImages, read when the switch panel first opens.
    sw_images: ?switchpanel.Images = null,
    sw_images_read: bool = false,
    dialogs: std.ArrayList(*Dialog) = .empty,
    focused_dialog: ?*Dialog = null,
    /// The dialog a pointer button went down on.
    pressed: ?*Dialog = null,
    pressed_close: bool = false,
    cycle: switchpanel.Cycle,
    balloon: Balloon,
    /// WINGs' balloon for the panels' widgets (HelpBalloons).
    help: HelpBalloon,
    /// Select window's pointer grab: the next press picks a window.
    select_cb: ?*const fn (ctx: *anyopaque, picked: ?*View) void = null,
    select_ctx: ?*anyopaque = null,
    /// The release of the press that picked one.
    select_release: bool = false,
    info_panel: ?*Dialog = null,
    legal_panel: ?*Dialog = null,
    exit_panel: ?*Dialog = null,
    kill_panel: ?*Dialog = null,
    kill_target: ?*View = null,
    /// An ExecuteInputCommand waiting for its dialog.
    pending: ?*Expansion = null,
    /// The text fields' clipboard and primary selection.
    clipboard: clipboard.Clipboard,
    /// The key held in a text field, repeating at its keyboard's rate.
    repeat: ?*c.struct_wl_event_source = null,
    repeat_kb: ?*c.struct_wlr_keyboard = null,
    repeat_keycode: u32 = 0,
    repeat_kb_destroy: c.struct_wl_listener = .{},

    pub fn create(s: *Server) !*Ui {
        const ui = try gpa.create(Ui);
        errdefer gpa.destroy(ui);
        ui.* = .{
            .server = s,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .fonts = undefined,
            .info_font = undefined,
            .prefs = Prefs.fromDefaults(&s.settings.defaults),
            .cycle = .{ .ui = ui },
            .balloon = .{ .ui = ui },
            .help = .{ .balloon = .{ .ui = ui } },
            .clipboard = .{ .seat = s.seat, .display = s.display, .loop = s.loop },
        };
        errdefer ui.arena.deinit();
        ui.fonts = try wings.Fonts.init(&s.fonts, fontConfig(s, ui.arena.allocator()));
        errdefer ui.fonts.deinit();
        ui.info_font = try ui.fonts.boldOfSize(ui.fonts.scaleY(12));
        ui.loadImages();
        ui.palette = .withAccent(widgets.readAccent(gpa, s.opts.io, s.opts.env));
        ui.gtk = .init(gpa, s.opts.io, s.opts.env, gnustep_paths.homeDir(s.opts.env));
        if (ui.gtk.fd >= 0) ui.gtk_source = c.wl_event_loop_add_fd(s.loop, ui.gtk.fd, c.WL_EVENT_READABLE, onGtkSettings, ui);
        return ui;
    }

    fn onGtkSettings(_: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
        const ui: *Ui = @ptrCast(@alignCast(data));
        const env = ui.server.opts.env;
        if (ui.gtk.changed(gpa, ui.server.opts.io, env, gnustep_paths.homeDir(env))) ui.reloadFonts();
        return 0;
    }

    /// The desktop's font changed: the panels use the new one from now on,
    /// laid out again by it, and the notifications shown are redrawn in it.
    pub fn reloadFonts(ui: *Ui) void {
        const s = ui.server;
        var scr = wings.Fonts.init(&s.fonts, fontConfig(s, ui.arena.allocator())) catch return;
        const info = scr.boldOfSize(scr.scaleY(12)) catch {
            scr.deinit();
            return;
        };
        ui.retired.appendSlice(gpa, &.{ ui.fonts.normal, ui.fonts.bold, ui.info_font }) catch {
            info.release();
            scr.deinit();
            return;
        };
        ui.fonts = scr;
        ui.info_font = info;
        s.notifications.reloadFont();
        log.info("using the desktop font {s} at {d} pixels", .{ scr.config.system_font, scr.config.default_font_size });
    }

    /// The user's Global domain changed: the panels take its accent
    /// colour, and the open dialogs are drawn in it again.
    pub fn reloadAccent(ui: *Ui) void {
        const p: wings.Palette = .withAccent(widgets.readAccent(gpa, ui.server.opts.io, ui.server.opts.env));
        if (std.meta.eql(p, ui.palette)) return;
        ui.palette = p;
        for (ui.dialogs.items) |d| d.paint();
    }

    /// The application icon, from the defaults.
    fn loadImages(ui: *Ui) void {
        const src = ui.iconSource();
        if (dock.loadIcon(src, "Logo", "WMPanel", 128)) |img| {
            defer img.release();
            // At the size it fits in, drawn from the file itself so it is
            // sharp at any scale.
            const full = if (img.source) |path| raster.loadImage(gpa, path, .{ .svg_size = 4 * @max(img.width, img.height) }) catch null else null;
            defer if (full) |f| f.release();
            ui.logo = wings.Pixmap.of(full orelse img, .{ img.width, img.height });
        }
    }

    /// The switch panel's images, read the first time they are asked
    /// for: many sessions never open the panel.
    pub fn switchImages(ui: *Ui) ?switchpanel.Images {
        if (!ui.sw_images_read) {
            ui.sw_images = switchpanel.Images.load(ui.server.settings.defaults.get("SwitchPanelImages").proplist, ui.iconSource());
            ui.sw_images_read = true;
        }
        return ui.sw_images;
    }

    fn freeImages(ui: *Ui) void {
        if (ui.sw_images) |*im| im.deinit();
        ui.sw_images = null;
        ui.sw_images_read = false;
        if (ui.logo) |*l| l.deinit();
        ui.logo = null;
    }

    pub fn destroy(ui: *Ui) void {
        ui.cycle.finish();
        while (ui.dialogs.items.len > 0) ui.closeDialog(ui.dialogs.items[ui.dialogs.items.len - 1]);
        ui.dialogs.deinit(gpa);
        if (ui.pending) |e| e.destroy();
        ui.stopRepeat();
        ui.clipboard.deinit();
        ui.balloon.deinit();
        ui.help.deinit();
        ui.freeImages();
        if (ui.gtk_source) |src| _ = c.wl_event_source_remove(src);
        ui.gtk.deinit(gpa);
        for (ui.retired.items) |f| f.release();
        ui.retired.deinit(gpa);
        ui.info_font.release();
        ui.fonts.deinit();
        ui.arena.deinit();
        gpa.destroy(ui);
    }

    /// The Settings domain changed: read the preferences again.
    pub fn reload(ui: *Ui) void {
        ui.prefs = Prefs.fromDefaults(&ui.server.settings.defaults);
        if (!ui.cycle.active) {
            ui.freeImages();
            ui.loadImages();
        }
    }

    pub fn iconSource(ui: *const Ui) dock.IconSource {
        return ui.server.settings.iconSource();
    }

    // ---- dialogs ----

    pub fn chromeChanged(ui: *Ui) void {
        for (ui.dialogs.items) |d| d.moveTo(d.win.x, d.win.y);
        if (ui.cycle.panel) |p| p.chromeChanged();
        // Hover targets may have moved with the output layout.
        ui.balloon.entered(null);
        ui.balloon.hide();
        ui.help.reset();
        ui.server.interact.chromeChanged();
    }

    pub fn openDialog(ui: *Ui, d: *Dialog) !void {
        try ui.dialogs.append(gpa, d);
        ui.focusDialog(d);
    }

    /// The panel gets the input focus; the focused window looks unfocused
    /// meanwhile.
    fn focusDialog(ui: *Ui, d: *Dialog) void {
        d.win.raise();
        if (ui.focused_dialog == d) return;
        ui.stopRepeat();
        if (ui.focused_dialog) |old| {
            old.setFocused(false);
            unsemi(old);
        }
        ui.focused_dialog = d;
        if (ui.server.focused) |v| if (v.focused) v.setFocused(false);
        // wWindowFocus of a transient: its owner is semi-focused.
        if (d.owner) |o| {
            o.semi_focused = true;
            o.setFocused(false);
        }
        // The application of the focused window is no longer active.
        ui.server.icons.focusChanged(null);
        ui.server.clearKeyboard();
        d.setFocused(true);
    }

    /// Closes and frees `d`; the focus goes to the last other panel, else
    /// back to the focused window.
    pub fn closeDialog(ui: *Ui, d: *Dialog) void {
        for (ui.dialogs.items, 0..) |x, i| if (x == d) {
            _ = ui.dialogs.orderedRemove(i);
            break;
        };
        if (ui.pressed == d) ui.pressed = null;
        inline for (.{ "info_panel", "legal_panel", "exit_panel", "kill_panel" }) |f| {
            if (@field(ui, f) == d) @field(ui, f) = null;
        }
        ui.help.reset();
        const had_focus = ui.focused_dialog == d;
        if (had_focus) ui.stopRepeat();
        if (had_focus) unsemi(d);
        if (had_focus) ui.focused_dialog = null;
        d.destroy();
        if (!had_focus) return;
        if (ui.dialogs.items.len > 0) {
            ui.focusDialog(ui.dialogs.items[ui.dialogs.items.len - 1]);
        } else if (ui.server.focused) |v| {
            ui.server.icons.focusChanged(v);
            ui.server.focusView(v);
        }
    }

    /// wWindowUnfocus of a panel: its owner is no longer semi-focused.
    fn unsemi(d: *Dialog) void {
        const o = d.owner orelse return;
        if (!o.semi_focused) return;
        o.semi_focused = false;
        o.setFocused(o.focused);
    }

    fn modalDialog(ui: *const Ui) ?*Dialog {
        for (ui.dialogs.items) |d| if (d.modal()) return d;
        return null;
    }

    fn dialogAt(ui: *const Ui, lx: f64, ly: f64) ?*Dialog {
        var i = ui.dialogs.items.len;
        while (i > 0) {
            i -= 1;
            if (ui.dialogs.items[i].win.contains(lx, ly)) return ui.dialogs.items[i];
        }
        return null;
    }

    // ---- entry points ----

    /// wShowInfoPanel: one Info Panel, raised when it is already open.
    pub fn showInfoPanel(ui: *Ui) void {
        if (ui.info_panel) |d| return ui.focusDialog(d);
        ui.info_panel = dialog.showInfoPanel(ui) catch |e| blk: {
            log.err("cannot open the Info Panel: {t}", .{e});
            break :blk null;
        };
    }

    /// wShowLegalPanel.
    pub fn showLegalPanel(ui: *Ui) void {
        if (ui.legal_panel) |d| return ui.focusDialog(d);
        ui.legal_panel = dialog.showLegalPanel(ui) catch |e| blk: {
            log.err("cannot open the Legal Panel: {t}", .{e});
            break :blk null;
        };
    }

    /// The Run binding: ExecuteInputCommand(scr, "exec %A(Run, Type command:)").
    pub fn runDialog(ui: *Ui) void {
        ui.executeInputCommand("exec %A(Run, Type command:)");
    }

    /// wMessageDialog: an alert panel with up to three buttons; `cb` gets
    /// the answer when one is chosen.
    pub fn messageDialog(ui: *Ui, title: []const u8, msg: []const u8, def: ?[]const u8, alt: ?[]const u8, oth: ?[]const u8, cb: dialog.Callback, ctx: ?*anyopaque) void {
        _ = dialog.alertPanel(ui, title, msg, def, alt, oth, null, cb, ctx) catch |e|
            log.err("cannot open the \"{s}\" panel: {t}", .{ title, e });
    }

    /// wInputDialog: a one-line input panel; `cb` gets the text on OK.
    pub fn inputDialog(ui: *Ui, title: []const u8, msg: []const u8, text: []const u8, cb: dialog.Callback, ctx: ?*anyopaque) void {
        _ = dialog.inputPanel(ui, title, msg, text, null, cb, ctx) catch |e|
            log.err("cannot open the \"{s}\" panel: {t}", .{ title, e });
    }

    /// ExecuteInputCommand: expands `cmdline`, asking for the %a and %A
    /// parts, then runs it with /bin/sh.
    pub fn executeInputCommand(ui: *Ui, cmdline: []const u8) void {
        if (ui.pending != null) return;
        const e = Expansion.create(ui, cmdline) catch return;
        ui.pending = e;
        e.run();
    }

    /// ExecuteExitCommand: asks with wExitDialog unless `quick`, then
    /// Shutdown(WSExitMode).
    pub fn exitCommand(ui: *Ui, quick: bool) void {
        if (ui.exit_panel != null) return;
        if (quick) return session.shutdown(ui.server, .exit);
        ui.exit_panel = dialog.alertPanel(ui, "Exit", "Are you sure you want to quit WayStep?", "Exit", "Cancel", null, ui.prefs.save_session_on_exit, onExitAnswer, ui) catch null;
    }

    fn onExitAnswer(ctx: ?*anyopaque, a: dialog.Answer) void {
        const ui: *Ui = @ptrCast(@alignCast(ctx));
        if (a.result != .default) return;
        ui.prefs.save_session_on_exit = a.save_session;
        session.shutdown(ui.server, .exit);
    }

    /// The root menu's Shutdown entry (shutdownCommand): Shutdown(WSKillMode)
    /// after confirmation unless `quick`.
    pub fn shutdownCommand(ui: *Ui, quick: bool) void {
        if (ui.exit_panel != null) return;
        if (quick) return session.shutdown(ui.server, .kill);
        ui.exit_panel = dialog.alertPanel(ui, "Kill X session", "Kill Window System session?\n(all applications will be closed)", "Kill", "Cancel", null, null, onShutdownAnswer, ui) catch null;
    }

    fn onShutdownAnswer(ctx: ?*anyopaque, a: dialog.Answer) void {
        const ui: *Ui = @ptrCast(@alignCast(ctx));
        if (a.result == .default) session.shutdown(ui.server, .kill);
    }

    /// The window menu's Kill entry (MC_KILL): kills the window's client
    /// unless DontConfirmKill is off and the answer is No.
    pub fn killWindow(ui: *Ui, v: *View) void {
        if (ui.prefs.dont_confirm_kill) return v.kill();
        if (ui.kill_panel != null) return;
        ui.kill_target = v;
        ui.kill_panel = dialog.alertPanel(ui, "Kill Application", "This will kill the application.\nAny unsaved changes will be lost.\nPlease confirm.", "Yes", "No", null, null, onKillAnswer, ui) catch null;
        if (ui.kill_panel == null) ui.kill_target = null;
    }

    fn onKillAnswer(ctx: ?*anyopaque, a: dialog.Answer) void {
        const ui: *Ui = @ptrCast(@alignCast(ctx));
        const v = ui.kill_target orelse return;
        ui.kill_target = null;
        if (a.result == .default) v.kill();
    }

    /// StartWindozeCycle for the FocusNext, FocusPrev, GroupNext or
    /// GroupPrev binding.
    pub fn startWindozeCycle(ui: *Ui, v: ?*View, next: bool, class_only: bool) void {
        if (v == null or ui.cycle.active) return;
        const d = &ui.server.settings.defaults;
        const sc = if (class_only)
            (if (next) d.keybind("GroupNextKey") else d.keybind("GroupPrevKey"))
        else if (next) d.keybind("FocusNextKey") else d.keybind("FocusPrevKey");
        ui.balloon.hide();
        ui.cycle.start(next, class_only, .{ .sym = sc.keysym, .mods = sc.modifiers });
    }

    fn binding(d: *const config.Defaults, comptime key: []const u8) switchpanel.Binding {
        const sc = d.keybind(key);
        return .{ .sym = sc.keysym, .mods = sc.modifiers };
    }

    // ---- server hooks ----

    /// A key event, before the key bindings. Returns true when the panels
    /// took it.
    pub fn handleKey(ui: *Ui, kb: *c.struct_wlr_keyboard, ev: *const c.struct_wlr_keyboard_key_event) bool {
        const s = ui.server;
        const pressed = ev.state == c.WL_KEYBOARD_KEY_STATE_PRESSED;
        const keycode = ev.keycode + 8;
        const state = kb.xkb_state orelse return false;
        var sym = c.xkb_state_key_get_one_sym(state, keycode);
        const mods = (c.wlr_keyboard_get_modifiers(kb) | s.ipc_mods) & keybind.modifiers_mask;
        if (ui.cycle.active) {
            const d = &s.settings.defaults;
            const b = [_]switchpanel.Binding{ binding(d, "FocusNextKey"), binding(d, "FocusPrevKey"), binding(d, "GroupNextKey"), binding(d, "GroupPrevKey") };
            // A binding matches a key that produces its keysym at any
            // level, as the key bindings do.
            if (kb.keymap) |km| for (b) |x| if (x.sym != 0 and keybind.produces(km, keycode, x.sym)) {
                sym = x.sym;
                break;
            };
            if (!ui.cycle.key(sym, mods, pressed, b[0], b[1], b[2], b[3])) return false;
            if (!pressed and ev.keycode < 1024) s.keys.consumed.unset(ev.keycode);
            return true;
        }
        if (!pressed and kb == ui.repeat_kb and keycode == ui.repeat_keycode) ui.stopRepeat();
        const d = ui.focused_dialog orelse return false;
        if (s.protocols.overlayHoldsKeyboard()) return false;
        // A focused panel has the keyboard, as its internal window does.
        if (!d.modal() and d.kind != .panel) return false;
        if (pressed) {
            // A key held in a text field repeats, as it does in clients;
            // the keys that end the panel do not.
            const repeats = d.activeField() != null and kb.repeat_info.rate > 0 and kb.keymap != null and
                c.xkb_keymap_key_repeats(kb.keymap, keycode) != 0 and switch (sym) {
                c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_Escape, c.XKB_KEY_Tab, c.XKB_KEY_ISO_Left_Tab => false,
                else => true,
            };
            if (repeats) ui.startRepeat(kb, keycode);
            ui.dialogKey(d, kb, keycode);
        }
        return true;
    }

    /// Key `keycode` (an XKB keycode) of `kb` in panel `d`.
    fn dialogKey(ui: *Ui, d: *Dialog, kb: *c.struct_wlr_keyboard, keycode: u32) void {
        const state = kb.xkb_state orelse return;
        const sym = c.xkb_state_key_get_one_sym(state, keycode);
        const mods = (c.wlr_keyboard_get_modifiers(kb) | ui.server.ipc_mods) & keybind.modifiers_mask;
        var buf: [16]u8 = undefined;
        const n = c.xkb_state_key_get_utf8(state, keycode, &buf, buf.len);
        const len: usize = if (n > 0) @min(@as(usize, @intCast(n)), buf.len - 1) else 0;
        const utf8 = buf[0..len];
        // Control characters are not text.
        const text = if (len == 1 and (utf8[0] < 0x20 or utf8[0] == 0x7f)) utf8[0..0] else utf8;
        d.key(sym, mods, text);
    }

    /// Repeats `keycode` after the keyboard's repeat delay, then at its
    /// rate (wlr_keyboard's repeat_info, which clients get too).
    fn startRepeat(ui: *Ui, kb: *c.struct_wlr_keyboard, keycode: u32) void {
        ui.stopRepeat();
        const t = c.wl_event_loop_add_timer(ui.server.loop, onRepeat, ui) orelse return;
        ui.repeat = t;
        ui.repeat_kb = kb;
        ui.repeat_keycode = keycode;
        wl.connect(&kb.base.events.destroy, Ui, "repeat_kb_destroy", ui, onRepeatKeyboardDestroy);
        _ = c.wl_event_source_timer_update(t, @max(kb.repeat_info.delay, 1));
    }

    pub fn stopRepeat(ui: *Ui) void {
        const t = ui.repeat orelse return;
        _ = c.wl_event_source_remove(t);
        ui.repeat = null;
        ui.repeat_kb = null;
        wl.disconnect(&ui.repeat_kb_destroy);
    }

    fn onRepeatKeyboardDestroy(ui: *Ui, _: ?*anyopaque) void {
        ui.stopRepeat();
    }

    fn onRepeat(data: ?*anyopaque) callconv(.c) c_int {
        const ui: *Ui = @ptrCast(@alignCast(data));
        const kb = ui.repeat_kb orelse return 0;
        // The key is still down and a panel with a text field still has
        // the keyboard; else the release went elsewhere.
        const held = for (kb.keycodes[0..kb.num_keycodes]) |k| {
            if (k + 8 == ui.repeat_keycode) break true;
        } else false;
        const d = ui.focused_dialog orelse return ui.stopRepeatFromTimer();
        if (!held or kb.repeat_info.rate <= 0 or d.activeField() == null) return ui.stopRepeatFromTimer();
        _ = c.wl_event_source_timer_update(ui.repeat.?, @max(@divTrunc(1000, kb.repeat_info.rate), 1));
        ui.dialogKey(d, kb, ui.repeat_keycode);
        return 0;
    }

    fn stopRepeatFromTimer(ui: *Ui) c_int {
        ui.stopRepeat();
        return 0;
    }

    /// The keyboard modifiers changed: a cycle bound with modifiers ends
    /// once they are released.
    pub fn modifiersChanged(ui: *Ui) void {
        if (!ui.cycle.active) return;
        const want = ui.cycle.binding.mods;
        if (want == 0) return;
        if (ui.server.modifiers() & want != want) ui.cycle.finish();
    }

    /// Pointer motion. Returns true when the panels took it.
    pub fn pointerMotion(ui: *Ui) bool {
        const s = ui.server;
        const lx = s.cursor.x;
        const ly = s.cursor.y;
        if (ui.cycle.active) {
            ui.cycle.pointer(lx, ly, false);
            return false;
        }
        if (ui.select_cb != null) return true;
        if (ui.pressed) |d| {
            if (!ui.pressed_close) d.motion(d.win.contentPoint(lx, ly));
            return true;
        }
        if (ui.dialogAt(lx, ly)) |d| {
            ui.balloon.entered(null);
            ui.helpCrossing(d, lx, ly);
            return false;
        }
        ui.help.crossed(null, .{}, null);
        const tag = s.hitTest(lx, ly).tag;
        if (tag != null or !s.icons.balloonEntered(&ui.balloon, lx, ly)) ui.balloon.entered(tag);
        return false;
    }

    /// Pointer button `xb` (X numbering) at `time`. Returns true when the
    /// panels took it.
    pub fn pointerButton(ui: *Ui, time: u32, xb: u32, pressed: bool) bool {
        const s = ui.server;
        const lx = s.cursor.x;
        const ly = s.cursor.y;
        if (ui.cycle.active) {
            if (!pressed) ui.cycle.pointer(lx, ly, true);
            return true;
        }
        if (ui.select_cb) |cb| {
            if (!pressed) return false;
            // event.xbutton.subwindow, then wWindowFor: a client window's
            // frame; the panels are internal windows.
            var picked: ?*View = null;
            if (ui.dialogAt(lx, ly) == null) if (s.hitTest(lx, ly).tag) |t| {
                picked = View.fromFrame(t.frame);
            };
            const ctx = ui.select_ctx.?;
            ui.select_cb = null;
            ui.select_ctx = null;
            ui.select_release = true;
            cursors.set(s, .root);
            cb(ctx, picked);
            return true;
        }
        if (!pressed and ui.select_release) {
            ui.select_release = false;
            return true;
        }
        if (!pressed) {
            const d = ui.pressed orelse return false;
            ui.pressed = null;
            if (ui.pressed_close) {
                ui.pressed_close = false;
                if (d.win.onCloseButton(lx, ly)) ui.closeDialog(d);
            } else d.button(d.win.contentPoint(lx, ly), false, xb, time);
            return true;
        }
        ui.balloon.hide();
        const d = ui.dialogAt(lx, ly) orelse return ui.modalDialog() != null;
        if (ui.modalDialog()) |m| if (m != d) return true;
        ui.focusDialog(d);
        ui.pressed = d;
        ui.pressed_close = d.win.onCloseButton(lx, ly);
        if (!ui.pressed_close) d.button(d.win.contentPoint(lx, ly), true, xb, time);
        return true;
    }

    /// The help balloon's crossings for the pointer at (lx, ly) on `d`:
    /// the innermost widget, else the panel itself.
    fn helpCrossing(ui: *Ui, d: *Dialog, lx: f64, ly: f64) void {
        const pt = d.win.contentPoint(lx, ly) orelse return ui.help.crossed(d, .{}, null);
        const w = d.widgetAt(pt[0], pt[1]) orelse return ui.help.crossed(d, .{}, null);
        const bw = ui.server.style.borderWidth();
        const r: wings.Rect = .{ .x = d.win.x + bw + w.rect.x, .y = d.win.y + bw + d.win.frame.top_width + w.rect.y, .w = w.rect.w, .h = w.rect.h };
        ui.help.crossed(w.id, r, w.balloon);
    }

    /// selectWindow's grab with SelectCursor: `cb` gets the window the
    /// next press is on, or null.
    pub fn startSelect(ui: *Ui, ctx: *anyopaque, cb: *const fn (ctx: *anyopaque, picked: ?*View) void) void {
        ui.select_cb = cb;
        ui.select_ctx = ctx;
        cursors.set(ui.server, .select);
    }

    /// Ends the grab of `ctx`, which goes away.
    pub fn cancelSelect(ui: *Ui, ctx: *anyopaque) void {
        if (ui.select_ctx != ctx) return;
        ui.select_cb = null;
        ui.select_ctx = null;
        cursors.set(ui.server, .root);
    }

    /// A window is unmapped or destroyed.
    pub fn viewGone(ui: *Ui, v: *View) void {
        inspector.viewGone(v);
        ui.cycle.viewGone(v);
        if (ui.kill_target == v) ui.kill_target = null;
        if (ui.balloon.object) |o| {
            const addr = @intFromPtr(o);
            if (addr >= @intFromPtr(v) and addr < @intFromPtr(v) + @sizeOf(View)) {
                ui.balloon.entered(null);
                ui.balloon.hide();
            }
        }
    }

    // ---- control socket ----

    /// The panels' control socket commands; null when `cmd` is not one.
    pub fn runCommand(ui: *Ui, cmd: []const u8, it: *std.mem.TokenIterator(u8, .any), line: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, cmd, "dialog")) {
            const what = it.next() orelse return "error: usage: dialog run|info|legal|exit|shutdown|kill|close";
            if (std.mem.eql(u8, what, "run")) {
                ui.runDialog();
            } else if (std.mem.eql(u8, what, "info")) {
                ui.showInfoPanel();
            } else if (std.mem.eql(u8, what, "legal")) {
                ui.showLegalPanel();
            } else if (std.mem.eql(u8, what, "exit")) {
                ui.exitCommand(false);
            } else if (std.mem.eql(u8, what, "shutdown")) {
                ui.shutdownCommand(false);
            } else if (std.mem.eql(u8, what, "kill")) {
                const v = ui.server.focused orelse return "error: no focused window";
                ui.killWindow(v);
            } else if (std.mem.eql(u8, what, "close")) {
                const d = ui.focused_dialog orelse return "error: no panel";
                ui.closeDialog(d);
            } else return "error: unknown dialog";
            return "ok";
        } else if (std.mem.eql(u8, cmd, "type")) {
            // The rest of the line, typed into the focused panel's field.
            const d = ui.focused_dialog orelse return "error: no panel";
            const text = std.mem.trimStart(u8, line[@min(it.index, line.len)..], " \t");
            var view = std.unicode.Utf8View.init(text) catch return "error: not UTF-8";
            var cps = view.iterator();
            while (cps.nextCodepointSlice()) |cp| d.key(0, 0, cp);
            return "ok";
        } else if (std.mem.eql(u8, cmd, "balloon")) {
            const what = it.next() orelse return "error: usage: balloon show X Y W H TEXT|hide";
            if (std.mem.eql(u8, what, "hide")) {
                ui.balloon.hide();
                return "ok";
            }
            if (!std.mem.eql(u8, what, "show")) return "error: usage: balloon show X Y W H TEXT|hide";
            var n: [4]i32 = undefined;
            for (&n) |*x| {
                x.* = std.fmt.parseInt(i32, it.next() orelse return "error: usage: balloon show X Y W H TEXT", 10) catch return "error: bad number";
                // The balloon adds its size to these.
                if (@abs(x.*) > 1 << 20) return "error: number out of range";
            }
            const text = std.mem.trimStart(u8, line[@min(it.index, line.len)..], " \t");
            ui.balloon.show(n[0], n[1], n[3], n[2], text);
            return "ok";
        } else if (std.mem.eql(u8, cmd, "session")) {
            const what = it.next() orelse return "error: usage: session save|exit|kill|restart";
            if (std.mem.eql(u8, what, "save")) {
                session.saveState(ui.server);
            } else if (std.mem.eql(u8, what, "exit")) {
                session.shutdown(ui.server, .exit);
            } else if (std.mem.eql(u8, what, "kill")) {
                session.shutdown(ui.server, .kill);
            } else if (std.mem.eql(u8, what, "restart")) {
                session.restart(ui.server, null);
            } else return "error: usage: session save|exit|kill|restart";
            return "ok";
        }
        return null;
    }
};

/// ExpandOptions, resumed after each %a or %A dialog.
const Expansion = struct {
    ui: *Ui,
    line: []u8,
    pos: usize = 0,
    out: std.ArrayList(u8) = .empty,

    fn create(ui: *Ui, line: []const u8) !*Expansion {
        const e = try gpa.create(Expansion);
        e.* = .{ .ui = ui, .line = gpa.dupe(u8, line) catch {
            gpa.destroy(e);
            return error.OutOfMemory;
        } };
        return e;
    }

    fn destroy(e: *Expansion) void {
        if (e.ui.pending == e) e.ui.pending = null;
        gpa.free(e.line);
        e.out.deinit(gpa);
        gpa.destroy(e);
    }

    /// Expands until the next input dialog or the end, where the command
    /// runs (ExecuteShellCommand).
    fn run(e: *Expansion) void {
        const line = e.line;
        while (e.pos < line.len) {
            const ch = line[e.pos];
            e.pos += 1;
            switch (ch) {
                '\\' => {
                    if (e.pos >= line.len) break;
                    const x = line[e.pos];
                    e.pos += 1;
                    e.out.append(gpa, switch (x) {
                        'n' => 10,
                        'r' => 13,
                        't' => 9,
                        else => x,
                    }) catch return e.destroy();
                },
                '%' => {
                    if (e.pos >= line.len) break;
                    const x = line[e.pos];
                    e.pos += 1;
                    switch (x) {
                        // No X window ids: as with no focused window.
                        'w' => e.out.append(gpa, ' ') catch return e.destroy(),
                        'W' => e.out.print(gpa, "0x{x}", .{e.ui.server.workspaces.current + 1}) catch return e.destroy(),
                        's' => {
                            log.warn("selection not available", .{});
                            return e.destroy();
                        },
                        'a', 'A' => return e.ask(x == 'A'),
                        else => e.out.appendSlice(gpa, &.{ '%', x }) catch return e.destroy(),
                    }
                },
                else => e.out.append(gpa, ch) catch return e.destroy(),
            }
        }
        const cmd = gpa.dupeSentinel(u8, e.out.items, 0) catch return e.destroy();
        defer gpa.free(cmd);
        e.destroy();
        if (!@import("../child.zig").shell(cmd, .detach)) log.err("cannot fork a new process", .{});
    }

    /// parseuserinputpart: the text up to one of `ends` at depth 0, after
    /// the character at pos.
    fn part(e: *Expansion, ends: []const u8) ?[]const u8 {
        e.pos += 1;
        const begin = e.pos;
        var depth: u32 = 0;
        while (e.pos < e.line.len) : (e.pos += 1) {
            const ch = e.line[e.pos];
            if (ch == '(') {
                depth += 1;
            } else if (depth > 0 and ch == ')') {
                depth -= 1;
            } else if (depth == 0 and std.mem.indexOfScalar(u8, ends, ch) != null) {
                return e.line[begin..e.pos];
            }
        }
        return null;
    }

    /// getuserinput: %a(title,prompt) or %A(title,prompt,name).
    fn ask(e: *Expansion, advanced: bool) void {
        var title: ?[]const u8 = null;
        var prompt: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        if (e.pos < e.line.len and e.line[e.pos] == '(') title = e.part(",)");
        if (title != null and e.pos < e.line.len and e.line[e.pos] == ',') prompt = e.part(",)");
        if (prompt != null and e.pos < e.line.len and e.line[e.pos] == ',') name = e.part(")");
        // The closing parenthesis (any one character, as in C).
        e.pos += 1;
        _ = dialog.inputPanel(
            e.ui,
            title orelse "Program Arguments",
            if (prompt) |p| std.mem.trim(u8, p, " ") else "Enter command arguments:",
            "",
            if (advanced) (name orelse "") else null,
            onAnswer,
            e,
        ) catch return e.destroy();
    }

    fn onAnswer(ctx: ?*anyopaque, a: dialog.Answer) void {
        const e: *Expansion = @ptrCast(@alignCast(ctx));
        if (a.result != .default) return e.destroy();
        e.out.appendSlice(gpa, a.text orelse "") catch return e.destroy();
        e.run();
    }
};
