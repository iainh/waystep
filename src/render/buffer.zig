//! PixelBuffer: a wlr_buffer over an opaque RGBA canvas (font.Canvas
//! layout: R, G, B, A bytes, rows packed), which is DRM_FORMAT_XBGR8888 in
//! memory. Frame parts and dock tiles paint into one and show it with a
//! wlr_scene_buffer.

const std = @import("std");
const c = @import("c");
const font = @import("font.zig");

const gpa = std.heap.c_allocator;

pub const PixelBuffer = struct {
    base: c.struct_wlr_buffer,
    pixels: []u8,
    width: u32,
    height: u32,
    /// DRM_FORMAT_XBGR8888, or DRM_FORMAT_ABGR8888 (premultiplied) for a
    /// buffer with transparent parts.
    format: u32 = c.DRM_FORMAT_XBGR8888,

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

    /// Like `create`, cleared to transparent, with the alpha bytes used.
    pub fn createAlpha(width: u32, height: u32) !*PixelBuffer {
        const b = try create(width, height);
        b.format = c.DRM_FORMAT_ABGR8888;
        @memset(b.pixels, 0);
        return b;
    }

    pub fn canvas(b: *PixelBuffer) font.Canvas {
        return .{ .width = b.width, .height = b.height, .pixels = b.pixels };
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
        gpa.free(b.pixels);
        gpa.destroy(b);
    }

    fn beginAccess(buf: [*c]c.struct_wlr_buffer, flags: u32, data: [*c]?*anyopaque, format: [*c]u32, stride: [*c]usize) callconv(.c) bool {
        if (flags & c.WLR_BUFFER_DATA_PTR_ACCESS_WRITE != 0) return false;
        const b = fromBase(buf);
        data.* = b.pixels.ptr;
        format.* = b.format;
        stride.* = @as(usize, b.width) * 4;
        return true;
    }

    fn endAccess(_: [*c]c.struct_wlr_buffer) callconv(.c) void {}
};
