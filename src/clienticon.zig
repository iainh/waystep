//! Icons that clients supply: the best image of a _NET_WM_ICON set
//! (wmspec.c's findBestIcon, which EnforceIconMargin changes), a WM_HINTS
//! icon pixmap and mask read back from the X server (wrlib's
//! RCreateImageFromXImage), and, for Wayland windows, which have no
//! equivalent in Window Maker, xdg-toplevel-icon buffers and the icon an
//! app_id's desktop entry names.

const std = @import("std");
const c = @import("c");
const raster = @import("wstk").raster;
const Image = raster.Image;
const icon_paint = @import("wm/icon.zig");

/// The longest side of a client icon that is used, the largest
/// IconSize. Bigger ones are passed over: a client could otherwise make
/// the compositor copy, scale and save gigabytes of pixels.
pub const max_side = 1024;

/// The most 32-bit items of an icon set read from a client: a largest
/// icon and plenty of smaller ones.
pub const max_set_len = 2 * max_side * max_side;

/// The size findBestIcon looks for: IconSize, or with EnforceIconMargin
/// the smaller size that leaves a margin (icon_paint.marginSize).
pub fn wantedSize(icon_size: i32, enforce_margin: bool) i32 {
    return if (enforce_margin) icon_paint.marginSize(icon_size) else icon_size;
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
        const src = fromArgb(gpa, data[(largestIcon(data) orelse return null)..]) orelse return null;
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
    return icon_paint.validateIconSize(img, @intCast(icon_size), enforce_margin);
}

/// Where the largest icon of a _NET_WM_ICON set starts, or null. Icons
/// longer than `max_side`, or cut short, are passed over.
fn largestIcon(data: []const u32) ?usize {
    var best: ?usize = null;
    var largest: u64 = 0;
    var i: usize = 0;
    while (i < data.len - 1) {
        const size = @as(u64, data[i]) * data[i + 1];
        if (size == 0) break;
        const usable = data[i] <= max_side and data[i + 1] <= max_side and size + 2 <= data.len - i;
        if (usable and size > largest) {
            best = i;
            largest = size;
        }
        i += @intCast(size + 2);
    }
    return best;
}

/// The PNGs kept in waystep-icons, which is in memory: past this many,
/// or this many bytes, the ones written or used longest ago go. An image
/// whose source went is drawn from its own pixels instead.
const max_kept = 64;
const max_kept_bytes = 32 << 20;

/// Gives `img`, the best image of the icon set `data`, the set's largest
/// icon as its source when that one is bigger, so HiDPI outputs draw from
/// it instead of enlarging `img`. Clients send pixels, not a file, so the
/// source is a PNG of them in $XDG_RUNTIME_DIR/waystep-icons, named by
/// their hash and written once.
pub fn keepLargest(gpa: std.mem.Allocator, img: *Image, data: []const u32) void {
    if (img.source != null or data.len < 2) return;
    const b = largestIcon(data) orelse return;
    const n = @as(usize, data[b]) * data[b + 1] + 2;
    if (b + n > data.len or @max(data[b], data[b + 1]) <= @max(img.width, img.height)) return;
    const runtime = c.getenv("XDG_RUNTIME_DIR") orelse return;
    const dir = std.fmt.allocPrintSentinel(gpa, "{s}/waystep-icons", .{std.mem.span(runtime)}, 0) catch return;
    defer gpa.free(dir);
    _ = c.mkdir(dir.ptr, 0o700);
    const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(data[b..][0..n]));
    const path = std.fmt.allocPrintSentinel(gpa, "{s}/{x:0>16}.png", .{ dir, hash }, 0) catch return;
    if (c.access(path.ptr, c.F_OK) != 0) {
        const large = fromArgb(gpa, data[b..]) orelse return gpa.free(path);
        defer large.release();
        if (!raster.savePng(large, path)) return gpa.free(path);
        prune(gpa, dir, max_kept, max_kept_bytes);
    } else {
        // Used again: the last to go.
        _ = c.utimensat(c.AT_FDCWD, path.ptr, null, 0);
    }
    img.source = path;
}

/// Deletes the PNGs in `dir` modified longest ago, past `keep` of them or
/// `keep_bytes` bytes. The newest stays.
fn prune(gpa: std.mem.Allocator, dir: [:0]const u8, keep: usize, keep_bytes: u64) void {
    const d = c.opendir(dir.ptr) orelse return;
    defer _ = c.closedir(d);
    const File = struct { name: [32]u8, mtime: i128, size: u64 };
    var files: std.ArrayList(File) = .empty;
    defer files.deinit(gpa);
    while (c.readdir(d)) |de| {
        const name = std.mem.sliceTo(&de.*.d_name, 0);
        if (!std.mem.endsWith(u8, name, ".png") or name.len >= 32) continue;
        var st: c.struct_stat = undefined;
        if (c.fstatat(c.dirfd(d), &de.*.d_name, &st, 0) != 0) continue;
        var f: File = .{ .name = @splat(0), .mtime = @as(i128, st.st_mtim.tv_sec) * std.time.ns_per_s + st.st_mtim.tv_nsec, .size = @intCast(st.st_size) };
        @memcpy(f.name[0..name.len], name);
        files.append(gpa, f) catch return;
    }
    std.mem.sort(File, files.items, {}, struct {
        fn newer(_: void, a: File, b: File) bool {
            return a.mtime > b.mtime;
        }
    }.newer);
    var bytes: u64 = 0;
    for (files.items, 0..) |*f, i| {
        bytes += f.size;
        if (i > 0 and (i >= keep or bytes > keep_bytes)) _ = c.unlinkat(c.dirfd(d), @ptrCast(&f.name), 0);
    }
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

// ---- Wayland ----

/// The ARGB data of square xdg-toplevel-icon buffers, as _NET_WM_ICON
/// lays it out: for each, its size, then its pixels without
/// premultiplied alpha.
pub fn appendArgb(gpa: std.mem.Allocator, out: *std.ArrayList(u32), width: u32, height: u32, stride: usize, data: [*]const u8, opaque_: bool) !void {
    try out.append(gpa, width);
    try out.append(gpa, height);
    for (0..height) |y| {
        // wl_shm lets a buffer start at any offset in its pool.
        const row: [*]align(1) const u32 = @ptrCast(data + y * stride);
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

test "prune keeps the PNGs modified last, by count and by bytes" {
    const gpa = std.testing.allocator;
    var tmpl = "/tmp/waystep-prune-XXXXXX".*;
    const dir: [:0]const u8 = std.mem.span(c.mkdtemp(&tmpl) orelse return error.SkipZigTest);
    defer _ = c.rmdir(dir.ptr);
    // 0.png to 5.png, 100 bytes each, each written a second after the one
    // before, and a file that is not a PNG, oldest of all.
    const names = [_][]const u8{ "0.png", "1.png", "2.png", "3.png", "4.png", "5.png", "notes.txt" };
    var buf: [64]u8 = undefined;
    for (names, 0..) |name, i| {
        const p = try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0);
        const fd = c.open(p.ptr, c.O_CREAT | c.O_WRONLY, @as(c_uint, 0o600));
        try std.testing.expect(fd >= 0);
        const zeros: [100]u8 = @splat(0);
        _ = c.write(fd, &zeros, zeros.len);
        _ = c.close(fd);
        const t: c.struct_timespec = .{ .tv_sec = if (i == 6) 1 else 1000 + @as(i64, @intCast(i)), .tv_nsec = 0 };
        const times = [2]c.struct_timespec{ t, t };
        _ = c.utimensat(c.AT_FDCWD, p.ptr, &times, 0);
    }
    const Left = struct {
        fn of(d: [:0]const u8) ![7]bool {
            var b: [64]u8 = undefined;
            var left: [7]bool = undefined;
            for (names, 0..) |name, i| left[i] = c.access((try std.fmt.bufPrintSentinel(&b, "{s}/{s}", .{ d, name }, 0)).ptr, c.F_OK) == 0;
            return left;
        }
    };
    prune(gpa, dir, 4, std.math.maxInt(u64));
    try std.testing.expectEqual([7]bool{ false, false, true, true, true, true, true }, try Left.of(dir));
    prune(gpa, dir, 4, 250);
    try std.testing.expectEqual([7]bool{ false, false, false, false, true, true, true }, try Left.of(dir));
    // The newest stays, even alone over the limit.
    prune(gpa, dir, 4, 50);
    try std.testing.expectEqual([7]bool{ false, false, false, false, false, true, true }, try Left.of(dir));
    for (names) |name| _ = c.unlink((try std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0)).ptr);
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

test "bestIcon scales down the largest icon it can use, not an oversized or cut one" {
    const gpa = std.testing.allocator;
    // A 100x100 icon, then one too long on a side, then one whose pixels
    // are cut off: the 100x100 one is the only one to use.
    var data: std.ArrayList(u32) = .empty;
    defer data.deinit(gpa);
    try data.appendSlice(gpa, &.{ 100, 100 });
    try data.appendNTimes(gpa, 0xff0000ff, 100 * 100);
    try data.appendSlice(gpa, &.{ max_side + 1, 20 });
    try data.appendNTimes(gpa, 0xffff0000, (max_side + 1) * 20);
    try data.appendSlice(gpa, &.{ 200, 200 });
    try data.appendNTimes(gpa, 0xff00ff00, 10);
    const img = bestIcon(gpa, data.items, 64, false).?;
    defer img.release();
    try std.testing.expectEqual(@as(u32, 64), img.width);
    // Blue, the 100x100 one's colour.
    try std.testing.expectEqual([4]u8{ 0, 0, 0xff, 0xff }, img.pixels()[0..4].*);
}
