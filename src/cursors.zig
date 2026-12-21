//! Window Maker's cursors (wPreferences.cursor[WCUR_*]): the *Cursor
//! defaults shown as xcursor theme images. A builtin cursor is an X cursor
//! font glyph, shown as the theme cursor of the same (legacy) name; a
//! bitmap cursor is drawn from its two XBM files, black on white.

const std = @import("std");
const c = @import("c");
const Server = @import("server.zig").Server;
const config = @import("wstk").defaults;
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const xbm = @import("render/xbm.zig");

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.cursors);

pub const Kind = enum {
    /// NormalCursor (WCUR_ROOT): the root window's, which Window Maker's
    /// own windows inherit.
    root,
    arrow,
    move,
    resize,
    top_left_resize,
    top_right_resize,
    bottom_left_resize,
    bottom_right_resize,
    vertical_resize,
    horizontal_resize,
    wait,
    question,
    text,
    select,
    capture,
};

pub const State = struct {
    /// What the pointer shows, for the control socket's `cursor`: an X
    /// cursor font glyph name, "-" for a bitmap (which has no name, as
    /// XFixes reports it), or "client" when a client chose.
    name: []const u8 = "left_ptr",
    /// The cursor `set` showed last, while nothing else changed the
    /// image: a bitmap is read from its files only when it is shown anew.
    shown: ?Kind = null,
};

fn spec(d: *const config.Defaults, kind: Kind) ?config.Cursor {
    return switch (kind) {
        .root => d.cursor("NormalCursor"),
        .arrow => d.cursor("ArrowCursor"),
        .move => d.cursor("MoveCursor"),
        .resize => d.cursor("ResizeCursor"),
        .top_left_resize => d.cursor("TopLeftResizeCursor"),
        .top_right_resize => d.cursor("TopRightResizeCursor"),
        .bottom_left_resize => d.cursor("BottomLeftResizeCursor"),
        .bottom_right_resize => d.cursor("BottomRightResizeCursor"),
        .vertical_resize => d.cursor("VerticalResizeCursor"),
        .horizontal_resize => d.cursor("HorizontalResizeCursor"),
        .wait => d.cursor("WaitCursor"),
        .question => d.cursor("QuestionCursor"),
        .text => d.cursor("TextCursor"),
        .select => d.cursor("SelectCursor"),
        .capture => d.cursor("CaptureCursor"),
    };
}

/// The cursor for a resize direction (moveres.Dir bits), as wMouseResizeWindow
/// picks it; null for no direction.
pub fn forResize(res: u32) ?Kind {
    const Dir = @import("wm/moveres.zig").Dir;
    if (res == Dir.up | Dir.left) return .top_left_resize;
    if (res == Dir.up | Dir.right) return .top_right_resize;
    if (res == Dir.down | Dir.left) return .bottom_left_resize;
    if (res == Dir.down | Dir.right) return .bottom_right_resize;
    if (res & (Dir.up | Dir.down) != 0) return .vertical_resize;
    if (res & (Dir.left | Dir.right) != 0) return .horizontal_resize;
    return null;
}

/// Shows the cursor `kind`. A cursor set to None shows the root window's
/// (a grab with no cursor shows the grab window's, the root).
pub fn set(s: *Server, kind: Kind) void {
    if (s.cursors.shown == kind) return;
    const sp = spec(&s.settings.defaults, kind) orelse return;
    switch (sp) {
        .none => {
            if (kind != .root) return set(s, .root);
            showGlyph(s, "left_ptr");
        },
        .builtin => |g| showGlyph(s, config.glyphName(g) orelse "left_ptr"),
        .bitmap => |b| {
            s.cursors.name = "-";
            const mgr_present = s.cursor_mgr != null;
            if (!mgr_present) return;
            showBitmap(s, b.bitmap, b.mask) catch |e| {
                log.warn("could not load cursor bitmap \"{s}\" ({t})", .{ b.bitmap, e });
                showGlyph(s, "left_ptr");
            };
        },
    }
    s.cursors.shown = kind;
}

/// A client set its own cursor.
pub fn clientSet(s: *Server) void {
    s.cursors.name = "client";
    forget(s);
}

/// The image `set` showed may have changed: the next `set` shows its
/// cursor again.
pub fn forget(s: *Server) void {
    s.cursors.shown = null;
}

fn showGlyph(s: *Server, name: [:0]const u8) void {
    s.cursors.name = name;
    if (s.cursor_mgr) |m| c.wlr_cursor_set_xcursor(s.cursor, m, name.ptr);
}

fn showBitmap(s: *Server, bitmap_file: []const u8, mask_file: []const u8) !void {
    const bitmap = try loadXbm(s, bitmap_file);
    defer gpa.free(bitmap.bits);
    const mask = try loadXbm(s, mask_file);
    defer gpa.free(mask.bits);
    // XCreatePixmapCursor: both are the cursor's size.
    if (bitmap.w != mask.w or bitmap.h != mask.h) return error.SizeMismatch;
    // Each bit a k x k block for the whole-number scale at or above the
    // chrome's, so the bitmap stays sharp on a scaled output.
    const k: usize = @intFromFloat(@max(1, @ceil(buffer.chrome_scale)));
    const bw: usize = @intCast(bitmap.w);
    const bh: usize = @intCast(bitmap.h);
    const buf = try PixelBuffer.createAlpha(@intCast(bw * k), @intCast(bh * k));
    defer buf.drop();
    for (0..bh * k) |y| for (0..bw * k) |x| {
        if (!mask.at(x / k, y / k)) continue;
        const v: u8 = if (bitmap.at(x / k, y / k)) 0 else 0xff;
        buf.pixels[(y * bw * k + x) * 4 ..][0..4].* = .{ v, v, v, 0xff };
    };
    c.wlr_cursor_set_buffer(s.cursor, &buf.base, @max(bitmap.x_hot, 0), @max(bitmap.y_hot, 0), @floatFromInt(k));
}

fn loadXbm(s: *Server, file: []const u8) !xbm.Bitmap {
    const path = s.settings.findPixmap(file) orelse return error.FileNotFound;
    defer gpa.free(path);
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return error.FileNotFound;
    defer _ = c.close(fd);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try text.appendSlice(gpa, chunk[0..@intCast(n)]);
        if (text.items.len > 1 << 20) return error.FileTooBig;
    }
    return xbm.parse(gpa, text.items);
}
