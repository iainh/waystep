//! The workspace pager (wsmap.c's StartWorkspaceMap): a strip of mini
//! workspaces that slides up from the bottom of the screen, grabs the
//! keyboard and pointer, and changes to the workspace clicked. The layout,
//! slide and painting are in wm/wsmap.zig.
//!
//! Entry points: `server.pager.start()` (StartWorkspaceMap; the
//! WorkspaceMapKey binding calls it when EnableWorkspacePager is set) and
//! the control socket's `workspace pager ...` commands.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const wsmap = @import("wm/wsmap.zig");
const Server = @import("server.zig").Server;
const keybind = @import("keybind.zig");
const font = @import("wstk").font;
const raster = @import("wstk").raster;
const buffer = @import("render/buffer.zig");
const config = @import("wstk").defaults;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.pager);

/// The info_text_font: WMBoldSystemFontOfSize(12) with BoldSystemFont =
/// "Sans:bold".
const info_font_name = "Sans:bold:pixelsize=12";
/// w_global.shortcut.modifiers_mask.
const modifiers_mask: u32 = 0xff & ~@as(u32, 1 << 1);

const Phase = enum { idle, showing, shown, hiding };

/// Workspace miniatures as wsmap.State reads them (get_mini_workspace).
const Images = struct {
    pager: *Pager,

    pub fn get(self: Images, i: u32) ?*raster.Image {
        const wss = &self.pager.server.workspaces;
        if (i >= wss.count()) return null;
        const map = wss.list.items[i].map orelse return null;
        const img = raster.cloneImage(map) catch return null;
        // enlight_workspace: the current one brighter.
        if (i == wss.current) raster.lightImage(img, .{ .alpha = 160 });
        return img;
    }

    pub fn has(self: Images, i: u32) bool {
        const wss = &self.pager.server.workspaces;
        return i < wss.count() and wss.list.items[i].map != null;
    }
};

pub const Pager = struct {
    server: *Server,
    phase: Phase = .idle,
    node: ?*scene.Buffer = null,
    timer: ?*c.struct_wl_event_source = null,
    /// Overrides the slide's wusleep, in milliseconds (`workspace pager
    /// delay`), so each step can be captured.
    step_delay_ms: ?u32 = null,
    /// Overrides IconSlideSpeed.
    speed: ?wsmap.Speed = null,

    // While open.
    geo: wsmap.Geometry = undefined,
    chrome: buffer.Chrome = undefined,
    state: wsmap.State = .{},
    exposed: bool = false,
    slide: wsmap.Slide = undefined,
    slide_start: i64 = 0,
    y: i32 = 0,
    origin: [2]i32 = .{ 0, 0 },
    info_font: ?*font.WMFont = null,
    frame: ?*raster.Image = null,
    label_bg: [2]?*raster.Image = .{ null, null },
    back_image: ?*raster.Image = null,
    back_color: raster.Color = wsmap.gray,
    /// The window's shape (XShapeCombineMask) when the pixmap has alpha:
    /// wswidth x wsheight, true where the alpha is over 250. Everything
    /// outside it, the bottom BORDER_WIDTH rows too, is cut away.
    back_mask: ?[]bool = null,
    /// The shape at the window's device pixels, for its buffer.
    back_shape: ?[]bool = null,
    /// The entry under the pointer and the one Button1 went down on.
    hover: ?u32 = null,
    pressed: ?u32 = null,
    /// The workspace to change to once the pager is gone.
    chosen: ?u32 = null,

    pub fn init(self: *Pager, server: *Server) void {
        self.* = .{ .server = server };
        self.timer = c.wl_event_loop_add_timer(server.loop, onTimer, self);
    }

    pub fn deinit(self: *Pager) void {
        if (self.timer) |t| _ = c.wl_event_source_remove(t);
        self.timer = null;
        self.freeWindow();
    }

    fn speedPref(self: *const Pager) wsmap.Speed {
        if (self.speed) |s| return s;
        const v = self.server.settings.defaults.enumeration("IconSlideSpeed", config.Speed);
        return switch (v) {
            .ultra_fast => .ultra_fast,
            .medium => .medium,
            .slow => .slow,
            .ultra_slow => .ultra_slow,
            else => .fast,
        };
    }

    /// StartWorkspaceMap.
    pub fn start(self: *Pager) void {
        if (self.phase != .idle) return;
        const srv = self.server;
        if (srv.protocols.overlayHoldsKeyboard()) return;
        const wss = &srv.workspaces;
        // Save the current screen before the pager shows.
        wss.mapUpdate();

        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(srv.output_layout, null, &box);
        if (box.width <= 0) return;
        self.origin = .{ box.x, box.y };
        const f = srv.fonts.getFont(info_font_name) catch return;
        self.info_font = f;
        self.geo = wsmap.Geometry.init(box.width, box.height, @intCast(f.height), wss.count());
        // Keep the shown strip's scale and grid throughout the slide, even
        // when most of the window is still off screen.
        self.chrome = buffer.chromeFor(box.x, box.y + self.geo.shown_y, self.geo.wswidth, self.geo.height());
        self.realize() catch {
            log.err("cannot draw the workspace pager", .{});
            self.freeWindow();
            return;
        };
        self.state = wsmap.State.init(wss.count(), wss.current, Images{ .pager = self });
        self.exposed = false;
        self.hover = null;
        self.pressed = null;
        self.chosen = null;
        wss.pager_busy = true;
        c.wlr_seat_pointer_clear_focus(srv.seat);
        // Mapped at (0, 0) before the first move: the X server restores
        // the Clip's background there; wmaker repaints the rest on Expose.
        if (srv.tiles) |*t| t.paintClipBare(wss.clipState(), .{
            .x = self.origin[0],
            .y = self.origin[1],
            .width = self.geo.wswidth,
            .height = self.geo.height(),
            .mask = self.back_mask,
        });
        self.phase = .showing;
        self.beginSlide(self.geo.hidden_y, self.geo.shown_y);
    }

    /// The textures workspace_map_realize and create_workspace_map set.
    fn realize(self: *Pager) !void {
        const srv = self.server;
        const t = &srv.theme;
        const g = self.geo;
        // At the device pixels the window is painted at.
        const sc = self.chrome.scale;
        self.frame = try t.title_textures[0].renderAt(gpa, @intCast(g.wswidth), wsmap.BORDER_WIDTH, .flat, sc);
        self.label_bg[0] = try t.title_textures[0].renderAt(gpa, @intCast(g.mini_w), @intCast(g.font_h), .flat, sc);
        self.label_bg[1] = try t.title_textures[1].renderAt(gpa, @intCast(g.mini_w), @intCast(g.font_h), .flat, sc);
        const back = &t.workspace_map_back;
        switch (back.kind) {
            .solid => self.back_color = back.normal,
            .pixmap => {
                self.back_color = wsmap.gray;
                const img = try back.renderAt(gpa, @intCast(g.wswidth), @intCast(g.wsheight), .flat, sc);
                self.back_image = img;
                // RConvertImageMask(..., 250), per device pixel for the
                // window's shape and per logical pixel for what it covers.
                if (img.hasAlpha()) {
                    const n: usize = @as(usize, img.width) * img.height;
                    const shape = try gpa.alloc(bool, n);
                    for (shape, 0..) |*m, i| m.* = img.data[i * 4 + 3] > 250;
                    self.back_shape = shape;
                    const lw: usize = @intCast(g.wswidth);
                    const lh: usize = @intCast(g.wsheight);
                    const mask = try gpa.alloc(bool, lw * lh);
                    for (0..lh) |y| for (0..lw) |x| {
                        const dx = @min(img.width - 1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(x)) * sc))));
                        const dy = @min(img.height - 1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(y)) * sc))));
                        mask[y * lw + x] = shape[@as(usize, dy) * img.width + dx];
                    };
                    self.back_mask = mask;
                }
            },
            else => self.back_color = wsmap.gray,
        }
    }

    fn freeWindow(self: *Pager) void {
        if (self.node) |n| n.node().destroy();
        self.node = null;
        self.state.deinit();
        self.state = .{};
        if (self.frame) |i| i.release();
        self.frame = null;
        for (&self.label_bg) |*b| {
            if (b.*) |i| i.release();
            b.* = null;
        }
        if (self.back_image) |i| i.release();
        self.back_image = null;
        if (self.back_mask) |m| gpa.free(m);
        self.back_mask = null;
        if (self.back_shape) |m| gpa.free(m);
        self.back_shape = null;
        if (self.info_font) |f| f.release();
        self.info_font = null;
    }

    fn beginSlide(self: *Pager, from: i32, to: i32) void {
        self.slide = wsmap.Slide.init(self.speedPref(), 0, from, 0, to);
        self.slide_start = @as(i64, c.time(null));
        self.step();
    }

    /// One iteration of slide_windows: a move, then its wusleep.
    fn step(self: *Pager) void {
        const pos = self.slide.next() orelse return self.slideDone();
        self.y = pos[1];
        // Painted once; each step only moves it.
        if (self.node == null) self.paint() else self.move();
        const delay = self.step_delay_ms orelse self.slide.delay_ms;
        if (self.timer) |t| _ = c.wl_event_source_timer_update(t, @intCast(@max(delay, 1)));
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Pager = @ptrCast(@alignCast(data));
        if (@as(i64, c.time(null)) - self.slide_start > wsmap.MAX_ANIMATION_TIME) {
            self.slideDone();
        } else self.step();
        return 0;
    }

    fn slideDone(self: *Pager) void {
        switch (self.phase) {
            .showing => {
                self.y = self.geo.shown_y;
                self.move();
                self.phase = .shown;
                self.shown();
            },
            .hiding => {
                self.freeWindow();
                self.phase = .idle;
                const srv = self.server;
                srv.workspaces.pager_busy = false;
                srv.processMotion(nowMs());
            },
            else => {},
        }
    }

    /// The pager in place: Expose paints it, FocusIn puts "?" on the
    /// workspaces without a miniature, and the Clip repaints.
    fn shown(self: *Pager) void {
        const srv = self.server;
        self.exposed = true;
        const size = @divTrunc(self.geo.mini_w, 3);
        var nbuf: [48]u8 = undefined;
        if (std.fmt.bufPrint(&nbuf, "Sans:bold:pixelsize={d}", .{size})) |name| {
            if (srv.fonts.getFont(name)) |bold| {
                defer bold.release();
                const back = srv.theme.title_textures[1].normal;
                if (wsmap.questionImage(gpa, self.geo, back, bold, self.chrome.scale)) |q| {
                    defer q.release();
                    self.state.focusIn(srv.workspaces.count(), Images{ .pager = self }, q);
                } else |_| {}
            } else |_| {}
        } else |_| {}
        _ = self.updateHover();
        self.paint();
        srv.workspaces.paintClip();
    }

    /// Paints the window and puts it at its slide position.
    fn paint(self: *Pager) void {
        const srv = self.server;
        const g = self.geo;
        const buf = (if (self.back_mask != null)
            self.chrome.createAlpha(@intCast(g.wswidth), @intCast(g.height()))
        else
            self.chrome.create(@intCast(g.wswidth), @intCast(g.height()))) catch return;
        defer buf.drop();
        var names: [wsmap.MAX_SHOWN * 10][]const u8 = undefined;
        const n = @min(srv.workspaces.count(), names.len);
        for (0..n) |i| names[i] = srv.workspaces.name(@intCast(i));
        const t = &srv.theme;
        wsmap.paint(buf.canvas(), g, &self.state, .{
            .back_color = self.back_color,
            .back_image = self.back_image,
            .frame = self.frame.?,
            .label_focused = self.label_bg[0].?,
            .label_unfocused = self.label_bg[1].?,
            .title_focused = colorOf(t.title_colors[0]),
            .title_unfocused = colorOf(t.title_colors[1]),
            .info_font = self.info_font.?,
            .names = names[0..n],
        }, self.exposed);
        if (self.back_shape) |shape| {
            for (0..buf.width * buf.height) |i| {
                if (i >= shape.len or !shape[i]) buf.pixels[i * 4 ..][0..4].* = .{ 0, 0, 0, 0 };
            }
        }
        if (self.node == null) {
            self.node = scene.Buffer.create(srv.level(.overlay), null);
        }
        const node = self.node orelse return;
        buf.present(node);
        node.node().raiseToTop();
        self.move();
    }

    /// Puts the window at its slide position.
    fn move(self: *Pager) void {
        const node = self.node orelse return;
        self.chrome.place(node.node(), self.origin[0], self.origin[1] + self.y);
    }

    fn colorOf(col: config.Color) font.Color {
        return .{ .red = col.red, .green = col.green, .blue = col.blue };
    }

    /// Ends the grab and slides away (workspace_map_destroy); `select`
    /// changes workspace first, as selected_workspace_callback does.
    fn close(self: *Pager, select: ?u32) void {
        if (self.phase != .shown) return;
        if (select) |w| self.server.workspaces.switchTo(w);
        self.phase = .hiding;
        self.beginSlide(self.geo.shown_y, self.geo.hidden_y);
    }

    /// Ends it at once, without choosing a workspace or sliding away.
    pub fn closeNow(self: *Pager) void {
        if (self.phase == .idle) return;
        if (self.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
        self.phase = .hiding;
        self.slideDone();
        // Opening it left the Clip bare until it was in place.
        self.server.workspaces.paintClip();
    }

    // ---- input: the pager grabs the pointer and keyboard ----

    /// Hit testing and confinement follow the snapped window.
    fn position(self: *const Pager) [2]i32 {
        if (self.node) |n| return .{ n.node().x, n.node().y };
        return .{ self.origin[0], self.origin[1] + self.y };
    }

    fn pointer(self: *const Pager) [2]i32 {
        const cur = self.server.cursor;
        const pos = self.position();
        return .{
            @as(i32, @intFromFloat(@floor(cur.x))) - pos[0],
            @as(i32, @intFromFloat(@floor(cur.y))) - pos[1],
        };
    }

    /// The entry whose button is under the pointer.
    fn entryAt(self: *const Pager, p: [2]i32) ?u32 {
        for (self.state.entries[0..wsmap.MAX_SHOWN], 0..) |e, i| {
            if (!e.mapped) continue;
            const b = self.geo.button(@intCast(i), self.state.shown);
            if (p[0] >= b.x and p[0] < b.x + b.w and p[1] >= b.y and p[1] < b.y + b.h) return @intCast(i);
        }
        return null;
    }

    /// Enter and Leave on the buttons. Returns whether a button's look
    /// changed, so the pager needs painting.
    fn updateHover(self: *Pager) bool {
        const now = self.entryAt(self.pointer());
        if (now == self.hover) return false;
        var repaint = false;
        if (self.hover) |h| repaint = self.state.entries[h].button.leave() or repaint;
        if (now) |h| repaint = self.state.entries[h].button.enter() or repaint;
        self.hover = now;
        return repaint;
    }

    /// Motion while the pager is up: confined to its window. Returns true
    /// when the pager took it.
    pub fn handleMotion(self: *Pager) bool {
        if (self.phase == .idle) return false;
        const srv = self.server;
        if (self.phase == .shown) {
            // XGrabPointer's confine_to.
            const pos = self.position();
            const x0: f64 = @floatFromInt(pos[0]);
            const y0: f64 = @floatFromInt(pos[1]);
            const x = std.math.clamp(srv.cursor.x, x0, x0 + @as(f64, @floatFromInt(self.geo.wswidth - 1)));
            const y = std.math.clamp(srv.cursor.y, y0, y0 + @as(f64, @floatFromInt(self.geo.height() - 1)));
            if (x != srv.cursor.x or y != srv.cursor.y) c.wlr_cursor_warp_closest(srv.cursor, null, x, y);
            if (self.updateHover()) self.paint();
        }
        return true;
    }

    /// Buttons while the pager is up. Returns true when the pager took it.
    pub fn handleButton(self: *Pager, button: u32, pressed: bool) bool {
        if (self.phase == .idle) return false;
        if (self.phase != .shown or button != c.BTN_LEFT) return true;
        if (pressed) {
            const i = self.entryAt(self.pointer()) orelse return true;
            self.pressed = i;
            self.state.entries[i].button.press();
            self.paint();
        } else if (self.pressed) |i| {
            self.pressed = null;
            const e = &self.state.entries[i];
            if (e.button.release()) {
                self.paint();
                self.close(e.workspace);
            } else self.paint();
        }
        return true;
    }

    /// Button6 and Button7 (horizontal scrolling) page by ten.
    pub fn handleAxis(self: *Pager, event: *c.struct_wlr_pointer_axis_event) bool {
        if (self.phase == .idle) return false;
        if (self.phase != .shown or event.orientation != c.WL_POINTER_AXIS_HORIZONTAL_SCROLL or event.delta == 0) return true;
        self.page(@as(i64, self.state.bulk) + @as(i64, if (event.delta < 0) -1 else 1));
        return true;
    }

    fn page(self: *Pager, bulk: i64) void {
        const wss = &self.server.workspaces;
        self.state.page(bulk, wss.count(), wss.current, Images{ .pager = self });
        self.hover = null;
        _ = self.updateHover();
        self.paint();
    }

    /// Keys while the pager is up: Escape or WorkspaceMapKey closes it,
    /// digits and Left/Right page. Returns true when the pager took it.
    pub fn handleKey(self: *Pager, kb: *c.struct_wlr_keyboard, keycode: u32, pressed: bool) bool {
        if (self.phase == .idle) return false;
        if (self.phase != .shown or !pressed) return true;
        const srv = self.server;
        const keymap = kb.keymap orelse return true;
        const xkc = keycode + 8;
        const mods = (c.wlr_keyboard_get_modifiers(kb) | srv.ipc_mods) & modifiers_mask;
        var syms: [*c]const c.xkb_keysym_t = null;
        const n = c.xkb_keymap_key_get_syms_by_level(keymap, xkc, 0, 0, &syms);
        const base: u32 = if (n > 0) syms[0] else 0;
        if (base == c.XKB_KEY_Escape or keybind.lookup(&srv.settings.defaults, keymap, xkc, mods) == .workspace_map) {
            self.close(null);
            return true;
        }
        // XLookupString's keysym.
        const ks: u32 = if (kb.xkb_state) |st| c.xkb_state_key_get_one_sym(st, xkc) else base;
        var bulk: i64 = -1;
        if (ks >= 0x30 and ks <= 0x39) {
            bulk = ks - 0x30;
        } else if (ks == c.XKB_KEY_Left) {
            bulk = @as(i64, self.state.bulk) - 1;
        } else if (ks == c.XKB_KEY_Right) bulk = @as(i64, self.state.bulk) + 1;
        if (bulk >= 0) self.page(bulk);
        return true;
    }

    // ---- the control socket ----

    /// `workspace pager` opens it (when EnableWorkspacePager is set);
    /// `workspace pager delay MS|default` and `workspace pager speed
    /// ultrafast|fast|medium|slow|ultraslow|default` change the slide.
    pub fn command(self: *Pager, it: *std.mem.TokenIterator(u8, .any)) []const u8 {
        const eql = std.mem.eql;
        const sub = it.next() orelse {
            if (!self.server.workspaces.prefs.enable_pager) return "error: the pager is off (EnableWorkspacePager)";
            self.start();
            return "ok";
        };
        const val = it.next() orelse return "error: usage: workspace pager [delay MS|default | speed SPEED|default]";
        if (eql(u8, sub, "delay")) {
            // A timer takes at most maxInt(c_int) milliseconds.
            self.step_delay_ms = if (eql(u8, val, "default")) null else std.fmt.parseInt(u31, val, 10) catch return "error: bad delay";
        } else if (eql(u8, sub, "speed")) {
            const names = [_][]const u8{ "ultrafast", "fast", "medium", "slow", "ultraslow" };
            if (eql(u8, val, "default")) {
                self.speed = null;
            } else for (names, 0..) |nm, i| {
                if (eql(u8, nm, val)) {
                    self.speed = @fromBackingInt(@intCast(i));
                    break;
                }
            } else return "error: bad speed";
        } else return "error: unknown pager command";
        return "ok";
    }
};

fn nowMs() u32 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @truncate(@as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000_000);
}
