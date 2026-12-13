//! Window shadows, after KDE's Breeze decoration a size smaller: two
//! blurred boxes a little inside the frame and moved down, drawn once per
//! focus state into a texture with the frame's place cut out, and shown
//! around each frame by eight scene buffers. The corners come from the
//! texture's corners and the sides stretch one row or column of it.
//!
//! Each texture is uploaded once and shared by every shadow's scene
//! buffers: they show it as a wlr_client_buffer, whose texture wlroots
//! keeps for all of them. A plain buffer would be uploaded again by each
//! scene buffer, and again each time one is set.

const std = @import("std");
const c = @import("c");
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;

/// One blurred box, as Breeze's ShadowParams: moved down `dy`, blurred
/// like a CSS box-shadow with blur radius `blur` (a Gaussian of standard
/// deviation blur / 2), at `alpha`.
const Box = struct { dy: f32, blur: f32, alpha: f32 };

/// Breeze's Shadow_Overlap: the boxes start this far inside the frame.
const inset = 3;

/// Breeze's Medium shadow, a size below its default Large.
const active: [2]Box = .{
    .{ .dy = 8, .blur = 32, .alpha = 0.9 },
    .{ .dy = 4, .blur = 16, .alpha = 0.3 },
};

/// Windows without the focus: the active shadow at three quarters of its
/// size and, as Breeze draws them, half its strength.
const inactive: [2]Box = .{
    .{ .dy = 6, .blur = 24, .alpha = 0.45 },
    .{ .dy = 3, .blur = 12, .alpha = 0.15 },
};

/// A shadow drawn for a square frame `2 * reach + 1` wide, in logical
/// pixels: how far it spreads past each side of the frame, and how far
/// into the frame a corner must reach before the sides are the same
/// along their length.
const Texture = struct {
    pb: *PixelBuffer,
    /// `pb` uploaded, holding one reference; null when the renderer could
    /// not make its texture, and the scene buffers show `pb` itself.
    cb: ?*c.struct_wlr_client_buffer = null,
    scale: f32,
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    reach: i32,

    fn side(t: *const Texture) i32 {
        return 2 * t.reach + 1;
    }

    /// The buffer the scene buffers show.
    fn shown(t: *const Texture) *c.struct_wlr_buffer {
        return if (t.cb) |cb| &cb.base else &t.pb.base;
    }
};

/// The renderer that uploads the textures (Server.create sets it).
pub var renderer: ?*c.struct_wlr_renderer = null;

// Exported by wlroots 0.20 but declared only in its private
// types/wlr_buffer.h; wlr_compositor uploads surfaces with it.
extern fn wlr_client_buffer_create(buffer: *c.struct_wlr_buffer, renderer: *c.struct_wlr_renderer) ?*c.struct_wlr_client_buffer;

/// The textures for inactive and active windows, made again when the
/// chrome scale changes. Scene buffers keep the ones they show.
var textures: [2]?Texture = .{ null, null };

fn texture(is_active: bool) ?*const Texture {
    const slot = &textures[@intFromBool(is_active)];
    if (slot.*) |*t| {
        if (t.scale == buffer.chrome_scale) return t;
        release(slot);
    }
    var t = render(if (is_active) &active else &inactive, buffer.chrome_scale) catch return null;
    if (renderer) |r| t.cb = wlr_client_buffer_create(&t.pb.base, r);
    slot.* = t;
    return &slot.*.?;
}

fn release(slot: *?Texture) void {
    const t = slot.* orelse return;
    if (t.cb) |cb| c.wlr_buffer_unlock(&cb.base);
    t.pb.drop();
    slot.* = null;
}

/// Lets the textures go, once the scene no longer shows them and before
/// the renderer that uploaded them is destroyed.
pub fn deinit() void {
    for (&textures) |*slot| release(slot);
}

/// How far past its edges a box's blur shows: three standard deviations.
fn spread(b: Box) i32 {
    return @intFromFloat(@ceil(1.5 * b.blur));
}

fn render(boxes: *const [2]Box, scale: f32) !Texture {
    var t: Texture = .{ .pb = undefined, .scale = scale, .left = 0, .top = 0, .right = 0, .bottom = 0, .reach = 0 };
    for (boxes) |b| {
        const s = spread(b);
        const dy: i32 = @intFromFloat(b.dy);
        t.left = @max(t.left, s - inset);
        t.right = t.left;
        t.top = @max(t.top, s - inset - dy);
        t.bottom = @max(t.bottom, s - inset + dy);
        t.reach = @max(t.reach, s + inset + @as(i32, @intCast(@abs(dy))));
    }
    const lw = t.left + t.side() + t.right;
    const lh = t.top + t.side() + t.bottom;
    const dw: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(lw)) * scale));
    const dh: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(lh)) * scale));
    t.pb = try PixelBuffer.createAlpha(dw, dh);

    // The frame, in logical pixels from the texture's corner.
    const fx0: f32 = @floatFromInt(t.left);
    const fy0: f32 = @floatFromInt(t.top);
    const fside: f32 = @floatFromInt(t.side());
    for (0..dh) |j| {
        const y = (@as(f32, @floatFromInt(j)) + 0.5) / scale - fy0;
        for (0..dw) |i| {
            const x = (@as(f32, @floatFromInt(i)) + 0.5) / scale - fx0;
            if (x >= 0 and x < fside and y >= 0 and y < fside) continue;
            // Painted one over the other, as Breeze's BoxShadowRenderer.
            var a: f32 = 0;
            for (boxes) |b| {
                const sigma = b.blur / 2;
                const bx = coverage(x, inset, fside - inset, sigma);
                const by = coverage(y, inset + b.dy, fside - inset + b.dy, sigma);
                const ba = b.alpha * bx * by;
                a = ba + a * (1 - ba);
            }
            // Black, premultiplied: only the alpha byte is set.
            t.pb.pixels[(j * dw + i) * 4 + 3] = @intFromFloat(@round(std.math.clamp(a, 0, 1) * 255));
        }
    }
    return t;
}

/// How much of the box [lo, hi) a Gaussian blur of standard deviation
/// `sigma` brings to `x`.
fn coverage(x: f32, lo: f32, hi: f32, sigma: f32) f32 {
    const k = 1 / (sigma * std.math.sqrt2);
    return 0.5 * (erf((x - lo) * k) - erf((x - hi) * k));
}

/// Abramowitz and Stegun 7.1.26, good to 1.5e-7.
fn erf(x: f32) f32 {
    const ax = @abs(x);
    const t = 1 / (1 + 0.3275911 * ax);
    const p = t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))));
    const r = 1 - p * @exp(-ax * ax);
    return if (x < 0) -r else r;
}

fn noInput(_: [*c]c.struct_wlr_scene_buffer, _: [*c]f64, _: [*c]f64) callconv(.c) bool {
    return false;
}

/// The shadow of one frame: its corners and sides, below the frame's
/// other parts. Clicks go through it.
pub const Shadow = struct {
    /// The parts' own tree, turned off while `update` changes them: each
    /// change to a shown node makes wlroots work out the whole scene's
    /// visibility again, and a node in a disabled tree skips that.
    tree: *c.struct_wlr_scene_tree,
    parts: [8]*c.struct_wlr_scene_buffer,
    /// The parts `update` gave a piece of the texture. A part's buffer
    /// cannot tell: once a GPU renderer has uploaded the texture, wlroots
    /// lets the buffer go and clears it.
    filled: [8]bool = @splat(false),
    enabled: bool = true,
    /// What it shows now, to skip updates that change nothing.
    shown: ?struct { tex: *PixelBuffer, w: i32, h: i32 } = null,

    pub fn init(parent: *c.struct_wlr_scene_tree) !Shadow {
        const tree = c.wlr_scene_tree_create(parent) orelse return error.OutOfMemory;
        errdefer c.wlr_scene_node_destroy(&tree.*.node);
        var s: Shadow = .{ .tree = tree, .parts = undefined };
        for (&s.parts) |*p| {
            p.* = c.wlr_scene_buffer_create(tree, null) orelse return error.OutOfMemory;
            p.*.point_accepts_input = noInput;
        }
        return s;
    }

    pub fn setEnabled(s: *Shadow, on: bool) void {
        s.enabled = on;
        for (s.parts, s.filled) |p, f| c.wlr_scene_node_set_enabled(&p.node, on and f);
    }

    /// Puts the shadow around a frame `w` x `h` with its corner at the
    /// parent's origin.
    pub fn update(s: *Shadow, w: i32, h: i32, is_active: bool) void {
        const t = texture(is_active) orelse return;
        if (s.shown) |o| if (o.tex == t.pb and o.w == w and o.h == h) return;
        s.shown = .{ .tex = t.pb, .w = w, .h = h };
        c.wlr_scene_node_set_enabled(&s.tree.node, false);
        defer c.wlr_scene_node_set_enabled(&s.tree.node, true);
        // How far each corner reaches into the frame: less on a frame too
        // small for two whole corners.
        const kl = @min(t.reach, @divTrunc(w, 2));
        const kr = @min(t.reach, w - kl);
        const kt = @min(t.reach, @divTrunc(h, 2));
        const kb = @min(t.reach, h - kt);
        const sd = t.side();
        // Source columns and rows in the texture, destination on screen.
        const xs = [3][2]i32{ .{ 0, t.left + kl }, .{ t.left + t.reach, 1 }, .{ t.left + sd - kr, kr + t.right } };
        const ys = [3][2]i32{ .{ 0, t.top + kt }, .{ t.top + t.reach, 1 }, .{ t.top + sd - kb, kb + t.bottom } };
        const xd = [3][2]i32{ .{ -t.left, t.left + kl }, .{ kl, w - kl - kr }, .{ w - kr, kr + t.right } };
        const yd = [3][2]i32{ .{ -t.top, t.top + kt }, .{ kt, h - kt - kb }, .{ h - kb, kb + t.bottom } };
        var n: usize = 0;
        for (0..3) |row| for (0..3) |col| {
            if (row == 1 and col == 1) continue;
            const p = s.parts[n];
            const dw = xd[col][1];
            const dh = yd[row][1];
            const filled = dw > 0 and dh > 0;
            s.filled[n] = filled;
            n += 1;
            if (!filled) {
                c.wlr_scene_buffer_set_buffer(p, null);
                c.wlr_scene_node_set_enabled(&p.node, false);
                continue;
            }
            const src: c.struct_wlr_fbox = .{
                .x = @as(f64, @floatFromInt(xs[col][0])) * t.scale,
                .y = @as(f64, @floatFromInt(ys[row][0])) * t.scale,
                .width = @as(f64, @floatFromInt(xs[col][1])) * t.scale,
                .height = @as(f64, @floatFromInt(ys[row][1])) * t.scale,
            };
            c.wlr_scene_buffer_set_buffer(p, t.shown());
            c.wlr_scene_buffer_set_source_box(p, &src);
            c.wlr_scene_buffer_set_dest_size(p, dw, dh);
            c.wlr_scene_node_set_position(&p.node, xd[col][0], yd[row][0]);
            c.wlr_scene_node_set_enabled(&p.node, s.enabled);
        };
    }
};
