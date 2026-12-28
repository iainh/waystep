//! PixelBuffer: a wlr_buffer over an opaque RGBA canvas (font.Canvas
//! layout: R, G, B, A bytes, rows packed), which is DRM_FORMAT_XBGR8888 in
//! memory. Frame parts and dock tiles paint into one and show it with a
//! scene.Buffer. A buffer with transparent parts is DRM_FORMAT_ABGR8888 in
//! memory; on Vulkan it reaches wlroots as a DRM_FORMAT_ARGB8888 copy
//! (B, G, R, A): wlroots' Vulkan renderer on the Asahi driver draws
//! nothing for ABGR8888.

const std = @import("std");
const c = @import("c");
const scene = @import("../scene.zig");
const font = @import("wstk").font;
const raster = @import("wstk").raster;

const gpa = @import("../alloc.zig").gpa;

/// Highest output scale for shared assets such as cursor themes.
pub var chrome_scale: f32 = 1;

/// Whether buffers with alpha reach wlroots as ARGB8888 copies: GLES2 and
/// Pixman read ABGR8888 as it is (Server sets it).
pub var argb_alpha = true;

/// The images chrome draws, scaled to the sizes it draws them at and kept
/// from one paint to the next.
pub var images: raster.ImageCache = .{ .gpa = gpa };

const xinerama = @import("../wm/xinerama.zig");
pub const Grid = struct { rect: xinerama.Rect, scale: f32 };
var grids: [xinerama.max_heads]Grid = undefined;
var count: usize = 0;

pub fn setGrids(outputs: []const Grid) bool {
    if (count == outputs.len) {
        for (grids[0..count], outputs) |old, new| {
            if (!std.meta.eql(old, new)) break;
        } else return false;
    }
    count = outputs.len;
    @memcpy(grids[0..count], outputs);
    return true;
}

/// Keep a tree together on the grid covering most of it. The first
/// output wins ties, including when the tree is entirely off screen.
pub fn chromeFor(x: i32, y: i32, w: i32, h: i32) Chrome {
    var best: i64 = -1;
    var chrome: Chrome = .{};
    for (grids[0..count]) |grid| {
        const area = xinerama.intersectionArea(grid.rect, .{ .x = x, .y = y, .w = @max(w, 1), .h = @max(h, 1) });
        if (area <= best) continue;
        best = area;
        chrome = .{ .scale = grid.scale, .x0 = grid.rect.x, .y0 = grid.rect.y };
    }
    return chrome;
}

test "a frame follows the largest intersection, including on offset heads" {
    defer _ = setGrids(&.{});
    _ = setGrids(&.{
        .{ .rect = .{ .x = -801, .y = 1, .w = 800, .h = 600 }, .scale = 1.5 },
        .{ .rect = .{ .x = -1, .y = 101, .w = 800, .h = 600 }, .scale = 2 },
    });
    const tie = chromeFor(-51, 101, 100, 80);
    try std.testing.expectEqual(1.5, tie.scale);
    try std.testing.expectEqual([2]i32{ -51, 103 }, tie.snap(.{ -51, 103 }, -50, 102));
    try std.testing.expectEqual(2, chromeFor(-50, 101, 100, 80).scale);
    try std.testing.expectEqual(1.5, chromeFor(-50, 61, 100, 80).scale);
}

/// The fewest logical pixels that are a whole number of device pixels at
/// `scale`; 1 when that takes more than 8, where snapping would move
/// things too far.
pub fn gridStep(scale: f32) i32 {
    var k: i32 = 1;
    while (k <= 8) : (k += 1) {
        const d = @as(f32, @floatFromInt(k)) * scale;
        if (@abs(d - @round(d)) < 1e-3) return k;
    }
    return 1;
}

pub const Chrome = struct {
    scale: f32 = 1,
    x0: i32 = 0,
    y0: i32 = 0,

    pub fn create(self: Chrome, width: u32, height: u32) !*PixelBuffer {
        return self.createAt(0, 0, width, height);
    }

    pub fn createAlpha(self: Chrome, width: u32, height: u32) !*PixelBuffer {
        const b = try self.create(width, height);
        b.format = c.DRM_FORMAT_ABGR8888;
        @memset(b.pixels, 0);
        return b;
    }

    /// Round both edges from the tree's origin so adjacent parts meet.
    pub fn createAt(self: Chrome, x: i32, y: i32, width: u32, height: u32) !*PixelBuffer {
        const dw = font.Canvas.devFrom(x, @intCast(width), self.scale);
        const dh = font.Canvas.devFrom(y, @intCast(height), self.scale);
        const b = try PixelBuffer.create(@intCast(@max(dw, 1)), @intCast(@max(dh, 1)));
        b.scale = self.scale;
        b.base_x = x;
        b.base_y = y;
        if (self.scale != 1) {
            b.logical_w = width;
            b.logical_h = height;
        }
        return b;
    }

    /// (x, y) moved onto the device pixel grid, where a tree of chrome shows
    /// each part unresampled at a fractional scale: to the nearest point, and
    /// halfway between two to the side of `from`, where the thing stands now.
    /// A thing dragged one way never steps back, as it would if snapping
    /// rounded away from where it stands.
    pub fn snap(self: Chrome, from: [2]i32, x: i32, y: i32) [2]i32 {
        const k = gridStep(self.scale);
        return .{ snapAxis(x, from[0], self.x0, k), snapAxis(y, from[1], self.y0, k) };
    }

    /// Puts a node of chrome found by the scene's hit test, not by its
    /// position, at `snap` of (x, y).
    pub fn place(self: Chrome, n: *scene.Node, x: i32, y: i32) void {
        const p = self.snap(.{ n.x, n.y }, x, y);
        n.setPosition(p[0], p[1]);
    }
};

fn snapAxis(v: i32, from: i32, origin: i32, k: i32) i32 {
    const below = origin + @divFloor(v - origin, k) * k;
    const up = below + k - v;
    if (v - below != up) return if (v - below < up) below else below + k;
    return if (from >= v) below + k else below;
}

test "snap to an output's grid" {
    var grid: Chrome = .{ .scale = 1.5, .x0 = 683 };
    try std.testing.expectEqual(2, gridStep(grid.scale));
    // On the grid, from the output's corner.
    try std.testing.expectEqual([2]i32{ 683, 0 }, grid.snap(.{ 0, 0 }, 683, 0));
    // Halfway between two points: the side it stands on.
    try std.testing.expectEqual([2]i32{ 683, 0 }, grid.snap(.{ 683, 0 }, 684, -1));
    try std.testing.expectEqual([2]i32{ 685, -2 }, grid.snap(.{ 685, -2 }, 684, -1));
    // Elsewhere the nearer point, whichever side it stands on.
    try std.testing.expectEqual(4, gridStep(1.75));
    grid.scale = 1.75;
    try std.testing.expectEqual([2]i32{ 683, 4 }, grid.snap(.{ 681, 5 }, 681, 5));
    try std.testing.expectEqual([2]i32{ 687, 4 }, grid.snap(.{ 683, 0 }, 686, 3));
    // Dragged right a pixel at a time, from what it showed last: it
    // never steps back.
    var at: i32 = 683;
    var x: i32 = 683;
    while (x < 700) : (x += 1) {
        const next = grid.snap(.{ at, 0 }, x, 0)[0];
        try std.testing.expect(next >= at);
        at = next;
    }
    try std.testing.expectEqual(1, gridStep(2));
}

/// `v` logical pixels at `scale`.
pub fn devicePixels(v: u32, scale: f32) u32 {
    if (scale == 1) return v;
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(v)) * scale))));
}

pub const PixelBuffer = struct {
    base: c.struct_wlr_buffer,
    pixels: []u8,
    width: u32,
    height: u32,
    /// DRM_FORMAT_XBGR8888, or DRM_FORMAT_ABGR8888 (premultiplied) for a
    /// buffer with transparent parts.
    format: u32 = c.DRM_FORMAT_XBGR8888,
    /// The size it shows at in logical pixels, when it holds device
    /// pixels for a scaled output; 0 when it is shown 1:1.
    logical_w: u32 = 0,
    logical_h: u32 = 0,
    /// Device pixels per logical pixel of its canvas: chrome is painted
    /// at the chrome scale, straight at device pixels.
    scale: f32 = 1,
    /// Where its pixels' corner lies in the tree that places it, in
    /// logical pixels: its device size and its canvas's device
    /// coordinates are rounded from the tree's corner, as the scene
    /// rounds them, so it shows unresampled when the tree sits on a
    /// device pixel (`snap`).
    base_x: i32 = 0,
    base_y: i32 = 0,
    /// The ARGB8888 copy of an ABGR8888 buffer that wlroots reads, made
    /// again on each read so that it follows later painting.
    argb: []u8 = &.{},

    const impl: c.struct_wlr_buffer_impl = .{
        .destroy = destroy,
        .begin_data_ptr_access = beginAccess,
        .end_data_ptr_access = endAccess,
    };

    /// A width x height buffer, cleared to opaque black. The caller owns
    /// one reference: hand it to a scene buffer, then `drop` it.
    pub fn create(width: u32, height: u32) !*PixelBuffer {
        if (width == 0 or height == 0) return error.InvalidSize;
        const b = try gpa.create(PixelBuffer);
        errdefer gpa.destroy(b);
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        var i: usize = 0;
        while (i < pixels.len) : (i += 4) pixels[i..][0..4].* = .{ 0, 0, 0, 0xff };
        b.* = .{ .base = .{}, .pixels = pixels, .width = width, .height = height };
        c.wlr_buffer_init(&b.base, &impl, @intCast(width), @intCast(height));
        return b;
    }

    /// Shows the buffer on `sb`, painted. The caller keeps its reference.
    pub fn present(b: *PixelBuffer, sb: *scene.Buffer) void {
        b.showOn(sb);
        images.sweep();
    }

    /// A new buffer like `b`, with its pixels, to change part of and show
    /// with `presentDamaged`.
    pub fn copy(b: *const PixelBuffer) !*PixelBuffer {
        const n = try create(b.width, b.height);
        @memcpy(n.pixels, b.pixels);
        n.format = b.format;
        n.logical_w = b.logical_w;
        n.logical_h = b.logical_h;
        n.scale = b.scale;
        n.base_x = b.base_x;
        n.base_y = b.base_y;
        return n;
    }

    /// Shows the buffer on `sb` in place of the copy it was made from,
    /// changed only in `d` (device pixels).
    pub fn presentDamaged(b: *PixelBuffer, sb: *scene.Buffer, d: font.Canvas.Clip) void {
        const x0 = @max(d.x0, 0);
        const y0 = @max(d.y0, 0);
        const x1 = @min(d.x1, @as(i32, @intCast(b.width)));
        const y1 = @min(d.y1, @as(i32, @intCast(b.height)));
        if (x1 <= x0 or y1 <= y0) return b.present(sb);
        sb.setBufferDamaged(&b.base, x0, y0, @intCast(x1 - x0), @intCast(y1 - y0));
        sb.setDestSize(@intCast(b.logical_w), @intCast(b.logical_h));
        images.sweep();
    }

    /// Like `create`, cleared to transparent, with the alpha bytes used.
    pub fn createAlpha(width: u32, height: u32) !*PixelBuffer {
        const b = try create(width, height);
        b.format = c.DRM_FORMAT_ABGR8888;
        @memset(b.pixels, 0);
        return b;
    }

    /// The canvas to paint on: laid out in logical pixels, set at the
    /// buffer's device pixels.
    pub fn canvas(b: *PixelBuffer) font.Canvas {
        return .{ .width = b.width, .height = b.height, .pixels = b.pixels, .scale = b.scale, .images = &images, .base_x = b.base_x, .base_y = b.base_y };
    }

    /// The logical size it shows at.
    pub fn logicalWidth(b: *const PixelBuffer) u32 {
        return if (b.logical_w != 0) b.logical_w else b.width;
    }

    pub fn logicalHeight(b: *const PixelBuffer) u32 {
        return if (b.logical_h != 0) b.logical_h else b.height;
    }

    /// Shows the buffer on a scene buffer, at its logical size when it is
    /// scaled.
    pub fn showOn(b: *PixelBuffer, sb: *scene.Buffer) void {
        sb.setBuffer(&b.base);
        sb.setDestSize(@intCast(b.logical_w), @intCast(b.logical_h));
    }

    /// Gives up the caller's reference.
    pub fn drop(b: *PixelBuffer) void {
        c.wlr_buffer_drop(&b.base);
    }

    fn fromBase(buf: [*c]c.struct_wlr_buffer) *PixelBuffer {
        const base: *c.struct_wlr_buffer = @ptrCast(buf);
        return @fieldParentPtr("base", base);
    }

    fn destroy(buf: [*c]c.struct_wlr_buffer) callconv(.c) void {
        const b = fromBase(buf);
        gpa.free(b.argb);
        gpa.free(b.pixels);
        gpa.destroy(b);
    }

    fn beginAccess(buf: [*c]c.struct_wlr_buffer, flags: u32, data: [*c]?*anyopaque, format: [*c]u32, stride: [*c]usize) callconv(.c) bool {
        if (flags & c.WLR_BUFFER_DATA_PTR_ACCESS_WRITE != 0) return false;
        const b = fromBase(buf);
        data.* = b.pixels.ptr;
        format.* = b.format;
        stride.* = @as(usize, b.width) * 4;
        if (b.format == c.DRM_FORMAT_ABGR8888 and argb_alpha) {
            if (b.argb.len == 0) b.argb = gpa.alloc(u8, b.pixels.len) catch return true;
            for (0..b.pixels.len / 4) |i| {
                const p = b.pixels[i * 4 ..][0..4];
                b.argb[i * 4 ..][0..4].* = .{ p[2], p[1], p[0], p[3] };
            }
            data.* = b.argb.ptr;
            format.* = c.DRM_FORMAT_ARGB8888;
        }
        return true;
    }

    fn endAccess(_: [*c]c.struct_wlr_buffer) callconv(.c) void {}
};
