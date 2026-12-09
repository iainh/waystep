//! An internal window (wManageInternalWindow): a WINGs window in a frame
//! with a titlebar, no left button, an optional close button and no
//! resizebar, on the floating level. Its contents are one canvas the
//! panel paints.

const std = @import("std");
const c = @import("c");
const Server = @import("../server.zig").Server;
const frame_mod = @import("../frame.zig");
const PixelBuffer = @import("../render/buffer.zig").PixelBuffer;
const wings = @import("wings.zig");

const gpa = std.heap.c_allocator;

pub const Window = struct {
    server: *Server,
    tree: *c.struct_wlr_scene_tree,
    frame: frame_mod.Frame = undefined,
    content: *c.struct_wlr_scene_buffer,
    /// The frame's outer corner (frame_x, frame_y).
    x: i32,
    y: i32,
    /// The client (WINGs window) size.
    width: i32,
    height: i32,

    /// Creates the window centred on the head (getCenter), with `title`
    /// (null: none) and the close button when `closable`.
    pub fn create(server: *Server, title: ?[]const u8, closable: bool, width: i32, height: i32) !*Window {
        const area = server.usableArea();
        // wGetPointToCenterRectInHead: the client size centred, which puts
        // the frame's corner there.
        const x = area.x1 + @divTrunc(area.x2 - area.x1 - width, 2);
        const y = area.y1 + @divTrunc(area.y2 - area.y1 - height, 2);
        const w = try gpa.create(Window);
        errdefer gpa.destroy(w);
        const tree: *c.struct_wlr_scene_tree = c.wlr_scene_tree_create(server.level(.floating)) orelse return error.OutOfMemory;
        w.* = .{
            .server = server,
            .tree = tree,
            .content = undefined,
            .x = x,
            .y = y,
            .width = width,
            .height = height,
        };
        try w.frame.init(tree, &server.style);
        // The server's hit test must not take this frame for a View's.
        inline for (.{ "titlebar", "left_button", "right_button", "resizebar" }) |p|
            @field(w.frame, p).node.data = null;
        // WFF_TITLEBAR | WFF_RIGHT_BUTTON | WFF_BORDER, the right button
        // hidden unless the panel can be closed.
        w.frame.setDecorations(.{ .resizebar = false, .hide_left_button = true, .hide_right_button = !closable });
        const t = try gpa.dupeSentinel(u8, title orelse "", 0);
        defer gpa.free(t);
        w.frame.setTitle(t.ptr);
        w.frame.state = .focused;
        w.frame.configure(width, w.frame.top_width + height);
        w.content = c.wlr_scene_buffer_create(tree, null) orelse return error.OutOfMemory;
        const bw = w.frame.borderWidth();
        c.wlr_scene_node_set_position(&w.content.node, bw, bw + w.frame.top_width);
        c.wlr_scene_node_set_position(&tree.node, x, y);
        return w;
    }

    /// Puts the frame's outer corner at (x, y), as wManageInternalWindow
    /// does with the position it is given.
    pub fn moveTo(w: *Window, x: i32, y: i32) void {
        w.x = x;
        w.y = y;
        c.wlr_scene_node_set_position(&w.tree.node, x, y);
    }

    pub fn destroy(w: *Window) void {
        w.frame.deinit();
        c.wlr_scene_node_destroy(&w.tree.node);
        gpa.destroy(w);
    }

    pub fn setFocused(w: *Window, focused: bool) void {
        w.frame.setState(if (focused) .focused else .unfocused);
    }

    pub fn raise(w: *Window) void {
        c.wlr_scene_node_raise_to_top(&w.tree.node);
    }

    /// A gray canvas the size of the contents; paint it, then `show` it.
    pub fn begin(w: *Window) !*PixelBuffer {
        const pb = try PixelBuffer.create(@intCast(w.width), @intCast(w.height));
        wings.fill(pb.canvas(), 0, 0, w.width, w.height, wings.gray);
        return pb;
    }

    pub fn show(w: *Window, pb: *PixelBuffer) void {
        c.wlr_scene_buffer_set_buffer(w.content, &pb.base);
        pb.drop();
    }

    /// The point (lx, ly) in contents coordinates, if it is inside them.
    pub fn contentPoint(w: *const Window, lx: f64, ly: f64) ?[2]i32 {
        const bw = w.server.style.borderWidth();
        const x: i32 = @as(i32, @intFromFloat(@floor(lx))) - w.x - bw;
        const y: i32 = @as(i32, @intFromFloat(@floor(ly))) - w.y - bw - w.frame.top_width;
        if (x < 0 or y < 0 or x >= w.width or y >= w.height) return null;
        return .{ x, y };
    }

    /// Whether (lx, ly) is anywhere on the window, frame included.
    pub fn contains(w: *const Window, lx: f64, ly: f64) bool {
        const bw = w.server.style.borderWidth();
        const x: i32 = @as(i32, @intFromFloat(@floor(lx))) - w.x;
        const y: i32 = @as(i32, @intFromFloat(@floor(ly))) - w.y;
        return x >= 0 and y >= 0 and x < w.width + 2 * bw and y < w.frame.top_width + w.height + 2 * bw;
    }

    /// Whether (lx, ly) is on the close button.
    pub fn onCloseButton(w: *const Window, lx: f64, ly: f64) bool {
        if (w.frame.rbutton_dont_fit or w.frame.decorations.hide_right_button) return false;
        const bw = w.server.style.borderWidth();
        const x: i32 = @as(i32, @intFromFloat(@floor(lx))) - w.x - bw;
        const y: i32 = @as(i32, @intFromFloat(@floor(ly))) - w.y - bw;
        const bs = w.frame.top_width;
        return y >= 0 and y < bs and x >= w.frame.width - bs + 1 and x <= w.frame.width;
    }
};
