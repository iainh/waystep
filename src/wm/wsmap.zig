//! The workspace pager (wsmap.c) without the scene: its geometry, the
//! slide animation (misc.c's slide_windows), the WINGs OnOff buttons and
//! labels it is made of, which workspaces it shows, and its painting.

const std = @import("std");
const font = @import("../render/font.zig");
const raster = @import("../render/raster.zig");
const Allocator = std.mem.Allocator;

pub const WORKSPACE_MAP_RATIO = 10;
pub const WORKSPACE_SEPARATOR_WIDTH = 12;
pub const MINI_WORKSPACE_PER_LINE = 5;
/// Mini workspaces shown at once (a bulk of ten).
pub const MAX_SHOWN = 2 * MINI_WORKSPACE_PER_LINE;
pub const BORDER_WIDTH = 5;
/// MAX_ANIMATION_TIME in wconfig.h (seconds).
pub const MAX_ANIMATION_TIME = 1;

/// WINGs' colours on a 24-bit visual.
pub const black = raster.Color.rgb(0, 0, 0);
pub const white = raster.Color.rgb(0xff, 0xff, 0xff);
/// WMGrayColor: 0xaeba, 0xaaaa, 0xaeba.
pub const gray = raster.Color.rgb(0xae, 0xaa, 0xae);

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

/// create_workspace_map's sizes, for the bottom edge (the only one used).
pub const Geometry = struct {
    mini_w: i32,
    mini_h: i32,
    /// The window is wswidth x (wsheight + BORDER_WIDTH).
    wswidth: i32,
    wsheight: i32,
    font_h: i32,
    /// Where it slides to and from.
    shown_y: i32,
    hidden_y: i32,

    pub fn init(scr_w: i32, scr_h: i32, font_h: i32, count: u32) Geometry {
        const mini_w = @divTrunc(scr_w, WORKSPACE_MAP_RATIO);
        const mini_h = @divTrunc(scr_h, WORKSPACE_MAP_RATIO);
        const rows: i32 = if (count > MINI_WORKSPACE_PER_LINE) 2 else 1;
        const wsheight = font_h + (mini_h + 2 * WORKSPACE_SEPARATOR_WIDTH) * rows;
        return .{
            .mini_w = mini_w,
            .mini_h = mini_h,
            .wswidth = scr_w,
            .wsheight = wsheight,
            .font_h = font_h,
            .shown_y = scr_h - wsheight - BORDER_WIDTH,
            .hidden_y = scr_h,
        };
    }

    pub fn height(g: Geometry) i32 {
        return g.wsheight + BORDER_WIDTH;
    }

    /// show_mini_workspace: the label of entry `index` of `max` shown;
    /// its button is right below, mini_w x mini_h.
    pub fn label(g: Geometry, index: u32, max: u32) Rect {
        const n: i32 = @intCast(if (max > MINI_WORKSPACE_PER_LINE) MINI_WORKSPACE_PER_LINE else max);
        const space = @divTrunc(g.wswidth - n * g.mini_w, n + 1);
        const i: i32 = if (index >= MINI_WORKSPACE_PER_LINE) 1 else 0;
        const j: i32 = @as(i32, @intCast(index)) - i * MINI_WORKSPACE_PER_LINE;
        return .{
            .x = j * g.mini_w + (j + 1) * space,
            .y = BORDER_WIDTH + WORKSPACE_SEPARATOR_WIDTH + i * (g.mini_h + 2 * WORKSPACE_SEPARATOR_WIDTH),
            .w = g.mini_w,
            .h = g.font_h,
        };
    }

    pub fn button(g: Geometry, index: u32, max: u32) Rect {
        const l = g.label(index, max);
        return .{ .x = l.x, .y = l.y + g.font_h, .w = g.mini_w, .h = g.mini_h };
    }
};

/// IconSlideSpeed.
pub const Speed = enum { ultra_fast, fast, medium, slow, ultra_slow };

/// slide_windows' parameters for each speed (ICON_SLIDE_* in wconfig.h).
const SlideParams = struct { delay: i32, steps: i32, slowdown: i32 };
const slide_params = [_]SlideParams{
    .{ .delay = 0, .steps = 50, .slowdown = 1 },
    .{ .delay = 0, .steps = 50, .slowdown = 3 },
    .{ .delay = 0, .steps = 30, .slowdown = 5 },
    .{ .delay = 0, .steps = 20, .slowdown = 10 },
    .{ .delay = 1, .steps = 10, .slowdown = 20 },
};

/// slide_windows as an iterator: each `next` is one XMoveWindow of the
/// loop, in C's float arithmetic. `delay_ms` is the wusleep after each.
pub const Slide = struct {
    x: f32,
    y: f32,
    px: f32,
    py: f32,
    dx: f32,
    dy: f32,
    to_x: i32,
    to_y: i32,
    steps: f32,
    slowdown: f32,
    dx_is_bigger: bool,
    is_dx_nul: bool,
    is_dy_nul: bool,
    delay_ms: u32,

    pub fn init(speed: Speed, from_x: i32, from_y: i32, to_x: i32, to_y: i32) Slide {
        const p = slide_params[@intFromEnum(speed)];
        const dx_int = to_x - from_x;
        const dy_int = to_y - from_y;
        var s: Slide = .{
            .x = @floatFromInt(from_x),
            .y = @floatFromInt(from_y),
            .px = 0,
            .py = 0,
            .dx = @floatFromInt(dx_int),
            .dy = @floatFromInt(dy_int),
            .to_x = to_x,
            .to_y = to_y,
            .steps = @floatFromInt(p.steps),
            .slowdown = @floatFromInt(p.slowdown),
            .dx_is_bigger = @abs(dx_int) > @abs(dy_int),
            .is_dx_nul = dx_int == 0,
            .is_dy_nul = dy_int == 0,
            .delay_ms = if (p.delay > 0) @intCast(p.delay) else 1,
        };
        if (s.dx_is_bigger) {
            s.px = s.clamp(s.dx / s.slowdown);
            s.py = if (s.is_dx_nul) 0 else s.px * s.dy / s.dx;
        } else {
            s.py = s.clamp(s.dy / s.slowdown);
            s.px = if (s.is_dy_nul) 0 else s.py * s.dx / s.dy;
        }
        return s;
    }

    fn clamp(s: *const Slide, v: f32) f32 {
        if (v < s.steps and v > 0) return s.steps;
        if (v > -s.steps and v < 0) return -s.steps;
        return v;
    }

    fn ix(v: f32) i32 {
        return @intFromFloat(v);
    }

    /// The next position, or null once the window is where it goes.
    pub fn next(s: *Slide) ?[2]i32 {
        if (ix(s.x) == s.to_x and ix(s.y) == s.to_y) return null;
        s.x += s.px;
        s.y += s.py;
        if ((s.px < 0 and ix(s.x) < s.to_x) or (s.px > 0 and ix(s.x) > s.to_x)) s.x = @floatFromInt(s.to_x);
        if ((s.py < 0 and ix(s.y) < s.to_y) or (s.py > 0 and ix(s.y) > s.to_y)) s.y = @floatFromInt(s.to_y);
        const decay = 1.0 - 1.0 / s.slowdown;
        if (s.dx_is_bigger) {
            s.px = s.clamp(s.px * decay);
            s.py = if (s.is_dx_nul) 0 else s.px * s.dy / s.dx;
        } else {
            s.py = s.clamp(s.py * decay);
            s.px = if (s.is_dy_nul) 0 else s.py * s.dx / s.dy;
        }
        return .{ ix(s.x), ix(s.y) };
    }
};

/// A WINGs WBTOnOff button (stateLight) as handleActionEvents drives it.
pub const Button = struct {
    selected: bool = false,
    pushed: bool = false,
    was_pushed: bool = false,
    prev_selected: bool = false,

    /// Returns true when it needs repainting.
    pub fn enter(b: *Button) bool {
        b.pushed = b.was_pushed;
        if (b.pushed) {
            b.selected = !b.prev_selected;
            return true;
        }
        return false;
    }

    pub fn leave(b: *Button) bool {
        b.was_pushed = b.pushed;
        const repaint = b.pushed;
        if (b.pushed) b.selected = b.prev_selected;
        b.pushed = false;
        return repaint;
    }

    pub fn press(b: *Button) void {
        b.prev_selected = b.selected;
        b.was_pushed = false;
        b.pushed = true;
        b.selected = !b.selected;
    }

    /// Returns true when the release clicks the button (its action runs).
    pub fn release(b: *Button) bool {
        const click = b.pushed;
        b.pushed = false;
        return click;
    }
};

/// One mini workspace: a label and an image button.
pub const Entry = struct {
    mapped: bool = false,
    /// The workspace it stands for (the button's text).
    workspace: u32 = 0,
    /// The label shows the focused title texture and colour.
    current: bool = false,
    image: ?*raster.Image = null,
    button: Button = .{},

    fn setImage(e: *Entry, img: ?*raster.Image) void {
        // A workspace without a miniature keeps the old image.
        const i = img orelse return;
        if (e.image) |old| old.release();
        e.image = i;
    }
};

/// What the pager shows: a bulk of up to ten mini workspaces.
pub const State = struct {
    entries: [MAX_SHOWN]Entry = @splat(.{}),
    /// How many widgets exist: min(count, 10).
    created: u32 = 0,
    /// How many entries show_mini_workspace laid out last.
    shown: u32 = 0,
    bulk: u32 = 0,

    pub fn deinit(s: *State) void {
        for (&s.entries) |*e| if (e.image) |i| i.release();
    }

    /// create_mini_workspace and workspace_map_realize. `images` gives
    /// each workspace's miniature (get_mini_workspace), owned by the state.
    pub fn init(count: u32, current: u32, images: anytype) State {
        var s: State = .{};
        s.created = @min(count, MAX_SHOWN);
        for (0..s.created) |i| {
            const e = &s.entries[i];
            e.mapped = true;
            e.workspace = @intCast(i);
            e.current = i == current;
            e.setImage(images.get(@intCast(i)));
        }
        s.shown = s.created;
        return s;
    }

    /// update_mini_workspace: shows bulk `bulk` of ten.
    pub fn page(s: *State, bulk: i64, count: u32, current: u32, images: anytype) void {
        if (bulk == s.bulk or bulk < 0) return;
        const b: u32 = @intCast(bulk);
        if (count <= b * MAX_SHOWN) return;
        s.bulk = b;
        const cnt = @min(count - b * MAX_SHOWN, MAX_SHOWN);
        for (0..MAX_SHOWN) |li| {
            const general: u32 = @intCast(li + b * MAX_SHOWN);
            const e = &s.entries[li];
            if (general < count) {
                e.workspace = general;
                e.current = general == current;
                e.setImage(images.get(general));
            } else if (li < count) {
                e.mapped = false;
            }
        }
        for (0..cnt) |i| s.entries[i].mapped = true;
        s.shown = cnt;
    }

    /// The FocusIn handler: the "?" picture on the buttons of workspaces
    /// without a miniature. wmaker indexes its ten widgets by workspace
    /// number here; past ten it would overrun them.
    pub fn focusIn(s: *State, count: u32, has_map: anytype, question: *raster.Image) void {
        for (0..@min(count, MAX_SHOWN)) |i| {
            if (!has_map.has(@intCast(i))) s.entries[i].setImage(question.retain());
        }
    }
};

/// dummy_background_pixmap with the FocusIn handler's "?": the unfocused
/// title texture's colour, and a black "?" in `bold` centred.
pub fn questionImage(gpa: Allocator, g: Geometry, back: raster.Color, bold: *font.WMFont) !*raster.Image {
    const w: u32 = @intCast(g.mini_w);
    const h: u32 = @intCast(g.mini_h);
    const px = try gpa.alloc(u8, @as(usize, w) * h * 4);
    defer gpa.free(px);
    var i: usize = 0;
    while (i < px.len) : (i += 4) px[i..][0..4].* = .{ back.red, back.green, back.blue, 0xff };
    const cv: font.Canvas = .{ .width = w, .height = h, .pixels = px };
    const tw = try bold.widthOfString("?");
    const x = @divTrunc(g.mini_w, 2) - @divTrunc(tw, 2);
    const y = @divTrunc(g.mini_h, 2) - @divTrunc(@as(i32, @intCast(bold.height)), 2);
    try bold.drawString(cv, .{ .red = 0, .green = 0, .blue = 0 }, x, y, "?");
    const img = try raster.Image.create(gpa, w, h, false);
    for (0..@as(usize, w) * h) |k| img.data[k * 3 ..][0..3].* = px[k * 4 ..][0..3].*;
    return img;
}

/// What painting needs besides the state.
pub const Look = struct {
    /// The window's background: WorkspaceMapBack's colour, or a tiled
    /// image for a pixmap texture.
    back_color: raster.Color,
    back_image: ?*const raster.Image = null,
    /// The frame strip: the focused title texture, wswidth x BORDER_WIDTH.
    frame: *const raster.Image,
    /// Label backgrounds: the focused and unfocused title textures at the
    /// label size.
    label_focused: *const raster.Image,
    label_unfocused: *const raster.Image,
    title_focused: font.Color,
    title_unfocused: font.Color,
    info_font: *font.WMFont,
    /// Names indexed by workspace.
    names: []const []const u8,
};

/// Paints the pager window into `cv` (wswidth x height()). Before the
/// first Expose only the window backgrounds show: no text, images or
/// frame outline.
pub fn paint(cv: font.Canvas, g: Geometry, s: *const State, look: Look, exposed: bool) void {
    // The window.
    if (look.back_image) |img| {
        var y: i32 = 0;
        while (y < cv.height) : (y += @intCast(img.height)) {
            var x: i32 = 0;
            while (x < cv.width) : (x += @intCast(img.width)) raster.toCanvas(img, cv.pixels, cv.width, cv.height, x, y);
        }
    } else fill(cv, .{ .x = 0, .y = 0, .w = @intCast(cv.width), .h = @intCast(cv.height) }, look.back_color);

    // The frame (WMFrame, WRSimple) along the top.
    blit(cv, look.frame, 0, 0, .{ .x = 0, .y = 0, .w = g.wswidth, .h = BORDER_WIDTH });
    if (exposed) outline(cv, .{ .x = 0, .y = 0, .w = g.wswidth, .h = BORDER_WIDTH }, black);

    for (s.entries[0..MAX_SHOWN], 0..) |e, i| {
        if (!e.mapped) continue;
        const l = g.label(@intCast(i), s.shown);
        // The label: its background pixmap, then the name at x + 4,
        // vertically centred, clipped to the label.
        blit(cv, if (e.current) look.label_focused else look.label_unfocused, l.x, l.y, l);
        if (exposed and e.workspace < look.names.len) {
            const fh: i32 = @intCast(look.info_font.height);
            const color = if (e.current) look.title_focused else look.title_unfocused;
            drawClipped(cv, l, look.info_font, color, l.x + 4, l.y + @divTrunc(l.h - fh, 2), look.names[e.workspace]);
        }
        // The button: WINGs gray, white when selected, the image centred.
        const b = g.button(@intCast(i), s.shown);
        fill(cv, b, if (exposed and e.button.selected) white else gray);
        if (exposed) if (e.image) |img| {
            const ix = b.x + @divTrunc(b.w - @as(i32, @intCast(img.width)), 2);
            const iy = b.y + @divTrunc(b.h - @as(i32, @intCast(img.height)), 2);
            blit(cv, img, ix, iy, b);
        };
    }
}

fn fill(cv: font.Canvas, r: Rect, col: raster.Color) void {
    const x0: usize = @intCast(std.math.clamp(r.x, 0, @as(i32, @intCast(cv.width))));
    const x1: usize = @intCast(std.math.clamp(r.x + r.w, 0, @as(i32, @intCast(cv.width))));
    const y0: usize = @intCast(std.math.clamp(r.y, 0, @as(i32, @intCast(cv.height))));
    const y1: usize = @intCast(std.math.clamp(r.y + r.h, 0, @as(i32, @intCast(cv.height))));
    for (y0..y1) |y| for (x0..x1) |x| {
        cv.pixels[(y * cv.width + x) * 4 ..][0..4].* = .{ col.red, col.green, col.blue, 0xff };
    };
}

/// XDrawRectangle(x, y, w - 1, h - 1).
fn outline(cv: font.Canvas, r: Rect, col: raster.Color) void {
    fill(cv, .{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, col);
    fill(cv, .{ .x = r.x, .y = r.y + r.h - 1, .w = r.w, .h = 1 }, col);
    fill(cv, .{ .x = r.x, .y = r.y, .w = 1, .h = r.h }, col);
    fill(cv, .{ .x = r.x + r.w - 1, .y = r.y, .w = 1, .h = r.h }, col);
}

/// An image at (x, y), clipped to `clip`.
fn blit(cv: font.Canvas, img: *const raster.Image, x: i32, y: i32, clip: Rect) void {
    const ch: usize = img.channels();
    var row: i32 = 0;
    while (row < img.height) : (row += 1) {
        const dy = y + row;
        if (dy < clip.y or dy >= clip.y + clip.h or dy < 0 or dy >= cv.height) continue;
        var col: i32 = 0;
        while (col < img.width) : (col += 1) {
            const dx = x + col;
            if (dx < clip.x or dx >= clip.x + clip.w or dx < 0 or dx >= cv.width) continue;
            const si = (@as(usize, @intCast(row)) * img.width + @as(usize, @intCast(col))) * ch;
            const di = (@as(usize, @intCast(dy)) * cv.width + @as(usize, @intCast(dx))) * 4;
            cv.pixels[di..][0..4].* = .{ img.data[si], img.data[si + 1], img.data[si + 2], 0xff };
        }
    }
}

/// Text drawn into the label's own pixmap (WINGs double-buffers), so it
/// does not spill out of it.
fn drawClipped(cv: font.Canvas, clip: Rect, f: *font.WMFont, color: font.Color, x: i32, y: i32, text: []const u8) void {
    if (clip.w <= 0 or clip.h <= 0) return;
    const w: u32 = @intCast(clip.w);
    const h: u32 = @intCast(clip.h);
    var buf: [256 * 64 * 4]u8 = undefined;
    if (@as(usize, w) * h * 4 > buf.len) return;
    const px = buf[0 .. @as(usize, w) * h * 4];
    for (0..h) |r| {
        const sy: usize = @intCast(clip.y + @as(i32, @intCast(r)));
        if (sy >= cv.height) continue;
        for (0..w) |col| {
            const sx: usize = @intCast(clip.x + @as(i32, @intCast(col)));
            if (sx >= cv.width) continue;
            px[(r * w + col) * 4 ..][0..4].* = cv.pixels[(sy * cv.width + sx) * 4 ..][0..4].*;
        }
    }
    f.drawString(.{ .width = w, .height = h, .pixels = px }, color, x - clip.x, y - clip.y, text) catch return;
    for (0..h) |r| {
        const sy: usize = @intCast(clip.y + @as(i32, @intCast(r)));
        if (sy >= cv.height) continue;
        for (0..w) |col| {
            const sx: usize = @intCast(clip.x + @as(i32, @intCast(col)));
            if (sx >= cv.width) continue;
            cv.pixels[(sy * cv.width + sx) * 4 ..][0..4].* = px[(r * w + col) * 4 ..][0..4].*;
        }
    }
}

const testing = std.testing;

fn slidePositions(speed: Speed, from: i32, to: i32, out: []i32) []i32 {
    var s = Slide.init(speed, 0, from, 0, to);
    var n: usize = 0;
    while (s.next()) |p| : (n += 1) out[n] = p[1];
    return out[0..n];
}

test "slide" {
    var buf: [64]i32 = undefined;
    // The reference's positions at 1024x768 (seen with xslidecap).
    try testing.expectEqualSlices(i32, &.{ 718, 668, 649 }, slidePositions(.fast, 768, 649, &buf));
    try testing.expectEqualSlices(i32, &.{ 699, 749, 768 }, slidePositions(.fast, 649, 768, &buf));
    // From the compiled C.
    try testing.expectEqualSlices(i32, &.{ 920, 856, 804, 763, 731, 701, 671, 641, 611, 600 }, slidePositions(.medium, 1000, 600, &buf));
    try testing.expectEqual(@as(u32, 1), Slide.init(.fast, 0, 0, 0, 1).delay_ms);
    try testing.expectEqual(@as(u32, 1), Slide.init(.ultra_slow, 0, 0, 0, 1).delay_ms);
}

test "geometry" {
    // Two workspaces at 1024x768 with a 14 pixel font.
    const g = Geometry.init(1024, 768, 14, 2);
    try testing.expectEqual(@as(i32, 114), g.wsheight);
    try testing.expectEqual(@as(i32, 649), g.shown_y);
    try testing.expectEqual(Rect{ .x = 273, .y = 17, .w = 102, .h = 14 }, g.label(0, 2));
    try testing.expectEqual(Rect{ .x = 648, .y = 31, .w = 102, .h = 76 }, g.button(1, 2));
    // Seven: two rows of up to five, spaced for five.
    const g7 = Geometry.init(1024, 768, 14, 7);
    try testing.expectEqual(@as(i32, 214), g7.wsheight);
    try testing.expectEqual(Rect{ .x = 85, .y = 17 + 100, .w = 102, .h = 14 }, g7.label(5, 7));
}

test "OnOff button" {
    var b: Button = .{};
    b.press();
    try testing.expect(b.selected);
    // Off and back on while held.
    try testing.expect(b.leave());
    try testing.expect(!b.selected);
    try testing.expect(b.enter());
    try testing.expect(b.selected);
    try testing.expect(b.release());
    // Released elsewhere: no click.
    var c: Button = .{};
    c.press();
    _ = c.leave();
    try testing.expect(!c.release());
    try testing.expect(!c.selected);
}

test "paging" {
    const NoImages = struct {
        fn get(_: @This(), _: u32) ?*raster.Image {
            return null;
        }
    };
    var s = State.init(15, 3, NoImages{});
    defer s.deinit();
    try testing.expectEqual(@as(u32, 10), s.shown);
    try testing.expect(s.entries[3].current);
    s.page(1, 15, 3, NoImages{});
    try testing.expectEqual(@as(u32, 5), s.shown);
    try testing.expectEqual(@as(u32, 14), s.entries[4].workspace);
    try testing.expect(!s.entries[5].mapped);
    try testing.expect(!s.entries[3].current);
    // Past the last bulk: unchanged.
    s.page(2, 15, 3, NoImages{});
    try testing.expectEqual(@as(u32, 1), s.bulk);
    s.page(0, 15, 3, NoImages{});
    try testing.expectEqual(@as(u32, 10), s.shown);
    try testing.expect(s.entries[9].mapped);
}
