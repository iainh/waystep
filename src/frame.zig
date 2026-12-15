//! A window frame: framewin.c for NewStyle = new. The geometry of
//! wFrameWindowUpdateBorders, updateTitlebar and reconfigure, and the
//! painting of wFrameWindowPaint, renderTexture, renderResizebarTexture and
//! paintButton. Each part (titlebar, buttons, resizebar) is a scene buffer
//! clipped to the frame core, as X clips the child windows; the border is a
//! rectangle around the core.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const raster = @import("render/raster.zig");
const font = @import("render/font.zig");
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const wm_theme = @import("wm/theme.zig");
const texture = @import("wm/texture.zig");
const Shadow = @import("shadow.zig").Shadow;

const gpa = @import("alloc.zig").gpa;

pub const RESIZEBAR_HEIGHT = 8;
pub const RESIZEBAR_CORNER_WIDTH = 28;
pub const RESIZEBAR_MIN_WIDTH = 20;
pub const TITLEBAR_EXTEND_SPACE = 4;
/// DEF_WINDOW_TITLE.
const default_title = "Untitled";

/// `edge`: the strips around the frame that resize it.
pub const Part = enum { titlebar, left_button, right_button, resizebar, client, edge };

/// The tag (scene.Node.setTag) of every node a click can land on.
pub const NodeTag = struct {
    frame: *Frame,
    part: Part,
};

pub const State = wm_theme.State;

/// What frames are drawn with: the theme and the title font.
pub const Style = struct {
    theme: *const wm_theme.Theme,
    title_font: *font.WMFont,

    pub fn fontHeight(s: *const Style) i32 {
        return @intCast(s.title_font.height);
    }

    /// The titlebar height (theight in wFrameWindowUpdateBorders).
    pub fn titleHeight(s: *const Style) i32 {
        return s.theme.titleHeight(s.fontHeight());
    }

    pub fn borderWidth(s: *const Style) i32 {
        return @intCast(s.theme.frame_border_width);
    }
};

/// A part's place in the core.
const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

/// The WFF_TITLEBAR, WFF_RESIZEBAR and WFF_BORDER flags of
/// wFrameWindowUpdateBorders, and the buttons wFrameWindowHideButton hid.
pub const Decorations = struct {
    titlebar: bool = true,
    resizebar: bool = true,
    border: bool = true,
    hide_left_button: bool = false,
    hide_right_button: bool = false,
};

pub const Frame = struct {
    style: *const Style,
    tree: *scene.Tree,
    /// Below the border; see `updateShadow`.
    shadow: Shadow,
    /// The sides other windows or the screen's edge are against.
    shadow_hide: Shadow.Sides = .{},
    /// Tiled: the shadow is the unfocused one whatever the focus.
    shadow_tiled: bool = false,
    border: *scene.Rect,
    resizebar: *scene.Buffer,
    titlebar: *scene.Buffer,
    left_button: *scene.Buffer,
    right_button: *scene.Buffer,
    /// Transparent strips around the frame's top, bottom, left and right
    /// that take a press to resize it, the border included.
    edges: [4]*scene.Rect,
    /// How far the strips reach outside the border; 0 hides them.
    edge_width: i32 = 0,
    tags: [5]NodeTag = undefined,
    decorations: Decorations = .{},

    /// frame->core->width and height.
    width: i32 = 0,
    height: i32 = 0,
    top_width: i32 = 0,
    bottom_width: i32 = RESIZEBAR_HEIGHT,
    state: State = .unfocused,
    /// The titlebar button drawn pushed, if any.
    pushed: ?Part = null,
    lbutton_dont_fit: bool = false,
    rbutton_dont_fit: bool = false,
    resizebar_corner_width: i32 = RESIZEBAR_CORNER_WIDTH,
    /// The size the resizebar is shown at (0 x 0 for its own size), or
    /// null when it shows nothing. Its scene buffer cannot tell: once a
    /// GPU renderer has uploaded it, wlroots lets the buffer go and
    /// clears it.
    resizebar_dest: ?[2]i32 = null,
    title: ?[:0]u8 = null,
    /// The title did not fit and was shortened (flags.incomplete_title).
    incomplete_title: bool = false,
    /// Where the titlebar is in the core (updateTitlebar).
    title_rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// wSelectWindow: the border is drawn in FrameSelectedBorderColor.
    selected: bool = false,
    /// The border shows the selection: wSelectWindow sets the border
    /// colour, and wFrameWindowChangeState sets it back to the focused or
    /// normal colour even on a selected window.
    border_selected: bool = false,
    /// wWindowUpdateButtonImages: kill_close windows show the kill image.
    kill_image: bool = false,
    /// The system bell flashes the title bar: it is drawn in the other
    /// state's texture and colours.
    flashing: bool = false,

    pub fn init(f: *Frame, parent: *scene.Tree, style: *const Style) !void {
        const tree: *scene.Tree = scene.Tree.create(parent) orelse return error.OutOfMemory;
        const black = [4]f32{ 0, 0, 0, 1 };
        const shadow = try Shadow.init(tree);
        const clear = [4]f32{ 0, 0, 0, 0 };
        var edges: [4]*scene.Rect = undefined;
        for (&edges) |*e| {
            e.* = scene.Rect.create(tree, 0, 0, &clear) orelse return error.OutOfMemory;
            e.*.node().setEnabled(false);
        }
        f.* = .{
            .style = style,
            .tree = tree,
            .shadow = shadow,
            .edges = edges,
            .border = scene.Rect.create(tree, 0, 0, &black) orelse return error.OutOfMemory,
            // The resizebar is lowered below the titlebar, and the buttons
            // are mapped raised above it, as in framewin.c.
            .resizebar = scene.Buffer.create(tree, null) orelse return error.OutOfMemory,
            .titlebar = scene.Buffer.create(tree, null) orelse return error.OutOfMemory,
            .left_button = scene.Buffer.create(tree, null) orelse return error.OutOfMemory,
            .right_button = scene.Buffer.create(tree, null) orelse return error.OutOfMemory,
            .top_width = style.titleHeight(),
        };
        const parts = [_]struct { *scene.Buffer, Part }{
            .{ f.titlebar, .titlebar },
            .{ f.left_button, .left_button },
            .{ f.right_button, .right_button },
            .{ f.resizebar, .resizebar },
        };
        for (parts, 0..) |p, i| {
            f.tags[i] = .{ .frame = f, .part = p[1] };
            p[0].node().setTag(&f.tags[i]);
        }
        f.tags[4] = .{ .frame = f, .part = .edge };
        // Above the border, which they cover; nothing else is under them.
        for (f.edges) |e| {
            e.node().setTag(&f.tags[4]);
            e.node().placeAbove(f.border.node());
        }
    }

    pub fn deinit(f: *Frame) void {
        if (f.title) |t| gpa.free(t);
        f.tree.node().destroy();
    }

    pub fn setTitle(f: *Frame, title: ?[*:0]const u8) void {
        if (f.title) |t| gpa.free(t);
        f.title = gpa.dupeSentinel(u8, if (title) |t| std.mem.span(t) else default_title, 0) catch null;
        if (f.width > 0) f.paintTitlebar();
    }

    /// The core's X border width: FrameBorderWidth, or 0 without a border.
    pub fn borderWidth(f: *const Frame) i32 {
        return if (f.decorations.border) f.style.borderWidth() else 0;
    }

    /// wFrameWindowUpdateBorders and wFrameWindowHideButton: which parts
    /// the frame has, and the titlebar height for the current style. The
    /// caller lays the frame out again.
    pub fn setDecorations(f: *Frame, d: Decorations) void {
        f.decorations = d;
        f.top_width = if (d.titlebar) f.style.titleHeight() else 0;
        f.bottom_width = if (d.resizebar) RESIZEBAR_HEIGHT else 0;
        f.titlebar.node().setEnabled(d.titlebar);
        f.left_button.node().setEnabled(d.titlebar);
        f.right_button.node().setEnabled(d.titlebar);
        f.resizebar.node().setEnabled(d.resizebar);
        f.border.node().setEnabled(d.border);
        f.updateShadow();
    }

    /// Shows the shadow when WindowShadows is set and the frame has any
    /// decoration.
    pub fn updateShadow(f: *Frame) void {
        const d = f.decorations;
        f.shadow.setEnabled(f.style.theme.window_shadows and (d.titlebar or d.resizebar or d.border));
    }

    pub fn setSelected(f: *Frame, selected: bool) void {
        if (f.selected == selected) return;
        f.selected = selected;
        f.border_selected = selected;
        f.paintBorder();
    }

    /// The button size: the titlebar height with NewStyle; the old and NeXT
    /// styles set smaller buttons into the titlebar.
    fn bsize(f: *const Frame) i32 {
        return switch (f.style.theme.title_style) {
            .new => f.top_width,
            .old => @max(1, f.top_width - 7),
            .next => @max(1, f.top_width - 8),
        };
    }

    /// The buttons sit inside the titlebar, 3 pixels from its ends,
    /// rather than at the corners of the frame.
    fn inset(f: *const Frame) bool {
        return f.style.theme.title_style != .new;
    }

    /// The left or right button is mapped: it exists, is not hidden and fits.
    fn buttonShown(f: *const Frame, part: Part) bool {
        const d = f.decorations;
        if (!d.titlebar) return false;
        return if (part == .left_button) !d.hide_left_button and !f.lbutton_dont_fit else !d.hide_right_button and !f.rbutton_dont_fit;
    }

    fn leftRect(f: *const Frame) Rect {
        const bs = f.bsize();
        if (f.inset()) return .{ .x = 3, .y = @divTrunc(f.top_width - bs, 2), .w = bs, .h = bs };
        return .{ .x = 0, .y = 0, .w = bs, .h = bs };
    }

    fn rightRect(f: *const Frame) Rect {
        const bs = f.bsize();
        if (f.inset()) return .{ .x = f.width - bs - 3, .y = @divTrunc(f.top_width - bs, 2), .w = bs, .h = bs };
        return .{ .x = f.width - bs + 1, .y = 0, .w = bs, .h = bs };
    }

    fn resizebarRect(f: *const Frame) Rect {
        return .{ .x = 0, .y = f.height - RESIZEBAR_HEIGHT, .w = f.width, .h = RESIZEBAR_HEIGHT };
    }

    /// wFrameWindowConfigure/reconfigure: sets the core size, lays out the
    /// parts and paints them. `height` is the whole core height (top +
    /// client + bottom, or top_width - 1 when shaded).
    pub fn configure(f: *Frame, width: i32, height: i32) void {
        f.width = width;
        f.height = height;
        const bw = f.borderWidth();
        f.border.setSize(width + 2 * bw, height + 2 * bw);

        // Buttons that do not fit are unmapped (k = 4 for the left button
        // with NewStyle, else 3; 2 for the right).
        f.lbutton_dont_fit = width < f.top_width * @as(i32, if (f.inset()) 3 else 4);
        f.rbutton_dont_fit = width < f.top_width * 2;

        // updateTitlebar: the titlebar spans the core plus one pixel, minus
        // the NewStyle buttons that are shown; inset buttons sit on it.
        var x: i32 = 0;
        var w: i32 = width + 1;
        if (!f.inset()) {
            if (f.buttonShown(.left_button)) {
                x = f.bsize();
                w -= f.bsize();
            }
            if (f.buttonShown(.right_button)) w -= f.bsize();
        }
        f.title_rect = .{ .x = x, .y = 0, .w = if (f.decorations.titlebar) w else 0, .h = f.top_width };

        f.resizebar_corner_width = RESIZEBAR_CORNER_WIDTH;
        if (width < RESIZEBAR_CORNER_WIDTH * 2 + RESIZEBAR_MIN_WIDTH)
            f.resizebar_corner_width = @divTrunc(width, 2);
        f.placeEdges();
        f.paint();
    }

    /// Lays the edge strips over the border and `edge_width` beyond it:
    /// the top and bottom ones span the corners.
    fn placeEdges(f: *Frame) void {
        const g = f.edge_width;
        const bw = f.borderWidth();
        const w = f.width + 2 * bw;
        const h = f.height + 2 * bw;
        const boxes = [4][4]i32{
            .{ -g, -g, w + 2 * g, g + bw },
            .{ -g, h - bw, w + 2 * g, g + bw },
            .{ -g, bw, g + bw, h - 2 * bw },
            .{ w - bw, bw, g + bw, h - 2 * bw },
        };
        for (f.edges, boxes) |e, b| {
            const on = g > 0 and b[2] > 0 and b[3] > 0;
            e.node().setEnabled(on);
            if (!on) continue;
            e.node().setPosition(b[0], b[1]);
            e.setSize(b[2], b[3]);
        }
    }

    /// An animation resized the core window to `height` without laying out
    /// its children (XResizeWindow): the border follows, the resizebar
    /// stays at `bar_y` and is clipped to the core. `configure` ends it.
    pub fn animResize(f: *Frame, height: i32, bar_y: i32) void {
        const bw = f.borderWidth();
        f.border.setSize(f.width + 2 * bw, height + 2 * bw);
        f.paintShadow(height);
        const rows = @min(bar_y + RESIZEBAR_HEIGHT, height) - bar_y;
        const on = f.decorations.resizebar and rows > 0 and f.resizebar_dest != null;
        f.resizebar.node().setEnabled(on);
        if (!on) return;
        f.resizebar.node().setPosition(bw, bw + bar_y);
        // The source box is in buffer pixels: device pixels at a scale.
        const sc = @import("render/buffer.zig").chrome_scale;
        const src: c.struct_wlr_fbox = .{ .x = 0, .y = 0, .width = @as(f64, @floatFromInt(f.width)) * sc, .height = @as(f64, @floatFromInt(rows)) * sc };
        f.resizebar.setSourceBox(&src);
        f.resizebar.setDestSize(f.width, rows);
    }

    /// Undoes `animResize`'s clipping of the resizebar.
    pub fn animEnd(f: *Frame) void {
        f.resizebar.setSourceBox(null);
        if (f.resizebar_dest) |d| f.resizebar.setDestSize(d[0], d[1]);
        f.resizebar.node().setEnabled(true);
    }

    pub fn setState(f: *Frame, state: State) void {
        if (f.state == state) return;
        f.state = state;
        f.border_selected = false;
        f.paintBorder();
        f.paintShadow(f.height);
        f.paintTitlebar();
        f.paintButton(.left_button);
        f.paintButton(.right_button);
    }

    /// Draws the title bar and its buttons as if the window had or lacked
    /// the focus, for the visual bell.
    pub fn setFlash(f: *Frame, on: bool) void {
        if (f.flashing == on) return;
        f.flashing = on;
        f.paintTitlebar();
        f.paintButton(.left_button);
        f.paintButton(.right_button);
    }

    /// The state the title bar is drawn in.
    fn titleState(f: *const Frame) State {
        if (!f.flashing) return f.state;
        return if (f.state == .focused) .unfocused else .focused;
    }

    /// paintButton(..., pushed) for the left or right button.
    pub fn setPushed(f: *Frame, part: ?Part) void {
        if (f.pushed == part) return;
        const old = f.pushed;
        f.pushed = part;
        if (old) |p| f.paintButton(p);
        if (part) |p| f.paintButton(p);
    }

    // ---- painting ----

    fn paint(f: *Frame) void {
        f.paintBorder();
        f.paintShadow(f.height);
        f.paintResizebar();
        f.paintTitlebar();
        f.paintButton(.left_button);
        f.paintButton(.right_button);
    }

    fn paintBorder(f: *Frame) void {
        const t = f.style.theme;
        const col = if (f.border_selected) t.frame_selected_border_color else if (f.state == .focused) t.frame_focused_border_color else t.frame_border_color;
        const rgba = [4]f32{
            @as(f32, @floatFromInt(col.red >> 8)) / 255.0,
            @as(f32, @floatFromInt(col.green >> 8)) / 255.0,
            @as(f32, @floatFromInt(col.blue >> 8)) / 255.0,
            1,
        };
        f.border.setColor(&rgba);
    }

    /// Hides the shadow on the sides in `hide`.
    pub fn setShadowSides(f: *Frame, hide: Shadow.Sides) void {
        if (f.shadow_hide == hide) return;
        f.shadow_hide = hide;
        f.paintShadow(f.height);
    }

    /// Draws the unfocused shadow even when focused (`tiled`).
    pub fn setShadowTiled(f: *Frame, tiled: bool) void {
        if (f.shadow_tiled == tiled) return;
        f.shadow_tiled = tiled;
        f.paintShadow(f.height);
    }

    /// The shadow around the border of a core `height` high: larger for
    /// the focused window, unless it is tiled.
    fn paintShadow(f: *Frame, height: i32) void {
        const bw = f.borderWidth();
        f.shadow.update(f.width + 2 * bw, height + 2 * bw, f.state == .focused and !f.shadow_tiled, f.shadow_hide);
    }

    fn titleTexture(f: *const Frame) *const texture.Texture {
        return &f.style.theme.title_textures[@backingInt(f.titleState())];
    }

    /// Puts `pb`, painted for the part at `r` in logical pixels, into
    /// `sb`, clipped to the core, at the frames' scale with the text in
    /// `log` drawn at device pixels. Takes over the caller's reference to
    /// `pb`.
    fn show(f: *Frame, sb: *scene.Buffer, pb: *PixelBuffer, r: Rect, log: ?*const font.DeviceLog) void {
        const scale = buffer.chrome_scale;
        const bw = f.borderWidth();
        const x0 = @max(r.x, 0);
        const y0 = @max(r.y, 0);
        const x1 = @min(r.x + r.w, f.width);
        const y1 = @min(r.y + r.h, f.height);
        if (x0 >= x1 or y0 >= y1) {
            pb.drop();
            sb.setBuffer(null);
            return;
        }
        sb.node().setPosition(bw + x0, bw + y0);
        if (x0 == r.x and y0 == r.y and x1 == r.x + r.w and y1 == r.y + r.h) {
            const out = pb.toScale(scale, log, 0, 0);
            defer out.drop();
            out.showOn(sb);
            return;
        }
        defer pb.drop();
        const vw: u32 = @intCast(x1 - x0);
        const vh: u32 = @intCast(y1 - y0);
        const crop = PixelBuffer.create(vw, vh) catch return;
        for (0..vh) |row| {
            const sy: usize = @intCast(y0 - r.y + @as(i32, @intCast(row)));
            const sx: usize = @intCast(x0 - r.x);
            const src = pb.pixels[(sy * pb.width + sx) * 4 ..][0 .. vw * 4];
            @memcpy(crop.pixels[row * vw * 4 ..][0 .. vw * 4], src);
        }
        const out = crop.toScale(scale, log, r.x - x0, r.y - y0);
        defer out.drop();
        out.showOn(sb);
    }

    /// renderTexture: the titlebar texture of the current state rendered
    /// at the core width + 1 and split into the left button, title and
    /// right button backgrounds, each with a raised bevel.
    const Backs = struct {
        left: ?*raster.Image = null,
        title: ?*raster.Image = null,
        right: ?*raster.Image = null,

        fn deinit(b: Backs) void {
            inline for (.{ "left", "title", "right" }) |n| if (@field(b, n)) |i| i.release();
        }
    };

    fn renderTitleBacks(f: *const Frame) Backs {
        var b: Backs = .{};
        const width: u32 = @intCast(f.width + 1);
        const bs: u32 = @intCast(f.bsize());
        const img = f.titleTexture().render(gpa, width, @intCast(f.top_width), .flat) catch return b;
        defer img.release();
        // Inset buttons draw their own backgrounds over the whole texture.
        if (f.inset()) {
            b.title = raster.cloneImage(img) catch null;
            if (b.title) |t| raster.bevelImage(t, .raised2);
            return b;
        }
        var x: u32 = 0;
        var w: u32 = img.width;
        if (f.buttonShown(.left_button)) {
            b.left = raster.getSubImage(img, 0, 0, bs, bs) catch null;
            if (b.left) |l| {
                raster.bevelImage(l, .raised2);
                x += l.width;
                w -= l.width;
            }
        }
        if (f.buttonShown(.right_button)) {
            b.right = raster.getSubImage(img, width - bs, 0, bs, bs) catch null;
            if (b.right) |r| {
                raster.bevelImage(r, .raised2);
                w -= r.width;
            }
        }
        b.title = (if (w != width) raster.getSubImage(img, x, 0, w, img.height) else raster.cloneImage(img)) catch null;
        if (b.title) |t| raster.bevelImage(t, .raised2);
        return b;
    }

    fn paintTitlebar(f: *Frame) void {
        const r = f.title_rect;
        if (r.w <= 0 or r.h <= 0) {
            f.titlebar.setBuffer(null);
            return;
        }
        const theme = f.style.theme;
        const tex = f.titleTexture();
        const pb = PixelBuffer.create(@intCast(r.w), @intCast(r.h)) catch return;
        var cv = pb.canvas();
        // On a scaled output the title is drawn at device pixels later.
        var log: font.DeviceLog = .{ .gpa = gpa };
        defer log.deinit();
        if (buffer.chrome_scale != 1) cv.log = &log;

        var backs: Backs = .{};
        defer backs.deinit();
        if (tex.isSolid()) {
            fill(cv, 0, 0, r.w, r.h, tex.normal);
            tex.drawBevel(cv.pixels, cv.width, cv.height, 0, 0, cv.width, cv.height, .raised, theme.title_style);
        } else {
            backs = f.renderTitleBacks();
            fill(cv, 0, 0, r.w, r.h, tex.normal);
            if (backs.title) |t| raster.toCanvas(t, cv.pixels, cv.width, cv.height, 0, 0);
        }

        if (f.title) |title| f.drawTitle(cv, title, tex, backs.title) catch {};
        f.show(f.titlebar, pb, r, if (cv.log != null) &log else null);
    }

    /// The title text: ShrinkString'd, justified, drawn into a w+2 buffer
    /// with the titlebar background and copied to (x-1, y).
    fn drawTitle(f: *Frame, cv: font.Canvas, title_full: []const u8, tex: *const texture.Texture, back: ?*raster.Image) !void {
        const theme = f.style.theme;
        const fnt = f.style.title_font;
        const tw = f.title_rect.w;
        // The title keeps clear of inset buttons, and is centred between
        // them unless one is missing.
        var lofs: i32 = 6;
        var rofs: i32 = 6;
        var all_buttons = true;
        if (f.inset()) {
            if (f.buttonShown(.left_button)) lofs += f.bsize() + 3 else all_buttons = false;
            if (f.buttonShown(.right_button)) rofs += f.bsize() + 3 else all_buttons = false;
        }
        const title = try font.shrinkString(gpa, fnt, title_full, tw - lofs - rofs);
        defer gpa.free(title);
        f.incomplete_title = !std.mem.eql(u8, title, title_full);
        const w = try fnt.widthOfString(title);
        const x: i32 = switch (theme.justify) {
            .left => lofs,
            .right => tw - w - rofs,
            .center => if (all_buttons) @divTrunc(tw - w, 2) else lofs + @divTrunc(tw - w - lofs - rofs, 2),
        };
        var y: i32 = theme.window_title_clearance + TITLEBAR_EXTEND_SPACE;
        const h = f.style.fontHeight();
        if (y * 2 + h > theme.window_title_max_height) y = @divTrunc(theme.window_title_max_height - h, 2);
        if (y * 2 + h < theme.window_title_min_height) y = @divTrunc(theme.window_title_min_height - h, 2);
        if (w + 2 <= 0 or h <= 0) return;

        const bw: u32 = @intCast(w + 2);
        const bh: u32 = @intCast(h);
        const buf = try gpa.alloc(u8, @as(usize, bw) * bh * 4);
        defer gpa.free(buf);
        // Clipped to the titlebar, not the buffer: on a scaled output the
        // text is drawn again with a bigger font, whose ink can reach past
        // the buffer's 1x box.
        const bcv: font.Canvas = .{ .width = bw, .height = bh, .pixels = buf, .log = cv.log, .log_x = x - 1, .log_y = y, .clip = .{ .x0 = 1 - x, .y0 = -y, .x1 = tw + 1 - x, .y1 = f.title_rect.h - y } };
        fill(bcv, 0, 0, @intCast(bw), @intCast(bh), tex.normal);
        if (back) |img| raster.toCanvas(img, buf, bw, bh, -(x - 1), -y);
        const col = theme.title_colors[@backingInt(f.titleState())];
        try fnt.drawString(bcv, .{ .red = col.red, .green = col.green, .blue = col.blue }, 1, 0, title);
        blit(cv, x - 1, y, bcv);
    }

    fn paintButton(f: *Frame, part: Part) void {
        const r = if (part == .left_button) f.leftRect() else f.rightRect();
        const sb = if (part == .left_button) f.left_button else f.right_button;
        if (!f.buttonShown(part) or f.width == 0) {
            sb.setBuffer(null);
            return;
        }
        const theme = f.style.theme;
        const tex = f.titleTexture();
        const pb = PixelBuffer.create(@intCast(r.w), @intCast(r.h)) catch return;
        var cv = pb.canvas();
        // On a scaled output a stroked image is drawn at device pixels later.
        var log: font.DeviceLog = .{ .gpa = gpa };
        defer log.deinit();
        if (buffer.chrome_scale != 1) cv.log = &log;
        const image = if (part == .left_button) &theme.button_iconify else if (f.kill_image) &theme.button_kill else &theme.button_close;
        const pushed = f.pushed == part;
        const white = raster.Color.rgb(0xff, 0xff, 0xff);
        const black = raster.Color.rgb(0, 0, 0);

        const iw: i32 = @intCast(image.width());
        const ih: i32 = @intCast(image.height());
        const style = theme.title_style;
        var width: i32 = iw;
        var left: i32 = 0;
        var d: i32 = 0;
        // An image twice as wide as high holds the pushed picture on its
        // right.
        if (iw >= ih * 2) width = @divTrunc(iw, 2);
        if (pushed and iw >= ih * 2) left = width;

        // XClearWindow, which a pushed NeXT button keeps along its right
        // and bottom edges. A NewStyle button's background is the pixel of
        // a solid texture or its slice of the rendered texture; inset
        // buttons have the widget colour (its dark shade with NeXT) and a
        // widget bevel.
        if (!pushed or style == .next) switch (style) {
            .new => {
                fill(cv, 0, 0, r.w, r.h, tex.normal);
                if (tex.isSolid()) {
                    tex.drawBevel(cv.pixels, cv.width, cv.height, 0, 0, cv.width, cv.height, .raised, style);
                } else {
                    const backs = f.renderTitleBacks();
                    defer backs.deinit();
                    if (if (part == .left_button) backs.left else backs.right) |img|
                        raster.toCanvas(img, cv.pixels, cv.width, cv.height, 0, 0);
                }
            },
            .old, .next => {
                const wt = &theme.widget_texture;
                fill(cv, 0, 0, r.w, r.h, if (style == .next) wt.dark else wt.normal);
                wt.drawBevel(cv.pixels, cv.width, cv.height, 0, 0, cv.width, cv.height, .raised, style);
            },
        };
        if (pushed) {
            switch (style) {
                .new => {
                    // XFillRectangle w-1 x h-1, then XDrawRectangle's outline.
                    fill(cv, 0, 0, r.w - 1, r.h - 1, white);
                    fill(cv, 0, 0, r.w, 1, black);
                    fill(cv, 0, r.h - 1, r.w, 1, black);
                    fill(cv, 0, 0, 1, r.h, black);
                    fill(cv, r.w - 1, 0, 1, r.h, black);
                },
                .old => {
                    // XFillRectangle w x h, then an outline whose right and
                    // bottom edges fall outside the button.
                    fill(cv, 0, 0, r.w, r.h, white);
                    fill(cv, 0, 0, r.w, 1, black);
                    fill(cv, 0, 0, 1, r.h, black);
                },
                // XFillRectangle w-3 x h-3 and its outline, in black.
                .next => fill(cv, 0, 0, r.w - 2, r.h - 2, black),
            }
            d = 1;
        }

        // The image as a clip mask, filled with the title colour (black
        // when pushed). The old and NeXT styles copy the image's own
        // colours through it, except that a pushed old-style button fills
        // it with dark grey; a stroked image is drawn in black.
        const x = @divTrunc(r.w - width, 2) + d;
        const y = @divTrunc(r.h - ih, 2) + d;
        const col = theme.title_colors[@backingInt(f.titleState())];
        const copy = style == .next or (style == .old and !pushed);
        const ink = switch (style) {
            .new => if (pushed) black else raster.Color.rgb(@intCast(col.red >> 8), @intCast(col.green >> 8), @intCast(col.blue >> 8)),
            .old => if (pushed) raster.Color.rgb(0x51, 0x55, 0x51) else black,
            .next => black,
        };
        const ox: f32 = @floatFromInt(x - left);
        const oy: f32 = @floatFromInt(y);
        const strokes = if (cv.log != null) image.strokes else null;
        const shapes = if (cv.log != null and copy) image.shapes else null;
        if (shapes) |ss| {
            for (ss) |s| s.draw(cv, ox, oy);
        } else if (strokes) |ls| {
            const cap: font.Canvas.Cap = if (image.square_caps) .square else .round;
            for (ls) |l| cv.line(ox + l[0], oy + l[1], ox + l[2], oy + l[3], l[4], cap, .{ .r = ink.red, .g = ink.green, .b = ink.blue });
        } else {
            var py: i32 = 0;
            while (py < r.h) : (py += 1) {
                const my = py - y;
                if (my < 0 or my >= ih) continue;
                var px: i32 = 0;
                while (px < r.w) : (px += 1) {
                    const mx = px - (x - left);
                    if (mx < 0 or mx >= iw) continue;
                    const i: usize = @intCast(my * iw + mx);
                    if (!image.mask[i]) continue;
                    const p = image.image.data[i * 4 ..][0..3];
                    put(cv, px, py, if (copy) raster.Color.rgb(p[0], p[1], p[2]) else ink);
                }
            }
        }
        f.show(sb, pb, r, if (cv.log != null) &log else null);
    }

    fn paintResizebar(f: *Frame) void {
        const r = f.resizebarRect();
        if (r.w <= 0 or !f.decorations.resizebar) {
            f.resizebar.setBuffer(null);
            f.resizebar_dest = null;
            return;
        }
        const tex = &f.style.theme.resizebar_texture;
        const pb = PixelBuffer.create(@intCast(r.w), @intCast(r.h)) catch return;
        const cv = pb.canvas();
        const w = r.w;
        const h = r.h;
        const cw = f.resizebar_corner_width;
        if (tex.isSolid()) {
            fill(cv, 0, 0, w, h, tex.normal);
            // XDrawLine draws both end points; the window clips them.
            fill(cv, 0, 0, w + 1, 1, tex.dim);
            fill(cv, 0, 1, w + 1, 1, tex.light);
            fill(cv, cw, 2, 1, h - 1, tex.dim);
            fill(cv, cw + 1, 2, 1, h - 1, tex.light);
            fill(cv, w - cw - 2, 2, 1, h - 1, tex.dim);
            fill(cv, w - cw - 1, 2, 1, h - 1, tex.light);
        } else if (tex.render(gpa, @intCast(w), @intCast(h), .flat)) |img| {
            // renderResizebarTexture.
            defer img.release();
            const light = raster.Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };
            const dark = raster.Color{ .red = 40, .green = 40, .blue = 40, .alpha = 0 };
            raster.operateLine(img, .subtract, 0, 0, w - 1, 0, dark);
            raster.operateLine(img, .add, 0, 1, w - 1, 1, light);
            raster.operateLine(img, .subtract, cw, 2, cw, h - 1, dark);
            raster.operateLine(img, .add, cw + 1, 2, cw + 1, h - 1, light);
            if (w > 1) raster.operateLine(img, .subtract, w - cw - 2, 2, w - cw - 2, h - 1, dark);
            raster.operateLine(img, .add, w - cw - 1, 2, w - cw - 1, h - 1, light);
            raster.toCanvas(img, cv.pixels, cv.width, cv.height, 0, 0);
        } else |_| {
            fill(cv, 0, 0, w, h, tex.normal);
        }
        f.show(f.resizebar, pb, r, null);
        // Read before anything renders, while the scene still holds the buffer.
        const sb = f.resizebar;
        f.resizebar_dest = if (sb.buffer() != null) .{ sb.destSize().w, sb.destSize().h } else null;
    }
};

fn put(cv: font.Canvas, x: i32, y: i32, col: raster.Color) void {
    if (x < 0 or y < 0 or x >= cv.width or y >= cv.height) return;
    const o = (@as(usize, @intCast(y)) * cv.width + @as(usize, @intCast(x))) * 4;
    cv.pixels[o..][0..4].* = .{ col.red, col.green, col.blue, 0xff };
}

/// XFillRectangle, clipped to the canvas.
pub fn fill(cv: font.Canvas, x: i32, y: i32, w: i32, h: i32, col: raster.Color) void {
    var py = @max(y, 0);
    while (py < @min(y + h, @as(i32, @intCast(cv.height)))) : (py += 1) {
        var px = @max(x, 0);
        while (px < @min(x + w, @as(i32, @intCast(cv.width)))) : (px += 1) put(cv, px, py, col);
    }
}

/// XCopyArea of all of `src` to (x, y), clipped.
fn blit(dst: font.Canvas, x: i32, y: i32, src: font.Canvas) void {
    var sy: i32 = 0;
    while (sy < src.height) : (sy += 1) {
        const dy = y + sy;
        if (dy < 0 or dy >= dst.height) continue;
        var sx: i32 = 0;
        while (sx < src.width) : (sx += 1) {
            const dx = x + sx;
            if (dx < 0 or dx >= dst.width) continue;
            const so = (@as(usize, @intCast(sy)) * src.width + @as(usize, @intCast(sx))) * 4;
            const do_ = (@as(usize, @intCast(dy)) * dst.width + @as(usize, @intCast(dx))) * 4;
            @memcpy(dst.pixels[do_..][0..4], src.pixels[so..][0..4]);
        }
    }
}
