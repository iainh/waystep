//! Window shadows, after KDE's Breeze decoration a size smaller: two
//! blurred boxes a little inside the frame and moved down, drawn once per
//! focus state into a texture with the frame's place cut out, and shown
//! around each frame in eight pieces by one scene node. The corners come
//! from the texture's corners and the sides stretch one row or column of
//! it. Each texture is a scene.Image, uploaded once and shared by every
//! shadow.
//!
//! On the GLES2 renderer a shader draws the same blurred boxes in those
//! pieces instead, so a shadow can take any size between the textures':
//! it grows and shrinks when the window gains or loses the focus, and
//! grows further while the window is dragged, as if lifted. Other
//! renderers show the textures and change at once.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const gles = @import("render/gles.zig");
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const Server = @import("server.zig").Server;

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

/// A window being dragged: higher above the others, so its shadow is
/// further down, softer and wider. Drawn only by the shader.
const lifted: [2]Box = .{
    .{ .dy = 16, .blur = 52, .alpha = 0.9 },
    .{ .dy = 6, .blur = 22, .alpha = 0.3 },
};

/// How high a window is: its shadow is `inactive`, `active` or
/// `lifted`, or one between them while it animates.
pub const Level = enum(u2) { inactive, active, lifted };

/// The boxes at a level from 0 (inactive) to 2 (lifted).
fn boxesAt(level: f32) [2]Box {
    const lo, const hi, const t = if (level <= 1) .{ &inactive, &active, level } else .{ &active, &lifted, level - 1 };
    var out: [2]Box = undefined;
    for (&out, lo, hi) |*o, a, b| o.* = .{
        .dy = a.dy + (b.dy - a.dy) * t,
        .blur = a.blur + (b.blur - a.blur) * t,
        .alpha = a.alpha + (b.alpha - a.alpha) * t,
    };
    return out;
}

/// How far past each side of the frame the boxes' blur shows.
const Extents = struct { left: i32, top: i32, right: i32, bottom: i32 };

fn extentsOf(boxes: *const [2]Box) Extents {
    var e: Extents = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    for (boxes) |b| {
        const s: f32 = @floatFromInt(spread(b));
        e.left = @max(e.left, @as(i32, @intFromFloat(s - inset)));
        e.top = @max(e.top, @as(i32, @intFromFloat(@ceil(s - inset - b.dy))));
        e.bottom = @max(e.bottom, @as(i32, @intFromFloat(@ceil(s - inset + b.dy))));
    }
    e.right = e.left;
    return e;
}

/// The server, for its renderer, event loop and DisableAnimations.
var server: ?*Server = null;

pub fn setup(s: *Server) void {
    server = s;
}

/// Whether the renderer draws shadows with the shader.
pub fn shaderDraws() bool {
    const s = server orelse return false;
    return c.wlr_renderer_is_gles2(s.renderer);
}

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
    /// The radius of its top corners and of its bottom ones.
    rt: f32,
    rb: f32,
};

/// The textures last drawn, for each focus state, frame size and corner
/// radii. Each is made again when the chrome scale changes. Shadows keep
/// the images they show.
var textures: [16]?Texture = @splat(null);
var textures_next: usize = 0;

/// The texture for a frame `w` x `h` whose top corners are rounded to
/// `rt` and bottom ones to `rb`.
fn texture(is_active: bool, w: i32, h: i32, rt: f32, rb: f32) ?*const Texture {
    const boxes = if (is_active) &active else &inactive;
    const sd = 2 * reachOf(boxes) + 1;
    const fw = std.math.clamp(w, 1, sd);
    const fh = std.math.clamp(h, 1, sd);
    const slot = for (&textures) |*s| {
        const t = s.* orelse continue;
        if (t.is_active == is_active and t.fw == fw and t.fh == fh and t.rt == rt and t.rb == rb) break s;
    } else blk: {
        const s = &textures[textures_next];
        textures_next = (textures_next + 1) % textures.len;
        release(s);
        break :blk s;
    };
    if (slot.*) |*t| {
        if (t.scale == buffer.chrome_scale) return t;
        release(slot);
    }
    var t = render(boxes, buffer.chrome_scale, fw, fh, rt, rb) catch return null;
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

fn render(boxes: *const [2]Box, scale: f32, fw: i32, fh: i32, rt: f32, rb: f32) !Texture {
    var t: Texture = .{ .pb = undefined, .scale = scale, .is_active = false, .fw = fw, .fh = fh, .left = 0, .top = 0, .right = 0, .bottom = 0, .reach = reachOf(boxes), .rt = rt, .rb = rb };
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
    const lim = @min(ffw, ffh) / 2;
    const rad = [4]f32{ @min(rt, lim), @min(rt, lim), @min(rb, lim), @min(rb, lim) };
    for (0..dh) |j| {
        const y = (@as(f32, @floatFromInt(j)) + 0.5) / scale - fy0;
        for (0..dw) |i| {
            const x = (@as(f32, @floatFromInt(i)) + 0.5) / scale - fx0;
            // The frame hides the shadow, but where its corners are
            // rounded off.
            var keep: f32 = 1;
            if (x >= 0 and x < ffw and y >= 0 and y < ffh) {
                keep = 1 - (cornerCoverage(x, y, .{ 0, 0, ffw, ffh }, rad, 1 / scale) orelse continue);
                if (keep <= 0) continue;
            }
            // Painted one over the other, as Breeze's BoxShadowRenderer.
            var a: f32 = 0;
            for (boxes) |b| {
                const ba = boxAlpha(x, y, b, .{ inset, inset + b.dy, ffw - inset, ffh - inset + b.dy }, rad);
                a = ba + a * (1 - ba);
            }
            // Black, premultiplied: only the alpha byte is set.
            t.pb.pixels[(j * dw + i) * 4 + 3] = @intFromFloat(@round(std.math.clamp(a * keep, 0, 1) * 255));
        }
    }
    return t;
}

/// A rounded corner of radius r leaves out of its box the part of the
/// r x r square past the arc: `spandrel_area` r^2 of it, centred
/// `spandrel_at` r in from the box's corner each way. It is small beside
/// the blur, so what it takes from the shadow is the Gaussian there times
/// its area. The shader in render/gles.zig does the same.
const spandrel_area: f32 = 1 - std.math.pi / 4.0;
const spandrel_at: f32 = (10 - 3 * std.math.pi) / (3 * (4 - std.math.pi));

/// What one blurred box `b` lying at `box` (x0, y0, x1, y1), its corners
/// rounded to `rad` (top left, top right, bottom left, bottom right),
/// brings to (x, y).
fn boxAlpha(x: f32, y: f32, b: Box, box: [4]f32, rad: [4]f32) f32 {
    const sigma = b.blur / 2;
    const k = 1 / (sigma * std.math.sqrt2);
    var a = coverage(x, box[0], box[2], sigma) * coverage(y, box[1], box[3], sigma);
    for (rad, 0..) |r, i| {
        if (r <= 0) continue;
        const cx = if (i % 2 == 0) box[0] + r * spandrel_at else box[2] - r * spandrel_at;
        const cy = if (i < 2) box[1] + r * spandrel_at else box[3] - r * spandrel_at;
        const dx = x - cx;
        const dy = y - cy;
        a -= r * r * spandrel_area * k * k / std.math.pi * @exp(-k * k * (dx * dx + dy * dy));
    }
    return b.alpha * @max(a, 0);
}

/// How much of (x, y), inside the rectangle `r` (x0, y0, x1, y1), one of
/// its corners rounded to `rad` (top left, top right, bottom left, bottom
/// right; 0 is square) covers, antialiased over `aa`; null away from its
/// rounded corners, where the rectangle covers all of it.
pub fn cornerCoverage(x: f32, y: f32, r: [4]f32, rad: [4]f32, aa: f32) ?f32 {
    const k, const cx, const cy = if (x < r[0] + rad[0] and y < r[1] + rad[0])
        .{ rad[0], r[0] + rad[0], r[1] + rad[0] }
    else if (x >= r[2] - rad[1] and y < r[1] + rad[1])
        .{ rad[1], r[2] - rad[1], r[1] + rad[1] }
    else if (x < r[0] + rad[2] and y >= r[3] - rad[2])
        .{ rad[2], r[0] + rad[2], r[3] - rad[2] }
    else if (x >= r[2] - rad[3] and y >= r[3] - rad[3])
        .{ rad[3], r[2] - rad[3], r[3] - rad[3] }
    else
        return null;
    const d = std.math.hypot(x - cx, y - cy);
    return std.math.clamp((k - d) / aa + 0.5, 0, 1);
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
    shown: ?struct { tex: *PixelBuffer, w: i32, h: i32, hide: Sides, level: f32, shader: bool, corners: [4]f32 } = null,
    /// The frame it goes around, from the last `update`.
    frame: ?struct { w: i32, h: i32, hide: Sides } = null,
    /// The level shown, from 0 (inactive) to 2 (lifted), and the one it
    /// animates to from `from`, since `start_ms`.
    level: f32 = 0,
    target: f32 = 0,
    from: f32 = 0,
    start_ms: i64 = 0,
    duration_ms: i64 = 0,
    timer: ?*c.struct_wl_event_source = null,
    /// The windows below that the shadow falls on (`setUnder`).
    under: [gles.Shadow.max_under]Under = undefined,
    under_n: usize = 0,
    /// The radius of the frame's corners (`setCorners`).
    corners: [4]f32 = @splat(0),
    /// The depth shown on each window below, which animates from
    /// `depth_from` to its `Under.depth` since `depth_start_ms`.
    depth: [gles.Shadow.max_under]f32 = undefined,
    depth_from: [gles.Shadow.max_under]f32 = undefined,
    depth_start_ms: i64 = 0,
    depth_animating: bool = false,

    /// A window below, from the frame's corner, and how much of its
    /// size the shadow takes on it: 1 for one far down, as the desktop.
    /// `id` tells the same window apart from one frame to the next.
    pub const Under = struct { id: usize, x: i32, y: i32, w: i32, h: i32, depth: f32 };

    const depth_ms = 220;

    /// Sides that cast no shadow: another window or the screen's edge
    /// is against them.
    pub const Sides = @import("wm/tiling.zig").Sides;

    pub fn init(parent: *scene.Tree) !Shadow {
        const p = scene.Pieces.create(parent) orelse return error.OutOfMemory;
        return .{ .pieces = p };
    }

    /// Stops its animation. The frame's tree destroys the node.
    pub fn deinit(s: *Shadow) void {
        if (s.timer) |t| _ = c.wl_event_source_remove(t);
        s.timer = null;
    }

    /// Rounds the frame's corners, and the shadow's with them, to `rad`:
    /// top left, top right, bottom left, bottom right; 0 is square. The
    /// next `update` shows it.
    pub fn setCorners(s: *Shadow, rad: [4]f32) void {
        s.corners = rad;
    }

    pub fn setEnabled(s: *Shadow, on: bool) void {
        s.enabled = on;
        s.pieces.node().setEnabled(on);
    }

    /// Puts the shadow around a frame `w` x `h` with its corner at the
    /// parent's origin, for a window at `level`. A side in `hide` loses
    /// its corners too: the shadows of the sides beside it run straight
    /// to the frame's edge, so windows side by side cast one shadow.
    /// When the shader draws it, a change of level animates.
    pub fn update(s: *Shadow, w: i32, h: i32, level: Level, hide: Sides) void {
        // Only the shader draws a lifted shadow.
        const to: f32 = if (level == .lifted and !shaderDraws()) 1 else @floatFromInt(@intFromEnum(level));
        if (to != s.target) {
            if (s.frame != null and s.enabled and animates()) {
                s.from = s.level;
                s.target = to;
                s.start_ms = nowMs();
                // Picked up quickly, set down gently.
                s.duration_ms = if (to == 2) 140 else if (s.from > 1) 260 else 180;
                s.arm();
            } else {
                s.stop();
                s.level = to;
                s.target = to;
            }
        }
        s.frame = .{ .w = w, .h = h, .hide = hide };
        s.show();
    }

    /// Sets the windows below the shadow falls on, nearest first; only
    /// the first `gles.Shadow.max_under` count.
    /// A window that comes under it, or whose depth changes, as when a
    /// window is raised over it, eases to its new depth from the one it
    /// showed, or from the desktop's.
    pub fn setUnder(s: *Shadow, list: []const Under) void {
        const n = @min(list.len, s.under.len);
        const same = n == s.under_n and for (list[0..n], s.under[0..n]) |a, b| {
            if (a.id != b.id or a.x != b.x or a.y != b.y or a.w != b.w or a.h != b.h or a.depth != b.depth) break false;
        } else true;
        if (same) return;
        // Each window's depth shown now and where it eases from, matched
        // by id; a window new under the shadow starts from the desktop.
        var depth: [gles.Shadow.max_under]f32 = undefined;
        var from: [gles.Shadow.max_under]f32 = undefined;
        var retarget = false;
        for (list[0..n], 0..) |u, i| {
            const old = for (s.under[0..s.under_n], 0..) |o, j| {
                if (o.id == u.id) break j;
            } else null;
            if (old) |j| {
                depth[i] = s.depth[j];
                from[i] = s.depth_from[j];
                if (s.under[j].depth != u.depth) retarget = true;
            } else {
                depth[i] = 1;
                from[i] = 1;
                if (u.depth != 1) retarget = true;
            }
        }
        @memcpy(s.under[0..n], list[0..n]);
        s.under_n = n;
        if (retarget and s.frame != null and s.enabled and animates()) {
            // From where each one is now.
            @memcpy(s.depth_from[0..n], depth[0..n]);
            @memcpy(s.depth[0..n], depth[0..n]);
            s.depth_start_ms = nowMs();
            s.depth_animating = true;
            s.arm();
        } else if (s.depth_animating) {
            @memcpy(s.depth[0..n], depth[0..n]);
            @memcpy(s.depth_from[0..n], from[0..n]);
        } else {
            for (s.depth[0..n], list[0..n]) |*d, u| d.* = u.depth;
        }
        s.shown = null;
        s.show();
    }

    fn animates() bool {
        const srv = server orelse return false;
        return shaderDraws() and !@import("anim.zig").disabled(srv);
    }

    fn arm(s: *Shadow) void {
        const srv = server.?;
        if (s.timer == null) s.timer = c.wl_event_loop_add_timer(srv.loop, onTimer, s);
        const t = s.timer orelse return s.stop();
        _ = c.wl_event_source_timer_update(t, stepMs());
    }

    /// Ends the animations where they are going.
    fn stop(s: *Shadow) void {
        s.level = s.target;
        if (s.depth_animating) {
            s.depth_animating = false;
            for (s.depth[0..s.under_n], s.under[0..s.under_n]) |*d, u| d.* = u.depth;
            s.shown = null;
        }
        if (s.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
    }

    /// How far an animation started at `start` and lasting `ms` is, eased
    /// out: quick at first, settling into place. 1 at its end.
    fn eased(start: i64, ms: i64) f32 {
        const u = std.math.clamp(@as(f32, @floatFromInt(nowMs() - start)) / @as(f32, @floatFromInt(@max(1, ms))), 0, 1);
        return 1 - (1 - u) * (1 - u) * (1 - u);
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const s: *Shadow = @ptrCast(@alignCast(data));
        var more = false;
        if (s.level != s.target) {
            const e = eased(s.start_ms, s.duration_ms);
            s.level = if (e >= 1) s.target else s.from + (s.target - s.from) * e;
            more = e < 1;
        }
        if (s.depth_animating) {
            const e = eased(s.depth_start_ms, depth_ms);
            for (s.depth[0..s.under_n], s.depth_from[0..s.under_n], s.under[0..s.under_n]) |*d, f, u|
                d.* = if (e >= 1) u.depth else f + (u.depth - f) * e;
            s.depth_animating = e < 1;
            more = more or e < 1;
            s.shown = null;
        }
        if (more) _ = c.wl_event_source_timer_update(s.timer.?, stepMs());
        s.show();
        return 0;
    }

    /// Lays the pieces out for the frame and level.
    fn show(s: *Shadow) void {
        const f = s.frame orelse return;
        const w = f.w;
        const h = f.h;
        const hide = f.hide;
        // The texture of the nearer state shows the pieces where the
        // shader does not draw them, as in a minimize's snapshot.
        const cr = s.corners;
        const t = texture(s.level >= 0.5, w, h, @max(cr[0], cr[1]), @max(cr[2], cr[3])) orelse return;
        const shader = shaderDraws();
        if (s.shown) |o| if (o.tex == t.pb and o.w == w and o.h == h and o.hide == hide and o.level == s.level and o.shader == shader and std.mem.eql(f32, &o.corners, &cr)) return;
        s.shown = .{ .tex = t.pb, .w = w, .h = h, .hide = hide, .level = s.level, .shader = shader, .corners = cr };
        const boxes = boxesAt(s.level);
        // How far the shadow shows past each side: the texture's, unless
        // the shader draws a level between the textures'.
        const ext: Extents = if (s.level == 0 or s.level == 1) .{ .left = t.left, .top = t.top, .right = t.right, .bottom = t.bottom } else extentsOf(&boxes);
        // How far each corner reaches into the frame: less on a frame too
        // small for two whole corners, none on a hidden side.
        const kl = if (hide.left) 0 else @min(t.reach, @divTrunc(w, 2));
        const kr = if (hide.right) 0 else @min(t.reach, w - kl);
        const kt = if (hide.top) 0 else @min(t.reach, @divTrunc(h, 2));
        const kb = if (hide.bottom) 0 else @min(t.reach, h - kt);
        const el = if (hide.left) 0 else ext.left;
        const er = if (hide.right) 0 else ext.right;
        const et = if (hide.top) 0 else ext.top;
        const eb = if (hide.bottom) 0 else ext.bottom;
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
        s.pieces.set(t.image, @max(0, el + w + er), @max(0, et + h + eb), list[0..n], if (shader) shaderOf(&boxes, el, et, w, h, hide, cr, s.under[0..s.under_n], s.depth[0..s.under_n]) else null);
    }
};

/// The boxes for the shader, around a frame `w` x `h` at (el, et) in the
/// node. A hidden side's box runs on past it, so the sides beside it
/// keep their whole shadow up to the frame's edge, as their texture
/// columns and rows do.
fn shaderOf(boxes: *const [2]Box, el: i32, et: i32, w: i32, h: i32, hide: Shadow.Sides, rad: [4]f32, under: []const Shadow.Under, depth: []const f32) gles.Shadow {
    const far = 1e6;
    const x0: f32 = @floatFromInt(el);
    const y0: f32 = @floatFromInt(et);
    const fw: f32 = @floatFromInt(w);
    const fh: f32 = @floatFromInt(h);
    var out: gles.Shadow = .{
        .box = .{
            if (hide.left) -far else x0 + inset,
            if (hide.top) -far else y0 + inset,
            if (hide.right) far else x0 + fw - inset,
            if (hide.bottom) far else y0 + fh - inset,
        },
        .layers = undefined,
        .frame = .{ x0, y0, x0 + fw, y0 + fh },
        .rad = rad,
    };
    for (&out.layers, boxes) |*l, b| l.* = .{ .dy = b.dy, .k = 1 / (b.blur / 2 * std.math.sqrt2), .alpha = b.alpha };
    // The shader starts at desktop depth and blends farthest first. Only
    // the far end at that depth is redundant. Use the animated depths.
    const n = std.mem.trimEnd(f32, depth, &.{1}).len;
    for (under[0..n], 0..) |u, i| {
        const ux: f32 = @floatFromInt(u.x + el);
        const uy: f32 = @floatFromInt(u.y + et);
        out.under[i] = .{ ux, uy, ux + @as(f32, @floatFromInt(u.w)), uy + @as(f32, @floatFromInt(u.h)) };
        out.under_f[i] = depth[i];
    }
    out.under_n = @intCast(n);
    return out;
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

/// About one output frame.
fn stepMs() c_int {
    return @intCast(@max(1, @divTrunc(@import("morph.zig").stepUs(server.?), 1000)));
}
