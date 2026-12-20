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

/// Device pixels per logical pixel waystep draws its own chrome at: the
/// highest output scale (Server.updateScale sets it).
pub var chrome_scale: f32 = 1;

/// Whether buffers with alpha reach wlroots as ARGB8888 copies: GLES2 and
/// Pixman read ABGR8888 as it is (Server sets it).
pub var argb_alpha = true;

/// The images chrome draws, scaled to the sizes it draws them at and kept
/// from one paint to the next.
pub var images: raster.ImageCache = .{ .gpa = gpa };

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

    /// A buffer for chrome `width` x `height` logical pixels, painted
    /// through `canvas` straight at the device pixels of the chrome
    /// scale and shown at its logical size.
    pub fn createChrome(width: u32, height: u32) !*PixelBuffer {
        const b = try create(devicePixels(width, chrome_scale), devicePixels(height, chrome_scale));
        b.scale = chrome_scale;
        if (chrome_scale != 1) {
            b.logical_w = width;
            b.logical_h = height;
        }
        return b;
    }

    /// Like `createChrome`, cleared to transparent with the alpha used.
    pub fn createChromeAlpha(width: u32, height: u32) !*PixelBuffer {
        const b = try createChrome(width, height);
        b.format = c.DRM_FORMAT_ABGR8888;
        @memset(b.pixels, 0);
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
        return .{ .width = b.width, .height = b.height, .pixels = b.pixels, .scale = b.scale, .images = &images };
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
