//! Balloons (balloon.c with SHAPED_BALLOON): the shaped help balloon that
//! shows a window's whole title when its titlebar shortened it, and any
//! text other areas ask for (appicons, miniwindows, the Clip).

const std = @import("std");
const c = @import("c");
const font = @import("../render/font.zig");
const PixelBuffer = @import("../render/buffer.zig").PixelBuffer;
const frame_mod = @import("../frame.zig");
const View = @import("../view.zig").View;
const wings = @import("wings.zig");
const Ui = @import("ui.zig").Ui;

const gpa = std.heap.c_allocator;

/// BALLOON_DELAY.
pub const delay_ms = 1000;
const SPACE = 12;
const BOTTOM = 1;
const RIGHT = 2;

/// A 1-bit mask and a pixmap of the same size, as drawBalloon draws them.
const Surface = struct {
    w: i32,
    h: i32,
    mask: []bool,
    pix: []wings.Rgb,

    fn init(w: i32, h: i32) !Surface {
        const n: usize = @intCast(w * h);
        const mask = try gpa.alloc(bool, n);
        @memset(mask, false);
        const pix = try gpa.alloc(wings.Rgb, n);
        @memset(pix, wings.black);
        return .{ .w = w, .h = h, .mask = mask, .pix = pix };
    }

    fn deinit(s: *Surface) void {
        gpa.free(s.mask);
        gpa.free(s.pix);
    }

    fn setMask(s: *Surface, x: i32, y: i32) void {
        if (x < 0 or y < 0 or x >= s.w or y >= s.h) return;
        s.mask[@intCast(y * s.w + x)] = true;
    }

    fn setPix(s: *Surface, x: i32, y: i32, col: wings.Rgb) void {
        if (x < 0 or y < 0 or x >= s.w or y >= s.h) return;
        s.pix[@intCast(y * s.w + x)] = col;
    }

    fn plot(s: *Surface, which: Which, x: i32, y: i32, col: wings.Rgb) void {
        if (which == .mask) s.setMask(x, y) else s.setPix(x, y, col);
    }
};

const Which = enum { mask, pix };

/// XFillRectangle.
fn fillRect(s: *Surface, which: Which, x: i32, y: i32, w: i32, h: i32, col: wings.Rgb) void {
    var py = y;
    while (py < y + h) : (py += 1) {
        var px = x;
        while (px < x + w) : (px += 1) s.plot(which, px, py, col);
    }
}

/// XFillArc of one quadrant of the w x h ellipse at (x, y): the pixels
/// whose centres are inside the ellipse and the quadrant. `quadrant` is
/// the start angle over 90 (0 upper right, 1 upper left, 2 lower left,
/// 3 lower right).
fn fillQuarter(s: *Surface, which: Which, x: i32, y: i32, w: i32, h: i32, quadrant: u2, col: wings.Rgb) void {
    if (w <= 0 or h <= 0) return;
    const a = @as(f64, @floatFromInt(w)) / 2.0;
    const b = @as(f64, @floatFromInt(h)) / 2.0;
    const cx = @as(f64, @floatFromInt(x)) + a;
    const cy = @as(f64, @floatFromInt(y)) + b;
    var py = y;
    while (py < y + h) : (py += 1) {
        var px = x;
        while (px < x + w) : (px += 1) {
            const dx = @as(f64, @floatFromInt(px)) + 0.5 - cx;
            const dy = @as(f64, @floatFromInt(py)) + 0.5 - cy;
            if ((dx * dx) / (a * a) + (dy * dy) / (b * b) > 1.0) continue;
            const in = switch (quadrant) {
                0 => dx >= 0 and dy <= 0,
                1 => dx <= 0 and dy <= 0,
                2 => dx <= 0 and dy >= 0,
                3 => dx >= 0 and dy >= 0,
            };
            if (in) s.plot(which, px, py, col);
        }
    }
}

const Pt = struct { x: i32, y: i32 };

/// XFillPolygon of a triangle: pixels whose centres are inside, with the
/// left and top edges included.
fn fillTriangle(s: *Surface, which: Which, pt: [3]Pt, col: wings.Rgb) void {
    var minx = pt[0].x;
    var maxx = pt[0].x;
    var miny = pt[0].y;
    var maxy = pt[0].y;
    for (pt[1..]) |p| {
        minx = @min(minx, p.x);
        maxx = @max(maxx, p.x);
        miny = @min(miny, p.y);
        maxy = @max(maxy, p.y);
    }
    const edge = struct {
        fn f(a: Pt, b: Pt, px: f64, py: f64) f64 {
            return (@as(f64, @floatFromInt(b.x - a.x))) * (py - @as(f64, @floatFromInt(a.y))) -
                (@as(f64, @floatFromInt(b.y - a.y))) * (px - @as(f64, @floatFromInt(a.x)));
        }
    }.f;
    var py = miny;
    while (py < maxy) : (py += 1) {
        var px = minx;
        while (px < maxx) : (px += 1) {
            const fx = @as(f64, @floatFromInt(px)) + 0.5;
            const fy = @as(f64, @floatFromInt(py)) + 0.5;
            const e0 = edge(pt[0], pt[1], fx, fy);
            const e1 = edge(pt[1], pt[2], fx, fy);
            const e2 = edge(pt[2], pt[0], fx, fy);
            if ((e0 >= 0 and e1 >= 0 and e2 >= 0) or (e0 <= 0 and e1 <= 0 and e2 <= 0)) s.plot(which, px, py, col);
        }
    }
}

/// A zero-width XDrawLine (Bresenham, both end points).
fn drawLine(s: *Surface, a: Pt, b: Pt, col: wings.Rgb) void {
    var x0 = a.x;
    var y0 = a.y;
    const dx: i32 = @intCast(@abs(b.x - a.x));
    const dy: i32 = -@as(i32, @intCast(@abs(b.y - a.y)));
    const sx: i32 = if (a.x < b.x) 1 else -1;
    const sy: i32 = if (a.y < b.y) 1 else -1;
    var err = dx + dy;
    while (true) {
        s.setPix(x0, y0, col);
        if (x0 == b.x and y0 == b.y) break;
        const e2 = 2 * err;
        if (e2 >= dy) {
            err += dy;
            x0 += sx;
        }
        if (e2 <= dx) {
            err += dx;
            y0 += sy;
        }
    }
}

/// drawBalloon.
fn drawBalloon(s: *Surface, x: i32, y: i32, w: i32, h: i32, side: u8) void {
    const rad = @divTrunc(h * 3, 10);
    const white = wings.white;
    // outline
    fillQuarter(s, .mask, x, y, rad, rad, 1, white);
    fillQuarter(s, .mask, x, y + h - 1 - rad, rad, rad, 2, white);
    fillQuarter(s, .mask, x + w - 1 - rad, y, rad, rad, 0, white);
    fillQuarter(s, .mask, x + w - 1 - rad, y + h - 1 - rad, rad, rad, 3, white);
    fillRect(s, .mask, x, y + @divTrunc(rad, 2), w, h - rad, white);
    fillRect(s, .mask, x + @divTrunc(rad, 2), y, w - rad, h, white);
    // interior
    fillQuarter(s, .pix, x + 1, y + 1, rad, rad, 1, white);
    fillQuarter(s, .pix, x + 1, y + h - 2 - rad, rad, rad, 2, white);
    fillQuarter(s, .pix, x + w - 2 - rad, y + 1, rad, rad, 0, white);
    fillQuarter(s, .pix, x + w - 2 - rad, y + h - 2 - rad, rad, rad, 3, white);
    fillRect(s, .pix, x + 1, y + 1 + @divTrunc(rad, 2), w - 2, h - 2 - rad, white);
    fillRect(s, .pix, x + 1 + @divTrunc(rad, 2), y + 1, w - 2 - rad, h - 2, white);

    var pt: [3]Pt = undefined;
    var ipt: [3]Pt = undefined;
    if (side & BOTTOM != 0) {
        pt[0].y = y + h - 1;
        pt[1].y = y + h - 1 + SPACE;
        pt[2].y = y + h - 1;
        for (0..3) |i| ipt[i].y = pt[i].y - 1;
    } else {
        pt[0].y = y;
        pt[1].y = y - SPACE;
        pt[2].y = y;
        for (0..3) |i| ipt[i].y = pt[i].y + 1;
    }
    const w1 = @max(h, 21);
    const d16 = struct {
        fn f(v: i32) i32 {
            return @divTrunc(v, 16);
        }
    }.f;
    if (side & RIGHT != 0) {
        pt[0].x = x + w - w1 + d16(2 * w1);
        pt[1].x = x + w - w1 + d16(11 * w1);
        pt[2].x = x + w - w1 + d16(7 * w1);
        ipt[0].x = x + 1 + w - w1 + d16(2 * (w1 - 1));
        ipt[1].x = x + 1 + w - w1 + d16(11 * (w1 - 1));
        ipt[2].x = x + 1 + w - w1 + d16(7 * (w1 - 1));
    } else {
        pt[0].x = x + w1 - d16(2 * w1);
        pt[1].x = x + w1 - d16(11 * w1);
        pt[2].x = x + w1 - d16(7 * w1);
        ipt[0].x = x - 1 + w1 - d16(2 * (w1 - 1));
        ipt[1].x = x - 1 + w1 - d16(11 * (w1 - 1));
        ipt[2].x = x - 1 + w1 - d16(7 * (w1 - 1));
    }
    fillTriangle(s, .mask, pt, white);
    fillTriangle(s, .pix, ipt, white);
    // fix outline
    drawLine(s, pt[0], pt[1], wings.black);
    drawLine(s, pt[1], pt[2], wings.black);
    if (side & RIGHT != 0) {
        pt[0].x += 1;
        pt[2].x -= 1;
    } else {
        pt[0].x -= 1;
        pt[2].x += 1;
    }
    drawLine(s, pt[0], pt[1], wings.black);
    drawLine(s, pt[1], pt[2], wings.black);
}

pub const Balloon = struct {
    ui: *Ui,
    node: ?*c.struct_wlr_scene_buffer = null,
    timer: ?*c.struct_wl_event_source = null,
    /// What the pointer is over (WObjDescriptor), compared by address.
    object: ?*const anyopaque = null,
    text: ?[]u8 = null,
    /// The object's geometry for showText.
    ox: i32 = 0,
    oy: i32 = 0,
    ow: i32 = 0,
    oh: i32 = 0,
    mapped: bool = false,

    pub fn deinit(b: *Balloon) void {
        if (b.timer) |t| _ = c.wl_event_source_remove(t);
        if (b.node) |n| c.wlr_scene_node_destroy(&n.node);
        if (b.text) |t| gpa.free(t);
    }

    /// wBalloonEnteredObject for a point over `tag` (null: the root or
    /// something without balloons).
    pub fn entered(b: *Balloon, tag: ?*frame_mod.NodeTag) void {
        const obj: ?*const anyopaque = tag;
        if (obj == b.object) return;
        b.object = obj;
        b.cancelTimer();
        if (b.text) |t| gpa.free(t);
        b.text = null;
        const t = tag orelse return b.hide();
        if (!b.ui.prefs.window_balloon) return b.hide();
        // frameBalloon: only the titlebar of a client window's frame.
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

    /// Shows `text` for an object at (x, y) of size w x h after the delay,
    /// as the appicon and miniwindow balloons do. Other areas call this.
    pub fn enterObject(b: *Balloon, object: *const anyopaque, x: i32, y: i32, w: i32, h: i32, text: []const u8) void {
        if (object == b.object) return;
        b.object = object;
        b.cancelTimer();
        if (b.text) |t| gpa.free(t);
        b.text = gpa.dupe(u8, text) catch return;
        b.ox = x;
        b.oy = y;
        b.ow = w;
        b.oh = h;
        b.startTimer();
    }

    fn cancelTimer(b: *Balloon) void {
        if (b.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    }

    fn startTimer(b: *Balloon) void {
        if (b.timer == null) b.timer = c.wl_event_loop_add_timer(b.ui.server.loop, onTimer, b);
        if (b.timer) |t| _ = c.wl_event_source_timer_update(t, delay_ms);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const b: *Balloon = @ptrCast(@alignCast(data));
        if (b.text) |t| b.show(b.ox, b.oy, b.oh, b.ow, t);
        return 0;
    }

    /// wBalloonHide.
    pub fn hide(b: *Balloon) void {
        b.cancelTimer();
        if (b.node) |n| c.wlr_scene_node_set_enabled(&n.node, false);
        b.mapped = false;
    }

    /// showText (shaped): the balloon for an object at (x, y), h high and
    /// w wide.
    pub fn show(b: *Balloon, x: i32, y: i32, h: i32, w: i32, text: []const u8) void {
        const f = b.ui.info_font;
        const fh: i32 = @intCast(f.height);
        // countLines and getMaxStringWidth.
        var lines: i32 = 1;
        for (text, 0..) |ch, i| {
            if (ch == '\n' and i + 1 < text.len) lines += 1;
        }
        var maxw: i32 = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| maxw = @max(maxw, wings.textWidth(f, l));
        var width = maxw + 16;
        var height = lines * fh + 4;
        if (height < 16) height = 16;
        if (width < height) width = height;
        const area = b.ui.server.usableArea();
        const scr_w = area.x2;
        var side: u8 = 0;
        var bx: i32 = undefined;
        if (x + width > scr_w) {
            side = RIGHT;
            bx = x - width + @divTrunc(w, 2);
            if (bx < 0) bx = 0;
        } else {
            bx = x + @divTrunc(w, 2);
        }
        if (bx + width > scr_w) bx = scr_w - width;
        var by: i32 = undefined;
        var ty: i32 = undefined;
        if (y - (height + SPACE) < 0) {
            by = y + h - 1;
            ty = SPACE;
        } else {
            side |= BOTTOM;
            by = y - (height + SPACE);
            ty = 0;
        }
        // makePixmap: width + SPACE by height + SPACE, shown width by
        // height + SPACE.
        var s = Surface.init(width + SPACE, height + SPACE) catch return;
        defer s.deinit();
        drawBalloon(&s, 0, if (side & BOTTOM != 0) 0 else SPACE, width, height, side);

        const pw: u32 = @intCast(width);
        const ph: u32 = @intCast(height + SPACE);
        const pb = PixelBuffer.create(pw, ph) catch return;
        pb.format = c.DRM_FORMAT_ABGR8888;
        const cv = pb.canvas();
        for (0..ph) |yy| for (0..pw) |xx| {
            const p = s.pix[yy * @as(usize, @intCast(s.w)) + xx];
            cv.pixels[(yy * pw + xx) * 4 ..][0..4].* = .{ p.r, p.g, p.b, 0xff };
        };
        // drawMultiLineString at (8, ty + 2).
        var ly = ty + 2;
        var it2 = std.mem.splitScalar(u8, text, '\n');
        while (it2.next()) |l| {
            wings.drawString(cv, f, wings.black, 8, ly, l);
            ly += fh;
        }
        for (0..ph) |yy| for (0..pw) |xx| {
            if (!s.mask[yy * @as(usize, @intCast(s.w)) + xx]) cv.pixels[(yy * pw + xx) * 4 ..][0..4].* = .{ 0, 0, 0, 0 };
        };
        if (b.node == null) b.node = c.wlr_scene_buffer_create(b.ui.server.level(.popup), null);
        const n = b.node orelse {
            pb.drop();
            return;
        };
        c.wlr_scene_buffer_set_buffer(n, &pb.base);
        pb.drop();
        // The window's 1-pixel border lies outside the shape.
        c.wlr_scene_node_set_position(&n.node, bx + 1, by + 1);
        c.wlr_scene_node_raise_to_top(&n.node);
        c.wlr_scene_node_set_enabled(&n.node, true);
        b.mapped = true;
    }
};
