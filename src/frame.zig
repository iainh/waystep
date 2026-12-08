//! A window frame: framewin.c's geometry for NewStyle = new.
//!
//! The frame is drawn with flat colours for now, with the same layout as
//! Window Maker's frame windows; the painting port (wFrameWindowPaint) comes
//! with the raster and font code. Coordinates are relative to the frame core,
//! which sits inside a border of `border_width` on every side.

const std = @import("std");
const c = @import("c");

pub const RESIZEBAR_HEIGHT = 8;
pub const RESIZEBAR_CORNER_WIDTH = 28;
pub const RESIZEBAR_MIN_WIDTH = 20;
pub const TITLEBAR_EXTEND_SPACE = 4;

pub const Part = enum { titlebar, left_button, right_button, resizebar, client };

/// Stored in `wlr_scene_node.data` of every node a click can land on.
pub const NodeTag = struct {
    frame: *Frame,
    part: Part,
};

pub const State = enum { focused, unfocused, pushed };

pub const Theme = struct {
    /// WMFontHeight(title font). 14 for the stock Sans bold 12 px.
    font_height: i32 = 14,
    title_clearance: i32 = 0,
    title_min_height: i32 = 0,
    title_max_height: i32 = std.math.maxInt(i32),
    border_width: i32 = 1,

    /// The titlebar height (theight in wFrameWindowUpdateBorders).
    pub fn titleHeight(t: Theme) i32 {
        var h = t.font_height + (t.title_clearance + TITLEBAR_EXTEND_SPACE) * 2;
        if (h > t.title_max_height) h = t.title_max_height;
        if (h < t.title_min_height) h = t.title_min_height;
        return h;
    }
};

const border_colour = [4]f32{ 0, 0, 0, 1 };
const title_colours = [3][4]f32{
    .{ 0, 0, 0, 1 }, // FTitleBack: black
    .{ 0xaa.0 / 255.0, 0xaa.0 / 255.0, 0xaa.0 / 255.0, 1 }, // UTitleBack
    .{ 0x66.0 / 255.0, 0x66.0 / 255.0, 0x66.0 / 255.0, 1 }, // PTitleBack: gray40
};
const resizebar_colour = [4]f32{ 0xaa.0 / 255.0, 0xaa.0 / 255.0, 0xaa.0 / 255.0, 1 };
const pushed_colour = [4]f32{ 1, 1, 1, 1 };

pub const Frame = struct {
    theme: Theme,
    tree: *c.struct_wlr_scene_tree,
    /// Clips the parts to the core, as the X frame window clips its children.
    border: *c.struct_wlr_scene_rect,
    titlebar: *c.struct_wlr_scene_rect,
    left_button: *c.struct_wlr_scene_rect,
    right_button: *c.struct_wlr_scene_rect,
    resizebar: *c.struct_wlr_scene_rect,
    tags: [4]NodeTag = undefined,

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
    title: ?[:0]u8 = null,

    pub fn init(f: *Frame, parent: *c.struct_wlr_scene_tree, theme: Theme) !void {
        const tree: *c.struct_wlr_scene_tree = c.wlr_scene_tree_create(parent) orelse return error.OutOfMemory;
        f.* = .{
            .theme = theme,
            .tree = tree,
            .border = c.wlr_scene_rect_create(tree, 0, 0, &border_colour) orelse return error.OutOfMemory,
            // Lowered below the titlebar, as framewin.c does.
            .resizebar = c.wlr_scene_rect_create(tree, 0, 0, &resizebar_colour) orelse return error.OutOfMemory,
            .titlebar = c.wlr_scene_rect_create(tree, 0, 0, &title_colours[1]) orelse return error.OutOfMemory,
            .left_button = c.wlr_scene_rect_create(tree, 0, 0, &title_colours[1]) orelse return error.OutOfMemory,
            .right_button = c.wlr_scene_rect_create(tree, 0, 0, &title_colours[1]) orelse return error.OutOfMemory,
            .top_width = theme.titleHeight(),
        };
        const parts = [_]struct { *c.struct_wlr_scene_rect, Part }{
            .{ f.titlebar, .titlebar },
            .{ f.left_button, .left_button },
            .{ f.right_button, .right_button },
            .{ f.resizebar, .resizebar },
        };
        for (parts, 0..) |p, i| {
            f.tags[i] = .{ .frame = f, .part = p[1] };
            p[0].node.data = &f.tags[i];
        }
    }

    pub fn deinit(f: *Frame) void {
        if (f.title) |t| std.heap.c_allocator.free(t);
        c.wlr_scene_node_destroy(&f.tree.node);
    }

    pub fn setTitle(f: *Frame, title: ?[*:0]const u8) void {
        if (f.title) |t| std.heap.c_allocator.free(t);
        f.title = if (title) |t| std.heap.c_allocator.dupeSentinel(u8, std.mem.span(t), 0) catch null else null;
    }

    /// The height of the client area for a core of the current height.
    pub fn bsize(f: *const Frame) i32 {
        return f.top_width;
    }

    /// wFrameWindowConfigure/reconfigure: sets the core size and lays out the
    /// parts. `height` is the whole core height (top + client + bottom, or
    /// top_width - 1 when shaded).
    pub fn configure(f: *Frame, width: i32, height: i32) void {
        f.width = width;
        f.height = height;
        const bw = f.theme.border_width;
        const theight = f.top_width;
        const bs = f.bsize();

        c.wlr_scene_rect_set_size(f.border, width + 2 * bw, height + 2 * bw);

        // Buttons that do not fit are unmapped (k = 4 for the left button
        // with NewStyle, 2 for the right).
        f.lbutton_dont_fit = width < theight * 4;
        f.rbutton_dont_fit = width < theight * 2;

        // updateTitlebar: the titlebar spans the core plus one pixel, minus
        // the buttons that are shown.
        var x: i32 = 0;
        var w: i32 = width + 1;
        if (!f.lbutton_dont_fit) {
            x = bs;
            w -= bs;
        }
        if (!f.rbutton_dont_fit) w -= bs;

        // Every part is clipped to the core.
        place(f.titlebar, bw, x, 0, w, theight, width, height);
        place(f.left_button, bw, 0, 0, bs, bs, width, height);
        c.wlr_scene_node_set_enabled(&f.left_button.node, !f.lbutton_dont_fit);
        place(f.right_button, bw, width - bs + 1, 0, bs, bs, width, height);
        c.wlr_scene_node_set_enabled(&f.right_button.node, !f.rbutton_dont_fit);

        place(f.resizebar, bw, 0, height - RESIZEBAR_HEIGHT, width, RESIZEBAR_HEIGHT, width, height);
        f.resizebar_corner_width = RESIZEBAR_CORNER_WIDTH;
        if (width < RESIZEBAR_CORNER_WIDTH * 2 + RESIZEBAR_MIN_WIDTH)
            f.resizebar_corner_width = @divTrunc(width, 2);
        f.paint();
    }

    fn place(r: *c.struct_wlr_scene_rect, bw: i32, x: i32, y: i32, w: i32, h: i32, cw: i32, ch: i32) void {
        const x0 = @max(x, 0);
        const y0 = @max(y, 0);
        const x1 = @min(x + w, cw);
        const y1 = @min(y + h, ch);
        c.wlr_scene_node_set_position(&r.node, bw + x0, bw + y0);
        c.wlr_scene_rect_set_size(r, @max(x1 - x0, 0), @max(y1 - y0, 0));
    }

    pub fn setState(f: *Frame, state: State) void {
        if (f.state == state) return;
        f.state = state;
        f.paint();
    }

    /// paintButton(..., pushed) for the left or right button.
    pub fn setPushed(f: *Frame, part: ?Part) void {
        if (f.pushed == part) return;
        f.pushed = part;
        f.paint();
    }

    fn paint(f: *Frame) void {
        const col = &title_colours[@intFromEnum(f.state)];
        c.wlr_scene_rect_set_color(f.titlebar, col);
        c.wlr_scene_rect_set_color(f.left_button, if (f.pushed == .left_button) &pushed_colour else col);
        c.wlr_scene_rect_set_color(f.right_button, if (f.pushed == .right_button) &pushed_colour else col);
    }

    /// Which section of the resizebar `x` (core coordinates) is in:
    /// -1 left corner, 0 middle, 1 right corner.
    pub fn resizebarSection(f: *const Frame, x: i32) i32 {
        if (x < f.resizebar_corner_width) return -1;
        if (x >= f.width - f.resizebar_corner_width) return 1;
        return 0;
    }
};
