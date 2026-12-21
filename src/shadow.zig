//! Window shadows, after KDE's Breeze decoration a size smaller: two
//! blurred boxes a little inside the frame and moved down, drawn once per
//! focus state into a texture with the frame's place cut out, and shown
//! around each frame in eight pieces by one scene node. The corners come
//! from the texture's corners and the sides stretch one row or column of
//! it. Each texture is a scene.Image, uploaded once and shared by every
//! shadow.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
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

/// A shadow drawn for a frame `fw` x `fh`, in logical pixels: how far it
/// spreads past each side of the frame, and how far into the frame a
/// corner must reach before the sides are the same along their length.
/// The frame is `2 * reach + 1` square unless the shadow is for a frame
/// smaller than that one way, such as a shaded window, whose shadow
/// does not split into a square's corners.
const Texture = struct {
    pb: *PixelBuffer,
    /// `pb` as the shadows show it; holds one reference.
    image: *scene.Image = undefined,
    scale: f32,
    is_active: bool,
    fw: i32,
    fh: i32,
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
    reach: i32,
};

/// The square textures for inactive and active windows, and the last few
/// for smaller frames. Each is made again when the chrome scale changes.
/// Shadows keep the images they show.
var textures: [2]?Texture = .{ null, null };
var small: [6]?Texture = @splat(null);
var small_next: usize = 0;

/// The texture for a frame `w` x `h`.
fn texture(is_active: bool, w: i32, h: i32) ?*const Texture {
    const boxes = if (is_active) &active else &inactive;
    const sd = 2 * reachOf(boxes) + 1;
    const fw = std.math.clamp(w, 1, sd);
    const fh = std.math.clamp(h, 1, sd);
    const slot = if (fw == sd and fh == sd) &textures[@intFromBool(is_active)] else for (&small) |*s| {
        const t = s.* orelse continue;
        if (t.is_active == is_active and t.fw == fw and t.fh == fh) break s;
    } else blk: {
        const s = &small[small_next];
        small_next = (small_next + 1) % small.len;
        release(s);
        break :blk s;
    };
    if (slot.*) |*t| {
        if (t.scale == buffer.chrome_scale) return t;
        release(slot);
    }
    var t = render(boxes, buffer.chrome_scale, fw, fh) catch return null;
    t.is_active = is_active;
    t.image = scene.Image.create(&t.pb.base) orelse {
        t.pb.drop();
        return null;
    };
    slot.* = t;
    return &slot.*.?;
}

fn release(slot: *?Texture) void {
    const t = slot.* orelse return;
    t.image.unref();
    t.pb.drop();
    slot.* = null;
}

/// Lets the textures go, once the scene no longer shows them.
pub fn deinit() void {
    for (&textures) |*slot| release(slot);
    for (&small) |*slot| release(slot);
}

/// How far past its edges a box's blur shows: three standard deviations.
fn spread(b: Box) i32 {
    return @intFromFloat(@ceil(1.5 * b.blur));
}

fn reachOf(boxes: *const [2]Box) i32 {
    var r: i32 = 0;
    for (boxes) |b| r = @max(r, spread(b) + inset + @as(i32, @intFromFloat(@abs(b.dy))));
    return r;
}

fn render(boxes: *const [2]Box, scale: f32, fw: i32, fh: i32) !Texture {
    var t: Texture = .{ .pb = undefined, .scale = scale, .is_active = false, .fw = fw, .fh = fh, .left = 0, .top = 0, .right = 0, .bottom = 0, .reach = reachOf(boxes) };
    for (boxes) |b| {
        const s = spread(b);
        const dy: i32 = @intFromFloat(b.dy);
        t.left = @max(t.left, s - inset);
        t.right = t.left;
        t.top = @max(t.top, s - inset - dy);
        t.bottom = @max(t.bottom, s - inset + dy);
    }
    const lw = t.left + fw + t.right;
    const lh = t.top + fh + t.bottom;
    const dw: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(lw)) * scale));
    const dh: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(lh)) * scale));
    t.pb = try PixelBuffer.createAlpha(dw, dh);

    // The frame, in logical pixels from the texture's corner.
    const fx0: f32 = @floatFromInt(t.left);
    const fy0: f32 = @floatFromInt(t.top);
    const ffw: f32 = @floatFromInt(fw);
    const ffh: f32 = @floatFromInt(fh);
    for (0..dh) |j| {
        const y = (@as(f32, @floatFromInt(j)) + 0.5) / scale - fy0;
        for (0..dw) |i| {
            const x = (@as(f32, @floatFromInt(i)) + 0.5) / scale - fx0;
            if (x >= 0 and x < ffw and y >= 0 and y < ffh) continue;
            // Painted one over the other, as Breeze's BoxShadowRenderer.
            var a: f32 = 0;
            for (boxes) |b| {
                const sigma = b.blur / 2;
                const bx = coverage(x, inset, ffw - inset, sigma);
                const by = coverage(y, inset + b.dy, ffh - inset + b.dy, sigma);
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

/// The shadow of one frame: its corners and sides, below the frame's
/// other parts. Clicks go through it.
pub const Shadow = struct {
    pieces: *scene.Pieces,
    enabled: bool = true,
    /// What it shows now, to skip updates that change nothing.
    shown: ?struct { tex: *PixelBuffer, w: i32, h: i32, hide: Sides } = null,

    /// Sides that cast no shadow: another window or the screen's edge
    /// is against them.
    pub const Sides = @import("wm/tiling.zig").Sides;

    pub fn init(parent: *scene.Tree) !Shadow {
        const p = scene.Pieces.create(parent) orelse return error.OutOfMemory;
        return .{ .pieces = p };
    }

    pub fn setEnabled(s: *Shadow, on: bool) void {
        s.enabled = on;
        s.pieces.node().setEnabled(on);
    }

    /// Puts the shadow around a frame `w` x `h` with its corner at the
    /// parent's origin. A side in `hide` loses its corners too: the
    /// shadows of the sides beside it run straight to the frame's edge,
    /// so windows side by side cast one shadow.
    pub fn update(s: *Shadow, w: i32, h: i32, is_active: bool, hide: Sides) void {
        const t = texture(is_active, w, h) orelse return;
        if (s.shown) |o| if (o.tex == t.pb and o.w == w and o.h == h and o.hide == hide) return;
        s.shown = .{ .tex = t.pb, .w = w, .h = h, .hide = hide };
        // How far each corner reaches into the frame: less on a frame too
        // small for two whole corners, none on a hidden side.
        const kl = if (hide.left) 0 else @min(t.reach, @divTrunc(w, 2));
        const kr = if (hide.right) 0 else @min(t.reach, w - kl);
        const kt = if (hide.top) 0 else @min(t.reach, @divTrunc(h, 2));
        const kb = if (hide.bottom) 0 else @min(t.reach, h - kt);
        // How far the shadow shows past each side.
        const el = if (hide.left) 0 else t.left;
        const er = if (hide.right) 0 else t.right;
        const et = if (hide.top) 0 else t.top;
        const eb = if (hide.bottom) 0 else t.bottom;
        // Source columns and rows in the texture, destination on screen.
        // A texture for a smaller frame is that frame's size, so its
        // corners meet with no side between them.
        const xs = [3][2]i32{ .{ 0, t.left + kl }, .{ t.left + t.reach, 1 }, .{ t.left + t.fw - kr, kr + t.right } };
        const ys = [3][2]i32{ .{ 0, t.top + kt }, .{ t.top + t.reach, 1 }, .{ t.top + t.fh - kb, kb + t.bottom } };
        const xd = [3][2]i32{ .{ -el, el + kl }, .{ kl, w - kl - kr }, .{ w - kr, kr + er } };
        const yd = [3][2]i32{ .{ -et, et + kt }, .{ kt, h - kt - kb }, .{ h - kb, kb + eb } };
        // The node's box starts at the texture's corner.
        var list: [scene.Pieces.max]scene.Pieces.Piece = undefined;
        var n: usize = 0;
        for (0..3) |row| for (0..3) |col| {
            if (row == 1 and col == 1) continue;
            const dw = xd[col][1];
            const dh = yd[row][1];
            if (dw <= 0 or dh <= 0) continue;
            list[n] = .{
                .dst = .{ .x = xd[col][0] + el, .y = yd[row][0] + et, .width = dw, .height = dh },
                .src = .{
                    .x = @as(f64, @floatFromInt(xs[col][0])) * t.scale,
                    .y = @as(f64, @floatFromInt(ys[row][0])) * t.scale,
                    .width = @as(f64, @floatFromInt(xs[col][1])) * t.scale,
                    .height = @as(f64, @floatFromInt(ys[row][1])) * t.scale,
                },
            };
            n += 1;
        };
        s.pieces.node().setPosition(-el, -et);
        s.pieces.set(t.image, @max(0, el + w + er), @max(0, et + h + eb), list[0..n]);
    }
};
