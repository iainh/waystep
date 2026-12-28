//! An internal window (wManageInternalWindow): a WINGs window in a frame
//! with a titlebar, no left button, an optional close button and no
//! resizebar, on the floating level. Its contents are one canvas the
//! panel paints.

const std = @import("std");
const c = @import("c");
const scene = @import("../scene.zig");
const Server = @import("../server.zig").Server;
const frame_mod = @import("../frame.zig");
const buffer = @import("../render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const wings = @import("wstk").wings;

const gpa = @import("../alloc.zig").gpa;

pub const Window = struct {
    server: *Server,
    tree: *scene.Tree,
    frame: frame_mod.Frame = undefined,
    content: *scene.Buffer,
    /// The frame's outer corner (frame_x, frame_y).
    x: i32,
    y: i32,
    /// The client (WINGs window) size.
    width: i32,
    height: i32,
    /// The contents shown, kept so that a small change can start from it.
    last: ?*PixelBuffer = null,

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
        const tree: *scene.Tree = scene.Tree.create(server.level(.floating)) orelse return error.OutOfMemory;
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
            @field(w.frame, p).node().setTag(null);
        // WFF_TITLEBAR | WFF_RIGHT_BUTTON | WFF_BORDER, the right button
        // hidden unless the panel can be closed.
        w.frame.setDecorations(.{ .resizebar = false, .hide_left_button = true, .hide_right_button = !closable });
        const t = try gpa.dupeSentinel(u8, title orelse "", 0);
        defer gpa.free(t);
        w.frame.setTitle(t.ptr);
        w.frame.state = .focused;
        w.frame.configure(width, w.frame.top_width + height);
        w.content = scene.Buffer.create(tree, null) orelse return error.OutOfMemory;
        const bw = w.frame.borderWidth();
        w.content.node().setPosition(bw, bw + w.frame.top_width);
        w.moveTo(x, y);
        return w;
    }

    /// Puts the frame's outer corner at the nearest device pixel to
    /// (x, y), so the panel shows unresampled.
    pub fn moveTo(w: *Window, x_: i32, y_: i32) void {
        const borders = 2 * w.frame.borderWidth();
        const chrome = buffer.chromeFor(x_, y_, w.width + borders, w.height + w.frame.top_width + borders);
        w.frame.setChrome(chrome);
        const x, const y = chrome.snap(.{ w.x, w.y }, x_, y_);
        w.x = x;
        w.y = y;
        w.tree.node().setPosition(x, y);
    }

    pub fn destroy(w: *Window) void {
        if (w.last) |l| l.drop();
        w.frame.deinit();
        w.tree.node().destroy();
        gpa.destroy(w);
    }

    pub fn setFocused(w: *Window, focused: bool) void {
        w.frame.setState(if (focused) .focused else .unfocused);
    }

    pub fn raise(w: *Window) void {
        w.tree.node().raiseToTop();
    }

    /// A gray canvas the size of the contents; paint it, then `show` it.
    pub fn begin(w: *Window) !*PixelBuffer {
        const bw = w.frame.borderWidth();
        const pb = try w.frame.chrome.createAt(bw, bw + w.frame.top_width, @intCast(w.width), @intCast(w.height));
        wings.fill(pb.canvas(), 0, 0, w.width, w.height, wings.gray);
        return pb;
    }

    pub fn show(w: *Window, pb: *PixelBuffer) void {
        pb.present(w.content);
        w.keep(pb);
    }

    /// A copy of the contents shown, to repaint part of and show with
    /// `showChanged`; null when there are none at the window's size and
    /// scale.
    pub fn again(w: *Window) ?*PixelBuffer {
        const l = w.last orelse return null;
        if (l.scale != w.frame.chrome.scale or l.base_y != w.frame.borderWidth() + w.frame.top_width or l.logicalWidth() != w.width or l.logicalHeight() != w.height) return null;
        return l.copy() catch null;
    }

    /// Shows a copy from `again` repainted only inside `r`.
    pub fn showChanged(w: *Window, pb: *PixelBuffer, r: wings.Rect) void {
        pb.presentDamaged(w.content, pb.canvas().deviceRect(r));
        w.keep(pb);
    }

    fn keep(w: *Window, pb: *PixelBuffer) void {
        if (w.last) |l| l.drop();
        w.last = pb;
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
