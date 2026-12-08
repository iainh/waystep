//! X bitmap files (XReadBitmapFile), for bitmap cursors.

const std = @import("std");

pub const Bitmap = struct {
    w: i32,
    h: i32,
    x_hot: i32 = -1,
    y_hot: i32 = -1,
    /// Rows of (w + 7) / 8 bytes, least significant bit first.
    bits: []u8,

    pub fn at(b: Bitmap, x: usize, y: usize) bool {
        const stride = (@as(usize, @intCast(b.w)) + 7) / 8;
        return b.bits[y * stride + x / 8] & (@as(u8, 1) << @intCast(x % 8)) != 0;
    }
};

/// XReadBitmapFile's format: #define NAME_width, _height and optionally
/// _x_hot and _y_hot, then the bytes in braces.
pub fn parse(gpa: std.mem.Allocator, text: []const u8) !Bitmap {
    var w: ?i32 = null;
    var h: ?i32 = null;
    var x_hot: i32 = -1;
    var y_hot: i32 = -1;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\r");
        const first = it.next() orelse continue;
        if (!std.mem.eql(u8, first, "#define")) continue;
        const name = it.next() orelse continue;
        const value = std.fmt.parseInt(i32, it.next() orelse continue, 0) catch continue;
        if (std.mem.endsWith(u8, name, "_width")) w = value else if (std.mem.endsWith(u8, name, "_height")) h = value else if (std.mem.endsWith(u8, name, "_x_hot")) x_hot = value else if (std.mem.endsWith(u8, name, "_y_hot")) y_hot = value;
    }
    const width = w orelse return error.BadBitmap;
    const height = h orelse return error.BadBitmap;
    if (width <= 0 or height <= 0 or width > 1024 or height > 1024) return error.BadBitmap;
    const open = std.mem.indexOfScalar(u8, text, '{') orelse return error.BadBitmap;
    const close = std.mem.indexOfScalarPos(u8, text, open, '}') orelse return error.BadBitmap;
    const size = (@as(usize, @intCast(width)) + 7) / 8 * @as(usize, @intCast(height));
    const bits = try gpa.alloc(u8, size);
    errdefer gpa.free(bits);
    var n: usize = 0;
    var nums = std.mem.tokenizeAny(u8, text[open + 1 .. close], ", \t\r\n");
    while (nums.next()) |tok| {
        if (n == size) break;
        bits[n] = @truncate(std.fmt.parseInt(u16, tok, 0) catch return error.BadBitmap);
        n += 1;
    }
    if (n < size) return error.BadBitmap;
    return .{ .w = width, .h = height, .x_hot = x_hot, .y_hot = y_hot, .bits = bits };
}

test parse {
    const b = try parse(std.testing.allocator, 
        \\#define t_width 9
        \\#define t_height 2
        \\#define t_x_hot 3
        \\static unsigned char t_bits[] = {
        \\   0x81, 0x01, 0x02, 0x00};
    );
    defer std.testing.allocator.free(b.bits);
    try std.testing.expectEqual(@as(i32, 9), b.w);
    try std.testing.expectEqual(@as(i32, 3), b.x_hot);
    try std.testing.expectEqual(@as(i32, -1), b.y_hot);
    try std.testing.expect(b.at(0, 0) and b.at(7, 0) and b.at(8, 0) and !b.at(1, 0));
    try std.testing.expect(b.at(1, 1) and !b.at(0, 1) and !b.at(8, 1));
}
