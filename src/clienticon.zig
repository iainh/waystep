//! Icons that clients supply: the best image of a _NET_WM_ICON set
//! (wmspec.c's findBestIcon, which EnforceIconMargin changes), a WM_HINTS
//! icon pixmap and mask read back from the X server (wrlib's
//! RCreateImageFromXImage), the XPM files the icon cache saves them as
//! (wrlib's RSaveXPM), and, for Wayland windows, which have no
//! equivalent in Window Maker, xdg-toplevel-icon buffers and the icon an
//! app_id's desktop entry names.

const std = @import("std");
const c = @import("c");
const raster = @import("render/raster.zig");
const Image = raster.Image;
const icon_paint = @import("wm/icon.zig");

/// The size findBestIcon looks for: IconSize, or with EnforceIconMargin
/// 75% of it rounded down to a multiple of 4, which leaves room for the
/// miniwindow title.
pub fn wantedSize(icon_size: i32, enforce_margin: bool) i32 {
    if (!enforce_margin) return icon_size;
    const w: i32 = @intFromFloat(@as(f64, @floatFromInt(icon_size)) * 0.75 + 0.5);
    return (w >> 2) << 2;
}

/// makeRImageFromARGBData: `data` starts with the width and height.
fn fromArgb(gpa: std.mem.Allocator, data: []const u32) ?*Image {
    const w = data[0];
    const h = data[1];
    if (w == 0 or h == 0) return null;
    const n = @as(usize, w) * h;
    if (data.len < n + 2) return null;
    const img = Image.create(gpa, w, h, true) catch return null;
    const px = img.pixels();
    for (data[2 .. n + 2], 0..) |p, i| {
        px[i * 4 + 3] = @truncate(p >> 24);
        px[i * 4 + 0] = @truncate(p >> 16);
        px[i * 4 + 1] = @truncate(p >> 8);
        px[i * 4 + 2] = @truncate(p);
    }
    return img;
}

/// get_window_image_from_x11's image of a _NET_WM_ICON property (32-bit
/// items): findBestIcon, then wIconValidateIconSize. Icons of the wanted
/// size or smaller are used as they are, the closest first; otherwise the
/// largest is scaled down to the wanted size.
pub fn bestIcon(gpa: std.mem.Allocator, data: []const u32, icon_size: i32, enforce_margin: bool) ?*Image {
    if (data.len < 2) return null;
    const wanted = wantedSize(icon_size, enforce_margin);
    var best: ?usize = null;
    var best_d: i64 = @as(i64, wanted) * wanted * 2;
    var i: usize = 0;
    while (i < data.len - 1) {
        const sx: i64 = @as(i32, @bitCast(data[i]));
        const sy: i64 = @as(i32, @bitCast(data[i + 1]));
        if (sx < 1 or sy < 1) break;
        if (sx <= wanted and sy <= wanted) {
            const dx = wanted - sx;
            const dy = wanted - sy;
            const d = dx * dx + dy * dy;
            if (d < best_d) {
                best = i;
                best_d = d;
            }
        }
        i += @intCast(sx * sy + 2);
    }
    const img = blk: {
        if (best) |b| break :blk fromArgb(gpa, data[b..]) orelse return null;
        // Scale down the largest icon.
        var largest: u64 = 0;
        i = 0;
        while (i < data.len - 1) {
            const size = @as(u64, data[i]) * data[i + 1];
            if (size == 0) break;
            if (size > largest) {
                best = i;
                largest = size;
            }
            i += @intCast(size + 2);
        }
        const src = fromArgb(gpa, data[(best orelse return null)..]) orelse return null;
        defer src.release();
        const wf: f64 = @floatFromInt(wanted);
        const sw: f64 = @floatFromInt(src.width);
        const sh: f64 = @floatFromInt(src.height);
        const scaled = if (src.width > src.height)
            raster.scaleImage(src, @intCast(wanted), @intFromFloat(wf / sw * sh))
        else
            raster.scaleImage(src, @intFromFloat(wf / sh * sw), @intCast(wanted));
        break :blk scaled catch return null;
    };
    return icon_paint.validateIconSize(img, @intCast(icon_size));
}

/// A ZPixmap XImage as XGetImage returns it.
pub const ZImage = struct {
    width: u32,
    height: u32,
    depth: u8,
    bits_per_pixel: u8,
    /// Bytes per scanline, with its padding.
    stride: usize,
    data: []const u8,
    lsb_first: bool = true,
    /// bitmap_format_bit_order, for 1-bit images.
    bitmap_lsb_first: bool = true,

    /// XGetPixel.
    pub fn pixel(z: *const ZImage, x: u32, y: u32) u32 {
        const row = z.data[y * z.stride ..];
        switch (z.bits_per_pixel) {
            1 => {
                const byte = row[x / 8];
                const bit: u3 = @intCast(x % 8);
                return if (z.bitmap_lsb_first) (byte >> bit) & 1 else (byte >> (7 - bit)) & 1;
            },
            8 => return row[x],
            16 => {
                const b = row[x * 2 ..][0..2];
                return if (z.lsb_first) @as(u32, b[0]) | @as(u32, b[1]) << 8 else @as(u32, b[1]) | @as(u32, b[0]) << 8;
            },
            24 => {
                const b = row[x * 3 ..][0..3];
                return if (z.lsb_first) @as(u32, b[0]) | @as(u32, b[1]) << 8 | @as(u32, b[2]) << 16 else @as(u32, b[2]) | @as(u32, b[1]) << 8 | @as(u32, b[0]) << 16;
            },
            else => {
                const b = row[x * 4 ..][0..4];
                return if (z.lsb_first) std.mem.readInt(u32, b, .little) else std.mem.readInt(u32, b, .big);
            },
        }
    }
};

fn shifts(mask: u32) i32 {
    var m = mask;
    var i: i32 = 0;
    while (m != 0) : (m >>= 1) i += 1;
    return i;
}

fn normalize(p: u32, mask: u32, shift: i32) u8 {
    const v = p & mask;
    return @truncate(if (shift > 0) v >> @intCast(shift) else v << @intCast(-shift));
}

/// RCreateImageFromXImage, for a TrueColor screen of depth `depth` with
/// the given channel masks: 1-bit images are black on white, and a mask
/// makes the image RGBA, opaque where the mask is set.
pub fn fromZImage(gpa: std.mem.Allocator, img: *const ZImage, mask: ?*const ZImage, depth: u8, masks: [3]u32) ?*Image {
    const out = Image.create(gpa, img.width, img.height, mask != null) catch return null;
    const ch: usize = if (mask != null) 4 else 3;
    const px = out.pixels();
    const rs = shifts(masks[0]) - 8;
    const gs = shifts(masks[1]) - 8;
    const bs = shifts(masks[2]) - 8;
    _ = depth;
    var d: usize = 0;
    for (0..img.height) |y| for (0..img.width) |x| {
        const p = img.pixel(@intCast(x), @intCast(y));
        if (img.depth == 1) {
            const v: u8 = if (p != 0) 0 else 0xff;
            px[d] = v;
            px[d + 1] = v;
            px[d + 2] = v;
        } else {
            px[d] = normalize(p, masks[0], rs);
            px[d + 1] = normalize(p, masks[1], gs);
            px[d + 2] = normalize(p, masks[2], bs);
        }
        d += ch;
    };
    if (mask) |m| {
        var a: usize = 3;
        for (0..img.height) |y| for (0..img.width) |x| {
            const set = y < m.height and x < m.width and m.width <= img.width and m.pixel(@intCast(x), @intCast(y)) != 0;
            px[a] = if (set) 0xff else 0;
            a += 4;
        };
    }
    return out;
}

/// I2CHAR.
fn indexChar(i: u32) u8 {
    return @intCast(if (i < 12) i + '0' else if (i < 38) i + 'A' - 12 else i + 'a' - 38);
}

/// RSaveXPM: the file, byte for byte as wrlib writes it. Pixels with
/// alpha 127 or less are transparent ("None").
pub fn xpmText(gpa: std.mem.Allocator, img: *const Image) ![]u8 {
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(gpa);
    var index: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer index.deinit(gpa);
    const alpha = img.hasAlpha();
    const ch: usize = img.channels();
    const px = img.pixels();
    const n = @as(usize, img.width) * img.height;
    for (0..n) |i| {
        const p = px[i * ch ..];
        if (alpha and p[3] <= 127) continue;
        const rgb = @as(u32, p[0]) << 16 | @as(u32, p[1]) << 8 | p[2];
        const r = try index.getOrPut(gpa, rgb);
        if (!r.found_existing) {
            r.value_ptr.* = @intCast(order.items.len);
            try order.append(gpa, rgb);
        }
    }
    // The colour list is built newest first.
    const count: u32 = @intCast(order.items.len + @intFromBool(alpha));
    var cpp: u5 = 1;
    while ((@as(u64, 1) << (@as(u6, cpp) * 6)) < count) cpp += 1;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const w = struct {
        fn code(o: *std.ArrayList(u8), a: std.mem.Allocator, idx: u32, len: u5) !void {
            var v = idx;
            for (0..len) |_| {
                try o.append(a, indexChar(v & 63));
                v >>= 6;
            }
        }
    };
    try out.print(gpa, "/* XPM */\nstatic char *image[] = {{\n\"{d} {d} {d} {d}\",\n", .{ img.width, img.height, count, cpp });
    if (alpha) {
        try out.append(gpa, '"');
        try out.appendNTimes(gpa, ' ', cpp);
        try out.appendSlice(gpa, " c None\",\n");
    }
    const total: u32 = @intCast(order.items.len);
    var k = total;
    while (k > 0) {
        k -= 1;
        const rgb = order.items[k];
        try out.append(gpa, '"');
        try w.code(&out, gpa, total - 1 - k, cpp);
        try out.print(gpa, " c #{x:0>2}{x:0>2}{x:0>2}\",\n", .{ rgb >> 16, (rgb >> 8) & 0xff, rgb & 0xff });
    }
    for (0..img.height) |y| {
        try out.append(gpa, '"');
        for (0..img.width) |x| {
            const p = px[(y * img.width + x) * ch ..];
            if (alpha and p[3] <= 127) {
                try out.appendNTimes(gpa, ' ', cpp);
            } else {
                const rgb = @as(u32, p[0]) << 16 | @as(u32, p[1]) << 8 | p[2];
                try w.code(&out, gpa, total - 1 - index.get(rgb).?, cpp);
            }
        }
        try out.appendSlice(gpa, if (y < img.height - 1) "\",\n" else "\"};\n");
    }
    return out.toOwnedSlice(gpa);
}

/// RSaveImage(image, path, "XPM").
pub fn saveXpm(gpa: std.mem.Allocator, img: *const Image, path: [:0]const u8) bool {
    const text = xpmText(gpa, img) catch return false;
    defer gpa.free(text);
    const f = c.fopen(path.ptr, "wb+") orelse return false;
    const ok = c.fwrite(text.ptr, 1, text.len, f) == text.len;
    return c.fclose(f) == 0 and ok;
}

// ---- Wayland ----

/// The ARGB data of square xdg-toplevel-icon buffers, as _NET_WM_ICON
/// lays it out: for each, its size, then its pixels without
/// premultiplied alpha.
pub fn appendArgb(gpa: std.mem.Allocator, out: *std.ArrayList(u32), width: u32, height: u32, stride: usize, data: [*]const u8, opaque_: bool) !void {
    try out.append(gpa, width);
    try out.append(gpa, height);
    for (0..height) |y| {
        const row: [*]const u32 = @ptrCast(@alignCast(data + y * stride));
        for (0..width) |x| {
            const p = row[x];
            const a: u32 = if (opaque_) 0xff else p >> 24;
            if (a == 0xff or a == 0) {
                try out.append(gpa, if (a == 0) 0 else p | 0xff000000);
                continue;
            }
            const r: u32 = @min(255, ((p >> 16) & 0xff) * 255 / a);
            const g: u32 = @min(255, ((p >> 8) & 0xff) * 255 / a);
            const b: u32 = @min(255, (p & 0xff) * 255 / a);
            try out.append(gpa, a << 24 | r << 16 | g << 8 | b);
        }
    }
}

test "wantedSize leaves the margin EnforceIconMargin asks for" {
    try std.testing.expectEqual(@as(i32, 64), wantedSize(64, false));
    try std.testing.expectEqual(@as(i32, 48), wantedSize(64, true));
    // 0.75 * 50 + 0.5 = 38, down to a multiple of 4.
    try std.testing.expectEqual(@as(i32, 36), wantedSize(50, true));
}

test "bestIcon takes the closest size that fits, else scales the largest" {
    const gpa = std.testing.allocator;
    // 2x2, 3x3 and 70x70 icons: 64 wants the 3x3 one, 48 too.
    var data: std.ArrayList(u32) = .empty;
    defer data.deinit(gpa);
    for ([_]u32{ 2, 3, 70 }) |s| {
        try data.append(gpa, s);
        try data.append(gpa, s);
        try data.appendNTimes(gpa, 0xff000000 | s, s * s);
    }
    const img = bestIcon(gpa, data.items, 64, false).?;
    defer img.release();
    try std.testing.expectEqual(@as(u32, 3), img.width);
    // Only the 70x70 one: scaled to the wanted 48 with the margin, which
    // fits without wIconValidateIconSize scaling it again.
    const big = bestIcon(gpa, data.items[2 + 4 + 2 + 9 ..], 64, true).?;
    defer big.release();
    try std.testing.expectEqual(@as(u32, 48), big.width);
    try std.testing.expectEqual(@as(u8, 70), big.pixels()[0 + 2]);
}

test "xpmText writes wrlib's colour order and transparent pixels" {
    const gpa = std.testing.allocator;
    const img = try Image.create(gpa, 3, 1, true);
    defer img.release();
    const px = img.pixels();
    @memcpy(px, &[_]u8{ 255, 0, 0, 255, 0, 0, 255, 255, 9, 9, 9, 100 });
    const text = try xpmText(gpa, img);
    defer gpa.free(text);
    try std.testing.expectEqualStrings(
        \\/* XPM */
        \\static char *image[] = {
        \\"3 1 3 1",
        \\"  c None",
        \\"0 c #0000ff",
        \\"1 c #ff0000",
        \\"10 "};
        \\
    , text);
}
