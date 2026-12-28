//! The switch panel (switchpanel.c) and Alt+Tab cycling (cycling.c's
//! StartWindozeCycle). The panel is one shaped buffer: the back image cut
//! into nine pieces and stretched (assemblePuzzleImage), an icon tile per
//! window, the selected one on the tile image, and the title of the
//! selected window.

const std = @import("std");
const c = @import("c");
const scene = @import("../scene.zig");
const raster = @import("wstk").raster;
const font = @import("wstk").font;
const buffer = @import("../render/buffer.zig");
const icon_paint = @import("../wm/icon.zig");
const View = @import("../view.zig").View;
const dock = @import("../dock.zig");
const PropList = @import("wstk").proplist.PropList;
const wings = @import("wstk").wings;
const widgets = @import("wstk").widgets;
const Ui = @import("ui.zig").Ui;
const session = @import("../session.zig");
const Shadow = @import("../shadow.zig").Shadow;

const gpa = @import("../alloc.zig").gpa;

/// The band behind the selected window's title: dark, so white text
/// reads on it.
const title_back: wings.Rgb = .gray(0x50);

/// SCREEN_BORDER_SPACING.
const screen_border_spacing = 2 * 20;

/// wPreferences.swtileImage and swbackImage (setSwPOptions).
pub const Images = struct {
    tile: *raster.Image,
    back: ?[9]*raster.Image = null,

    pub fn deinit(im: *Images) void {
        im.tile.release();
        if (im.back) |b| for (b) |i| i.release();
    }

    /// SwitchPanelImages = (tile, back, cwidth, cheight), found on
    /// PixmapPath. Null when there is no tile image.
    pub fn load(value: ?*const PropList, src: dock.IconSource) ?Images {
        const arr = value orelse return null;
        if (!arr.isArray() or arr.count() == 0) return null;
        var out: Images = undefined;
        var back: ?[9]*raster.Image = null;
        if (arr.count() == 4) back = loadBack(arr, src);
        const tile = loadFile(src, arr.at(0).?.getString() orelse "") orelse {
            if (back) |b| for (b) |i| i.release();
            return null;
        };
        out = .{ .tile = tile, .back = back };
        return out;
    }

    fn loadBack(arr: *const PropList, src: dock.IconSource) ?[9]*raster.Image {
        const name = arr.at(1).?.getString() orelse return null;
        const img = loadFile(src, name) orelse return null;
        defer img.release();
        const cw = std.fmt.parseInt(i32, arr.at(2).?.getString() orelse "0", 10) catch 0;
        const ch = std.fmt.parseInt(i32, arr.at(3).?.getString() orelse "0", 10) catch 0;
        const iw: i32 = @intCast(img.width);
        const ih: i32 = @intCast(img.height);
        if (cw <= 0 or ch <= 0 or cw >= iw - 2 or ch >= ih - 2) {
            std.log.warn("Invalid split sizes for switch panel back image.", .{});
            return null;
        }
        const sw = @divTrunc(iw - cw, 2);
        const th = @divTrunc(ih - ch, 2);
        const xs = [3]i32{ 0, sw, sw + cw };
        const ws = [3]i32{ sw, cw, sw };
        const ys = [3]i32{ 0, th, th + ch };
        const hs = [3]i32{ th, ch, th };
        var pieces: [9]*raster.Image = undefined;
        for (0..9) |i| {
            const r = i / 3;
            const col = i % 3;
            // chopOffImage.
            const p = raster.Image.create(gpa, @intCast(ws[col]), @intCast(hs[r]), img.hasAlpha()) catch {
                for (pieces[0..i]) |q| q.release();
                return null;
            };
            raster.copyArea(p, img, xs[col], ys[r], @intCast(ws[col]), @intCast(hs[r]), 0, 0);
            pieces[i] = p;
        }
        return pieces;
    }

    fn loadFile(src: dock.IconSource, name: []const u8) ?*raster.Image {
        const path = dock.findFile(src, name) orelse {
            std.log.warn("Could not find image \"{s}\" for option \"SwitchPanelImages\"", .{name});
            return null;
        };
        defer gpa.free(path);
        return raster.loadImage(gpa, path, .{}) catch null;
    }
};

/// assemblePuzzleImage.
fn assemblePuzzle(images: *const [9]*raster.Image, width: u32, height: u32) ?*raster.Image {
    const tw: i32 = @as(i32, @intCast(width)) - @as(i32, @intCast(images[0].width + images[2].width));
    const th: i32 = @as(i32, @intCast(height)) - @as(i32, @intCast(images[0].height + images[6].height));
    if (tw <= 0 or th <= 0) return null;
    const img = raster.Image.create(gpa, width, height, true) catch return null;
    raster.fillImage(img, .{ .alpha = 255 });
    const W: i32 = @intCast(width);
    const H: i32 = @intCast(height);
    const Piece = struct { i: usize, w: ?u32, h: ?u32, x: i32, y: i32 };
    const stretched = [_]Piece{
        .{ .i = 1, .w = @intCast(tw), .h = null, .x = @intCast(images[0].width), .y = 0 },
        .{ .i = 7, .w = @intCast(tw), .h = null, .x = @intCast(images[6].width), .y = H - @as(i32, @intCast(images[6].height)) },
        .{ .i = 3, .w = null, .h = @intCast(th), .x = 0, .y = @intCast(images[0].height) },
        .{ .i = 5, .w = null, .h = @intCast(th), .x = W - @as(i32, @intCast(images[5].width)), .y = @intCast(images[2].height) },
        .{ .i = 4, .w = @intCast(tw), .h = @intCast(th), .x = @intCast(images[0].width), .y = @intCast(images[0].height) },
    };
    for (stretched) |p| {
        const src = images[p.i];
        const tmp = raster.smoothScaleImage(src, p.w orelse src.width, p.h orelse src.height, .mitchell) catch continue;
        defer tmp.release();
        raster.copyArea(img, tmp, 0, 0, tmp.width, tmp.height, p.x, p.y);
    }
    const corners = [_]struct { usize, i32, i32 }{
        .{ 0, 0, 0 },
        .{ 2, W - @as(i32, @intCast(images[2].width)), 0 },
        .{ 6, 0, H - @as(i32, @intCast(images[6].height)) },
        .{ 8, W - @as(i32, @intCast(images[8].width)), H - @as(i32, @intCast(images[8].height)) },
    };
    for (corners) |k| {
        const src = images[k[0]];
        raster.copyArea(img, src, 0, 0, src.width, src.height, k[1], k[2]);
    }
    return img;
}

/// The window's wm_class: WM_CLASS's class, or an xdg app_id.
pub fn windowClass(v: *const View) ?[]const u8 {
    return session.instanceClass(v)[1];
}

/// canReceiveFocus: 1, 0, or -1 for a window that is miniaturized,
/// hidden or shaded but not mapped.
pub fn canReceiveFocus(v: *const View) i32 {
    const s = v.server;
    if (!v.omnipresent and v.workspace != s.workspaces.current) return 0;
    if (s.settings.defaults.boolean("CycleActiveHeadOnly") and s.viewHead(v) != s.heads().forPointer()) return 0;
    if (!v.mapped) return 0;
    if (v.hidden) return -1;
    return 1;
}

/// sameWindowClass.
fn sameClass(a: *const View, b: *const View) bool {
    const ca = windowClass(a) orelse return false;
    const cb = windowClass(b) orelse return false;
    return std.mem.eql(u8, ca, cb);
}

const ICON_SELECTED = 1 << 1;
const ICON_DIM = 1 << 2;

pub const Panel = struct {
    ui: *Ui,
    chrome: buffer.Chrome = .{},
    shadow: ?Shadow = null,
    windows: std.ArrayList(*View) = .empty,
    images: std.ArrayList(?*raster.Image) = .empty,
    flags: std.ArrayList(u8) = .empty,
    current: i32 = 0,
    first_visible: i32 = 0,
    visible_count: i32 = 0,
    /// Holds the shadow and, above it, the panel.
    tree: ?*scene.Tree = null,
    /// Null without a tile image: the panel is not drawn.
    node: ?*scene.Buffer = null,
    /// The back image, at device pixels.
    bg: ?*raster.Image = null,
    /// The panel's pixels before its icons and title: the back image,
    /// shaped (empty without one).
    base: []u8 = &.{},
    /// The tile behind the selected icon, at device pixels.
    tile: ?*raster.Image = null,
    font: ?*font.WMFont = null,
    title: ?[]u8 = null,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    icon_size: i32 = 64,
    tile_size: i32 = 77,
    border_space: i32 = 10,
    label_height: i32 = 25,

    /// wInitSwitchPanel. Null when no window can be switched to.
    pub fn create(ui: *Ui, curwin: *View, class_only: bool) ?*Panel {
        const scr = &ui.fonts;
        const p = gpa.create(Panel) catch return null;
        p.* = .{ .ui = ui };
        p.icon_size = ui.prefs.switch_panel_icon_size;
        p.tile_size = @intFromFloat(@as(f32, @floatFromInt(p.icon_size)) * 1.2 + 0.5);
        p.border_space = scr.scaleY(10);
        p.label_height = scr.scaleY(25);

        // makeWindowListArray from the focused window back.
        const views = ui.server.views.items;
        const focused = ui.server.focused orelse curwin;
        var i = views.len;
        while (i > 0) {
            i -= 1;
            const v = views[i];
            if (canReceiveFocus(v) == 0) continue;
            if (class_only and !sameClass(focused, v)) continue;
            p.windows.append(gpa, v) catch {};
        }
        const count: i32 = @intCast(p.windows.items.len);
        if (count == 0) {
            p.windows.deinit(gpa);
            gpa.destroy(p);
            return null;
        }
        const area = ui.server.usableArea();
        const head_w = area.x2 - area.x1;
        var width = p.tile_size * count;
        var fit = count;
        if (width > head_w) {
            fit = @divTrunc(head_w - screen_border_spacing, p.tile_size);
            width = fit * p.tile_size;
        }
        p.visible_count = fit;
        p.flags.appendNTimes(gpa, 0, p.windows.items.len) catch {};

        const images = ui.switchImages() orelse {
            p.current = p.indexOf(curwin) orelse 0;
            return p;
        };
        const height = p.label_height + p.tile_size;
        if (images.back) |*b| p.bg = assemblePuzzle(b, @intCast(width + 2 * p.border_space), @intCast(height + 2 * p.border_space));
        p.font = scr.boldOfSize(scr.scaleY(12)) catch null;
        // The panel without a back image has a label below the icons.
        const extra: i32 = if (p.bg == null) 5 else 0;
        p.width = width + 2 * p.border_space;
        p.height = height + extra + 2 * p.border_space;

        for (p.windows.items) |v| {
            const inst, const cls = session.instanceClass(v);
            var img = dock.loadIcon(ui.iconSource(), inst orelse "", cls orelse "", @intCast(p.tile_size));
            if (img) |im| img = icon_paint.fitIcon(im, @intCast(p.icon_size), icon_paint.tile_border);
            p.images.append(gpa, img) catch {};
        }
        p.tree = scene.Tree.create(ui.server.level(.popup));
        if (p.tree) |t| {
            // A back image has its own shape, which the shadow would not fit.
            if (p.bg == null and ui.server.theme.window_shadows) {
                p.shadow = Shadow.init(t) catch null;
            }
            p.node = scene.Buffer.create(t, null);
        }
        p.current = p.indexOf(curwin) orelse -1;
        if (p.current >= 0) p.flags.items[@intCast(p.current)] = ICON_SELECTED;
        p.chromeChanged();
        return p;
    }

    pub fn chromeChanged(p: *Panel) void {
        const tree = p.tree orelse return;
        const area = p.ui.server.usableArea();
        const x = area.x1 + @divTrunc(area.x2 - area.x1 - p.width, 2);
        const y = area.y1 + @divTrunc(area.y2 - area.y1 - p.height, 2);
        const chrome = buffer.chromeFor(x, y, p.width, p.height);
        p.x, p.y = chrome.snap(.{ p.x, p.y }, x, y);
        tree.node().setPosition(p.x, p.y);
        const rebuild = p.tile == null or p.chrome.scale != chrome.scale;
        p.chrome = chrome;
        if (!rebuild) return;
        if (p.shadow) |*s| s.update(p.width, p.height, .inactive, .{}, chrome.scale);
        const images = p.ui.switchImages() orelse return;
        if (p.tile) |tile| {
            tile.release();
            // Start from the original pieces, not the previous device image.
            if (p.bg) |bg| {
                if (assemblePuzzle(&images.back.?, @intCast(p.width), @intCast(p.height))) |fresh| {
                    bg.release();
                    p.bg = fresh;
                }
                gpa.free(p.base);
                p.base = &.{};
            }
        }
        const dts = buffer.devicePixels(@intCast(p.tile_size), chrome.scale);
        p.tile = raster.smoothScaleImage(images.tile, dts, dts, .mitchell) catch images.tile.retain();
        if (p.bg) |bg| p.makeBase(bg, chrome.scale);
        p.paint();
    }

    /// The back image at the device size of the panel, and the pixels
    /// every paint starts from: it with RConvertImageMask's threshold of
    /// 250 applied, made once.
    fn makeBase(p: *Panel, bg: *raster.Image, sc: f32) void {
        const dw = buffer.devicePixels(@intCast(p.width), sc);
        const dh = buffer.devicePixels(@intCast(p.height), sc);
        if (bg.width != dw or bg.height != dh) {
            const big = raster.smoothScaleImage(bg, dw, dh, .mitchell) catch return;
            bg.release();
            p.bg = big;
        }
        const img = p.bg.?;
        const base = gpa.alloc(u8, @as(usize, dw) * dh * 4) catch return;
        raster.toCanvas(img, base, dw, dh, 0, 0);
        const data = img.pixels();
        for (0..@as(usize, dw) * dh) |k| {
            if (data[k * 4 + 3] <= 250) base[k * 4 ..][0..4].* = .{ 0, 0, 0, 0 };
        }
        p.base = base;
    }

    fn indexOf(p: *const Panel, v: *const View) ?i32 {
        for (p.windows.items, 0..) |w, i| if (w == v) return @intCast(i);
        return null;
    }

    /// wSwitchPanelDestroy.
    pub fn destroy(p: *Panel) void {
        if (p.shadow) |*s| s.deinit();
        if (p.tree) |t| t.node().destroy();
        for (p.images.items) |i| if (i) |im| im.release();
        p.images.deinit(gpa);
        p.windows.deinit(gpa);
        p.flags.deinit(gpa);
        if (p.tile) |t| t.release();
        if (p.bg) |b| b.release();
        gpa.free(p.base);
        if (p.font) |f| f.release();
        if (p.title) |t| gpa.free(t);
        gpa.destroy(p);
    }

    /// Forgets a window that went away.
    pub fn remove(p: *Panel, v: *View) void {
        const i = p.indexOf(v) orelse return;
        const u: usize = @intCast(i);
        _ = p.windows.orderedRemove(u);
        if (p.images.items.len > u) {
            if (p.images.orderedRemove(u)) |im| im.release();
        }
        _ = p.flags.orderedRemove(u);
        if (p.current > i or p.current >= @as(i32, @intCast(p.windows.items.len))) p.current -= 1;
        p.paint();
    }

    fn changeImage(p: *Panel, i: i32, selected: bool, dim: bool) void {
        var desired: u8 = 0;
        if (selected) desired |= ICON_SELECTED;
        if (dim) desired |= ICON_DIM;
        p.flags.items[@intCast(i)] = desired;
    }

    /// scrollIcons.
    fn scroll(p: *Panel, delta: i32) void {
        const count: i32 = @intCast(p.windows.items.len);
        if (count <= p.visible_count) return;
        var nfirst = p.first_visible + delta;
        if (nfirst < 0) nfirst = 0 else if (nfirst >= count - p.visible_count) nfirst = count - p.visible_count;
        p.first_visible = nfirst;
    }

    /// wSwitchPanelSelectNext.
    pub fn selectNext(p: *Panel, back: bool, ignore_minimized_: bool, class_only: bool) ?*View {
        const count: i32 = @intCast(p.windows.items.len);
        if (count == 0) return null;
        var ignore_minimized = ignore_minimized_ and p.ui.prefs.cycle_ignore_minimized;
        const orig = p.current;
        if (ignore_minimized and canReceiveFocus(p.at(@mod(count + p.current, count))) < 0) ignore_minimized = false;
        const curwin = p.at(@max(orig, 0));
        var wwin: *View = undefined;
        while (true) {
            while (true) {
                p.current += if (back) -1 else 1;
                p.current = @mod(count + p.current, count);
                wwin = p.at(p.current);
                if (!class_only or p.current == orig) break;
                if (sameClass(wwin, curwin)) break;
            }
            if (!(ignore_minimized and p.current != orig and canReceiveFocus(wwin) < 0)) break;
        }
        var dim = false;
        for (p.windows.items, 0..) |w, ui_| {
            const i: i32 = @intCast(ui_);
            if (i == p.current) continue;
            if (!class_only or sameClass(w, curwin)) {
                p.changeImage(i, false, false);
            } else {
                if (i == orig) dim = true;
                p.changeImage(i, false, true);
            }
        }
        if (p.current < p.first_visible) {
            p.scroll(p.current - p.first_visible);
        } else if (p.current - p.first_visible >= p.visible_count) {
            p.scroll(p.current - p.first_visible - p.visible_count + 1);
        }
        if (orig >= 0 and p.current != orig) p.changeImage(orig, false, dim);
        p.changeImage(p.current, true, false);
        p.paint();
        return wwin;
    }

    /// wSwitchPanelSelectFirst.
    pub fn selectFirst(p: *Panel, back: bool) ?*View {
        const count: i32 = @intCast(p.windows.items.len);
        if (count == 0) return null;
        if (back) {
            p.current = count - 1;
            p.scroll(count);
        } else {
            p.current = 0;
            p.scroll(-count);
        }
        for (0..p.windows.items.len) |i| p.changeImage(@intCast(i), @as(i32, @intCast(i)) == p.current, false);
        p.paint();
        return p.at(p.current);
    }

    /// wSwitchPanelHandleEvent for pointer motion at (lx, ly).
    pub fn pointerAt(p: *Panel, lx: f64, ly: f64) ?*View {
        if (p.node == null) return null;
        const x: i32 = @as(i32, @intFromFloat(@floor(lx))) - p.x - p.border_space;
        const y: i32 = @as(i32, @intFromFloat(@floor(ly))) - p.y - p.border_space;
        if (x < 0 or y < 0 or y >= p.tile_size or x >= p.visible_count * p.tile_size) return null;
        const focus = p.first_visible + @divTrunc(x, p.tile_size);
        if (focus >= @as(i32, @intCast(p.windows.items.len)) or focus == p.current) return null;
        for (0..p.windows.items.len) |i| p.changeImage(@intCast(i), @as(i32, @intCast(i)) == focus, false);
        p.current = focus;
        p.paint();
        return p.at(focus);
    }

    fn at(p: *const Panel, i: i32) *View {
        return p.windows.items[@intCast(i)];
    }

    /// Paints the whole panel: the back image, each visible icon as
    /// changeImage draws it, and the title.
    fn paint(p: *Panel) void {
        const node = p.node orelse return;
        const pb = p.chrome.create(@intCast(p.width), @intCast(p.height)) catch return;
        const cv = pb.canvas();
        if (p.bg != null and p.base.len == cv.pixels.len) {
            pb.format = c.DRM_FORMAT_ABGR8888;
            @memcpy(cv.pixels, p.base);
        } else {
            wings.fill(cv, 0, 0, p.width, p.height, wings.gray);
            wings.drawRelief(cv, &p.ui.palette, 0, 0, p.width, p.height, .simple);
        }
        var i = p.first_visible;
        while (i < p.first_visible + p.visible_count and i < @as(i32, @intCast(p.windows.items.len))) : (i += 1) p.paintIcon(cv, i);
        p.drawTitle(cv);
        pb.present(node);
        pb.drop();
    }

    /// changeImage's drawing of icon i, composed at device pixels.
    fn paintIcon(p: *Panel, cv: wings.Canvas, i: i32) void {
        const lx = p.border_space + (i - p.first_visible) * p.tile_size;
        const sx = cv.dev(lx);
        const sy = cv.dev(p.border_space);
        const tw: i32 = cv.dev(lx + p.tile_size) - sx;
        const th: i32 = cv.dev(p.border_space + p.tile_size) - sy;
        if (tw <= 0 or th <= 0) return;
        const back = raster.Image.create(gpa, @intCast(tw), @intCast(th), true) catch return;
        defer back.release();
        if (p.bg) |bg| {
            raster.copyArea(back, bg, sx, sy, @intCast(tw), @intCast(th), 0, 0);
        } else {
            raster.fillImage(back, .{ .red = wings.gray.r, .green = wings.gray.g, .blue = wings.gray.b, .alpha = 255 });
        }
        const flags = p.flags.items[@intCast(i)];
        if (flags & ICON_SELECTED != 0) if (p.tile) |t| {
            raster.combineArea(back, t, 0, 0, t.width, t.height, @divTrunc(tw - @as(i32, @intCast(t.width)), 2), @divTrunc(th - @as(i32, @intCast(t.height)), 2));
        };
        if (p.images.items[@intCast(i)]) |source| {
            const img = icon_paint.deviceImage(source, p.chrome.scale);
            var opaq: i32 = if (flags & ICON_DIM != 0) 75 else 255;
            if (canReceiveFocus(p.at(i)) < 0) opaq = 50;
            raster.combineAreaWithOpaqueness(back, img, 0, 0, img.width, img.height, @divTrunc(tw - @as(i32, @intCast(img.width)), 2), @divTrunc(th - @as(i32, @intCast(img.height)), 2), opaq);
        }
        // The icon is a child of the viewport, which clips it.
        const vx0 = cv.dev(p.border_space);
        const vx1 = @min(cv.dev(p.border_space + p.visible_count * p.tile_size), @as(i32, @intCast(cv.width)));
        const x0 = @max(sx, vx0);
        const x1 = @min(sx + tw, vx1);
        if (x0 >= x1) return;
        var y: i32 = 0;
        while (y < th and sy + y < cv.height) : (y += 1) {
            var s: usize = (@as(usize, @intCast(y)) * back.width + @as(usize, @intCast(x0 - sx))) * 4;
            var d: usize = (@as(usize, @intCast(sy + y)) * cv.width + @as(usize, @intCast(x0))) * 4;
            var x = x0;
            while (x < x1) : (x += 1) {
                cv.pixels[d..][0..4].* = .{ back.data[s], back.data[s + 1], back.data[s + 2], 0xff };
                s += 4;
                d += 4;
            }
        }
    }

    /// drawTitle.
    fn drawTitle(p: *Panel, cv: wings.Canvas) void {
        const f = p.font orelse return;
        if (p.current < 0) return;
        const v = p.at(p.current);
        const title: []const u8 = if (v.frame.title) |t| t else return;
        var title_buf: [256]u8 = undefined;
        // The label below the icons draws its text 5 pixels in.
        const inset: i32 = if (p.bg == null) 5 else 0;
        const ntitle = widgets.fit(f, title, p.width - 2 * (p.border_space + inset), &title_buf);
        if (p.bg == null) {
            // The label below the icons.
            const r: wings.Rect = .{ .x = p.border_space, .y = p.border_space + p.tile_size + 5, .w = p.width - 2 * p.border_space, .h = p.label_height };
            const l: wings.Label = .{ .rect = r, .text = ntitle, .font = f, .text_color = wings.white, .relief = .simple, .back = title_back };
            l.paint(&p.ui.fonts, &p.ui.palette, cv);
            return;
        }
        var x: i32 = undefined;
        if (!std.mem.eql(u8, ntitle, title)) {
            x = p.border_space;
        } else {
            const w = wings.textWidth(f, ntitle);
            x = p.border_space + (p.current - p.first_visible) * p.tile_size + @divTrunc(p.tile_size, 2) - @divTrunc(w, 2);
            if (x < p.border_space) {
                x = p.border_space;
            } else if (x + w > p.width - p.border_space) x = p.width - p.border_space - w;
        }
        const y = p.height - p.border_space - p.label_height + @divTrunc(@as(i32, @intCast(f.height)), 2);
        wings.drawString(cv, f, wings.white, x, y, ntitle);
    }
};

/// A key binding: keysym and modifiers.
pub const Binding = struct { sym: u32 = 0, mods: u32 = 0 };

/// StartWindozeCycle, as a state machine fed one event at a time.
pub const Cycle = struct {
    ui: *Ui,
    panel: ?*Panel = null,
    active: bool = false,
    binding: Binding = .{},
    class_only: bool = false,
    new_focused: ?*View = null,
    old_focused: ?*View = null,
    esc_cancel: bool = false,

    /// change_focus_and_raise: the new window looks focused (wWindowFocus);
    /// CirculateRaise raises it under the panel.
    fn changeFocus(cy: *Cycle, new: ?*View, esc_cancel: bool) void {
        const v = new orelse return;
        if (cy.old_focused) |o| if (o != v) o.setFocused(false);
        v.setFocused(true);
        cy.old_focused = v;
        if (cy.ui.prefs.circ_raise and !esc_cancel and (v.mapped and !v.hidden)) v.raise();
    }

    /// Starts cycling from the focused window. `has_modifier`: the
    /// binding has modifiers, so the cycle lasts until they are released.
    pub fn start(cy: *Cycle, next: bool, class_only: bool, binding: Binding) void {
        const wwin = cy.ui.server.focused orelse return;
        cy.* = .{ .ui = cy.ui, .binding = binding, .class_only = class_only, .old_focused = wwin };
        cy.panel = Panel.create(cy.ui, wwin, class_only);
        if (cy.panel) |p| {
            cy.new_focused = if (wwin.mapped and !wwin.hidden and !cy.ui.prefs.panel_only_open)
                p.selectNext(!next, true, false)
            else
                p.selectFirst(false);
            cy.changeFocus(cy.new_focused, false);
        } else cy.new_focused = wwin;
        cy.active = true;
        if (binding.mods == 0 or cy.panel == null) cy.finish();
    }

    /// The end of StartWindozeCycle: the panel goes and the chosen window
    /// is raised and focused.
    pub fn finish(cy: *Cycle) void {
        if (!cy.active) return;
        cy.active = false;
        if (cy.panel) |p| p.destroy();
        cy.panel = null;
        if (cy.new_focused) |v| if (!cy.esc_cancel) {
            const s = cy.ui.server;
            if (v.iconic.hidden) if (v.iconic.app) |a| {
                // Let the application walk raise the chosen window last.
                // Its other miniwindows should stay minimized.
                a.last_focused = v;
                s.icons.unhideApplication(a, false, false);
                if (v.iconic.miniaturized) s.anim.then(restoreMini, v);
                return;
            };
            if (v.iconic.miniaturized) return s.icons.deiconify(v);
            v.raise();
            s.focusView(v);
        };
        if (cy.esc_cancel) {
            // The visual focus goes back to the window that has it.
            if (cy.old_focused) |o| if (cy.ui.server.focused != o) o.setFocused(false);
            if (cy.ui.server.focused) |f| f.setFocused(true);
        }
    }

    fn restoreMini(ctx: ?*anyopaque) void {
        const v: *View = @ptrCast(@alignCast(ctx));
        if (v.mapped and !v.iconic.hidden) v.server.icons.deiconify(v);
    }

    pub fn viewGone(cy: *Cycle, v: *View) void {
        if (cy.new_focused == v) cy.new_focused = null;
        if (cy.old_focused == v) cy.old_focused = null;
        if (cy.panel) |p| p.remove(v);
    }

    /// One key of the cycle's loop. Returns false for \"something else\":
    /// the cycle ended and the key goes on to normal handling.
    pub fn key(cy: *Cycle, sym: u32, mods: u32, pressed: bool, next: Binding, prev: Binding, gnext: Binding, gprev: Binding) bool {
        const p = cy.panel orelse {
            cy.finish();
            return false;
        };
        const is = struct {
            fn f(b: Binding, s: u32, m: u32) bool {
                return b.sym != 0 and b.sym == s and b.mods == m;
            }
        }.f;
        const shift = sym == c.XKB_KEY_Shift_L or sym == c.XKB_KEY_Shift_R;
        if (pressed) {
            if (is(next, sym, mods) or is(gnext, sym, mods) or sym == c.XKB_KEY_Right) {
                cy.new_focused = p.selectNext(false, sym != c.XKB_KEY_Right, !cy.class_only and is(gnext, sym, mods));
                cy.changeFocus(cy.new_focused, false);
            } else if (is(prev, sym, mods) or is(gprev, sym, mods) or sym == c.XKB_KEY_Left) {
                cy.new_focused = p.selectNext(true, sym != c.XKB_KEY_Left, !cy.class_only and is(gprev, sym, mods));
                cy.changeFocus(cy.new_focused, false);
            } else if (sym == c.XKB_KEY_Home or sym == c.XKB_KEY_End) {
                cy.new_focused = p.selectFirst(sym != c.XKB_KEY_Home);
                cy.changeFocus(cy.new_focused, false);
            } else if (sym == c.XKB_KEY_Escape) {
                cy.new_focused = p.selectFirst(false);
                cy.changeFocus(cy.new_focused, true);
                cy.esc_cancel = true;
                cy.finish();
            } else if (sym == c.XKB_KEY_Return) {
                cy.finish();
            } else if (!shift) {
                cy.finish();
                return false;
            }
            return true;
        }
        if (shift and cy.ui.prefs.strict_windoze_cycle) return true;
        if (sym == c.XKB_KEY_Left or sym == c.XKB_KEY_Right or sym == c.XKB_KEY_Return) return true;
        if (sym != cy.binding.sym) cy.finish();
        return true;
    }

    /// Pointer motion or a button release on the panel.
    pub fn pointer(cy: *Cycle, lx: f64, ly: f64, release: bool) void {
        const p = cy.panel orelse return;
        if (p.pointerAt(lx, ly)) |v| {
            cy.new_focused = v;
            cy.changeFocus(v, false);
            if (release) cy.finish();
        }
    }
};
