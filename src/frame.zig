//! A window frame: framewin.c for NewStyle = new. The geometry of
//! wFrameWindowUpdateBorders, updateTitlebar and reconfigure, and the
//! painting of wFrameWindowPaint, renderTexture, renderResizebarTexture and
//! paintButton. Each part (titlebar, buttons, resizebar) is a scene buffer
//! clipped to the frame core, as X clips the child windows; the border is a
//! rectangle around the core.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const raster = @import("wstk").raster;
const font = @import("wstk").font;
const widgets = @import("wstk").widgets;
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const wm_theme = @import("wstk").theme;
const texture = @import("wstk").texture;
const shadow_mod = @import("shadow.zig");
const Shadow = shadow_mod.Shadow;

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
    chrome: buffer.Chrome = .{},
    style: *const Style,
    tree: *scene.Tree,
    /// Below the border; see `updateShadow`.
    shadow: Shadow,
    /// The sides other windows or the screen's edge are against.
    shadow_hide: Shadow.Sides = .{},
    /// Tiled: the shadow is the unfocused one whatever the focus.
    shadow_tiled: bool = false,
    /// Being dragged: the shadow is the lifted one.
    lifted: bool = false,
    /// Maximized: every corner is square.
    square: bool = false,
    /// The border, in three rectangles that leave out its rounded
    /// corners (`placeBorder`): the rows between them across its width,
    /// and the rows above and below between the corners.
    border: *scene.Rect,
    border_top: *scene.Rect,
    border_bottom: *scene.Rect,
    /// The rounded corners of the border: top left, top right, bottom
    /// left, bottom right.
    border_corners: [4]*scene.Buffer,
    /// The radius of each outer corner, in that order; 0 is square.
    radii: [4]i32 = @splat(0),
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
    /// The titlebar texture of each state last rendered, at device
    /// pixels, kept so that the titlebar and its buttons, and a change of
    /// focus, paint from it.
    title_tex: [3]?*raster.Image = @splat(null),
    title_tex_key: [3]TexKey = undefined,
    /// Everything is painted on the next `configure`, not only what the
    /// size changed: the decorations or the theme changed.
    stale: bool = true,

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
            .border_top = scene.Rect.create(tree, 0, 0, &black) orelse return error.OutOfMemory,
            .border_bottom = scene.Rect.create(tree, 0, 0, &black) orelse return error.OutOfMemory,
            .border_corners = undefined,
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
        // The rest of the border lies just above it, under the edges.
        for (&f.border_corners) |*b| {
            b.* = scene.Buffer.create(tree, null) orelse return error.OutOfMemory;
            b.*.node().placeAbove(f.border.node());
        }
        f.border_bottom.node().placeAbove(f.border.node());
        f.border_top.node().placeAbove(f.border.node());
    }

    pub fn deinit(f: *Frame) void {
        f.shadow.deinit();
        f.dropTitleTextures();
        if (f.title) |t| gpa.free(t);
        f.tree.node().destroy();
    }

    pub fn setTitle(f: *Frame, title: ?[*:0]const u8) void {
        const new = if (title) |t| std.mem.span(t) else default_title;
        if (f.title) |t| if (std.mem.eql(u8, t, new)) return;
        if (f.title) |t| gpa.free(t);
        f.title = gpa.dupeSentinel(u8, new, 0) catch null;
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
        // The theme may have changed under the same texture.
        f.dropTitleTextures();
        f.stale = true;
        f.top_width = if (d.titlebar) f.style.titleHeight() else 0;
        f.bottom_width = if (d.resizebar) RESIZEBAR_HEIGHT else 0;
        f.titlebar.node().setEnabled(d.titlebar);
        f.left_button.node().setEnabled(d.titlebar);
        f.right_button.node().setEnabled(d.titlebar);
        f.resizebar.node().setEnabled(d.resizebar);
        f.border.node().setEnabled(d.border);
        if (!d.border) {
            f.border_top.node().setEnabled(false);
            f.border_bottom.node().setEnabled(false);
            for (f.border_corners) |b| b.node().setEnabled(false);
        }
        f.updateShadow();
    }

    /// The radius of each outer corner of a core `height` high: top left,
    /// top right, bottom left, bottom right. The titlebar's corners are
    /// rounded to FrameCornerRadius, and the resizebar's unless
    /// `square_bottom`; a corner on a side whose shadow is hidden is
    /// square, so tiled windows meet edge to edge, and so is every corner
    /// of a maximized window. No corner takes more than half the frame or
    /// more than the part it is cut from.
    fn cornerRadii(f: *const Frame, height: i32, square_bottom: bool) [4]i32 {
        if (f.square) return @splat(0);
        const radius: i32 = @intCast(@min(f.style.theme.frame_corner_radius, 1 << 12));
        const d = f.decorations;
        const bw = f.borderWidth();
        const lim = @max(0, @min(@divTrunc(f.width + 2 * bw, 2), @divTrunc(height + 2 * bw, 2)));
        // Clear of the bevel along the part's other side, which the
        // corner takes its edges' look from beside.
        const top: i32 = if (d.titlebar) @min(radius, f.top_width - 2 + bw, lim) else 0;
        const has_bar = d.resizebar and height >= f.top_width + RESIZEBAR_HEIGHT;
        const bottom: i32 = if (has_bar and !square_bottom) @min(radius, RESIZEBAR_HEIGHT - 2 + bw, lim) else 0;
        const h = f.shadow_hide;
        return .{
            if (h.left or h.top) 0 else top,
            if (h.right or h.top) 0 else top,
            if (h.left or h.bottom) 0 else bottom,
            if (h.right or h.bottom) 0 else bottom,
        };
    }

    /// Lays the border out around a core `height` high, its corners
    /// rounded to `radii`.
    fn placeBorder(f: *Frame, height: i32) void {
        const bw = f.borderWidth();
        const w = f.width + 2 * bw;
        const h = height + 2 * bw;
        const r = f.radii;
        const rt = @max(r[0], r[1]);
        const rb = @max(r[2], r[3]);
        f.border.node().setPosition(0, rt);
        f.border.setSize(w, @max(0, h - rt - rb));
        const strips = [2]struct { *scene.Rect, i32, i32, i32, i32 }{
            .{ f.border_top, r[0], 0, w - r[0] - r[1], rt },
            .{ f.border_bottom, r[2], h - rb, w - r[2] - r[3], rb },
        };
        for (strips) |st| {
            const on = f.decorations.border and st[3] > 0 and st[4] > 0;
            st[0].node().setEnabled(on);
            if (!on) continue;
            st[0].node().setPosition(st[1], st[2]);
            st[0].setSize(st[3], st[4]);
        }
        f.paintCorners(height);
    }

    /// Paints the border's rounded corners around a core `height` high.
    fn paintCorners(f: *Frame, height: i32) void {
        const bw = f.borderWidth();
        const w = f.width + 2 * bw;
        const h = height + 2 * bw;
        const col = f.borderColor();
        var rad: [4]f32 = undefined;
        for (&rad, f.radii) |*o, r| o.* = @floatFromInt(r);
        for (f.border_corners, f.radii, 0..) |sb, r, i| {
            const node = sb.node();
            node.setEnabled(false);
            if (!f.decorations.border or r <= 0) continue;
            const x = if (i % 2 == 0) 0 else w - r;
            const y = if (i < 2) 0 else h - r;
            const pb = f.chrome.createAt(x, y, @intCast(r), @intCast(r)) catch continue;
            defer pb.drop();
            fill(pb.canvas(), 0, 0, r, r, raster.Color.rgb(@intCast(col.red >> 8), @intCast(col.green >> 8), @intCast(col.blue >> 8)));
            roundOff(pb, .{ 0, 0, @floatFromInt(w), @floatFromInt(h) }, rad);
            node.setPosition(x, y);
            pb.showOn(sb);
            node.setEnabled(true);
        }
    }

    /// The corners of a core `height` high again, and what they are cut
    /// from: after the sides whose shadow is hidden, or whether the window
    /// is maximized, changed.
    fn roundCorners(f: *Frame) void {
        const radii = f.cornerRadii(f.height, false);
        if (std.mem.eql(i32, &radii, &f.radii)) return;
        f.radii = radii;
        f.placeBorder(f.height);
        if (f.width == 0) return;
        f.paintResizebar();
        f.paintTitlebar();
        f.paintButton(.left_button);
        f.paintButton(.right_button);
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
        return .{ .x = f.width - bs, .y = 0, .w = bs, .h = bs };
    }

    fn resizebarRect(f: *const Frame) Rect {
        return .{ .x = 0, .y = f.height - RESIZEBAR_HEIGHT, .w = f.width, .h = RESIZEBAR_HEIGHT };
    }

    /// wFrameWindowConfigure/reconfigure: sets the core size, lays out the
    /// parts and paints them. `height` is the whole core height (top +
    /// client + bottom, or top_width - 1 when shaded).
    pub fn configure(f: *Frame, width: i32, height: i32) void {
        // Only the height changed, and not across the titlebar (shading):
        // the titlebar and its buttons stay as they are.
        const keep_top = !f.stale and width == f.width and @min(height, f.top_width) == @min(f.height, f.top_width);
        f.stale = false;
        f.width = width;
        f.height = height;
        f.radii = f.cornerRadii(height, false);
        f.placeBorder(height);

        // Buttons that do not fit are unmapped (k = 4 for the left button
        // with NewStyle, else 3; 2 for the right).
        f.lbutton_dont_fit = width < f.top_width * @as(i32, if (f.inset()) 3 else 4);
        f.rbutton_dont_fit = width < f.top_width * 2;

        // updateTitlebar: the titlebar spans the core, minus the NewStyle
        // buttons that are shown; inset buttons sit on it. Window Maker
        // makes it a pixel wider, which the core clips, cutting off the
        // right edge's bevel and a pushed close button's outline.
        var x: i32 = 0;
        var w: i32 = width;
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
        if (keep_top) {
            f.paintShadow(f.height);
            f.paintResizebar();
        } else f.paint();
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
        // The bottom is the client's, cut off, until `configure`.
        f.radii = f.cornerRadii(height, true);
        f.placeBorder(height);
        f.paintShadow(height);
        const rows = @min(bar_y + RESIZEBAR_HEIGHT, height) - bar_y;
        const on = f.decorations.resizebar and rows > 0 and f.resizebar_dest != null;
        f.resizebar.node().setEnabled(on);
        if (!on) return;
        f.resizebar.node().setPosition(bw, bw + bar_y);
        // The source box is in buffer pixels: device pixels at a scale,
        // rounded from the frame's corner as the buffer was painted.
        const sc = f.chrome.scale;
        const src: c.struct_wlr_fbox = .{
            .x = 0,
            .y = 0,
            .width = @floatFromInt(font.Canvas.devFrom(bw, f.width, sc)),
            .height = @floatFromInt(font.Canvas.devFrom(bw + bar_y, rows, sc)),
        };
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

    pub fn setChrome(f: *Frame, chrome: buffer.Chrome) void {
        const repaint = f.chrome.scale != chrome.scale;
        f.chrome = chrome;
        if (repaint and f.width > 0) f.paint();
    }

    fn paint(f: *Frame) void {
        f.paintBorder();
        f.paintShadow(f.height);
        f.paintResizebar();
        f.paintTitlebar();
        f.paintButton(.left_button);
        f.paintButton(.right_button);
    }

    fn borderColor(f: *const Frame) @TypeOf(f.style.theme.frame_border_color) {
        const t = f.style.theme;
        return if (f.border_selected) t.frame_selected_border_color else if (f.state == .focused) t.frame_focused_border_color else t.frame_border_color;
    }

    fn paintBorder(f: *Frame) void {
        const col = f.borderColor();
        const rgba = [4]f32{
            @as(f32, @floatFromInt(col.red >> 8)) / 255.0,
            @as(f32, @floatFromInt(col.green >> 8)) / 255.0,
            @as(f32, @floatFromInt(col.blue >> 8)) / 255.0,
            1,
        };
        f.border.setColor(&rgba);
        f.border_top.setColor(&rgba);
        f.border_bottom.setColor(&rgba);
        f.paintCorners(f.height);
    }

    /// Hides the shadow on the sides in `hide`.
    pub fn setShadowSides(f: *Frame, hide: Shadow.Sides) void {
        if (f.shadow_hide == hide) return;
        f.shadow_hide = hide;
        f.roundCorners();
        f.paintShadow(f.height);
    }

    /// Draws the unfocused shadow even when focused (`tiled`).
    pub fn setShadowTiled(f: *Frame, tiled: bool) void {
        if (f.shadow_tiled == tiled) return;
        f.shadow_tiled = tiled;
        f.paintShadow(f.height);
    }

    /// Squares every corner while the window is maximized.
    pub fn setSquare(f: *Frame, on: bool) void {
        if (f.square == on) return;
        f.square = on;
        f.roundCorners();
        f.paintShadow(f.height);
    }

    /// Shows the window as lifted while it is dragged.
    pub fn setLifted(f: *Frame, on: bool) void {
        if (f.lifted == on) return;
        f.lifted = on;
        f.paintShadow(f.height);
    }

    /// The shadow around the border of a core `height` high: larger for
    /// the focused window, unless it is tiled, and larger still while
    /// it is dragged.
    fn paintShadow(f: *Frame, height: i32) void {
        const bw = f.borderWidth();
        var rad: [4]f32 = undefined;
        for (&rad, f.radii) |*o, r| o.* = @floatFromInt(r);
        f.shadow.setCorners(rad);
        const level: shadow_mod.Level = if (f.lifted) .lifted else if (f.state == .focused and !f.shadow_tiled) .active else .inactive;
        f.shadow.update(f.width + 2 * bw, height + 2 * bw, level, f.shadow_hide, f.chrome.scale);
    }

    fn titleTexture(f: *const Frame) *const texture.Texture {
        return &f.style.theme.title_textures[@backingInt(f.titleState())];
    }

    /// A buffer for the part at `r`, painted at the device pixels it lands
    /// on inside the frame tree.
    fn createPart(f: *const Frame, r: Rect) !*PixelBuffer {
        const bw = f.borderWidth();
        return f.chrome.createAt(bw + r.x, bw + r.y, @intCast(r.w), @intCast(r.h));
    }

    /// Puts `pb`, painted for the part at `r` in logical pixels, into
    /// `sb`, clipped to the core: a part sticking out shows only the
    /// device pixels inside it, with nothing copied. Takes over the
    /// caller's reference to `pb`.
    fn show(f: *Frame, sb: *scene.Buffer, pb: *PixelBuffer, r: Rect) void {
        defer pb.drop();
        const bw = f.borderWidth();
        const x0 = @max(r.x, 0);
        const y0 = @max(r.y, 0);
        const x1 = @min(r.x + r.w, f.width);
        const y1 = @min(r.y + r.h, f.height);
        if (x0 >= x1 or y0 >= y1) {
            sb.setBuffer(null);
            return;
        }
        // Cut along the inside of the border's rounded corners.
        var inner: [4]f32 = undefined;
        for (&inner, f.radii) |*o, rr| o.* = @floatFromInt(@max(0, rr - bw));
        const fb: f32 = @floatFromInt(bw);
        roundOff(pb, .{ fb, fb, fb + @as(f32, @floatFromInt(f.width)), fb + @as(f32, @floatFromInt(f.height)) }, inner);
        sb.node().setPosition(bw + x0, bw + y0);
        pb.showOn(sb);
        if (x0 == r.x and y0 == r.y and x1 == r.x + r.w and y1 == r.y + r.h) {
            sb.setSourceBox(null);
            return;
        }
        const cv = pb.canvas();
        const sx = cv.devX(x0 - r.x);
        const sy = cv.devY(y0 - r.y);
        const src: c.struct_wlr_fbox = .{
            .x = @floatFromInt(sx),
            .y = @floatFromInt(sy),
            .width = @floatFromInt(cv.devX(x1 - r.x) - sx),
            .height = @floatFromInt(cv.devY(y1 - r.y) - sy),
        };
        sb.setSourceBox(&src);
        sb.setDestSize(x1 - x0, y1 - y0);
        buffer.images.sweep();
    }

    /// renderTexture: the titlebar texture of the current state rendered
    /// at the core width, at device pixels: rendered once for the
    /// titlebar and both buttons, and again only when the size or the
    /// scale changes.
    fn titleTextureImage(f: *Frame) ?*raster.Image {
        const i = @backingInt(f.titleState());
        const key: TexKey = .{ .tex = f.titleTexture(), .width = f.width, .height = f.top_width, .scale = f.chrome.scale, .base = f.borderWidth() };
        if (f.title_tex[i]) |t| {
            if (std.meta.eql(f.title_tex_key[i], key)) return t;
            t.release();
            f.title_tex[i] = null;
        }
        const dw = font.Canvas.devFrom(key.base, key.width, key.scale);
        const dh = font.Canvas.devFrom(key.base, key.height, key.scale);
        f.title_tex[i] = key.tex.renderDevice(gpa, @intCast(dw), @intCast(dh), .flat, key.scale) catch return null;
        f.title_tex_key[i] = key;
        return f.title_tex[i];
    }

    fn dropTitleTextures(f: *Frame) void {
        for (&f.title_tex) |*t| {
            if (t.*) |img| img.release();
            t.* = null;
        }
    }

    /// The part of the titlebar texture from logical x, `w` wide, with a
    /// raised bevel: a button's or the title's background, at the device
    /// pixels of a canvas `w` wide, so neighbouring parts continue the
    /// texture.
    fn titleBack(f: *Frame, x: i32, w: i32) ?*raster.Image {
        const img = f.titleTextureImage() orelse return null;
        const bw = f.borderWidth();
        const s = f.chrome.scale;
        const dx: u32 = @intCast(font.Canvas.devFrom(bw, x, s));
        if (dx >= img.width) return null;
        const dw = @min(@as(u32, @intCast(font.Canvas.devFrom(bw, x + w, s))) - dx, img.width - dx);
        const part = raster.getSubImage(img, dx, 0, dw, img.height) catch return null;
        raster.bevelImageThick(part, .raised2, hairline(s));
        return part;
    }

    fn paintTitlebar(f: *Frame) void {
        const r = f.title_rect;
        if (r.w <= 0 or r.h <= 0) {
            f.titlebar.setBuffer(null);
            return;
        }
        const theme = f.style.theme;
        const tex = f.titleTexture();
        const pb = f.createPart(r) catch return;
        const cv = pb.canvas();
        fill(cv, 0, 0, r.w, r.h, tex.normal);
        if (tex.isSolid()) {
            tex.drawBevel(cv, .{ .x = 0, .y = 0, .w = r.w, .h = r.h }, .raised, theme.title_style);
        } else if (f.titleBack(if (f.inset()) 0 else r.x, r.w)) |back| {
            // Inset buttons draw their own backgrounds over the whole
            // texture.
            defer back.release();
            raster.toCanvas(back, cv.pixels, cv.width, cv.height, 0, 0);
        }
        if (f.title) |title| f.drawTitle(cv, title) catch {};
        f.show(f.titlebar, pb, r);
    }

    /// The title text, shortened to fit and justified, inside the titlebar.
    fn drawTitle(f: *Frame, cv: font.Canvas, title_full: []const u8) !void {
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
        var title_buf: [256]u8 = undefined;
        const title = widgets.fit(fnt, title_full, tw - lofs - rofs, &title_buf);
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
        const col = theme.title_colors[@backingInt(f.titleState())];
        try fnt.drawString(cv.clipped(0, 0, tw, f.title_rect.h), .{ .red = col.red, .green = col.green, .blue = col.blue }, x, y, title);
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
        const pb = f.createPart(r) catch return;
        const cv = pb.canvas();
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
                    tex.drawBevel(cv, .{ .x = 0, .y = 0, .w = r.w, .h = r.h }, .raised, style);
                } else if (f.titleBack(if (part == .left_button) 0 else f.width - r.w, r.w)) |img| {
                    defer img.release();
                    raster.toCanvas(img, cv.pixels, cv.width, cv.height, 0, 0);
                }
            },
            .old, .next => {
                const wt = &theme.widget_texture;
                fill(cv, 0, 0, r.w, r.h, if (style == .next) wt.dark else wt.normal);
                wt.drawBevel(cv, .{ .x = 0, .y = 0, .w = r.w, .h = r.h }, .raised, style);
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
        const strokes = if (cv.scale != 1) image.strokes else null;
        const shapes = if (cv.scale != 1 and copy) image.shapes else null;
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
        f.show(sb, pb, r);
    }

    fn paintResizebar(f: *Frame) void {
        const r = f.resizebarRect();
        if (r.w <= 0 or !f.decorations.resizebar) {
            f.resizebar.setBuffer(null);
            f.resizebar_dest = null;
            return;
        }
        const tex = &f.style.theme.resizebar_texture;
        const pb = f.createPart(r) catch return;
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
        } else if (tex.renderDevice(gpa, cv.width, cv.height, .flat, pb.scale)) |img| {
            // renderResizebarTexture, each line a hairline thick.
            defer img.release();
            const light = raster.Color{ .red = 80, .green = 80, .blue = 80, .alpha = 0 };
            const dark = raster.Color{ .red = 40, .green = 40, .blue = 40, .alpha = 0 };
            const t = hairline(f.chrome.scale);
            const dw: i32 = @intCast(img.width);
            const dh: i32 = @intCast(img.height);
            const dev = struct {
                fn at(k: font.Canvas, v: i32) i32 {
                    return k.devX(@max(v, 0));
                }
            }.at;
            band(img, .subtract, 0, 0, dw, t, dark);
            band(img, .add, 0, t, dw, 2 * t, light);
            band(img, .subtract, dev(cv, cw), 2 * t, dev(cv, cw) + t, dh, dark);
            band(img, .add, dev(cv, cw + 1), 2 * t, dev(cv, cw + 1) + t, dh, light);
            if (w > 1) band(img, .subtract, dev(cv, w - cw - 2), 2 * t, dev(cv, w - cw - 2) + t, dh, dark);
            band(img, .add, dev(cv, w - cw - 1), 2 * t, dev(cv, w - cw - 1) + t, dh, light);
            raster.toCanvas(img, cv.pixels, cv.width, cv.height, 0, 0);
        } else |_| {
            fill(cv, 0, 0, w, h, tex.normal);
        }
        f.show(f.resizebar, pb, r);
        // Read before anything renders, while the scene still holds the buffer.
        const sb = f.resizebar;
        f.resizebar_dest = if (sb.buffer() != null) .{ sb.destSize().w, sb.destSize().h } else null;
    }
};

/// Rounds off the corners of `pb`, a part at its base in the frame tree,
/// that fall at the corners of the rectangle `r` (x0, y0, x1, y1) rounded
/// to `rad` (top left, top right, bottom left, bottom right; 0 is square).
///
/// The part's edges turn the corner with the arc: each pixel near it takes
/// what the two straight edges beside the corner show at its depth, mixed
/// by which way the arc faces there, as a surface lit from the top left
/// would be. A bevel's light top and left lines stay light round the top
/// left corner and turn into the dark right ones round the top right,
/// whatever the texture, title style or pushed button drew. Outside the
/// arc the part is cleared, antialiased over a device pixel. The pixels
/// become premultiplied, with the alpha used.
fn roundOff(pb: *PixelBuffer, r: [4]f32, rad: [4]f32) void {
    const s = pb.scale;
    const ox = @round(@as(f32, @floatFromInt(pb.base_x)) * s);
    const oy = @round(@as(f32, @floatFromInt(pb.base_y)) * s);
    const pw: i32 = @intCast(pb.width);
    const ph: i32 = @intCast(pb.height);
    // Where logical x and y fall in the part's device pixels.
    const devx = struct {
        fn f(v: f32, sc: f32, o: f32) i32 {
            return @as(i32, @intFromFloat(@round(v * sc) - o));
        }
    }.f;
    // A bevel is no deeper than this; deeper in, the part keeps its own
    // pixels, such as a gradient or a button's image.
    const bevel_max = 4 * hairline(pb.scale) + 1;
    const Px = [4]f32;
    const read = struct {
        fn f(b: *PixelBuffer, x: i32, y: i32) Px {
            const cx: usize = @intCast(std.math.clamp(x, 0, @as(i32, @intCast(b.width)) - 1));
            const cy: usize = @intCast(std.math.clamp(y, 0, @as(i32, @intCast(b.height)) - 1));
            const p = b.pixels[(cy * b.width + cx) * 4 ..][0..4];
            return .{ @floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2]), @floatFromInt(p[3]) };
        }
    }.f;
    var cut = false;
    for (rad, 0..) |k, ci| {
        if (k <= 0) continue;
        const left = ci % 2 == 0;
        const top = ci < 2;
        // The corner's square and the edges beside it, in device pixels.
        const ex = devx(if (left) r[0] else r[2], s, ox);
        const ey = devx(if (top) r[1] else r[3], s, oy);
        const sx0 = devx(if (left) r[0] else r[2] - k, s, ox);
        const sx1 = devx(if (left) r[0] + k else r[2], s, ox);
        const sy0 = devx(if (top) r[1] else r[3] - k, s, oy);
        const sy1 = devx(if (top) r[1] + k else r[3], s, oy);
        if (sx1 <= 0 or sy1 <= 0 or sx0 >= pw or sy0 >= ph) continue;
        // What each edge shows at each depth, read where the square meets
        // the straight part of it, before the corner is drawn over: the
        // top or bottom edge down the square's column farthest from the
        // side, the side down its row farthest from the top or bottom.
        var edge_h: [16]Px = undefined;
        var edge_v: [16]Px = undefined;
        const n: usize = @intCast(@min(bevel_max, 16));
        const col = if (left) sx1 - 1 else sx0;
        const row = if (top) sy1 - 1 else sy0;
        for (0..n) |q| {
            const qi: i32 = @intCast(q);
            edge_h[q] = read(pb, col, if (top) ey + qi else ey - 1 - qi);
            edge_v[q] = read(pb, if (left) ex + qi else ex - 1 - qi, row);
        }
        // How deep the edges' lines go: below that both are the same
        // colour all the way.
        var depth_end: usize = 0;
        for (1..n) |q| {
            if (!std.mem.eql(f32, &edge_h[q], &edge_h[n - 1]) or !std.mem.eql(f32, &edge_v[q], &edge_v[n - 1])) depth_end = q;
        }
        const lines: f32 = @floatFromInt(depth_end + 1);
        const sample = struct {
            fn f(e: []const Px, at: f32) Px {
                const p = std.math.clamp(at, 0, @as(f32, @floatFromInt(e.len - 1)));
                const ii: usize = @intFromFloat(@floor(p));
                const jj = @min(ii + 1, e.len - 1);
                const t = p - @floor(p);
                var o: Px = undefined;
                for (&o, e[ii], e[jj]) |*v, a, b| v.* = a + (b - a) * t;
                return o;
            }
        }.f;
        const cx = if (left) r[0] + k else r[2] - k;
        const cy = if (top) r[1] + k else r[3] - k;
        var j = @max(sy0, 0);
        while (j < @min(sy1, ph)) : (j += 1) {
            const y = (oy + @as(f32, @floatFromInt(j)) + 0.5) / s;
            var i = @max(sx0, 0);
            while (i < @min(sx1, pw)) : (i += 1) {
                const x = (ox + @as(f32, @floatFromInt(i)) + 0.5) / s;
                // Towards the corner from the arc's centre.
                const ux = @max(0, if (left) cx - x else x - cx);
                const uy = @max(0, if (top) cy - y else y - cy);
                const d = std.math.hypot(ux, uy);
                const cov = std.math.clamp((k - d) * s + 0.5, 0, 1);
                const p = pb.pixels[(@as(usize, @intCast(j)) * pb.width + @as(usize, @intCast(i))) * 4 ..][0..4];
                if (cov < 1) cut = true;
                if (cov <= 0) {
                    @memset(p, 0);
                    continue;
                }
                // Device pixels in from the arc, at the pixel's centre.
                const depth = (k - d) * s - 0.5;
                var px: Px = .{ @floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2]), @floatFromInt(p[3]) };
                if (depth < lines) {
                    // Facing the top or bottom edge at 0, the side at a
                    // right angle; lit from the top left, a facing turns
                    // from one edge's look to the other's as cos - sin.
                    const th = std.math.atan2(ux, uy);
                    const wh = (1 + @cos(th) - @sin(th)) / 2;
                    const a = sample(edge_h[0..n], depth);
                    const b = sample(edge_v[0..n], depth);
                    // Into the part's own pixels over the last one.
                    const keep = std.math.clamp(depth - (lines - 1), 0, 1);
                    for (&px, a, b) |*v, va, vb| v.* = (va * wh + vb * (1 - wh)) * (1 - keep) + v.* * keep;
                }
                for (p, px) |*o, v| o.* = @intFromFloat(@round(std.math.clamp(v * cov, 0, 255)));
            }
        }
    }
    if (cut) pb.format = c.DRM_FORMAT_ABGR8888;
}

/// What the titlebar texture was rendered for.
const TexKey = struct { tex: *const texture.Texture, width: i32, height: i32, scale: f32, base: i32 };

/// A one-pixel line's thickness in device pixels at the chrome scale.
fn hairline(scale: f32) i32 {
    return @max(1, @as(i32, @intFromFloat(@floor(scale))));
}

/// The device pixels of `img` from (x0, y0) up to (x1, y1) changed by
/// `op` with `col`, as one line of a bevel.
fn band(img: *raster.Image, op: raster.PixelOperation, x0: i32, y0: i32, x1: i32, y1: i32, col: raster.Color) void {
    if (x1 <= x0 or y1 <= y0) return;
    raster.operateRectangle(img, op, x0, y0, x1 - 1, y1 - 1, col);
}

fn put(cv: font.Canvas, x: i32, y: i32, col: raster.Color) void {
    cv.put(.{ .x = x, .y = y }, .{ .r = col.red, .g = col.green, .b = col.blue });
}

/// XFillRectangle, clipped to the canvas.
pub fn fill(cv: font.Canvas, x: i32, y: i32, w: i32, h: i32, col: raster.Color) void {
    cv.fill(.{ .x = x, .y = y, .w = w, .h = h }, .{ .r = col.red, .g = col.green, .b = col.blue });
}
