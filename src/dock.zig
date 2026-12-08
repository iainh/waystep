//! The Dock and Clip main tiles, drawn as Window Maker draws them at
//! startup: the icon tile (IconBack), wClipMakeTile's clip tile, the
//! Logo.WMDock and Logo.WMClip icons from WMWindowAttributes combined in
//! (icon_update_pixmap), and wClipIconPaint's workspace name, number and
//! arrows. They do not react to clicks yet.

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

const gpa = std.heap.c_allocator;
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

    pub fn deinit(t: *Tiles) void {
        if (t.dock) |d| c.wlr_scene_node_destroy(&d.node);
        if (t.clip) |cl| c.wlr_scene_node_destroy(&cl.node);
        t.* = .{};
    }

    /// Draws both tiles: the Clip at (x, y) and the Dock at
    /// (x + width - icon_size, y), on `tree`.
    pub fn create(tree: *c.struct_wlr_scene_tree, theme: *const wm_theme.Theme, clip_font: *font.WMFont, src: IconSource, x: i32, y: i32, width: i32) !Tiles {
        const size = theme.icon_size;
        const icon_tile = try theme.renderIconTile();
        defer icon_tile.release();
        var t: Tiles = .{};

        // The Dock: Logo.WMDock on the icon tile.
        {
            const icon = loadIcon(src, "Logo", "WMDock", size);
            defer if (icon) |i| i.release();
            const img = try composeIcon(icon_tile, icon);
            defer img.release();
            const pb = try PixelBuffer.create(size, size);
            defer pb.drop();
            raster.toCanvas(img, pb.pixels, size, size, 0, 0);
            t.dock = c.wlr_scene_buffer_create(tree, &pb.base);
            if (t.dock) |d| c.wlr_scene_node_set_position(&d.node, x + width - @as(i32, @intCast(size)), y);
        }

        // The Clip: Logo.WMClip on the clip tile, then wClipIconPaint.
        {
            const clip_tile = try clipMakeTile(icon_tile);
            defer clip_tile.release();
            const icon = loadIcon(src, "Logo", "WMClip", size);
            defer if (icon) |i| i.release();
            const img = try composeIcon(clip_tile, icon);
            defer img.release();
            const pb = try PixelBuffer.create(size, size);
            defer pb.drop();
            raster.toCanvas(img, pb.pixels, size, size, 0, 0);
            paintClip(pb.canvas(), theme, clip_font);
            t.clip = c.wlr_scene_buffer_create(tree, &pb.base);
            if (t.clip) |cl| c.wlr_scene_node_set_position(&cl.node, x, y);
        }
        return t;
    }
};

/// wClipIconPaint for the first workspace, with the Clip not collapsed and
/// no button pushed.
fn paintClip(cv: font.Canvas, theme: *const wm_theme.Theme, clip_font: *font.WMFont) void {
    const icon_size = 64; // ICON_SIZE
    const col16 = theme.clip_title_color;
    const color: font.Color = .{ .red = col16.red, .green = col16.green, .blue = col16.blue };
    // The name of a workspace made at startup; WMState renames it later
    // without repainting the Clip.
    const ws_name = "Workspace 1";
    const ws_number = "1";
    const fh: i32 = @intCast(clip_font.height);

    // ShowClipTitle = YES.
    const ty = icon_size - fh - 3;
    clip_font.drawString(cv, color, clip_button_size * icon_size / 64, ty, ws_name) catch {};
    const nw = clip_font.widthOfString(ws_number) catch 0;
    clip_font.drawString(cv, color, @divTrunc(icon_size / 2 - nw, 2), 2, ws_number) catch {};

    // paintClipButtons: two arrows, each a filled triangle and its outline.
    const ink = raster.Color.rgb(@intCast(col16.red >> 8), @intCast(col16.green >> 8), @intCast(col16.blue >> 8));
    const pt = clip_button_size * icon_size / 64;
    const as = pt - 15;
    // Top right: (64-5-as, 5), (58, 5), (58, 4+as).
    var yy: i32 = 5;
    while (yy <= 4 + as) : (yy += 1) {
        const x0 = icon_size - 5 - as + (yy - 5);
        fill(cv, x0, yy, icon_size - 6 - x0 + 1, 1, ink);
    }
    // Bottom left: (5, 64-5-as), (5, 58), (4+as, 58).
    yy = icon_size - 5 - as;
    while (yy <= icon_size - 6) : (yy += 1) {
        const x1 = 5 + (yy - (icon_size - 5 - as));
        fill(cv, 5, yy, x1 - 5 + 1, 1, ink);
    }
}
