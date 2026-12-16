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

const gpa = @import("../alloc.zig").gpa;

/// Device pixels per logical pixel waystep draws its own chrome at: the
/// highest output scale (Server.updateScale sets it).
pub var chrome_scale: f32 = 1;

/// Whether buffers with alpha reach wlroots as ARGB8888 copies: GLES2 and
/// Pixman read ABGR8888 as it is (Server sets it).
pub var argb_alpha = true;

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
    /// For chrome painted at a scale: the text and lines painted on it, drawn again
    /// at device pixels when it is shown.
    log: ?*font.DeviceLog = null,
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

    /// A buffer for chrome painted in logical pixels and shown with
    /// `present` at the chrome scale.
    pub fn createChrome(width: u32, height: u32) !*PixelBuffer {
        const b = try create(width, height);
        if (chrome_scale != 1) {
            const l = gpa.create(font.DeviceLog) catch {
                b.drop();
                return error.OutOfMemory;
            };
            l.* = .{ .gpa = gpa, .scale = chrome_scale };
            b.log = l;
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

    /// Shows the buffer on `sb` at the chrome scale: as it is at scale 1,
    /// else made bigger with its text drawn at device pixels. The caller
    /// keeps its reference.
    pub fn present(b: *PixelBuffer, sb: *scene.Buffer) void {
        if (chrome_scale != 1) if (b.scaledCopy(chrome_scale, b.log, 0, 0)) |d| {
            defer d.drop();
            return d.showOn(sb);
        };
        b.showOn(sb);
    }

    /// Like `create`, cleared to transparent, with the alpha bytes used.
    pub fn createAlpha(width: u32, height: u32) !*PixelBuffer {
        const b = try create(width, height);
        b.format = c.DRM_FORMAT_ABGR8888;
        @memset(b.pixels, 0);
        return b;
    }

    pub fn canvas(b: *PixelBuffer) font.Canvas {
        return .{ .width = b.width, .height = b.height, .pixels = b.pixels, .log = b.log };
    }

    /// Shows the buffer on a scene buffer, at its logical size when it is
    /// scaled.
    pub fn showOn(b: *PixelBuffer, sb: *scene.Buffer) void {
        sb.setBuffer(&b.base);
        sb.setDestSize(@intCast(b.logical_w), @intCast(b.logical_h));
    }

    /// The buffer painted at logical size, made into one at `scale`:
    /// each logical pixel becomes the device pixels it covers, then the
    /// text and lines in `log` are drawn again at device pixels, moved by
    /// (dx, dy). Takes over the caller's reference to `b`; at scale 1
    /// returns it unchanged.
    pub fn toScale(b: *PixelBuffer, scale: f32, log: ?*const font.DeviceLog, dx: i32, dy: i32) *PixelBuffer {
        if (scale == 1) return b;
        const d = b.scaledCopy(scale, log, dx, dy) orelse return b;
        b.drop();
        return d;
    }

    /// The device-pixel copy `toScale` makes, without giving up `b`.
    fn scaledCopy(b: *PixelBuffer, scale: f32, log: ?*const font.DeviceLog, dx: i32, dy: i32) ?*PixelBuffer {
        const dw: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(b.width)) * scale))));
        const dh: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(b.height)) * scale))));
        const d = create(dw, dh) catch return null;
        d.format = b.format;
        // The source column of each device column is worked out once, and
        // a device row from the same source row as the one above is a copy
        // of it.
        const cols = gpa.alloc(u32, dw) catch {
            d.drop();
            return null;
        };
        defer gpa.free(cols);
        for (cols, 0..) |*col, x| col.* = @min(b.width - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(x)) / scale)));
        const src = std.mem.bytesAsSlice([4]u8, b.pixels);
        const dst = std.mem.bytesAsSlice([4]u8, d.pixels);
        var prev_sy: ?u32 = null;
        for (0..dh) |y| {
            const sy = @min(b.height - 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(y)) / scale)));
            const row = dst[y * dw ..][0..dw];
            if (prev_sy == sy) {
                @memcpy(row, dst[(y - 1) * dw ..][0..dw]);
                continue;
            }
            const srow = src[@as(usize, sy) * b.width ..][0..b.width];
            for (row, cols) |*p, col| p.* = srow[col];
            prev_sy = sy;
        }
        d.logical_w = b.width;
        d.logical_h = b.height;
        if (log) |l| {
            var cv = d.canvas();
            cv.scale = scale;
            l.replay(cv, dx, dy);
        }
        return d;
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
        if (b.log) |l| {
            l.deinit();
            gpa.destroy(l);
        }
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
