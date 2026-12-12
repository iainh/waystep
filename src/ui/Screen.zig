//! A WMScreen's fonts and scale base.

const std = @import("std");
const c = @import("c");
const font = @import("../render/font.zig");
const gpa = @import("../alloc.zig").gpa;
const FontConfig = @import("FontConfig.zig");

const Screen = @This();

lib: *font.Library,
config: FontConfig,
/// scrPtr->normalFont and boldFont.
normal_font: *font.WMFont,
bold_font: *font.WMFont,
/// WMGetScaleBaseFromSystemFont.
scale_width: i32,
scale_height: i32,

pub fn init(lib: *font.Library, config: FontConfig) !Screen {
    var s: Screen = undefined;
    s.lib = lib;
    s.config = config;
    s.normal_font = try s.systemFontOfSize(0);
    s.bold_font = s.boldSystemFontOfSize(0) catch s.normal_font.retain();
    s.scale_width = try s.normal_font.widthOfString("abcdefghijklmnopqrstuvwxyz");
    s.scale_height = @intCast(s.normal_font.height);
    return s;
}

pub fn deinit(s: *Screen) void {
    s.normal_font.release();
    s.bold_font.release();
}

/// WMScaleX.
pub fn scaleX(s: *const Screen, v: i32) i32 {
    return @intFromFloat(@as(f64, @floatFromInt(v)) / 177.0 * @as(f64, @floatFromInt(s.scale_width)) + 0.5);
}

/// WMScaleY.
pub fn scaleY(s: *const Screen, v: i32) i32 {
    return @intFromFloat(@as(f64, @floatFromInt(v)) / 15.0 * @as(f64, @floatFromInt(s.scale_height)) + 0.5);
}

/// WMSystemFontOfSize (0: the default size).
pub fn systemFontOfSize(s: *Screen, size: i32) !*font.WMFont {
    return s.fontOfSize(s.config.system_font, size);
}

/// WMBoldSystemFontOfSize.
pub fn boldSystemFontOfSize(s: *Screen, size: i32) !*font.WMFont {
    return s.fontOfSize(s.config.bold_system_font, size);
}

/// makeFontOfSize, then WMCreateFont.
fn fontOfSize(s: *Screen, name: []const u8, size: i32) !*font.WMFont {
    const spec = try makeFontOfSize(name, size, s.config.default_font_size);
    defer gpa.free(spec);
    return (try s.lib.createFont(spec)) orelse error.NoFont;
}

pub fn createFont(s: *Screen, name: []const u8) !*font.WMFont {
    return (try s.lib.createFont(name)) orelse error.NoFont;
}

/// makeFontOfSize (wfont.c): the font name with its pixel size replaced
/// (size > 0) or defaulted (size 0), unparsed by fontconfig.
fn makeFontOfSize(name: []const u8, size: i32, default_size: i32) ![:0]u8 {
    const z = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(z);
    const pattern = c.FcNameParse(z.ptr) orelse return error.BadFontName;
    defer c.FcPatternDestroy(pattern);
    var v: c.FcValue = undefined;
    if (size > 0) {
        _ = c.FcPatternDel(pattern, c.FC_PIXEL_SIZE);
        _ = c.FcPatternAddDouble(pattern, c.FC_PIXEL_SIZE, @floatFromInt(size));
    } else if (size == 0 and c.FcPatternGet(pattern, "size", 0, &v) != c.FcResultMatch and
        c.FcPatternGet(pattern, c.FC_PIXEL_SIZE, 0, &v) != c.FcResultMatch)
    {
        _ = c.FcPatternAddDouble(pattern, c.FC_PIXEL_SIZE, @floatFromInt(default_size));
    }
    const out = c.FcNameUnparse(pattern) orelse return error.OutOfMemory;
    defer c.FcStrFree(out);
    return gpa.dupeSentinel(u8, std.mem.span(@as([*:0]const u8, @ptrCast(out))), 0);
}
