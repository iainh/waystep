//! The notch bar. On a display with a camera notch (wm/notch.zig) the
//! strip beside the camera is kept from windows (Server.headUsable), and
//! the bar fills its two ears with the theme's title bars: the current
//! workspace and the focused window's title on the left, the battery and
//! the time on the right. NotchBar = NO leaves the strip empty.
//!
//! A press on the workspace opens the workspace menu, a press on the
//! title the window's menu, and the wheel changes workspace; other
//! presses on the bar are the root window's. The bar is below the
//! windows and the Dock and Clip, which cover its outer ends.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const notch = @import("wm/notch.zig");
const wm_theme = @import("wm/theme.zig");
const texture = @import("wm/texture.zig");
const raster = @import("render/raster.zig");
const font = @import("render/font.zig");
const PixelBuffer = @import("render/buffer.zig").PixelBuffer;
const Server = @import("server.zig").Server;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.notchbar);

/// Space around each piece of text, in logical pixels.
const pad = 8;

/// One display's strip.
const Bar = struct {
    output: *c.struct_wlr_output,
    /// The output's top-left corner and width in the layout.
    x: i32,
    y: i32,
    width: i32,
    strip: notch.Strip,
    /// Null with NotchBar = NO.
    node: ?*c.struct_wlr_scene_buffer,
    /// How far the Dock and Clip reach into each ear from its outer end.
    inset_left: i32 = 0,
    inset_right: i32 = 0,
    /// The workspace name's and the title's spans, from the left edge.
    ws_span: [2]i32 = .{ 0, 0 },
    title_span: [2]i32 = .{ 0, 0 },
};

const Battery = struct { percent: u8, charging: bool };

/// What the bars show, kept to repaint only when it changes.
const Content = struct {
    buf: [512]u8 = undefined,
    ws_len: usize = 0,
    title_len: usize = 0,
    clock_len: usize = 0,
    battery: ?Battery = null,

    fn workspace(t: *const Content) []const u8 {
        return t.buf[0..t.ws_len];
    }
    fn title(t: *const Content) []const u8 {
        return t.buf[t.ws_len..][0..t.title_len];
    }
    fn clock(t: *const Content) []const u8 {
        return t.buf[t.ws_len + t.title_len ..][0..t.clock_len];
    }

    /// Appends `text`, cut at a character boundary when it does not fit
    /// in what is left of `buf`, minus `keep` bytes for what comes after.
    fn add(t: *Content, text: []const u8, keep: usize) usize {
        const at = t.ws_len + t.title_len + t.clock_len;
        var n = @min(text.len, t.buf.len - at - keep);
        if (n < text.len) while (n > 0 and text[n] & 0xc0 == 0x80) : (n -= 1) {};
        @memcpy(t.buf[at..][0..n], text[0..n]);
        return n;
    }

    fn eql(a: *const Content, b: *const Content) bool {
        return std.mem.eql(u8, a.workspace(), b.workspace()) and std.mem.eql(u8, a.title(), b.title()) and
            std.mem.eql(u8, a.clock(), b.clock()) and std.meta.eql(a.battery, b.battery);
    }
};

pub const NotchBars = struct {
    server: *Server,
    /// The built-in panel's notch from the device tree.
    device_tree: ?notch.Notch = null,
    bars: std.ArrayList(Bar) = .empty,
    battery: ?Battery = null,
    /// What the bars show now; null forces a repaint.
    shown: ?Content = null,
    /// Fires at each minute for the clock and the battery.
    timer: ?*c.struct_wl_event_source = null,

    pub fn init(nb: *NotchBars, s: *Server) void {
        nb.* = .{ .server = s };
        if (openDir(s, "/sys/firmware/devicetree/base")) |dir| {
            defer dir.close(s.opts.io);
            nb.device_tree = notch.fromDeviceTree(s.opts.io, dir);
        }
        if (nb.device_tree) |n| log.info("the built-in panel has a {d}x{d} notch", .{ n.width, n.height });
        nb.timer = c.wl_event_loop_add_timer(s.loop, onTimer, nb);
    }

    pub fn deinit(nb: *NotchBars) void {
        if (nb.timer) |t| _ = c.wl_event_source_remove(t);
        nb.timer = null;
        nb.clear();
        nb.bars.deinit(gpa);
        nb.bars = .empty;
    }

    fn clear(nb: *NotchBars) void {
        for (nb.bars.items) |b| if (b.node) |n| c.wlr_scene_node_destroy(&n.node);
        nb.bars.clearRetainingCapacity();
    }

    /// The notch of `o`: its OutputLayout entry's, else the device tree's
    /// for the built-in panel.
    fn notchOf(nb: *NotchBars, o: *c.struct_wlr_output) ?notch.Notch {
        if (nb.server.layoutEntry(o)) |e| if (e.notch) |n| return switch (n) {
            .off => null,
            .size => |size| size,
        };
        if (std.mem.startsWith(u8, std.mem.span(o.name), "eDP")) return nb.device_tree;
        return null;
    }

    /// The strip windows keep out of on `o`, if it has a notch.
    pub fn stripOf(nb: *const NotchBars, o: *c.struct_wlr_output) ?notch.Strip {
        for (nb.bars.items) |b| if (b.output == o) return b.strip;
        return null;
    }

    /// Finds the notches of the outputs in the layout again and redraws
    /// the bars: the layout, the look or the defaults changed.
    pub fn rebuild(nb: *NotchBars) void {
        const s = nb.server;
        nb.clear();
        nb.shown = null;
        const show = s.settings.defaults.boolean("NotchBar");
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| {
            const o: *c.struct_wlr_output = lo.output;
            if (!o.enabled or o.transform != c.WL_OUTPUT_TRANSFORM_NORMAL) continue;
            const n = nb.notchOf(o) orelse continue;
            var box: c.struct_wlr_box = .{};
            c.wlr_output_layout_get_box(s.output_layout, o, &box);
            if (box.width <= 0) continue;
            var bar: Bar = .{ .output = o, .x = box.x, .y = box.y, .width = box.width, .strip = notch.strip(n, o.scale, box.width), .node = null };
            if (show) {
                bar.node = c.wlr_scene_buffer_create(s.level(.sunken), null);
                if (bar.node) |node| {
                    c.wlr_scene_node_lower_to_bottom(&node.node);
                    c.wlr_scene_node_set_position(&node.node, box.x, box.y);
                }
            }
            nb.bars.append(gpa, bar) catch |e| {
                if (bar.node) |node| c.wlr_scene_node_destroy(&node.node);
                log.err("cannot keep the notch of {s}: {t}", .{ std.mem.span(o.name), e });
            };
        }
        // X clients' _NET_WORKAREA leaves out the strips.
        s.protocols.publishWorkarea();
        if (nb.timer) |t| _ = c.wl_event_source_timer_update(t, if (nb.anyShown()) 1 else 0);
    }

    fn anyShown(nb: *const NotchBars) bool {
        for (nb.bars.items) |b| if (b.node != null) return true;
        return false;
    }

    /// Repaints the bars if what they show changed: the focus, a title or
    /// the workspace.
    pub fn refresh(nb: *NotchBars) void {
        if (!nb.anyShown()) return;
        var now: Content = .{};
        nb.gather(&now);
        var moved = false;
        for (nb.bars.items) |*b| moved = nb.updateInsets(b) or moved;
        if (!moved) if (nb.shown) |*old| if (old.eql(&now)) return;
        nb.shown = now;
        for (nb.bars.items) |*b| nb.paint(b, &now);
    }

    fn gather(nb: *NotchBars, t: *Content) void {
        const s = nb.server;
        var clock: [64]u8 = undefined;
        const time = clockText(&clock);
        t.ws_len = t.add(s.workspaces.name(s.workspaces.current), time.len);
        const title: []const u8 = if (s.focused) |v| v.frame.title orelse "" else "";
        t.title_len = t.add(title, time.len);
        t.clock_len = t.add(time, 0);
        t.battery = nb.battery;
    }

    /// The Dock's and the Clip's main tiles where they cover an ear.
    fn updateInsets(nb: *NotchBars, b: *Bar) bool {
        const s = nb.server;
        const size = s.icons.iconSize();
        const f = s.settings.defaults.flags;
        var left: i32 = 0;
        var right: i32 = 0;
        const docks = [_]?*@import("docks.zig").Dock{ if (f.nodock) null else s.icons.dock, if (f.noclip) null else s.icons.currentClip() };
        for (docks) |dk| {
            const d = dk orelse continue;
            if (!d.mapped) continue;
            if (d.y_pos >= b.y + b.strip.height or d.y_pos + size <= b.y) continue;
            if (d.x_pos >= b.x + b.width or d.x_pos + size <= b.x) continue;
            if (d.x_pos + @divTrunc(size, 2) < b.x + @divTrunc(b.width, 2)) {
                left = @max(left, d.x_pos + size - b.x);
            } else right = @max(right, b.x + b.width - d.x_pos);
        }
        const moved = left != b.inset_left or right != b.inset_right;
        b.inset_left = left;
        b.inset_right = right;
        return moved;
    }

    fn paint(nb: *NotchBars, b: *Bar, t: *const Content) void {
        const node = b.node orelse return;
        const s = nb.server;
        const theme = &s.theme;
        const fnt = s.style.title_font;
        const h = b.strip.height;
        const pb = PixelBuffer.createChrome(@intCast(b.width), @intCast(h)) catch return;
        defer pb.drop();
        const cv = pb.canvas();
        const unfocused = @backingInt(wm_theme.State.unfocused);
        const focused = @backingInt(wm_theme.State.focused);
        const ear = &theme.title_textures[unfocused];
        const ear_col = theme.title_colors[unfocused];
        drawTexture(cv, ear, 0, b.strip.left, h);
        drawTexture(cv, ear, b.strip.right, b.width - b.strip.right, h);
        const ty = @divTrunc(h - @as(i32, @intCast(fnt.height)), 2);

        // The left ear: the workspace as a focused title, then the title.
        b.ws_span = .{ 0, 0 };
        b.title_span = .{ 0, 0 };
        var x = b.inset_left;
        const ws_w = (fnt.widthOfString(t.workspace()) catch 0) + 2 * pad;
        if (t.ws_len > 0 and x + ws_w <= b.strip.left) {
            drawTexture(cv, &theme.title_textures[focused], x, ws_w, h);
            fnt.drawString(cv, fontColor(theme.title_colors[focused]), x + pad, ty, t.workspace()) catch {};
            b.ws_span = .{ x, x + ws_w };
            x += ws_w;
        }
        const room = b.strip.left - x - 2 * pad;
        if (t.title_len > 0 and room > 0) {
            if (font.shrinkString(gpa, fnt, t.title(), room)) |title| {
                defer gpa.free(title);
                fnt.drawString(cv, fontColor(ear_col), x + pad, ty, title) catch {};
                b.title_span = .{ x, b.strip.left };
            } else |_| {}
        }

        // The right ear, from its outer end: the time, then the battery.
        var r = b.width - b.inset_right - pad;
        const clock_w = fnt.widthOfString(t.clock()) catch 0;
        if (r - clock_w >= b.strip.right + pad) {
            fnt.drawString(cv, fontColor(ear_col), r - clock_w, ty, t.clock()) catch {};
            r -= clock_w + 2 * pad;
        } else r = b.strip.right;
        if (t.battery) |bat| {
            var buf: [8]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}%", .{bat.percent}) catch "";
            const text_w = fnt.widthOfString(text) catch 0;
            const ih = @max(6, @divTrunc(@as(i32, @intCast(fnt.height)) * 3, 5));
            const iw = 2 * ih;
            if (r - text_w - pad - iw >= b.strip.right + pad) {
                fnt.drawString(cv, fontColor(ear_col), r - text_w, ty, text) catch {};
                drawBattery(cv, r - text_w - pad - iw, @divTrunc(h - ih, 2), iw, ih, bat, rgb(ear_col), ear.normal);
            }
        }
        pb.present(node);
    }

    fn barUnderPointer(nb: *NotchBars) ?*Bar {
        const s = nb.server;
        var sx: f64 = 0;
        var sy: f64 = 0;
        const node = c.wlr_scene_node_at(&s.scene.tree.node, s.cursor.x, s.cursor.y, &sx, &sy) orelse return null;
        for (nb.bars.items) |*b| if (b.node) |n| if (&n.node == node) return b;
        return null;
    }

    /// A press on a bar. False when it is the root window's.
    pub fn press(nb: *NotchBars, xb: u32, mods: u32) bool {
        if (xb != 1) return false;
        const b = nb.barUnderPointer() orelse return false;
        const s = nb.server;
        const px: i32 = @as(i32, @intFromFloat(@floor(s.cursor.x))) - b.x;
        if (px >= b.ws_span[0] and px < b.ws_span[1]) {
            s.menus.openClipWorkspaceMenu(xb, mods);
            return true;
        }
        if (px >= b.title_span[0] and px < b.title_span[1]) if (s.focused) |v| {
            s.menus.notchBarMenu(v, b.y + b.strip.height, xb, mods);
            return true;
        };
        return false;
    }

    /// The wheel on a bar changes workspace, as on the Clip.
    pub fn axis(nb: *NotchBars, ev: *c.struct_wlr_pointer_axis_event) bool {
        if (ev.orientation != c.WL_POINTER_AXIS_VERTICAL_SCROLL or ev.delta == 0) return false;
        _ = nb.barUnderPointer() orelse return false;
        nb.server.workspaces.relativeChange(if (ev.delta < 0) 1 else -1);
        return true;
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const nb: *NotchBars = @ptrCast(@alignCast(data));
        nb.battery = readBattery(nb.server);
        nb.refresh();
        // Just after the next minute starts.
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_REALTIME, &ts);
        const into: i64 = @mod(@as(i64, ts.tv_sec), 60) * 1000 + @divTrunc(@as(i64, ts.tv_nsec), 1_000_000);
        if (nb.timer) |t| _ = c.wl_event_source_timer_update(t, @intCast(60_000 - into + 50));
        return 0;
    }
};

fn openDir(s: *Server, path: []const u8) ?std.Io.Dir {
    return std.Io.Dir.cwd().openDir(s.opts.io, path, .{ .iterate = true }) catch null;
}

/// "Thu 10 Dec  14:05" in local time.
fn clockText(buf: *[64]u8) []const u8 {
    var now: c.time_t = c.time(null);
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&now, &tm) == null) return "";
    var day: [16]u8 = undefined;
    var month: [16]u8 = undefined;
    const dn = c.strftime(&day, day.len, "%a", &tm);
    const mn = c.strftime(&month, month.len, "%b", &tm);
    return std.fmt.bufPrint(buf, "{s} {d} {s}  {d:0>2}:{d:0>2}", .{ day[0..dn], @as(u32, @intCast(tm.tm_mday)), month[0..mn], @as(u32, @intCast(tm.tm_hour)), @as(u32, @intCast(tm.tm_min)) }) catch "";
}

/// The first battery in /sys/class/power_supply.
fn readBattery(s: *Server) ?Battery {
    const io = s.opts.io;
    var dir = openDir(s, "/sys/class/power_supply") orelse return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        var path: [300]u8 = undefined;
        var buf: [32]u8 = undefined;
        const kind = dir.readFile(io, std.fmt.bufPrint(&path, "{s}/type", .{e.name}) catch continue, &buf) catch continue;
        if (!std.mem.startsWith(u8, kind, "Battery")) continue;
        const cap = dir.readFile(io, std.fmt.bufPrint(&path, "{s}/capacity", .{e.name}) catch continue, &buf) catch continue;
        const percent = std.fmt.parseInt(u8, std.mem.trim(u8, cap, " \n"), 10) catch continue;
        const status = dir.readFile(io, std.fmt.bufPrint(&path, "{s}/status", .{e.name}) catch continue, &buf) catch "";
        return .{ .percent = @min(percent, 100), .charging = std.mem.startsWith(u8, status, "Charging") };
    }
    return null;
}

fn fontColor(col: wm_theme.Color) font.Color {
    return .{ .red = col.red, .green = col.green, .blue = col.blue };
}

fn rgb(col: wm_theme.Color) [3]u8 {
    return .{ @intCast(col.red >> 8), @intCast(col.green >> 8), @intCast(col.blue >> 8) };
}

/// `tex` rendered with a raised bevel over the width x h span at x.
fn drawTexture(cv: font.Canvas, tex: *const texture.Texture, x: i32, width: i32, h: i32) void {
    if (width <= 0 or h <= 0) return;
    const img = tex.render(gpa, @intCast(width), @intCast(h), .raised) catch return;
    defer img.release();
    raster.toCanvas(img, cv.pixels, cv.width, cv.height, x, 0);
}

/// A filled rectangle of logical pixels, drawn at device pixels.
fn fillBox(cv: font.Canvas, x0: f32, y0: f32, x1: f32, y1: f32, col: [3]u8) void {
    cv.triangle(.{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 } }, col);
    cv.triangle(.{ .{ x0, y0 }, .{ x1, y1 }, .{ x0, y1 } }, col);
}

/// A battery w x h at (x, y): an outline with a terminal, filled to its
/// charge, with a bolt in the ear's colour while it charges.
fn drawBattery(cv: font.Canvas, x: i32, y: i32, w: i32, h: i32, bat: Battery, col: [3]u8, back: raster.Color) void {
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const body: f32 = @floatFromInt(w - 2);
    const fh: f32 = @floatFromInt(h);
    // The outline's lines run through pixel centres.
    const l = fx + 0.5;
    const t = fy + 0.5;
    const r = fx + body - 0.5;
    const bo = fy + fh - 0.5;
    cv.line(l, t, r, t, 1, .square, col);
    cv.line(l, bo, r, bo, 1, .square, col);
    cv.line(l, t, l, bo, 1, .square, col);
    cv.line(r, t, r, bo, 1, .square, col);
    fillBox(cv, fx + body, fy + fh / 3, fx + body + 2, fy + fh * 2 / 3, col);
    const inner = body - 4;
    const level = inner * @as(f32, @floatFromInt(bat.percent)) / 100;
    if (level > 0) fillBox(cv, fx + 2, fy + 2, fx + 2 + level, fy + fh - 2, col);
    if (bat.charging) {
        const cx = fx + body / 2;
        const bolt = [3]u8{ back.red, back.green, back.blue };
        cv.triangle(.{ .{ cx + fh * 0.15, fy + 1 }, .{ cx - fh * 0.3, fy + fh * 0.55 }, .{ cx + 0.5, fy + fh * 0.55 } }, bolt);
        cv.triangle(.{ .{ cx - fh * 0.15, fy + fh - 1 }, .{ cx + fh * 0.3, fy + fh * 0.45 }, .{ cx - 0.5, fy + fh * 0.45 } }, bolt);
    }
}
