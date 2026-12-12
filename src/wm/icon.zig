//! What an icon window shows (icon.c, appicon.c): the tile with the icon
//! image, the miniwindow title, and the application icon decorations
//! (the Dock's three dots, the hidden-application dot, the omnipresent
//! corner and the launching stipple). Paints into a canvas; the
//! compositor shows the canvas on a scene buffer.

const std = @import("std");
const raster = @import("../render/raster.zig");
const font = @import("../render/font.zig");
const texture = @import("texture.zig");
const theme_mod = @import("theme.zig");
const Allocator = std.mem.Allocator;

/// TILE_NORMAL, TILE_CLIP and TILE_DRAWER.
pub const TileType = enum { normal, clip, drawer };

/// The screen-wide pieces every icon is drawn with (WScreen's icon_tile,
/// clip_tile, drawer_tile, icon_title_texture, icon_title_font and
/// icon_back_texture).
pub const Look = struct {
    gpa: Allocator,
    size: u32,
    icon_tile: *raster.Image,
    clip_tile: *raster.Image,
    drawer_tile: *raster.Image,
    title_font: *font.WMFont,
    title_color: font.Color,
    /// IconTitleBack as a solid texture: normal, light and dim colours.
    title_tex: texture.Texture,
    /// icon_back_texture->light, for shadowed (attracted) icons.
    shadow: raster.Color,

    /// `dock_on_right` picks which side the drawer tile's arrow points to.
    pub fn init(gpa: Allocator, theme: *const theme_mod.Theme, title_font: *font.WMFont, dock_on_right: bool) !Look {
        const icon_tile = try theme.renderIconTile();
        errdefer icon_tile.release();
        const clip_tile = try clipMakeTile(icon_tile);
        errdefer clip_tile.release();
        const drawer_tile = try drawerMakeTile(icon_tile, dock_on_right);
        const tc = theme.icon_title_color;
        // setIconTile: wTextureMakeSolid of the texture's colour.
        const n = theme.icon_back_texture.normal;
        const back = texture.Texture.makeSolid(.{ .red = @as(u16, n.red) << 8, .green = @as(u16, n.green) << 8, .blue = @as(u16, n.blue) << 8 });
        return .{
            .gpa = gpa,
            .size = theme.icon_size,
            .icon_tile = icon_tile,
            .clip_tile = clip_tile,
            .drawer_tile = drawer_tile,
            .title_font = title_font.retain(),
            .title_color = .{ .red = tc.red, .green = tc.green, .blue = tc.blue },
            .title_tex = texture.Texture.makeSolid(theme.icon_title_back),
            .shadow = back.light,
        };
    }

    pub fn deinit(l: *Look) void {
        l.icon_tile.release();
        l.clip_tile.release();
        l.drawer_tile.release();
        l.title_font.release();
    }

    /// swapDrawers: the drawer tile for the Dock's new side.
    pub fn setDockSide(l: *Look, on_right: bool) !void {
        const t = try drawerMakeTile(l.icon_tile, on_right);
        l.drawer_tile.release();
        l.drawer_tile = t;
    }

    pub fn tile(l: *const Look, t: TileType) *raster.Image {
        return switch (t) {
            .normal => l.icon_tile,
            .clip => l.clip_tile,
            .drawer => l.drawer_tile,
        };
    }
};

/// CLIP_BUTTON_SIZE.
pub const clip_button_size = 23;
/// ICON_BORDER in icon.c.
const icon_border = 3;

/// wClipMakeTile.
pub fn clipMakeTile(normal: *const raster.Image) !*raster.Image {
    const t = try raster.cloneImage(normal);
    const size: i32 = @intCast(normal.width);
    const pt: i32 = @divTrunc(clip_button_size * size, 64);
    const tp: i32 = size - 1 - pt;
    const as: i32 = pt - 15;
    const icon_size = 64; // ICON_SIZE in the arrow bevels
    const black = raster.Color{ .alpha = 255 };
    const dark = raster.Color{ .red = 60, .green = 60, .blue = 60, .alpha = 0 };
    const light = raster.Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };

    // top right
    raster.operateLine(t, .subtract, tp, 0, size - 2, pt - 1, dark);
    raster.drawLine(t, tp - 1, 0, size - 1, pt + 1, black);
    raster.operateLine(t, .add, tp, 2, size - 3, pt, light);
    // arrow bevel
    raster.operateLine(t, .subtract, icon_size - 7 - as, 4, icon_size - 5, 4, dark);
    raster.operateLine(t, .subtract, icon_size - 6 - as, 5, icon_size - 5, 6 + as, dark);
    raster.operateLine(t, .add, icon_size - 5, 4, icon_size - 5, 6 + as, light);
    // bottom left
    raster.operateLine(t, .add, 2, tp + 2, pt - 2, size - 3, dark);
    raster.drawLine(t, 0, tp - 1, pt + 1, size - 1, black);
    raster.operateLine(t, .subtract, 0, tp - 2, pt + 1, size - 2, light);
    // arrow bevel
    raster.operateLine(t, .subtract, 4, icon_size - 7 - as, 4, icon_size - 5, dark);
    raster.operateLine(t, .subtract, 5, icon_size - 6 - as, 6 + as, icon_size - 5, dark);
    raster.operateLine(t, .add, 4, icon_size - 5, 6 + as, icon_size - 5, light);
    return t;
}

/// wDrawerMakeTile.
pub fn drawerMakeTile(normal: *const raster.Image, dock_on_right: bool) !*raster.Image {
    const t = try raster.cloneImage(normal);
    const s = 64; // ICON_SIZE
    const dark = raster.Color{ .red = 60, .green = 60, .blue = 60, .alpha = 0 };
    const light = raster.Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };
    if (dock_on_right) {
        raster.operateLine(t, .subtract, 11, s / 2 - 7, 4, s / 2, dark);
        raster.operateLine(t, .subtract, 11, s / 2 + 7, 4, s / 2, dark);
        raster.operateLine(t, .add, 11, s / 2 - 7, 11, s / 2 + 7, light);
    } else {
        raster.operateLine(t, .subtract, s - 1 - 11, s / 2 - 7, s - 1 - 4, s / 2, dark);
        raster.operateLine(t, .add, s - 1 - 11, s / 2 + 7, s - 1 - 4, s / 2, light);
        raster.operateLine(t, .subtract, s - 1 - 11, s / 2 - 7, s - 1 - 11, s / 2 + 7, dark);
    }
    return t;
}

/// The biggest image an icon shows with EnforceIconMargin: 75% of the
/// icon size rounded down to a multiple of 4, which leaves a margin
/// around the image and room for the miniwindow title.
pub fn marginSize(icon_size: i32) i32 {
    const w: i32 = @intFromFloat(@as(f64, @floatFromInt(icon_size)) * 0.75 + 0.5);
    return (w >> 2) << 2;
}

/// The width or height, whichever is bigger, of the image's visible
/// pixels: those that are not fully transparent.
fn inkSize(icon: *const raster.Image) u32 {
    if (!icon.hasAlpha()) return @max(icon.width, icon.height);
    const px = icon.pixels();
    var x0: u32 = icon.width;
    var y0: u32 = icon.height;
    var x1: u32 = 0;
    var y1: u32 = 0;
    for (0..icon.height) |y| for (0..icon.width) |x| {
        if (px[(y * icon.width + x) * 4 + 3] == 0) continue;
        x0 = @min(x0, @as(u32, @intCast(x)));
        y0 = @min(y0, @as(u32, @intCast(y)));
        x1 = @max(x1, @as(u32, @intCast(x)) + 1);
        y1 = @max(y1, @as(u32, @intCast(y)) + 1);
    };
    if (x1 == 0) return 0;
    return @max(x1 - x0, y1 - y0);
}

/// wIconValidateIconSize. With EnforceIconMargin, which Window Maker
/// applies only to the size of _NET_WM_ICON it picks, an image whose
/// visible part is bigger than marginSize is smoothly scaled until that
/// part fits, so full-bleed cached and file icons keep the margin too,
/// and icons that bring their own transparent margin keep their size.
/// Either way an image still bigger than the icon is then scaled to fit.
pub fn validateIconSize(image: *raster.Image, max_size: u32, enforce_margin: bool) *raster.Image {
    var icon = image;
    if (enforce_margin) {
        const fit: u64 = @intCast(marginSize(@intCast(max_size)));
        const ink: u64 = inkSize(icon);
        if (ink > fit) {
            const w: u32 = @intCast(@max(1, icon.width * fit / ink));
            const h: u32 = @intCast(@max(1, icon.height * fit / ink));
            if (smoothScaleAlpha(icon, w, h)) |scaled| {
                icon.release();
                icon = scaled;
            } else |_| {}
        }
    }
    if (max_size + icon_border < icon.width or max_size + icon_border < icon.height) {
        const scaled = (if (icon.width > icon.height)
            raster.scaleImage(icon, max_size - icon_border, icon.height * (max_size - icon_border) / icon.width)
        else
            raster.scaleImage(icon, icon.width * (max_size - icon_border) / icon.height, max_size - icon_border)) catch return icon;
        icon.release();
        return scaled;
    }
    return icon;
}

/// Everything one icon window shows.
pub const Paint = struct {
    tile: TileType = .normal,
    image: ?*const raster.Image = null,
    /// Miniwindows have a title; appicons and docked icons do not.
    show_title: bool = false,
    title: ?[]const u8 = null,
    shadowed: bool = false,
    highlighted: bool = false,
    selected: bool = false,
    /// The selection rectangle's dash offset (cycleColor steps it).
    select_step: i32 = 0,
    // wAppIconPaint's extras.
    /// Docked, not running and with a command: the three dots.
    dots: bool = false,
    /// The application is hidden (HIDDENDOT): the first dot.
    hidden_dot: bool = false,
    omnipresent: bool = false,
    launching: bool = false,
};

fn put(cv: font.Canvas, x: i32, y: i32, col: raster.Color) void {
    if (x < 0 or y < 0 or x >= cv.width or y >= cv.height) return;
    const o = (@as(usize, @intCast(y)) * cv.width + @as(usize, @intCast(x))) * 4;
    cv.pixels[o..][0..4].* = .{ col.red, col.green, col.blue, 0xff };
}

/// XFillRectangle, clipped.
pub fn fillRect(cv: font.Canvas, x: i32, y: i32, w: i32, h: i32, col: raster.Color) void {
    var py = @max(y, 0);
    while (py < @min(y + h, @as(i32, @intCast(cv.height)))) : (py += 1) {
        var px = @max(x, 0);
        while (px < @min(x + w, @as(i32, @intCast(cv.width)))) : (px += 1) put(cv, px, py, col);
    }
}

/// XDrawLine for horizontal and vertical lines (both ends drawn).
fn hvLine(cv: font.Canvas, x0: i32, y0: i32, x1: i32, y1: i32, col: raster.Color) void {
    fillRect(cv, @min(x0, x1), @min(y0, y1), @as(i32, @intCast(@abs(x1 - x0))) + 1, @as(i32, @intCast(@abs(y1 - y0))) + 1, col);
}

/// icon_update_pixmap: the tile with the image, shadowed and highlighted,
/// and the title background; then wIconPaint and wAppIconPaint.
pub fn render(l: *const Look, p: Paint, cv: font.Canvas) !void {
    const size: i32 = @intCast(l.size);
    const t = try raster.cloneImage(l.tile(p.tile));
    defer t.release();
    var theight: i32 = 0;
    if (p.show_title) theight = @intCast(l.title_font.height);
    if (p.image) |img| {
        const iw: i32 = @intCast(img.width);
        const ih: i32 = @intCast(img.height);
        const w = if (iw > size) size else iw;
        const x = @divTrunc(size - w, 2);
        const sx = @divTrunc(iw - w, 2);
        const h = if (ih + theight > size) size - theight else ih;
        const y = theight + @divTrunc(size - theight - h, 2);
        const sy = @divTrunc(ih - h, 2);
        raster.combineArea(t, img, sx, sy, @intCast(w), @intCast(h), x, y);
    }
    if (p.shadowed) {
        var col = l.shadow;
        col.alpha = 150;
        raster.clearImage(t, col);
    }
    if (p.highlighted) raster.lightImage(t, .{ .red = 0, .green = 0, .blue = 0, .alpha = 160 });
    raster.toCanvas(t, cv.pixels, cv.width, cv.height, 0, 0);

    if (p.show_title) {
        // drawIconTitleBackground
        fillRect(cv, 0, 0, size, theight + 1, l.title_tex.normal);
        hvLine(cv, 0, 0, size, 0, l.title_tex.light);
        hvLine(cv, 0, 0, 0, theight + 1, l.title_tex.light);
        hvLine(cv, size - 1, 0, size - 1, theight + 1, l.title_tex.dim);
        // update_icon_title
        if (p.title) |title| {
            const shrunk = try font.shrinkString(l.gpa, l.title_font, title, size - 4);
            defer l.gpa.free(shrunk);
            const w = l.title_font.widthOfString(shrunk) catch 0;
            const x = if (w > size - 4) (size - 4) - w else @divTrunc(size - w, 2);
            l.title_font.drawString(cv, l.title_color, x, 1, shrunk) catch {};
        }
    }
    if (p.selected) drawSelection(cv, p.select_step);

    if (p.dots) drawDots(cv, size, size);
    if (p.hidden_dot) drawDots(cv, size, 7);
    if (p.omnipresent) drawCorner(cv, l.title_tex);
    if (p.launching) stipple(cv);
}

/// The icon_select_gc rectangle: LineDoubleDash with 4-pixel dashes,
/// white on black, around the edge.
pub fn drawSelection(cv: font.Canvas, step: i32) void {
    const w: i32 = @intCast(cv.width);
    const h: i32 = @intCast(cv.height);
    var d: i32 = 0;
    const Walker = struct {
        fn at(c: font.Canvas, x: i32, y: i32, dist: i32, off: i32) void {
            const phase = @mod(dist + off, 8);
            put(c, x, y, if (phase < 4) raster.Color.rgb(255, 255, 255) else raster.Color.rgb(0, 0, 0));
        }
    };
    const off = -step;
    var x: i32 = 0;
    while (x < w - 1) : (x += 1) {
        Walker.at(cv, x, 0, d, off);
        d += 1;
    }
    var y: i32 = 0;
    while (y < h - 1) : (y += 1) {
        Walker.at(cv, w - 1, y, d, off);
        d += 1;
    }
    x = w - 1;
    while (x > 0) : (x -= 1) {
        Walker.at(cv, x, h - 1, d, off);
        d += 1;
    }
    y = h - 1;
    while (y > 0) : (y -= 1) {
        Walker.at(cv, 0, y, d, off);
        d += 1;
    }
}

/// scr->dock_dots (make3Dots) copied through its mask, `width` columns
/// of it.
fn drawDots(cv: font.Canvas, size: i32, width: i32) void {
    const m = @max(@divTrunc(size, 64), 1);
    var pix: [128 * 128]raster.Color = undefined;
    const n: usize = @intCast(size);
    if (n > 128) return;
    for (pix[0 .. n * n]) |*q| q.* = raster.Color.rgb(0, 0, 0);
    const Draw = struct {
        fn rect(px: []raster.Color, sz: usize, x: i32, y: i32, w: i32, h: i32, col: raster.Color) void {
            var yy = @max(y, 0);
            while (yy < @min(y + h, @as(i32, @intCast(sz)))) : (yy += 1) {
                var xx = @max(x, 0);
                while (xx < @min(x + w, @as(i32, @intCast(sz)))) : (xx += 1)
                    px[@as(usize, @intCast(yy)) * sz + @as(usize, @intCast(xx))] = col;
            }
        }
        // draw_dot passes corners where XFillRectangle wants sizes, so
        // its rectangles run off the pixmap; only the mask shows dots.
        fn dot(px: []raster.Color, sz: usize, x: i32, y: i32, dm: i32) void {
            const black = raster.Color.rgb(0, 0, 0);
            const white = raster.Color.rgb(255, 255, 255);
            rect(px, sz, x, y, x + 2 * dm, y + dm, black);
            rect(px, sz, x, y + dm, x + dm, y + 2 * dm, black);
            rect(px, sz, x + 2 * dm, y, x + 3 * dm, y + 2 * dm, white);
            rect(px, sz, x + dm, y + dm, x + 2 * dm, y + 2 * dm, white);
        }
    };
    const y0 = size - 6 * m;
    Draw.dot(pix[0 .. n * n], n, 4 * m, y0, m);
    Draw.dot(pix[0 .. n * n], n, 9 * m, y0, m);
    Draw.dot(pix[0 .. n * n], n, 14 * m, y0, m);
    for ([_]i32{ 4, 9, 14 }) |dx| {
        var yy: i32 = y0;
        while (yy < y0 + 2 * m) : (yy += 1) {
            var xx: i32 = dx * m;
            while (xx < dx * m + 3 * m) : (xx += 1) {
                if (xx >= width) continue;
                put(cv, xx, yy, pix[@as(usize, @intCast(yy)) * n + @as(usize, @intCast(xx))]);
            }
        }
    }
}

/// drawCorner: the omnipresent mark, a filled triangle (1,1) (12,1)
/// (1,12) with light edges on the top and left.
fn drawCorner(cv: font.Canvas, tex: texture.Texture) void {
    // X fills pixels whose centres are inside; centres on the slanted
    // edge are outside because the interior is to their left.
    var y: i32 = 1;
    while (y <= 11) : (y += 1) {
        var x: i32 = 1;
        while (x + y <= 11) : (x += 1) put(cv, x, y, tex.normal);
    }
    hvLine(cv, 0, 0, 0, 12, tex.light);
    hvLine(cv, 0, 0, 12, 0, tex.light);
}

/// The launching feedback: stipple_gc (2x2 bitmap 0x02, 0x01) filled in
/// white over the whole icon.
fn stipple(cv: font.Canvas) void {
    var y: i32 = 0;
    while (y < cv.height) : (y += 1) {
        var x: i32 = 0;
        while (x < cv.width) : (x += 1) {
            if (@mod(x + y, 2) == 1) put(cv, x, y, raster.Color.rgb(255, 255, 255));
        }
    }
}

test "the Dock's dots and the hidden dot" {
    var px: [64 * 64 * 4]u8 = @splat(0x80);
    const cv: font.Canvas = .{ .width = 64, .height = 64, .pixels = &px };
    drawDots(cv, 64, 64);
    const at = struct {
        fn f(p: []const u8, x: usize, y: usize) u8 {
            return p[(y * 64 + x) * 4];
        }
    }.f;
    // Each dot is 3x2 at (4,58), (9,58), (14,58): the first draws black
    // on its top left two pixels, the rest white; later dots overpaint
    // the earlier ones' oversized rectangles.
    try std.testing.expectEqual(@as(u8, 0), at(&px, 4, 58));
    try std.testing.expectEqual(@as(u8, 0), at(&px, 5, 58));
    try std.testing.expectEqual(@as(u8, 255), at(&px, 6, 58));
    try std.testing.expectEqual(@as(u8, 0), at(&px, 4, 59));
    try std.testing.expectEqual(@as(u8, 255), at(&px, 5, 59));
    // Outside the mask nothing changes.
    try std.testing.expectEqual(@as(u8, 0x80), at(&px, 7, 58));
    try std.testing.expectEqual(@as(u8, 0x80), at(&px, 4, 60));

    var px2: [64 * 64 * 4]u8 = @splat(0x80);
    const cv2: font.Canvas = .{ .width = 64, .height = 64, .pixels = &px2 };
    drawDots(cv2, 64, 7);
    try std.testing.expectEqual(@as(u8, 255), at(&px2, 6, 58));
    try std.testing.expectEqual(@as(u8, 0x80), at(&px2, 9, 58));
}

test {
    std.testing.refAllDecls(@This());
}

// ---- HiDPI ----

/// The files the modern icon set keeps next to NAME for larger sizes:
/// DIR/128/NAME and DIR/256/NAME, with their pixel sizes.
pub const hires_sizes = [_]u32{ 128, 256 };

/// DIR/SIZE/NAME for the icon file `source`.
pub fn hiresPath(gpa: Allocator, source: []const u8, size: u32) ![:0]u8 {
    const dir = std.fs.path.dirname(source) orelse ".";
    return std.fmt.allocPrintSentinel(gpa, "{s}/{d}/{s}", .{ dir, size, std.fs.path.basename(source) }, 0);
}

/// Which hi-res file to use for an icon `needed` device pixels wide: the
/// smallest that is at least that big, else the biggest there is (null
/// when there is none). `have` says which of `hires_sizes` exist.
pub fn pickHires(needed: u32, have: [hires_sizes.len]bool) ?usize {
    var best: ?usize = null;
    for (hires_sizes, 0..) |sz, i| {
        if (!have[i]) continue;
        best = i;
        if (sz >= needed) return i;
    }
    return best;
}

/// RSmoothScaleImage on every channel: wrlib's filter on the colour,
/// and the same filter on the alpha, which RSmoothScaleImage drops.
pub fn smoothScaleAlpha(src: *const raster.Image, w: u32, h: u32) !*raster.Image {
    const rgb = try raster.smoothScaleImage(src, w, h, .mitchell);
    if (!src.hasAlpha()) return rgb;
    defer rgb.release();
    const a = try raster.Image.create(src.allocator, src.width, src.height, false);
    defer a.release();
    const sp = src.pixels();
    for (0..@as(usize, src.width) * src.height) |i| @memset(a.data[i * 3 ..][0..3], sp[i * 4 + 3]);
    const sa = try raster.smoothScaleImage(a, w, h, .mitchell);
    defer sa.release();
    const out = try raster.Image.create(src.allocator, w, h, true);
    for (0..@as(usize, w) * h) |i| {
        @memcpy(out.data[i * 4 ..][0..3], rgb.data[i * 3 ..][0..3]);
        out.data[i * 4 + 3] = sa.data[i * 3];
    }
    return out;
}

/// The icon image at `scale`: the hi-res file next to its source when one
/// exists, else the 1x image smoothly scaled, at the 1x image's size
/// times the scale. Cached on the image.
pub fn deviceImage(img: *raster.Image, scale: f32) *raster.Image {
    if (img.device) |d| if (img.device_scale == scale) return d;
    const tw: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(img.width)) * scale))));
    const th: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(img.height)) * scale))));
    const gpa = img.allocator;
    var chosen: ?*raster.Image = null;
    if (img.source) |src| {
        var have: [hires_sizes.len]bool = undefined;
        var loaded: [hires_sizes.len]?*raster.Image = @splat(null);
        defer for (loaded) |l| if (l) |x| x.release();
        for (hires_sizes, 0..) |sz, i| {
            const path = hiresPath(gpa, src, sz) catch continue;
            defer gpa.free(path);
            loaded[i] = raster.loadImage(gpa, path, .{}) catch null;
            have[i] = loaded[i] != null;
        }
        if (pickHires(@max(tw, th), have)) |i| chosen = loaded[i].?.retain();
        // No hi-res file: the source itself, which may be bigger than
        // the 1x image made from it.
        if (chosen == null) chosen = raster.loadImage(gpa, src, .{}) catch null;
    }
    const base = chosen orelse img.retain();
    defer base.release();
    const dev = if (base.width == tw and base.height == th) base.retain() else smoothScaleAlpha(base, tw, th) catch return img;
    if (img.device) |old| old.release();
    img.device = dev;
    img.device_scale = scale;
    return dev;
}

/// Draws the icon image at device pixels over `dcv`, the 1x icon `a1x`
/// (painted without the image) made bigger: inside the image's place,
/// every device pixel whose logical pixel still shows the bare tile gets
/// the tile with the device image blended over it, so the title, dots
/// and other marks drawn over the image stay on top.
pub fn overlayDeviceImage(l: *const Look, p: Paint, a1x: []const u8, dcv: font.Canvas) void {
    const img = p.image orelse return;
    const scale = dcv.scale;
    const size: i32 = @intCast(l.size);
    const tile = l.tile(p.tile);
    const theight: i32 = if (p.show_title) @intCast(l.title_font.height) else 0;
    // render's placement, in logical pixels.
    const iw: i32 = @intCast(img.width);
    const ih: i32 = @intCast(img.height);
    const w = if (iw > size) size else iw;
    const x = @divTrunc(size - w, 2);
    const sx = @divTrunc(iw - w, 2);
    const h = if (ih + theight > size) size - theight else ih;
    const y = theight + @divTrunc(size - theight - h, 2);
    const sy = @divTrunc(ih - h, 2);
    const dev = deviceImage(@constCast(img), scale);
    const dch: usize = dev.channels();
    const tch: usize = tile.channels();
    var py = dcv.dev(y);
    while (py < dcv.dev(y + h) and py < dcv.height) : (py += 1) {
        const ly: i32 = @intFromFloat(@as(f32, @floatFromInt(py)) / scale);
        const iy = py - dcv.dev(y) + dcv.dev(sy);
        if (iy < 0 or iy >= dev.height) continue;
        var px = dcv.dev(x);
        while (px < dcv.dev(x + w) and px < dcv.width) : (px += 1) {
            const lx: i32 = @intFromFloat(@as(f32, @floatFromInt(px)) / scale);
            const ix = px - dcv.dev(x) + dcv.dev(sx);
            if (ix < 0 or ix >= dev.width or lx >= size or ly >= size) continue;
            const ao = (@as(usize, @intCast(ly)) * l.size + @as(usize, @intCast(lx))) * 4;
            const to = (@as(usize, @intCast(ly)) * tile.width + @as(usize, @intCast(lx))) * tch;
            if (!std.mem.eql(u8, a1x[ao..][0..3], tile.data[to..][0..3])) continue;
            const io = (@as(usize, @intCast(iy)) * dev.width + @as(usize, @intCast(ix))) * dch;
            const alpha: u32 = if (dch == 4) dev.data[io + 3] else 255;
            const o = (@as(usize, @intCast(py)) * dcv.width + @as(usize, @intCast(px))) * 4;
            for (0..3) |k| {
                const t: u32 = tile.data[to + k];
                const s: u32 = dev.data[io + k];
                dcv.pixels[o + k] = @intCast((s * alpha + t * (255 - alpha) + 127) / 255);
            }
        }
    }
}

test "the smallest hi-res file that is big enough, else the biggest" {
    try std.testing.expectEqual(@as(?usize, 0), pickHires(128, .{ true, true }));
    try std.testing.expectEqual(@as(?usize, 1), pickHires(192, .{ true, true }));
    try std.testing.expectEqual(@as(?usize, 1), pickHires(96, .{ false, true }));
    try std.testing.expectEqual(@as(?usize, 0), pickHires(400, .{ true, false }));
    try std.testing.expectEqual(@as(?usize, null), pickHires(128, .{ false, false }));
    const p = try hiresPath(std.testing.allocator, "/usr/share/icons/GNUterm.png", 128);
    defer std.testing.allocator.free(p);
    try std.testing.expectEqualStrings("/usr/share/icons/128/GNUterm.png", p);
}

test "smooth scaling keeps the alpha channel" {
    const gpa = std.testing.allocator;
    const src = try raster.Image.create(gpa, 4, 4, true);
    defer src.release();
    // Opaque red left half, transparent right half.
    for (0..16) |i| src.data[i * 4 ..][0..4].* = if (i % 4 < 2) .{ 255, 0, 0, 255 } else .{ 0, 0, 0, 0 };
    const out = try smoothScaleAlpha(src, 8, 8);
    defer out.release();
    try std.testing.expect(out.hasAlpha());
    try std.testing.expect(out.data[(3 * 8 + 0) * 4 + 3] > 200);
    try std.testing.expect(out.data[(3 * 8 + 7) * 4 + 3] < 50);
}

test "EnforceIconMargin shrinks what reaches the margin, by its visible part" {
    // size x size with an opaque w x h block at (x, y), the rest clear.
    const make = struct {
        fn f(size: u32, x: u32, y: u32, w: u32, h: u32) !*raster.Image {
            const img = try raster.Image.create(std.testing.allocator, size, size, true);
            for (y..y + h) |r| for (x..x + w) |col| {
                img.data[(r * size + col) * 4 + 3] = 255;
            };
            return img;
        }
    }.f;
    const Case = struct { size: u32, x: u32, y: u32, w: u32, h: u32, margin: bool, want_w: u32, want_h: u32 };
    for ([_]Case{
        // Full bleed: down to 48, the 75% margin size of 64.
        .{ .size = 64, .x = 0, .y = 0, .w = 64, .h = 64, .margin = true, .want_w = 48, .want_h = 48 },
        // 40 wide but 56 tall off-centre: scaled by 48/56 as a whole.
        .{ .size = 64, .x = 0, .y = 8, .w = 40, .h = 56, .margin = true, .want_w = 54, .want_h = 54 },
        // Its own 8-pixel margin already leaves 48: kept.
        .{ .size = 64, .x = 8, .y = 8, .w = 48, .h = 48, .margin = true, .want_w = 64, .want_h = 64 },
        // Too big for the icon even with little to show.
        .{ .size = 128, .x = 60, .y = 60, .w = 8, .h = 8, .margin = true, .want_w = 61, .want_h = 61 },
        // Window Maker's sizing without EnforceIconMargin.
        .{ .size = 64, .x = 0, .y = 0, .w = 64, .h = 64, .margin = false, .want_w = 64, .want_h = 64 },
    }) |k| {
        const out = validateIconSize(try make(k.size, k.x, k.y, k.w, k.h), 64, k.margin);
        defer out.release();
        try std.testing.expectEqual(k.want_w, out.width);
        try std.testing.expectEqual(k.want_h, out.height);
    }
}
