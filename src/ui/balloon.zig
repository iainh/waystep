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
const raster = @import("../render/raster.zig");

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

/// XFillArc of one quadrant (90 degrees from `quadrant` * 90) of the w x h
/// ellipse at (x, y), in the default ArcPieSlice mode: miFillArcSliceI
/// with miFillArcSetup and miFillArcSliceSetup for axis-aligned angles.
fn fillQuarter(s: *Surface, which: Which, x: i32, y: i32, w: i32, h: i32, quadrant: u2, col: wings.Rgb) void {
    // miFillArcEmpty
    if (w <= 0 or h <= 0 or (w == 1 and h & 1 != 0)) return;
    // miFillArcSetup
    var iy: i32 = h >> 1;
    const dy: i32 = h & 1;
    const yorg = y + iy;
    var dx: i32 = w & 1;
    const xorg = x + (w >> 1) + dx;
    dx = 1 - dx;
    var ym: i32 = undefined;
    var xm: i32 = undefined;
    var yk: i32 = undefined;
    var xk: i32 = undefined;
    var e: i32 = undefined;
    if (w == h) {
        ym = 8;
        xm = 8;
        yk = iy << 3;
        if (dx == 0) {
            xk = 0;
            e = -1;
        } else {
            iy += 1;
            yk += 4;
            xk = -4;
            e = -(iy << 3);
        }
    } else {
        ym = (w * w) << 3;
        xm = (h * h) << 3;
        yk = iy * ym;
        if (dy == 0) yk -= ym >> 1;
        if (dx == 0) {
            xk = 0;
            e = -(xm >> 3);
        } else {
            iy += 1;
            yk += ym;
            xk = -(xm >> 1);
            e = xk - yk;
        }
    }
    // miFillArcSliceSetup, ArcPieSlice, for angle1 = quadrant * 90 and
    // angle2 = angle1 + 90.
    const a1: u32 = quadrant;
    const a2: u32 = (a1 + 1) % 4;
    var min_top_y: i32 = 0;
    const max_top_y: i32 = h >> 1;
    var min_bot_y: i32 = 1 - (h & 1);
    const max_bot_y: i32 = max_top_y - 1;
    const edge1_top = a1 < 2;
    const edge2_top = a2 <= 2;
    if (a2 == 0 or a1 == 2) {
        const top = if (a2 != 0) edge2_top else edge1_top;
        min_top_y = if (top) min_bot_y else h;
        min_bot_y = 0;
    } else if (a1 == 0 or a2 == 2) {
        min_top_y = min_bot_y;
        const top = if (a1 != 0) edge1_top else edge2_top;
        min_bot_y = if (top) h else 0;
    }
    const e1x = pieEdge(x, w, a1, !edge1_top);
    const e2x = pieEdge(x, w, a2, edge2_top);

    var ix: i32 = 0;
    while (iy > 0) {
        // MIFILLARCSTEP
        e += yk;
        while (e >= 0) {
            ix += 1;
            xk -= xm;
            e += xk;
        }
        iy -= 1;
        yk -= ym;
        var slw = (ix << 1) + dx;
        if (e == xk and slw > 1) slw -= 1;
        if (iy >= min_top_y and iy <= max_top_y) {
            var xl = xorg - ix;
            var xr = xl + slw - 1;
            if (edge1_top and e1x < xr) xr = e1x;
            if (edge2_top and e2x > xl) xl = e2x;
            fillSpan(s, which, xl, xr, yorg - iy, col);
        }
        if (iy >= min_bot_y and iy <= max_bot_y) {
            var xl = xorg - ix;
            var xr = xl + slw - 1;
            if (!edge1_top and e1x > xl) xl = e1x;
            if (!edge2_top and e2x < xr) xr = e2x;
            fillSpan(s, which, xl, xr, yorg + iy + dy, col);
        }
    }
}

/// miGetPieEdge for an angle on an axis (0 east, 1 north, 2 west, 3
/// south): the x the edge clips spans at.
fn pieEdge(x: i32, w: i32, angle: u32, left: bool) i32 {
    if (angle % 2 == 0) return if (left) -65536 else 65536;
    var ex = x + (w >> 1);
    if (left and w & 1 != 0) {
        ex += 1;
    } else if (!left and w & 1 == 0) ex -= 1;
    return ex;
}

fn fillSpan(s: *Surface, which: Which, xl: i32, xr: i32, y: i32, col: wings.Rgb) void {
    var px = xl;
    while (px <= xr) : (px += 1) s.plot(which, px, y, col);
}

const Pt = struct { x: i32, y: i32 };

/// BRESINITPGON and BRESINCRPGON: one edge of miFillConvexPoly.
const PolyEdge = struct {
    x: i32 = 0,
    d: i32 = 0,
    m: i32 = 0,
    m1: i32 = 0,
    incr1: i32 = 0,
    incr2: i32 = 0,

    fn init(e: *PolyEdge, dy: i32, x1: i32, x2: i32) void {
        if (dy == 0) return;
        e.x = x1;
        const dx = x2 - x1;
        e.m = @divTrunc(dx, dy);
        if (dx < 0) {
            e.m1 = e.m - 1;
            e.incr1 = -2 * dx + 2 * dy * e.m1;
            e.incr2 = -2 * dx + 2 * dy * e.m;
            e.d = 2 * e.m * dy - 2 * dx - 2 * dy;
        } else {
            e.m1 = e.m + 1;
            e.incr1 = 2 * dx - 2 * dy * e.m1;
            e.incr2 = 2 * dx - 2 * dy * e.m;
            e.d = -2 * e.m * dy + 2 * dx;
        }
    }

    fn step(e: *PolyEdge) void {
        const take = if (e.m1 > 0) e.d > 0 else e.d >= 0;
        if (take) {
            e.x += e.m1;
            e.d += e.incr1;
        } else {
            e.x += e.m;
            e.d += e.incr2;
        }
    }
};

/// XFillPolygon with Convex: miFillConvexPoly.
fn fillTriangle(s: *Surface, which: Which, pt: [3]Pt, col: wings.Rgb) void {
    const count = pt.len;
    var imin: usize = 0;
    var ymax = pt[0].y;
    for (pt, 0..) |p, i| {
        if (p.y < pt[imin].y) imin = i;
        if (p.y > ymax) ymax = p.y;
    }
    var nextleft = imin;
    var nextright = imin;
    var y = pt[imin].y;
    var l: PolyEdge = .{};
    var r: PolyEdge = .{};
    while (true) {
        if (pt[nextleft].y == y) {
            const left = nextleft;
            nextleft = (nextleft + 1) % count;
            l.init(pt[nextleft].y - pt[left].y, pt[left].x, pt[nextleft].x);
        }
        if (pt[nextright].y == y) {
            const right = nextright;
            nextright = if (nextright == 0) count - 1 else nextright - 1;
            r.init(pt[nextright].y - pt[right].y, pt[right].x, pt[nextright].x);
        }
        var i = @min(pt[nextleft].y, pt[nextright].y) - y;
        if (i < 0) return;
        while (i > 0) : (i -= 1) {
            if (l.x < r.x) fillSpan(s, which, l.x, r.x - 1, y, col) else fillSpan(s, which, r.x, l.x - 1, y, col);
            y += 1;
            l.step();
            r.step();
        }
        if (y == ymax) break;
    }
}

/// DEFAULTZEROLINEBIAS: the octants (OCTANT2 | OCTANT3 | OCTANT4 |
/// OCTANT5) whose ties go to the minor axis later.
const zero_line_bias: u32 = (1 << 3) | (1 << 7) | (1 << 6) | (1 << 4);

/// A zero-width line as fbSegment draws it, with the last point only when
/// `last`.
fn drawSegment(s: *Surface, a: Pt, b: Pt, last: bool, col: wings.Rgb) void {
    var octant: u5 = 0;
    var adx = b.x - a.x;
    var ady = b.y - a.y;
    var sx: i32 = 1;
    var sy: i32 = 1;
    if (adx < 0) {
        adx = -adx;
        sx = -1;
        octant |= 4;
    }
    if (ady < 0) {
        ady = -ady;
        sy = -1;
        octant |= 2;
    }
    const xmajor = adx > ady;
    const major = if (xmajor) adx else ady;
    const minor = if (xmajor) ady else adx;
    if (!xmajor) octant |= 1;
    const e1 = minor << 1;
    const e2 = e1 - (major << 1);
    var e = e1 - major;
    e -= @intCast((zero_line_bias >> octant) & 1);
    const e3 = e2 - e1;
    e -= e1;
    var len = major;
    if (last) len += 1;
    var x = a.x;
    var y = a.y;
    while (len > 0) : (len -= 1) {
        s.setPix(x, y, col);
        if (xmajor) x += sx else y += sy;
        e += e1;
        if (e >= 0) {
            e += e3;
            if (xmajor) y += sy else x += sx;
        }
    }
}

/// XDrawLines of three points with CapButt.
fn drawLines(s: *Surface, pt: [3]Pt, col: wings.Rgb) void {
    drawSegment(s, pt[0], pt[1], false, col);
    drawSegment(s, pt[1], pt[2], true, col);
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
    drawLines(s, pt, wings.black);
    if (side & RIGHT != 0) {
        pt[0].x += 1;
        pt[2].x -= 1;
    } else {
        pt[0].x -= 1;
        pt[2].x += 1;
    }
    drawLines(s, pt, wings.black);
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
    node: ?*c.struct_wlr_scene_buffer = null,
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
        if (b.node) |n| c.wlr_scene_node_destroy(&n.node);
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
        if (b.node) |n| c.wlr_scene_node_set_enabled(&n.node, false);
        b.mapped = false;
    }

    /// wBalloonHide.
    pub fn hide(b: *Balloon) void {
        if (b.mapped) b.unmap() else if (b.pending) b.cancelTimer();
        b.prev_kind = .none;
    }

    /// Puts a drawn balloon on the screen at (x, y).
    fn map(b: *Balloon, pb: *PixelBuffer, x: i32, y: i32) void {
        if (b.node == null) b.node = c.wlr_scene_buffer_create(b.ui.server.level(.popup), null);
        const n = b.node orelse {
            pb.drop();
            return;
        };
        c.wlr_scene_buffer_set_buffer(n, &pb.base);
        pb.drop();
        c.wlr_scene_node_set_position(&n.node, x, y);
        c.wlr_scene_node_raise_to_top(&n.node);
        c.wlr_scene_node_set_enabled(&n.node, true);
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
            short = frame_mod.shrinkString(f, title, width - minipreview_border * 2) catch null;
            if (short) |s| title_h = countLines(s) * fh + 4;
            height += title_h;
        }
        const scr_w = b.ui.server.icons.scr_width;
        var x = x_;
        var y = y_;
        if (x < 0) {
            x = 0;
        } else if (x + width > scr_w - 1) x = scr_w - width - 1;
        if (y - height - 2 < 0) {
            y += @intCast(b.ui.server.theme.icon_size);
            if (y < 0) y = 0;
        } else y -= height + 2;
        if (width <= 0 or height <= 0) return;

        // The window's 1-pixel border (border_pixel 0) around its contents.
        const pw: u32 = @intCast(width + 2);
        const ph: u32 = @intCast(height + 2);
        const pb = PixelBuffer.create(pw, ph) catch return;
        const cv = pb.canvas();
        @memset(cv.pixels[0 .. pw * ph * 4], 0);
        const theme = &b.ui.server.theme;
        const bg = theme.title_textures[0].normal;
        for (1..ph - 1) |yy| for (1..pw - 1) |xx| {
            cv.pixels[(yy * pw + xx) * 4 ..][0..4].* = .{ bg.red, bg.green, bg.blue, 0xff };
        };
        for (0..ph) |yy| for (0..pw) |xx| {
            if (yy == 0 or xx == 0 or yy == ph - 1 or xx == pw - 1) cv.pixels[(yy * pw + xx) * 4 ..][0..4].* = .{ 0, 0, 0, 0xff };
        };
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
        // XCopyArea of MiniPreviewSize - 1 - 2 * MINIPREVIEW_BORDER square.
        const n: i32 = @min(size - 1 - minipreview_border * 2, @as(i32, @intCast(@min(preview.width, preview.height))));
        const ch: usize = if (preview.format == .rgba) 4 else 3;
        var py: i32 = 0;
        while (py < n) : (py += 1) {
            const dy = 1 + minipreview_border + title_h + py;
            if (dy >= ph - 1) break;
            var px: i32 = 0;
            while (px < n) : (px += 1) {
                const dx = 1 + minipreview_border + px;
                if (dx >= pw - 1) break;
                const si = (@as(usize, @intCast(py)) * preview.width + @as(usize, @intCast(px))) * ch;
                const p = preview.data[si..][0..3];
                cv.pixels[(@as(usize, @intCast(dy)) * pw + @as(usize, @intCast(dx))) * 4 ..][0..4].* = .{ p[0], p[1], p[2], 0xff };
            }
        }
        b.map(pb, x, y);
    }

    /// showText (shaped): the balloon for an object at (x, y), h high and
    /// w wide.
    pub fn show(b: *Balloon, x: i32, y: i32, h: i32, w: i32, text: []const u8) void {
        b.showWith(b.ui.info_font, b.ui.server.usableArea().x2, 1, x, y, h, w, text);
    }

    /// showText (shaped) of a balloon of `font`, kept within `scr_w`,
    /// whose window has a border `bw` pixels wide outside its shape.
    /// The text is centred in the balloon, which is at least 16 high.
    fn showWith(b: *Balloon, f: *font.WMFont, scr_w: i32, bw: i32, x: i32, y: i32, h: i32, w: i32, text: []const u8) void {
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
        // drawMultiLineString at (8, ty + 2), W_PaintText centred.
        var ly = ty + @divTrunc(height - lines * fh, 2);
        var it2 = std.mem.splitScalar(u8, text, '\n');
        while (it2.next()) |l| {
            wings.drawString(cv, f, wings.black, 8, ly, l);
            ly += fh;
        }
        for (0..ph) |yy| for (0..pw) |xx| {
            if (!s.mask[yy * @as(usize, @intCast(s.w)) + xx]) cv.pixels[(yy * pw + xx) * 4 ..][0..4].* = .{ 0, 0, 0, 0 };
        };
        // The window's border lies outside the shape.
        b.map(pb, bx + bw, by + bw);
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

    /// showBalloon: the screen's normal font, kept on the whole screen,
    /// in a window without a border.
    fn showBalloon(h: *HelpBalloon) void {
        const ui = h.balloon.ui;
        const r = h.rect;
        h.balloon.showWith(ui.scr.normal_font, ui.server.icons.scr_width, 0, r.x, r.y, r.h, r.w, h.text);
        h.no_delay = true;
    }
};
