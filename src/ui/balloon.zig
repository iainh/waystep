//! Balloons (balloon.c with SHAPED_BALLOON): the shaped help balloon that
//! shows a window's whole title when its titlebar shortened it, and any
//! text other areas ask for (appicons, miniwindows, the Clip).

const std = @import("std");
const c = @import("c");
const scene = @import("../scene.zig");
const font = @import("wstk").font;
const PixelBuffer = @import("../render/buffer.zig").PixelBuffer;
const buffer = @import("../render/buffer.zig");
const frame_mod = @import("../frame.zig");
const View = @import("../view.zig").View;
const wings = @import("wstk").wings;
const Ui = @import("ui.zig").Ui;
const raster = @import("wstk").raster;

const gpa = @import("../alloc.zig").gpa;

/// BALLOON_DELAY.
pub const delay_ms = 1000;
const SPACE = 12;
const BOTTOM = 1;
const RIGHT = 2;

/// drawBalloon's shape on a transparent canvas: a w x h box at (x, y)
/// with rounded corners and a tail SPACE long on the side `side` names,
/// white inside a black edge one logical pixel wide, antialiased and
/// drawn at device pixels with its coverage in the alpha.
fn drawBalloon(cv: font.Canvas, x: i32, y: i32, w: i32, h: i32, side: u8) void {
    const s = cv.scale;
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    // XFillArc of rad x rad at the corners: a radius of rad / 2.
    const r: f32 = @as(f32, @floatFromInt(@divTrunc(h * 3, 10))) / 2 * s;
    const hx = fw * s / 2;
    const hy = fh * s / 2;
    const cx = (fx + fw / 2) * s;
    const cy = (fy + fh / 2) * s;

    // The tail: its tip SPACE beyond the box's edge, its base on the
    // edge where drawBalloon puts it, carried on into the box so that
    // the two join without an edge between them.
    const bottom = side & BOTTOM != 0;
    const edge_y: f32 = if (bottom) fy + fh else fy;
    const dir: f32 = if (bottom) 1 else -1;
    const w1: f32 = @floatFromInt(@max(h, 21));
    const base = if (side & RIGHT != 0)
        [2]f32{ fx + fw - w1 + 2 * w1 / 16, fx + fw - w1 + 7 * w1 / 16 }
    else
        [2]f32{ fx + w1 - 2 * w1 / 16, fx + w1 - 7 * w1 / 16 };
    const tip_x = if (side & RIGHT != 0) fx + fw - w1 + 11 * w1 / 16 else fx + w1 - 11 * w1 / 16;
    const tip: [2]f32 = .{ tip_x * s, (edge_y + dir * SPACE) * s };
    const reach: f32 = @as(f32, SPACE + 4) / SPACE;
    var tri: [3][2]f32 = undefined;
    tri[0] = tip;
    for (base, 1..) |bx, i| {
        const b: [2]f32 = .{ bx * s, edge_y * s };
        tri[i] = .{ tip[0] + (b[0] - tip[0]) * reach, tip[1] + (b[1] - tip[1]) * reach };
    }
    // The edges' outward normals, with the triangle's winding either way.
    var normals: [3][3]f32 = undefined;
    const area = (tri[1][0] - tri[0][0]) * (tri[2][1] - tri[0][1]) - (tri[1][1] - tri[0][1]) * (tri[2][0] - tri[0][0]);
    const wind: f32 = if (area > 0) 1 else -1;
    for (0..3) |i| {
        const a = tri[i];
        const b = tri[(i + 1) % 3];
        const ex = b[0] - a[0];
        const ey = b[1] - a[1];
        const len = @sqrt(ex * ex + ey * ey);
        const nx = wind * ey / len;
        const ny = -wind * ex / len;
        normals[i] = .{ nx, ny, -(nx * a[0] + ny * a[1]) };
    }

    const ew = s;
    for (0..cv.height) |py| {
        const qy = @abs(@as(f32, @floatFromInt(py)) + 0.5 - cy) - (hy - r);
        for (0..cv.width) |px| {
            const pxf = @as(f32, @floatFromInt(px)) + 0.5;
            const pyf = @as(f32, @floatFromInt(py)) + 0.5;
            // The pixel centre's distance outside the shape, negative
            // inside it: the rounded box's, or the tail's when nearer.
            const qx = @abs(pxf - cx) - (hx - r);
            const ox = @max(qx, 0);
            const oy = @max(qy, 0);
            var d = @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0) - r;
            var dt: f32 = -std.math.inf(f32);
            for (normals) |n| dt = @max(dt, n[0] * pxf + n[1] * pyf + n[2]);
            d = @min(d, dt);
            const outer = std.math.clamp(0.5 - d, 0, 1);
            if (outer == 0) continue;
            const inner = std.math.clamp(0.5 - (d + ew), 0, 1);
            // Premultiplied: white inside, black along the edge.
            const v: u8 = @intFromFloat(@round(inner * 255));
            cv.pixels[(py * cv.width + px) * 4 ..][0..4].* = .{ v, v, v, @intFromFloat(@round(outer * 255)) };
        }
    }
}

/// The kinds of object balloons tell apart (WObjDescriptor.parent_type).
pub const Kind = enum { none, frame, dock_icon, appicon, miniwindow };

/// What an icon's balloon shows (appiconBalloon, miniwindowBalloon):
/// `off` when its preference is off, `hide` when it has nothing to show.
pub const Content = union(enum) {
    off,
    hide,
    show: struct {
        text: []const u8,
        /// The icon's mini-preview (miniwindows only).
        preview: ?*raster.Image = null,
    },
};

/// MINIPREVIEW_BORDER.
pub const minipreview_border = 1;

/// countLines.
fn countLines(text: []const u8) i32 {
    var lines: i32 = 1;
    for (text, 0..) |ch, i| {
        if (ch == '\n' and i + 1 < text.len) lines += 1;
    }
    return lines;
}

pub const Balloon = struct {
    ui: *Ui,
    node: ?*scene.Buffer = null,
    timer: ?*c.struct_wl_event_source = null,
    /// A showBalloon timer is running.
    pending: bool = false,
    /// What the pointer is over (WObjDescriptor), compared by address.
    object: ?*const anyopaque = null,
    text: ?[]u8 = null,
    preview: ?*raster.Image = null,
    /// The object's geometry for showText.
    ox: i32 = 0,
    oy: i32 = 0,
    ow: i32 = 0,
    oh: i32 = 0,
    mapped: bool = false,
    prev_kind: Kind = .none,
    /// ignoreTimer: a balloon was shown since the pointer last entered
    /// nothing, so the next icon's shows at once.
    ignore_timer: bool = false,

    pub fn deinit(b: *Balloon) void {
        if (b.timer) |t| _ = c.wl_event_source_remove(t);
        if (b.node) |n| n.node().destroy();
        if (b.text) |t| gpa.free(t);
        if (b.preview) |p| p.release();
    }

    /// The start of wBalloonEnteredObject; false when there is nothing
    /// more to do.
    fn begin(b: *Balloon, obj: ?*const anyopaque) bool {
        if (obj == b.object) return false;
        b.object = obj;
        if (b.pending) {
            b.cancelTimer();
            b.ignore_timer = false;
        }
        if (b.text) |t| gpa.free(t);
        b.text = null;
        if (b.preview) |p| p.release();
        b.preview = null;
        if (obj == null) {
            b.hide();
            b.ignore_timer = false;
            return false;
        }
        return true;
    }

    /// wBalloonEnteredObject for a point over `tag`, a part of a frame
    /// (null: the root or something without balloons).
    pub fn entered(b: *Balloon, tag: ?*frame_mod.NodeTag) void {
        if (!b.begin(tag)) return;
        defer b.prev_kind = .frame;
        if (!b.ui.prefs.window_balloon) return;
        // frameBalloon: only the titlebar of a client window's frame.
        const t = tag.?;
        if (t.part != .titlebar) return b.hide();
        const f = t.frame;
        const title = f.title orelse return;
        if (!f.incomplete_title) return;
        const v = View.fromFrame(f);
        b.text = gpa.dupe(u8, title) catch return;
        b.oh = f.top_width;
        b.ox = v.frame_x;
        b.oy = v.frame_y;
        b.ow = f.width;
        b.startTimer();
    }

    /// wBalloonEnteredObject for an application icon, a Dock or Clip icon
    /// or a miniwindow at (x, y), w wide; `h` is the height showText
    /// places the balloon by.
    pub fn enterObject(b: *Balloon, object: *const anyopaque, kind: Kind, x: i32, y: i32, w: i32, h: i32, content: Content) void {
        if (!b.begin(object)) return;
        defer b.prev_kind = kind;
        const what = switch (content) {
            .off => return,
            .hide => return b.hide(),
            .show => |s| s,
        };
        b.text = gpa.dupe(u8, what.text) catch return;
        if (what.preview) |p| b.preview = p.retain();
        b.ox = x;
        b.oy = y;
        b.ow = w;
        b.oh = h;
        const other: Kind = if (kind == .miniwindow) .appicon else .miniwindow;
        if ((b.prev_kind == kind or b.prev_kind == other) and b.ignore_timer) {
            b.unmap();
            b.showBalloon();
        } else b.startTimer();
    }

    /// The object went away: the pointer is over what was below it.
    pub fn forget(b: *Balloon, object: *const anyopaque) void {
        if (b.object == object) _ = b.begin(null);
    }

    fn cancelTimer(b: *Balloon) void {
        b.pending = false;
        if (b.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    }

    fn startTimer(b: *Balloon) void {
        if (b.timer == null) b.timer = c.wl_event_loop_add_timer(b.ui.server.loop, onTimer, b);
        if (b.timer) |t| _ = c.wl_event_source_timer_update(t, delay_ms);
        b.pending = true;
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const b: *Balloon = @ptrCast(@alignCast(data));
        b.showBalloon();
        return 0;
    }

    /// showBalloon.
    fn showBalloon(b: *Balloon) void {
        b.pending = false;
        b.ignore_timer = true;
        const t = b.text orelse return;
        if (b.ui.prefs.miniwin_preview_balloon) if (b.preview) |p| return b.showPreview(b.ox, b.oy, t, p);
        b.show(b.ox, b.oy, b.oh, b.ow, t);
    }

    fn unmap(b: *Balloon) void {
        if (b.node) |n| n.node().setEnabled(false);
        b.mapped = false;
    }

    /// wBalloonHide.
    pub fn hide(b: *Balloon) void {
        if (b.mapped) b.unmap() else if (b.pending) b.cancelTimer();
        b.prev_kind = .none;
    }

    /// Puts a drawn balloon on the screen at (x, y).
    fn map(b: *Balloon, chrome: buffer.Chrome, pb: *PixelBuffer, x: i32, y: i32) void {
        if (b.node == null) b.node = scene.Buffer.create(b.ui.server.level(.popup), null);
        const n = b.node orelse {
            pb.drop();
            return;
        };
        pb.present(n);
        pb.drop();
        chrome.place(n.node(), x, y);
        n.node().raiseToTop();
        n.node().setEnabled(true);
        b.mapped = true;
    }

    /// show_minipreview: the miniwindow's preview, under its title with
    /// MiniwindowTitleBalloons, in a bordered window above or below it.
    fn showPreview(b: *Balloon, x_: i32, y_: i32, title: []const u8, preview: *raster.Image) void {
        const f = b.ui.info_font;
        const fh: i32 = @intCast(f.height);
        const size = b.ui.prefs.minipreview_size;
        const width = size;
        var height = size;
        var short: ?[]u8 = null;
        defer if (short) |s| gpa.free(s);
        var title_h: i32 = 0;
        if (b.ui.prefs.miniwin_title_balloon) {
            short = font.shrinkString(gpa, f, title, width - minipreview_border * 2) catch null;
            if (short) |s| title_h = countLines(s) * fh + 4;
            height += title_h;
        }
        const heads = b.ui.server.heads();
        const head = heads.rectFor(heads.forPoint(.{ .x = x_, .y = y_ }));
        const x = std.math.clamp(x_, head.x, head.x + @max(0, head.w - width - 2));
        var y = y_;
        if (y - height - 2 < head.y) {
            y += @intCast(b.ui.server.theme.icon_size);
            if (y < head.y) y = head.y;
        } else y -= height + 2;
        if (width <= 0 or height <= 0) return;

        // The window's 1-pixel border (border_pixel 0) around its contents.
        const pw: u32 = @intCast(width + 2);
        const ph: u32 = @intCast(height + 2);
        const chrome = buffer.chromeFor(x, y, width + 2, height + 2);
        const pb = chrome.create(pw, ph) catch return;
        const cv = pb.canvas();
        const theme = &b.ui.server.theme;
        const bg = theme.title_textures[0].normal;
        const all: wings.Rect = .{ .w = @intCast(pw), .h = @intCast(ph) };
        cv.fill(all, .{ .r = bg.red, .g = bg.green, .b = bg.blue });
        cv.outline(all, wings.black);
        if (short) |s| {
            const fg = theme.title_colors[0].rgb8();
            const col: wings.Rgb = .{ .r = fg.red, .g = fg.green, .b = fg.blue };
            var ly: i32 = 1 + minipreview_border;
            var it = std.mem.splitScalar(u8, s, '\n');
            while (it.next()) |l| {
                wings.drawString(cv, f, col, 1 + minipreview_border, ly, l);
                ly += fh;
            }
        }
        // The preview, made at the device size of its square.
        const n = size - minipreview_border * 2;
        const at = 1 + minipreview_border;
        cv.within(.{ .x = 1, .y = 1, .w = @intCast(pw - 2), .h = @intCast(ph - 2) }).image(preview, .{ .x = at, .y = at + title_h, .w = n, .h = n });
        b.map(chrome, pb, x, y);
    }

    /// showText (shaped): the balloon for an object at (x, y), h high and
    /// w wide.
    pub fn show(b: *Balloon, x: i32, y: i32, h: i32, w: i32, text: []const u8) void {
        b.showWith(b.ui.info_font, 1, x, y, h, w, text);
    }

    /// showText (shaped) of a balloon kept on its object's head,
    /// whose window has a border `bw` pixels wide outside its shape.
    /// The text is centred in the balloon, which is at least 16 high.
    fn showWith(b: *Balloon, f: *font.WMFont, bw: i32, x: i32, y: i32, h: i32, w: i32, text: []const u8) void {
        const heads = b.ui.server.heads();
        const head = heads.rectFor(heads.forRect(.{ .x = x, .y = y, .w = w, .h = h }));
        const fh: i32 = @intCast(f.height);
        // countLines and getMaxStringWidth.
        const lines = countLines(text);
        var maxw: i32 = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| maxw = @max(maxw, wings.textWidth(f, l));
        var width = maxw + 16;
        var height = lines * fh + 4;
        if (height < 16) height = 16;
        if (width < height) width = height;
        var side: u8 = 0;
        var bx: i32 = undefined;
        if (x + width > head.x + head.w) {
            side = RIGHT;
            bx = x - width + @divTrunc(w, 2);
        } else {
            bx = x + @divTrunc(w, 2);
        }
        bx = std.math.clamp(bx, head.x, head.x + @max(0, head.w - width - 2 * bw));
        var by: i32 = undefined;
        var ty: i32 = undefined;
        if (y - (height + SPACE) < head.y) {
            by = y + h - 1;
            ty = SPACE;
        } else {
            side |= BOTTOM;
            by = y - (height + SPACE);
            ty = 0;
        }
        // width by height + SPACE: the box and its tail.
        const pw: u32 = @intCast(width);
        const ph: u32 = @intCast(height + SPACE);
        const chrome = buffer.chromeFor(bx + bw, by + bw, width, height + SPACE);
        const pb = chrome.createAlpha(pw, ph) catch return;
        const cv = pb.canvas();
        drawBalloon(cv, 0, if (side & BOTTOM != 0) 0 else SPACE, width, height, side);
        // drawMultiLineString at (8, ty + 2), W_PaintText centred.
        var ly = ty + @divTrunc(height - lines * fh, 2);
        var it2 = std.mem.splitScalar(u8, text, '\n');
        while (it2.next()) |l| {
            wings.drawString(cv, f, wings.black, 8, ly, l);
            ly += fh;
        }
        // The window's border lies outside the shape.
        b.map(chrome, pb, bx + bw, by + bw);
    }
};

/// WINGs' balloon (wballoon.c), for the widgets of a panel that have
/// balloon text (WMSetBalloonTextForView): shown after the pointer stays
/// on a widget for 500 ms, and at once on another widget within 150 ms of
/// one being shown.
pub const HelpBalloon = struct {
    balloon: Balloon,
    enabled: bool = false,
    /// forWindow: the widget the balloon is for.
    for_id: ?*const anyopaque = null,
    /// What the pointer is in now (a widget or a panel), entered or not.
    hovered: ?*const anyopaque = null,
    rect: wings.Rect = .{},
    text: []const u8 = "",
    timer: ?*c.struct_wl_event_source = null,
    no_delay_timer: ?*c.struct_wl_event_source = null,
    no_delay: bool = false,

    /// DEFAULT_DELAY and NO_DELAY_DELAY.
    const delay = 500;
    const no_delay_delay = 150;

    pub fn deinit(h: *HelpBalloon) void {
        if (h.timer) |t| _ = c.wl_event_source_remove(t);
        if (h.no_delay_timer) |t| _ = c.wl_event_source_remove(t);
        h.balloon.deinit();
    }

    /// WMSetBalloonEnabled.
    pub fn setEnabled(h: *HelpBalloon, on: bool) void {
        h.enabled = on;
        h.balloon.unmap();
    }

    /// The pointer is in `id` (null: none of the panels), a widget at
    /// `rect` on the screen with balloon text `text`: the crossing's
    /// LeaveNotify and EnterNotify.
    pub fn crossed(h: *HelpBalloon, id: ?*const anyopaque, rect: wings.Rect, text: ?[]const u8) void {
        if (id == h.hovered) return;
        if (h.hovered) |old| h.leave(old);
        h.hovered = id;
        if (id != null) h.enter(id.?, rect, text);
    }

    /// W_BalloonHandleLeaveView.
    fn leave(h: *HelpBalloon, id: *const anyopaque) void {
        if (h.for_id != id) return;
        if (h.balloon.mapped) {
            h.balloon.unmap();
            h.startTimer(&h.no_delay_timer, onNoDelay, no_delay_delay);
        }
        h.stopTimer(h.timer);
        h.for_id = null;
    }

    /// W_BalloonHandleEnterView.
    fn enter(h: *HelpBalloon, id: *const anyopaque, rect: wings.Rect, text: ?[]const u8) void {
        if (!h.enabled) return;
        const t = text orelse return h.balloon.unmap();
        h.stopTimer(h.timer);
        h.stopTimer(h.no_delay_timer);
        h.for_id = id;
        h.rect = rect;
        h.text = t;
        if (h.no_delay) return h.showBalloon();
        h.startTimer(&h.timer, onTimer, delay);
    }

    /// Forgets the widgets of a panel that closes.
    pub fn reset(h: *HelpBalloon) void {
        h.stopTimer(h.timer);
        h.balloon.unmap();
        h.for_id = null;
        h.hovered = null;
    }

    fn startTimer(h: *HelpBalloon, slot: *?*c.struct_wl_event_source, cb: c.wl_event_loop_timer_func_t, ms: i32) void {
        if (slot.* == null) slot.* = c.wl_event_loop_add_timer(h.balloon.ui.server.loop, cb, h);
        if (slot.*) |t| _ = c.wl_event_source_timer_update(t, ms);
    }

    fn stopTimer(_: *HelpBalloon, t: ?*c.struct_wl_event_source) void {
        if (t) |x| _ = c.wl_event_source_timer_update(x, 0);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const h: *HelpBalloon = @ptrCast(@alignCast(data));
        if (h.for_id != null) h.showBalloon();
        return 0;
    }

    fn onNoDelay(data: ?*anyopaque) callconv(.c) c_int {
        const h: *HelpBalloon = @ptrCast(@alignCast(data));
        h.no_delay = false;
        return 0;
    }

    /// showBalloon: the screen's normal font, kept on the widget's head,
    /// in a window without a border.
    fn showBalloon(h: *HelpBalloon) void {
        const ui = h.balloon.ui;
        const r = h.rect;
        h.balloon.showWith(ui.fonts.normal, 0, r.x, r.y, r.h, r.w, h.text);
        h.no_delay = true;
    }
};
