//! The Dock and Clip main tiles, drawn as Window Maker draws them at
//! startup: the icon tile (IconBack), wClipMakeTile's clip tile, the
//! Logo.WMDock and Logo.WMClip icons from WMWindowAttributes combined in
//! (icon_update_pixmap), and wClipIconPaint's workspace name, number and
//! arrows. The Clip repaints for the current workspace through
//! Tiles.paintClip; the tiles do not react to clicks otherwise yet.

const std = @import("std");
const c = @import("c");
const raster = @import("render/raster.zig");
const font = @import("render/font.zig");
const PixelBuffer = @import("render/buffer.zig").PixelBuffer;
const wm_theme = @import("wm/theme.zig");
const window_attributes = @import("config/defaults.zig").window_attributes;
const PropList = @import("config/proplist.zig").PropList;
const gnustep_paths = @import("config/gnustep_paths.zig");
const fill = @import("frame.zig").fill;

const gpa = @import("alloc.zig").gpa;
const Environ = std.process.Environ;

/// CLIP_BUTTON_SIZE in wconfig.h.
const clip_button_size = 23;
/// ICON_BORDER in wconfig.h.
const icon_border = 2;

/// What icon lookups need: the WMWindowAttributes domain and IconPath.
pub const IconSource = struct {
    attributes: ?*const PropList,
    /// IconPath, ':'-separated and not yet expanded.
    icon_path: []const u8,
    env: *const Environ.Map,
    home: []const u8,
};

fn ignoreWarning(_: []const u8) void {}

/// wfindfile: the first existing path/file on the ':'-separated paths,
/// with `~` and `$VAR` expanded. The caller owns the result.
pub fn findFile(src: IconSource, file: []const u8) ?[:0]u8 {
    if (file.len == 0) return null;
    if (file[0] == '/' or file[0] == '~' or file[0] == '$' or src.icon_path.len == 0) {
        const full = (gnustep_paths.expandPath(gpa, src.env, src.home, file) catch return null) orelse return null;
        defer gpa.free(full);
        return existing(full);
    }
    var it = std.mem.tokenizeScalar(u8, src.icon_path, ':');
    while (it.next()) |dir| {
        const sep: []const u8 = if (dir[dir.len - 1] == '/') "" else "/";
        const joined = std.mem.concat(gpa, u8, &.{ dir, sep, file }) catch return null;
        defer gpa.free(joined);
        const full = (gnustep_paths.expandPath(gpa, src.env, src.home, joined) catch continue) orelse continue;
        defer gpa.free(full);
        if (existing(full)) |p| return p;
    }
    return null;
}

fn existing(path: []const u8) ?[:0]u8 {
    const z = gpa.dupeSentinel(u8, path, 0) catch return null;
    if (c.access(z.ptr, c.F_OK) == 0) return z;
    gpa.free(z);
    return null;
}

/// set_icon_image_from_database: the instance.class icon, found and loaded
/// (get_icon_filename, get_rimage_from_file, wIconValidateIconSize).
pub fn loadIcon(src: IconSource, instance: []const u8, class: []const u8, max_size: u32) ?*raster.Image {
    const name = window_attributes.iconFile(src.attributes, instance, class, false, ignoreWarning);
    var path = if (name) |n| findFile(src, n) else null;
    if (path == null) {
        // The default icon.
        if (window_attributes.iconFile(src.attributes, null, null, true, ignoreWarning)) |n| path = findFile(src, n);
    }
    const p = path orelse return null;
    defer gpa.free(p);
    const image = raster.loadImage(gpa, p, .{}) catch return null;
    return validateIconSize(image, max_size);
}

/// wIconValidateIconSize.
fn validateIconSize(icon: *raster.Image, max_size: u32) *raster.Image {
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

/// wClipMakeTile.
pub fn clipMakeTile(normal: *const raster.Image) !*raster.Image {
    const tile = try raster.cloneImage(normal);
    const size: i32 = @intCast(normal.width);
    const pt: i32 = @divTrunc(clip_button_size * size, 64);
    const tp: i32 = size - 1 - pt;
    const as: i32 = pt - 15;
    const icon_size = 64; // ICON_SIZE in the arrow bevels
    const black = raster.Color{ .alpha = 255 };
    const dark = raster.Color{ .red = 60, .green = 60, .blue = 60, .alpha = 0 };
    const light = raster.Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };

    // top right
    raster.operateLine(tile, .subtract, tp, 0, size - 2, pt - 1, dark);
    raster.drawLine(tile, tp - 1, 0, size - 1, pt + 1, black);
    raster.operateLine(tile, .add, tp, 2, size - 3, pt, light);
    // arrow bevel
    raster.operateLine(tile, .subtract, icon_size - 7 - as, 4, icon_size - 5, 4, dark);
    raster.operateLine(tile, .subtract, icon_size - 6 - as, 5, icon_size - 5, 6 + as, dark);
    raster.operateLine(tile, .add, icon_size - 5, 4, icon_size - 5, 6 + as, light);
    // bottom left
    raster.operateLine(tile, .add, 2, tp + 2, pt - 2, size - 3, dark);
    raster.drawLine(tile, 0, tp - 1, pt + 1, size - 1, black);
    raster.operateLine(tile, .subtract, 0, tp - 2, pt + 1, size - 2, light);
    // arrow bevel
    raster.operateLine(tile, .subtract, 4, icon_size - 7 - as, 4, icon_size - 5, dark);
    raster.operateLine(tile, .subtract, 5, icon_size - 6 - as, 6 + as, icon_size - 5, dark);
    raster.operateLine(tile, .add, 4, icon_size - 5, 6 + as, icon_size - 5, light);
    return tile;
}

/// icon_update_pixmap without a title: the icon image centred on a copy
/// of the tile, cropped to it.
fn composeIcon(tile: *const raster.Image, image: ?*const raster.Image) !*raster.Image {
    const out = try raster.cloneImage(tile);
    const img = image orelse return out;
    const size = tile.width;
    const w = @min(img.width, size);
    const x: i32 = @intCast((size - w) / 2);
    const sx: i32 = @intCast((img.width - w) / 2);
    const h = if (img.height > size) size else img.height;
    const y: i32 = @intCast((size - h) / 2);
    const sy: i32 = @intCast((img.height - h) / 2);
    raster.combineArea(out, img, sx, sy, w, h, x, y);
    return out;
}

/// The Dock's and Clip's main tiles on a level of the scene.
pub const Tiles = struct {
    dock: ?*c.struct_wlr_scene_buffer = null,
    clip: ?*c.struct_wlr_scene_buffer = null,
    /// The Clip's tile with its logo (what wIconPaint draws), kept for
    /// repainting.
    clip_base: ?*raster.Image = null,
    theme: *const wm_theme.Theme = undefined,
    clip_font: *font.WMFont = undefined,

    pub fn deinit(t: *Tiles) void {
        if (t.dock) |d| c.wlr_scene_node_destroy(&d.node);
        if (t.clip) |cl| c.wlr_scene_node_destroy(&cl.node);
        if (t.clip_base) |b| b.release();
        t.* = .{};
    }

    /// Draws both tiles: the Clip at (x, y) and the Dock at
    /// (x + width - icon_size, y), on `tree`.
    pub fn create(tree: *c.struct_wlr_scene_tree, theme: *const wm_theme.Theme, clip_font: *font.WMFont, src: IconSource, x: i32, y: i32, width: i32) !Tiles {
        const size = theme.icon_size;
        const icon_tile = try theme.renderIconTile();
        defer icon_tile.release();
        var t: Tiles = .{ .theme = theme, .clip_font = clip_font };

        // The Dock: Logo.WMDock on the icon tile.
        {
            const icon = loadIcon(src, "Logo", "WMDock", size);
            defer if (icon) |i| i.release();
            const img = try composeIcon(icon_tile, icon);
            defer img.release();
            const pb = try PixelBuffer.createChrome(size, size);
            defer pb.drop();
            raster.toCanvas(img, pb.pixels, size, size, 0, 0);
            t.dock = c.wlr_scene_buffer_create(tree, null);
            if (t.dock) |d| pb.present(d);
            if (t.dock) |d| c.wlr_scene_node_set_position(&d.node, x + width - @as(i32, @intCast(size)), y);
        }

        // The Clip: Logo.WMClip on the clip tile, then wClipIconPaint.
        {
            const clip_tile = try clipMakeTile(icon_tile);
            defer clip_tile.release();
            const icon = loadIcon(src, "Logo", "WMClip", size);
            defer if (icon) |i| i.release();
            t.clip_base = try composeIcon(clip_tile, icon);
            errdefer t.clip_base.?.release();
            const pb = try PixelBuffer.create(size, size);
            defer pb.drop();
            t.clip = c.wlr_scene_buffer_create(tree, &pb.base);
            if (t.clip) |cl| c.wlr_scene_node_set_position(&cl.node, x, y);
            t.paintClip(.{});
        }
        return t;
    }

    /// wClipIconPaint: the Clip's tile, then the workspace's name and
    /// number and the arrows as `state` says.
    pub fn paintClip(t: *Tiles, state: ClipState) void {
        const node = t.clip orelse return;
        const base = t.clip_base orelse return;
        const size = t.theme.icon_size;
        const pb = PixelBuffer.createChrome(size, size) catch return;
        defer pb.drop();
        raster.toCanvas(base, pb.pixels, size, size, 0, 0);
        paintClipText(pb.canvas(), t.theme, t.clip_font, state);
        pb.present(node);
    }

    /// The Clip as the X server shows it after a window covered it, before
    /// wmaker repaints it on Expose: the tile and logo alone where
    /// `cover` covered it, as `state` paints it elsewhere.
    pub fn paintClipBare(t: *Tiles, state: ClipState, cover: Cover) void {
        const node = t.clip orelse return;
        const base = t.clip_base orelse return;
        const size = t.theme.icon_size;
        const pb = PixelBuffer.createChrome(size, size) catch return;
        defer pb.drop();
        raster.toCanvas(base, pb.pixels, size, size, 0, 0);
        paintClipText(pb.canvas(), t.theme, t.clip_font, state);
        const bare = PixelBuffer.create(size, size) catch return;
        defer bare.drop();
        raster.toCanvas(base, bare.pixels, size, size, 0, 0);
        var ox: c_int = 0;
        var oy: c_int = 0;
        _ = c.wlr_scene_node_coords(&node.node, &ox, &oy);
        for (0..size) |py| for (0..size) |px| {
            const x = ox + @as(i32, @intCast(px)) - cover.x;
            const y = oy + @as(i32, @intCast(py)) - cover.y;
            if (!cover.covers(x, y)) continue;
            const i = (py * size + px) * 4;
            pb.pixels[i..][0..4].* = bare.pixels[i..][0..4].*;
        };
        pb.present(node);
    }
};

/// A window over the Clip: its rectangle in layout coordinates and, when
/// shaped, its mask (`width` wide, true where the window is).
pub const Cover = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    mask: ?[]const bool = null,

    fn covers(cv: Cover, x: i32, y: i32) bool {
        if (x < 0 or y < 0 or x >= cv.width or y >= cv.height) return false;
        const m = cv.mask orelse return true;
        const i: usize = @intCast(y * cv.width + x);
        return i < m.len and m[i];
    }
};

/// What wClipIconPaint shows for the current workspace.
pub const ClipState = struct {
    /// 0-based.
    workspace: u32 = 0,
    name: []const u8 = "Workspace 1",
    collapsed: bool = false,
    /// lclip_button_pushed and rclip_button_pushed.
    left_pushed: bool = false,
    right_pushed: bool = false,
    /// ShowClipTitle: the workspace's name under the number.
    show_title: bool = true,
};

/// wClipIconPaint after wIconPaint: the workspace name and number, then
/// paintClipButtons.
pub fn paintClipText(cv: font.Canvas, theme: *const wm_theme.Theme, clip_font: *font.WMFont, state: ClipState) void {
    const icon_size = 64; // ICON_SIZE
    const col16 = if (state.collapsed) theme.cclip_title_color else theme.clip_title_color;
    const color: font.Color = .{ .red = col16.red, .green = col16.green, .blue = col16.blue };
    var nbuf: [16]u8 = undefined;
    const ws_number = std.fmt.bufPrint(&nbuf, "{d}", .{state.workspace + 1}) catch "?";
    const fh: i32 = @intCast(clip_font.height);

    const ty = icon_size - fh - 3;
    if (state.show_title) clip_font.drawString(cv, color, clip_button_size * icon_size / 64, ty, state.name) catch {};
    const nw = clip_font.widthOfString(ws_number) catch 0;
    clip_font.drawString(cv, color, @divTrunc(icon_size / 2 - nw, 2), 2, ws_number) catch {};

    // paintClipButtons: the white triangle of a pushed arrow, then each
    // arrow, a filled triangle and its outline, in the normal Clip title
    // colour (black, draw_gc's colour after a white fill, when pushed).
    const normal = theme.clip_title_color;
    const ink = raster.Color.rgb(@intCast(normal.red >> 8), @intCast(normal.green >> 8), @intCast(normal.blue >> 8));
    const black = raster.Color.rgb(0, 0, 0);
    const white = raster.Color.rgb(255, 255, 255);
    const pt = clip_button_size * icon_size / 64;
    const tp = icon_size - pt;
    const as = pt - 15;
    if (state.right_pushed) {
        triangle(cv, .{ .{ tp + 1, 1 }, .{ icon_size - 2, 1 }, .{ icon_size - 2, pt - 1 } }, white);
    } else if (state.left_pushed) {
        triangle(cv, .{ .{ 1, tp }, .{ pt, icon_size - 2 }, .{ 1, icon_size - 2 } }, white);
    }
    // gc and draw_gc are the same GC: after a pushed fill both arrows are
    // drawn black.
    const arrow = if (state.right_pushed or state.left_pushed) black else ink;
    // On scaled chrome the arrows are drawn at device pixels, their long
    // edge half a pixel out so they cover what the 1x rows cover.
    if (cv.log != null) {
        const rgb: font.Rgb = .{ .r = arrow.red, .g = arrow.green, .b = arrow.blue };
        const r: f32 = icon_size - 5;
        const n: f32 = @floatFromInt(as);
        cv.triangle(.{ .{ r - n - 0.5, 5 }, .{ r, 5 }, .{ r, 5 + n + 0.5 } }, rgb);
        cv.triangle(.{ .{ 5, r - n - 0.5 }, .{ 5, r }, .{ 5 + n + 0.5, r } }, rgb);
        return;
    }
    // Top right: (64-5-as, 5), (58, 5), (58, 4+as).
    var yy: i32 = 5;
    while (yy <= 4 + as) : (yy += 1) {
        const x0 = icon_size - 5 - as + (yy - 5);
        fill(cv, x0, yy, icon_size - 6 - x0 + 1, 1, arrow);
    }
    // Bottom left: (5, 64-5-as), (5, 58), (4+as, 58).
    yy = icon_size - 5 - as;
    while (yy <= icon_size - 6) : (yy += 1) {
        const x1 = 5 + (yy - (icon_size - 5 - as));
        fill(cv, 5, yy, x1 - 5 + 1, 1, arrow);
    }
}

/// XFillPolygon of a triangle as the X server's miFillConvexPoly fills it:
/// each scanline y from the top vertex to the one above the bottom vertex,
/// with its edges sampled at y, takes the pixels from ceil(left) up to
/// ceil(right) - 1.
/// fillTriangle at 1x, or the same triangle at device pixels on scaled
/// chrome.
fn triangle(cv: font.Canvas, p: [3][2]i32, col: raster.Color) void {
    if (cv.log == null) return fillTriangle(cv, p, col);
    var f: [3][2]f32 = undefined;
    for (p, 0..) |v, i| f[i] = .{ @floatFromInt(v[0]), @floatFromInt(v[1]) };
    cv.triangle(f, .{ .r = col.red, .g = col.green, .b = col.blue });
}

fn fillTriangle(cv: font.Canvas, p: [3][2]i32, col: raster.Color) void {
    var ymin = p[0][1];
    var ymax = p[0][1];
    for (p) |q| {
        ymin = @min(ymin, q[1]);
        ymax = @max(ymax, q[1]);
    }
    var y = ymin;
    while (y < ymax) : (y += 1) {
        const fy: f64 = @floatFromInt(y);
        var xl: f64 = std.math.inf(f64);
        var xr: f64 = -std.math.inf(f64);
        for (0..3) |i| {
            const a = p[i];
            const b = p[(i + 1) % 3];
            if (a[1] == b[1] or y < @min(a[1], b[1]) or y > @max(a[1], b[1])) continue;
            const t = (fy - @as(f64, @floatFromInt(a[1]))) / @as(f64, @floatFromInt(b[1] - a[1]));
            const x = @as(f64, @floatFromInt(a[0])) + t * @as(f64, @floatFromInt(b[0] - a[0]));
            xl = @min(xl, x);
            xr = @max(xr, x);
        }
        if (xl > xr) continue;
        const x0: i32 = @intFromFloat(@ceil(xl));
        const x1: i32 = @intFromFloat(@ceil(xr));
        fill(cv, x0, y, x1 - x0, 1, col);
    }
}
