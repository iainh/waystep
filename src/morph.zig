//! Animations Window Maker could not draw on X, drawn by the renderer (on
//! the GPU when there is one) at the output's frame rate. Both show the
//! window as it was when the animation started.
//!
//! genie: miniaturizing and hiding (IconificationStyle = Genie). The
//! window is drawn once into a texture; every frame then draws it into a
//! buffer one device pixel row at a time, each row narrowed by a funnel
//! from the window down to its icon, so the window bends towards the icon
//! and pours into it. The pixels each row's ends and the shape's top and
//! bottom rows only partly cover are drawn at that fraction of their
//! opacity, so the edges are anti-aliased. Restoring runs the same path
//! backwards.
//!
//! morph: maximizing, unmaximizing and fullscreen. A copy of the window's
//! scene tree, sharing its buffers, stretches to the new geometry with a
//! slight overshoot, keeping the title bar, resize bar and shadow at
//! their size, then fades into the window once its client has drawn at
//! the new size.
//!
//! open and close: a window shown for the first time fades in from a
//! little smaller, and one that goes away fades out, shrinking a little.
//! Each is a copy, as the morph's, scaled about the window's centre.
//!
//! They run on the Animator, so `anim capture` and `anim delay` record and
//! slow them: they then take a fixed number of steps. The close fade
//! outlives its window, so it runs detached, beside the others; `anim
//! capture DIR move` records it.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const anim = @import("anim.zig");
const iconyard = @import("wm/iconyard.zig");
const View = @import("view.zig").View;
const Server = @import("server.zig").Server;
const PixelBuffer = @import("render/buffer.zig").PixelBuffer;
const gles = @import("render/gles.zig");

const gpa = @import("alloc.zig").gpa;

const Rect = iconyard.Rect;

const genie_ms = 420;
const morph_move_ms = 220;
const morph_fade_ms = 140;
/// The steps a morph waits at most for the client to draw at its new size.
const morph_max_wait = 15;

/// A rectangle with fractional coordinates, so slow steps do not judder.
const RectF = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    fn of(r: Rect) RectF {
        return .{ .x = @floatFromInt(r.x), .y = @floatFromInt(r.y), .w = @floatFromInt(r.w), .h = @floatFromInt(r.h) };
    }

    fn lerp(a: RectF, b: RectF, t: f32) RectF {
        return .{ .x = mix(a.x, b.x, t), .y = mix(a.y, b.y, t), .w = mix(a.w, b.w, t), .h = mix(a.h, b.h, t) };
    }
};

fn mix(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

fn clamp01(t: f32) f32 {
    return std.math.clamp(t, 0, 1);
}

fn smoothstep(t: f32) f32 {
    return t * t * (3 - 2 * t);
}

fn easeInOutCubic(t: f32) f32 {
    return if (t < 0.5) 4 * t * t * t else 1 - std.math.pow(f32, -2 * t + 2, 3) / 2;
}

pub fn easeOutCubic(t: f32) f32 {
    return 1 - std.math.pow(f32, 1 - t, 3);
}

/// Ends a little past 1 and settles back: about 4% at its furthest.
fn easeOutBack(t: f32) f32 {
    const c1: f32 = 1.0;
    const c3 = c1 + 1;
    const u = t - 1;
    return 1 + c3 * u * u * u + c1 * u * u;
}

fn frameRect(v: *const View) Rect {
    return .{ .x = v.frame_x, .y = v.frame_y, .w = v.frame.width, .h = v.frame.height };
}

/// One leaf of the window's scene tree, or the part of it shown, copied,
/// at its place relative to the window's frame. Rectangles are copied as
/// one-pixel buffers: unlike scene rectangles, buffers can refuse input,
/// so clicks go through the copy to what is under it.
pub const Piece = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    sb: *scene.Buffer = undefined,
    opacity: f32 = 1,
};

fn noInput(_: *scene.Buffer, _: *f64, _: *f64) callconv(.c) bool {
    return false;
}

/// A copy of a window's scene tree, laid out for any rectangle.
pub const Copy = struct {
    tree: *scene.Tree,
    pieces: std.ArrayList(Piece) = .empty,
    /// The window's frame when it was copied.
    base: Rect,

    /// Copies what `v` shows just above it, even when it is not shown.
    /// Only the parts of each leaf that nothing opaque above it hides are
    /// copied: when the copy fades, what the window hides (the black
    /// rectangle behind its frame, the shadow's corners) must stay hidden.
    pub fn create(v: *View) ?Copy {
        var leaves: std.ArrayList(Leaf) = .empty;
        defer {
            for (leaves.items) |*l| l.deinit();
            leaves.deinit(gpa);
        }
        collectChildren(&leaves, v.tree.node(), 0, 0);
        if (leaves.items.len == 0) return null;
        const tree: *scene.Tree = scene.Tree.create(v.tree.node().parent().?) orelse return null;
        tree.node().placeAbove(v.tree.node());
        var cp: Copy = .{ .tree = tree, .base = frameRect(v) };

        // What each leaf shows, from the top one down.
        const shown = gpa.alloc(c.pixman_region32_t, leaves.items.len) catch {
            cp.destroy();
            return null;
        };
        defer {
            for (shown) |*r| c.pixman_region32_fini(r);
            gpa.free(shown);
        }
        var hidden: c.pixman_region32_t = undefined;
        c.pixman_region32_init(&hidden);
        defer c.pixman_region32_fini(&hidden);
        var i = leaves.items.len;
        while (i > 0) {
            i -= 1;
            const l = &leaves.items[i];
            c.pixman_region32_init_rect(&shown[i], l.x, l.y, @intCast(l.w), @intCast(l.h));
            _ = c.pixman_region32_subtract(&shown[i], &shown[i], &hidden);
            c.pixman_region32_translate(&l.solid, l.x, l.y);
            _ = c.pixman_region32_union(&hidden, &hidden, &l.solid);
        }
        for (leaves.items, shown) |*l, *r| {
            // A rotated buffer's rows are not the screen's: it stays whole.
            if (l.kind == .buffer and l.kind.buffer.transform != c.WL_OUTPUT_TRANSFORM_NORMAL) {
                cp.emit(l, .{ .x1 = l.x, .y1 = l.y, .x2 = l.x + l.w, .y2 = l.y + l.h });
                continue;
            }
            var n: c_int = 0;
            const boxes = c.pixman_region32_rectangles(r, &n);
            for (0..@intCast(n)) |k| cp.emit(l, boxes[k]);
        }
        if (cp.pieces.items.len == 0) {
            cp.destroy();
            return null;
        }
        return cp;
    }

    pub fn destroy(cp: *Copy) void {
        cp.tree.node().destroy();
        cp.pieces.deinit(gpa);
    }

    /// A leaf of the window's scene tree, at its place in the frame, and
    /// its opaque part in its own coordinates, as the scene works it out.
    const Leaf = struct {
        x: i32,
        y: i32,
        w: i32,
        h: i32,
        kind: union(enum) {
            rect: struct {
                /// Premultiplied.
                color: [4]f32,
                /// A 1x1 image of it, made for the first copied part.
                img: ?*scene.Image = null,
            },
            buffer: struct {
                show: Shown,
                /// The part of the buffer shown, in buffer pixels.
                src: c.struct_wlr_fbox,
                transform: scene.Buffer.Transform,
                opacity: f32,
            },
        },
        solid: c.pixman_region32_t,

        /// What every copied part of a buffer draws: an image sharing the
        /// scene's texture, referenced by the leaf, or a client buffer,
        /// locked by the leaf, whose texture is shared already.
        const Shown = union(enum) { img: *scene.Image, client: *c.struct_wlr_buffer };

        fn deinit(l: *Leaf) void {
            c.pixman_region32_fini(&l.solid);
            switch (l.kind) {
                .rect => |r| if (r.img) |img| img.unref(),
                .buffer => |b| switch (b.show) {
                    .img => |img| img.unref(),
                    .client => |buf| c.wlr_buffer_unlock(buf),
                },
            }
        }
    };

    /// Collects the leaves under the tree `node`, even when it is disabled
    /// itself: the window is hidden while it animates.
    fn collectChildren(leaves: *std.ArrayList(Leaf), node: *scene.Node, x: i32, y: i32) void {
        var next = node.asTree().bottom();
        while (next) |child| : (next = child.above()) {
            collect(leaves, child, x + child.pos().x, y + child.pos().y);
        }
    }

    fn collect(leaves: *std.ArrayList(Leaf), node: *scene.Node, x: i32, y: i32) void {
        if (!node.isEnabled()) return;
        var l: Leaf = .{ .x = x, .y = y, .w = 0, .h = 0, .kind = undefined, .solid = undefined };
        switch (node.kind()) {
            .tree => return collectChildren(leaves, node, x, y),
            .rect => {
                const r: *scene.Rect = node.asRect();
                const size = r.size();
                const color = r.color();
                if (size.w <= 0 or size.h <= 0 or color[3] == 0) return;
                l.w = size.w;
                l.h = size.h;
                l.kind = .{ .rect = .{ .color = color } };
                if (color[3] >= 1) c.pixman_region32_init_rect(&l.solid, 0, 0, @intCast(l.w), @intCast(l.h)) else c.pixman_region32_init(&l.solid);
            },
            .buffer => {
                const b: *scene.Buffer = node.asBuffer();
                const show: Leaf.Shown = if (b.shareImage()) |img|
                    .{ .img = img }
                else
                    .{ .client = c.wlr_buffer_lock(b.buffer() orelse return) };
                const bw, const bh = switch (show) {
                    .img => |img| .{ img.width, img.height },
                    .client => |buf| .{ buf.width, buf.height },
                };
                var src: c.struct_wlr_fbox = b.sourceBox();
                if (c.wlr_fbox_empty(&src)) src = .{ .x = 0, .y = 0, .width = @floatFromInt(bw), .height = @floatFromInt(bh) };
                // The size it is shown at, as the scene works it out.
                l.w = b.destSize().w;
                l.h = b.destSize().h;
                if (l.w <= 0 or l.h <= 0) {
                    l.w = @intFromFloat(@round(src.width));
                    l.h = @intFromFloat(@round(src.height));
                    if (b.transform() & 1 != 0) std.mem.swap(i32, &l.w, &l.h);
                }
                l.kind = .{ .buffer = .{ .show = show, .src = src, .transform = b.transform(), .opacity = b.opacity() } };
                if (l.w <= 0 or l.h <= 0) {
                    c.pixman_region32_init(&l.solid);
                    return l.deinit();
                }
                if (b.opacity() < 1) {
                    c.pixman_region32_init(&l.solid);
                } else if (b.isOpaque()) {
                    c.pixman_region32_init_rect(&l.solid, 0, 0, @intCast(l.w), @intCast(l.h));
                } else {
                    c.pixman_region32_init(&l.solid);
                    _ = c.pixman_region32_copy(&l.solid, b.opaqueRegion());
                }
            },
            // A shadow: each piece is a leaf of its own, never opaque.
            .pieces => {
                const p: *scene.Pieces = node.asPieces();
                const img = p.image() orelse return;
                for (p.list()) |piece| {
                    var pl: Leaf = .{
                        .x = x + piece.dst.x,
                        .y = y + piece.dst.y,
                        .w = piece.dst.width,
                        .h = piece.dst.height,
                        .kind = .{ .buffer = .{ .show = .{ .img = img.ref() }, .src = piece.src, .transform = c.WL_OUTPUT_TRANSFORM_NORMAL, .opacity = 1 } },
                        .solid = undefined,
                    };
                    c.pixman_region32_init(&pl.solid);
                    leaves.append(gpa, pl) catch pl.deinit();
                }
                return;
            },
        }
        leaves.append(gpa, l) catch l.deinit();
    }

    /// Copies the part `box` of leaf `l`.
    fn emit(cp: *Copy, l: *Leaf, box: c.pixman_box32_t) void {
        const lw: f32 = @floatFromInt(l.w);
        const lh: f32 = @floatFromInt(l.h);
        const x: f32 = @floatFromInt(box.x1);
        const w: f32 = @floatFromInt(box.x2 - box.x1);
        const y: f32 = @floatFromInt(box.y1);
        const y1: f32 = @floatFromInt(box.y2);
        {
            var piece: Piece = .{ .x = x, .y = y, .w = w, .h = y1 - y };
            switch (l.kind) {
                .rect => |*r| {
                    if (r.img == null) {
                        const pb = PixelBuffer.create(1, 1) catch return;
                        defer pb.drop();
                        // Both premultiplied.
                        for (0..4) |k| pb.pixels[k] = @intFromFloat(@round(std.math.clamp(r.color[k], 0, 1) * 255));
                        if (r.color[3] < 1) pb.format = c.DRM_FORMAT_ABGR8888;
                        r.img = scene.Image.create(&pb.base) orelse return;
                    }
                    piece.sb = scene.Buffer.createImage(cp.tree, r.img.?) orelse return;
                    cp.append(piece);
                },
                .buffer => |b| {
                    const sb: *scene.Buffer = switch (b.show) {
                        .img => |img| scene.Buffer.createImage(cp.tree, img),
                        .client => |buf| scene.Buffer.create(cp.tree, buf),
                    } orelse return;
                    if (b.transform == c.WL_OUTPUT_TRANSFORM_NORMAL) {
                        // The same part of the buffer, in buffer pixels.
                        const lx: f32 = @floatFromInt(l.x);
                        const ly: f32 = @floatFromInt(l.y);
                        const part: c.struct_wlr_fbox = .{
                            .x = b.src.x + @as(f64, (x - lx) / lw) * b.src.width,
                            .y = b.src.y + @as(f64, (y - ly) / lh) * b.src.height,
                            .width = @as(f64, w / lw) * b.src.width,
                            .height = @as(f64, (y1 - y) / lh) * b.src.height,
                        };
                        sb.setSourceBox(&part);
                    } else sb.setSourceBox(&b.src);
                    sb.setTransform(b.transform);
                    sb.setFilterMode(c.WLR_SCALE_FILTER_BILINEAR);
                    piece.sb = sb;
                    piece.opacity = b.opacity;
                    cp.append(piece);
                },
            }
        }
    }

    fn append(cp: *Copy, p: Piece) void {
        p.sb.setInputFilter(noInput);
        cp.pieces.append(gpa, p) catch p.sb.node().destroy();
    }

    /// Lays every piece out where `map.box` puts it ({x0, y0, x1, y1} on
    /// the screen), at `alpha` of its opacity.
    pub fn place(cp: *Copy, map: anytype, alpha: f32) void {
        // Each change to a shown piece works out again what the whole
        // scene shows under it; changed while hidden, the copy needs that
        // only once, when it shows again.
        const tree = cp.tree.node();
        const shown = tree.isEnabled();
        tree.setEnabled(false);
        defer tree.setEnabled(shown);
        for (cp.pieces.items) |*p| {
            const n = p.sb.node();
            const b = map.box(p);
            // Both edges are rounded, so neighbouring pieces stay joined.
            // A client's surfaces can reach 2^20 past a frame 1 pixel
            // wide, which stretches far past an i32: they are held far
            // off every output.
            const far = 1 << 24;
            const x0: i32 = @intFromFloat(@round(std.math.clamp(b[0], -far, far)));
            const y0: i32 = @intFromFloat(@round(std.math.clamp(b[1], -far, far)));
            const x1: i32 = @intFromFloat(@round(std.math.clamp(b[2], -far, far)));
            const y1: i32 = @intFromFloat(@round(std.math.clamp(b[3], -far, far)));
            if (x1 <= x0 or y1 <= y0) {
                n.setEnabled(false);
                continue;
            }
            n.setEnabled(true);
            n.setPosition(x0, y0);
            p.sb.setDestSize(x1 - x0, y1 - y0);
            p.sb.setOpacity(p.opacity * alpha);
        }
    }
};

/// The progress of an animation, from 0 to 1, from the time since it
/// started. When steps are captured or delayed it moves in equal steps
/// instead. It ends at once when the Animator finishes the animation
/// early: `finish` shows the end.
pub const Clock = struct {
    anim: *const anim.Animator,
    start: i64,
    ms: u32,
    i: u32 = 0,
    fixed: bool,
    ended: bool = false,

    pub fn init(s: *Server, ms: u32) Clock {
        const a = &s.anim;
        return .{ .anim = a, .start = nowUs(), .ms = ms, .fixed = a.capture_dir != null or a.delay_ms != null };
    }

    fn nowUs() i64 {
        var ts: c.struct_timespec = undefined;
        _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
        return @as(i64, ts.tv_sec) * 1_000_000 + @divTrunc(@as(i64, ts.tv_nsec), 1000);
    }

    /// The next point to show, or null after the end was shown.
    pub fn next(cl: *Clock) ?f32 {
        if (cl.ended or cl.anim.finishing) return null;
        const i: f32 = @floatFromInt(cl.i);
        cl.i += 1;
        const ms: f32 = @floatFromInt(cl.ms);
        var t = if (cl.fixed)
            // One step for each frame at 60 Hz.
            i / @max(1, @round(ms / 16))
        else
            @max(@as(f32, @floatFromInt(nowUs() - cl.start)) / (ms * 1000), i / (ms / 2));
        if (t >= 1) {
            t = 1;
            cl.ended = true;
        }
        return t;
    }
};

/// A hidden surface gets no frame callbacks from the scene, and clients
/// wait for one to draw again.
fn frameDone(v: *View) void {
    const s = v.surface() orelse return;
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    c.wlr_surface_send_frame_done(s, &ts);
}

/// The time to the next step: a little under the first output's frame, so
/// no frame is missed.
pub fn stepUs(s: *Server) u32 {
    const outs = s.outputs.items;
    const mhz: i64 = if (outs.len > 0) outs[0].wlr_output.refresh else 0;
    const frame: i64 = if (mhz > 0) @divTrunc(1_000_000_000, mhz) else 16_667;
    return @intCast(@max(4000, @divTrunc(frame * 3, 4)));
}

// ---- genie ----

/// Where the genie puts the window at a point `u` of the way from the
/// window `w` to its icon `i`, in layout coordinates.
const GenieShape = struct {
    w: RectF,
    i: RectF,
    /// How far the funnel has closed, 0 to 1.
    funnel: f32,
    /// The screen rows of the funnel's wide end (the window's edge away
    /// from the icon) and narrow end (the icon's edge facing the window).
    wide_y: f32,
    narrow_y: f32,
    /// Where the window's top and bottom edges are now.
    top: f32,
    bottom: f32,

    fn at(w: RectF, i: RectF, u: f32) GenieShape {
        const below = i.y + i.h / 2 >= w.y + w.h / 2;
        // The window bends first, then slides down the funnel, its edge
        // nearest the icon leading.
        const near = easeInOutCubic(clamp01((u - 0.25) / 0.6));
        const far = easeInOutCubic(clamp01((u - 0.4) / 0.6));
        return .{
            .w = w,
            .i = i,
            .funnel = easeInOutCubic(clamp01(u / 0.45)),
            .wide_y = if (below) w.y else w.y + w.h,
            .narrow_y = if (below) i.y else i.y + i.h,
            .top = mix(w.y, i.y, if (below) far else near),
            .bottom = mix(w.y + w.h, i.y + i.h, if (below) near else far),
        };
    }

    /// The screen row of the window's row `y` (from its frame's top).
    fn screenY(g: *const GenieShape, y: f32) f32 {
        return g.top + y / @max(1, g.w.h) * (g.bottom - g.top);
    }

    /// The window's row shown on screen row `sy`.
    fn localY(g: *const GenieShape, sy: f32) f32 {
        return (sy - g.top) / @max(0.001, g.bottom - g.top) * g.w.h;
    }

    /// Where the frame's left and right edges are on screen row `sy`.
    fn edges(g: *const GenieShape, sy: f32) [2]f32 {
        const span = g.narrow_y - g.wide_y;
        const q = if (@abs(span) < 1) 1 else clamp01((sy - g.wide_y) / span);
        const k = g.funnel * smoothstep(q);
        return .{ mix(g.w.x, g.i.x, k), mix(g.w.x + g.w.w, g.i.x + g.i.w, k) };
    }
};

/// ARGB8888 buffers from the server's allocator: linear ones, which any
/// renderer can draw into and read, or else the driver's own layout.
fn allocFormat(s: *Server, w: i32, h: i32) ?struct { buf: *c.struct_wlr_buffer, modifier: u64 } {
    // DRM_FORMAT_MOD_LINEAR and DRM_FORMAT_MOD_INVALID.
    for ([_]u64{ 0, 0x00ffffffffffffff }) |m| {
        var mods = [1]u64{m};
        const fmt: c.struct_wlr_drm_format = .{ .format = c.DRM_FORMAT_ARGB8888, .len = 1, .capacity = 1, .modifiers = &mods };
        if (c.wlr_allocator_create_buffer(s.allocator, w, h, &fmt)) |b| return .{ .buf = b, .modifier = m };
    }
    return null;
}

/// The window drawn once, its shadow included, at `scale`.
const Snapshot = struct {
    buf: *c.struct_wlr_buffer,
    tex: *c.struct_wlr_texture,
    /// What it covers relative to the frame's corner, in logical pixels.
    box: RectF,
    /// The modifier its buffer was allocated with, for the frames'.
    modifier: u64,

    fn create(v: *View, scale: f32) ?Snapshot {
        const s = v.server;
        var leaves: std.ArrayList(Copy.Leaf) = .empty;
        defer {
            for (leaves.items) |*l| l.deinit();
            leaves.deinit(gpa);
        }
        Copy.collectChildren(&leaves, v.tree.node(), 0, 0);
        if (leaves.items.len == 0) return null;
        var x0: i32 = std.math.maxInt(i32);
        var y0: i32 = std.math.maxInt(i32);
        var x1: i32 = std.math.minInt(i32);
        var y1: i32 = std.math.minInt(i32);
        for (leaves.items) |l| {
            x0 = @min(x0, l.x);
            y0 = @min(y0, l.y);
            x1 = @max(x1, l.x + l.w);
            y1 = @max(y1, l.y + l.h);
        }
        const dev = struct {
            fn px(v_: i32, sc: f32) i32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v_)) * sc));
            }
        }.px;
        const dw = dev(x1 - x0, scale);
        const dh = dev(y1 - y0, scale);
        if (dw <= 0 or dh <= 0) return null;
        const a = allocFormat(s, dw, dh) orelse return null;
        const pass = c.wlr_renderer_begin_buffer_pass(s.renderer, a.buf, null) orelse {
            c.wlr_buffer_drop(a.buf);
            return null;
        };
        c.wlr_render_pass_add_rect(pass, &.{
            .box = .{ .x = 0, .y = 0, .width = dw, .height = dh },
            .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .blend_mode = c.WLR_RENDER_BLEND_MODE_NONE,
        });
        // Bottom to top, as the scene draws them; both edges of each are
        // rounded, so neighbours stay joined.
        for (leaves.items) |l| {
            const bx = dev(l.x - x0, scale);
            const by = dev(l.y - y0, scale);
            const dst: c.struct_wlr_box = .{ .x = bx, .y = by, .width = dev(l.x + l.w - x0, scale) - bx, .height = dev(l.y + l.h - y0, scale) - by };
            if (dst.width <= 0 or dst.height <= 0) continue;
            switch (l.kind) {
                // The scene's rectangle colours are premultiplied.
                .rect => |r| {
                    const col = r.color;
                    c.wlr_render_pass_add_rect(pass, &.{ .box = dst, .color = .{ .r = col[0], .g = col[1], .b = col[2], .a = col[3] } });
                },
                .buffer => |b| {
                    const t = switch (b.show) {
                        .img => |img| img.texture(s.renderer),
                        .client => |buf| (c.wlr_client_buffer_get(buf) orelse continue).*.texture,
                    } orelse continue;
                    var o = std.mem.zeroes(c.struct_wlr_render_texture_options);
                    o.texture = t;
                    o.src_box = b.src;
                    o.dst_box = dst;
                    o.alpha = &b.opacity;
                    o.transform = b.transform;
                    o.filter_mode = c.WLR_SCALE_FILTER_BILINEAR;
                    c.wlr_render_pass_add_texture(pass, &o);
                },
            }
        }
        const tex = if (c.wlr_render_pass_submit(pass)) c.wlr_texture_from_buffer(s.renderer, a.buf) else null;
        const t = tex orelse {
            c.wlr_buffer_drop(a.buf);
            return null;
        };
        return .{
            .buf = a.buf,
            .tex = t,
            .box = RectF.of(.{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 }),
            .modifier = a.modifier,
        };
    }

    fn destroy(sn: *Snapshot) void {
        c.wlr_texture_destroy(sn.tex);
        c.wlr_buffer_drop(sn.buf);
    }
};

const Genie = struct {
    snap: Snapshot,
    v: *View,
    /// The window's frame and its icon, in layout coordinates.
    win: Rect,
    icon: Rect,
    /// To the icon (miniaturizing), or from it.
    shrink: bool,
    clock: Clock,
    scale: f32,
    /// The area the frames are drawn over: the window and its shadow,
    /// and the icon, in layout coordinates.
    area: Rect,
    chain: *c.struct_wlr_swapchain,
    node: *scene.Buffer,
    done: anim.Done,
    ctx: ?*anyopaque,

    fn step(p: *anyopaque) ?u32 {
        const g: *Genie = @ptrCast(@alignCast(p));
        const t = g.clock.next() orelse return null;
        // The way from the window to the icon; restoring runs it backwards.
        const u = if (g.shrink) t else 1 - t;
        g.draw(&GenieShape.at(RectF.of(g.win), RectF.of(g.icon), u), 1 - 0.5 * u * u * u);
        return stepUs(g.v.server);
    }

    /// Draws the window bent to `shape` into the next buffer, one device
    /// pixel row at a time, at `alpha`, and shows it.
    fn draw(g: *Genie, shape: *const GenieShape, alpha: f32) void {
        const buf = c.wlr_swapchain_acquire(g.chain) orelse return;
        defer c.wlr_buffer_unlock(buf);
        const pass = c.wlr_renderer_begin_buffer_pass(g.v.server.renderer, buf, null) orelse return;
        const sc = g.scale;
        const ox: f32 = @floatFromInt(g.area.x);
        const oy: f32 = @floatFromInt(g.area.y);
        const dh = buf.*.height;
        c.wlr_render_pass_add_rect(pass, &.{
            .box = .{ .x = 0, .y = 0, .width = buf.*.width, .height = dh },
            .color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
            .blend_mode = c.WLR_RENDER_BLEND_MODE_NONE,
        });
        const box = g.snap.box;
        const rdr = g.v.server.renderer;
        if (gles.canDrawGenie(rdr, g.snap.tex) and gles.genie(rdr, g.snap.tex, &.{
            .win_x = shape.w.x,
            .win_w = shape.w.w,
            .win_h = shape.w.h,
            .icon_x = shape.i.x,
            .icon_w = shape.i.w,
            .funnel = shape.funnel,
            .wide_y = shape.wide_y,
            .narrow_y = shape.narrow_y,
            .top = shape.top,
            .bottom = shape.bottom,
            .box = .{ box.x, box.y, box.w, box.h },
            .ox = ox,
            .oy = oy,
            .scale = sc,
            .alpha = alpha,
        })) {
            if (c.wlr_render_pass_submit(pass)) g.node.setBuffer(buf);
            return;
        }
        // The device rows the window covers now.
        const top = (shape.screenY(box.y) - oy) * sc;
        const bottom = (shape.screenY(box.y + box.h) - oy) * sc;
        var row: i32 = @max(0, @as(i32, @intFromFloat(@floor(@min(top, bottom)))));
        const last: i32 = @min(dh, @as(i32, @intFromFloat(@ceil(@max(top, bottom)))));
        const tex_w: f32 = @floatFromInt(g.snap.tex.width);
        const tex_scale = @as(f32, @floatFromInt(g.snap.tex.height)) / box.h;
        while (row < last) : (row += 1) {
            const r: f32 = @floatFromInt(row);
            const sy0 = oy + r / sc;
            const sy1 = oy + (r + 1) / sc;
            // The window's rows on this one, and how much of it they fill.
            const ly0 = shape.localY(sy0);
            const ly1 = shape.localY(sy1);
            const c0 = std.math.clamp(@min(ly0, ly1), box.y, box.y + box.h);
            const c1 = std.math.clamp(@max(ly0, ly1), box.y, box.y + box.h);
            if (c1 <= c0) continue;
            const cover = (c1 - c0) / @max(0.0001, @abs(ly1 - ly0));
            const e = shape.edges((sy0 + sy1) / 2);
            const k = (e[1] - e[0]) / @max(1, shape.w.w);
            // Where the snapshot's sides are on this row, in device pixels.
            const dx0 = (e[0] + box.x * k - ox) * sc;
            const dx1 = dx0 + box.w * k * sc;
            const src: c.struct_wlr_fbox = .{ .x = 0, .y = (c0 - box.y) * tex_scale, .width = tex_w, .height = (c1 - c0) * tex_scale };
            span(pass, g.snap.tex, src, dx0, dx1, row, alpha * cover);
        }
        if (!c.wlr_render_pass_submit(pass)) return;
        g.node.setBuffer(buf);
    }

    /// Draws the source rows `src` across device columns dx0 to dx1 of
    /// row `row`; the pixels at each end it only partly covers are drawn
    /// at that fraction of `alpha`.
    fn span(pass: *c.struct_wlr_render_pass, tex: *c.struct_wlr_texture, src: c.struct_wlr_fbox, dx0: f32, dx1: f32, row: i32, alpha: f32) void {
        const w = dx1 - dx0;
        if (w <= 0) return;
        const Part = struct { x: f32, cols: f32, s0: f32, s1: f32, a: f32 };
        var parts: [3]Part = undefined;
        var n: usize = 0;
        const a = @ceil(dx0);
        const b = @floor(dx1);
        if (@floor(dx0) == @floor(dx1) or b < a) {
            // Narrower than one pixel.
            parts[0] = .{ .x = @floor(dx0), .cols = 1, .s0 = 0, .s1 = 1, .a = alpha * w };
            n = 1;
        } else {
            if (a > dx0) {
                parts[n] = .{ .x = a - 1, .cols = 1, .s0 = 0, .s1 = (a - dx0) / w, .a = alpha * (a - dx0) };
                n += 1;
            }
            if (b > a) {
                parts[n] = .{ .x = a, .cols = b - a, .s0 = (a - dx0) / w, .s1 = (b - dx0) / w, .a = alpha };
                n += 1;
            }
            if (dx1 > b) {
                parts[n] = .{ .x = b, .cols = 1, .s0 = (b - dx0) / w, .s1 = 1, .a = alpha * (dx1 - b) };
                n += 1;
            }
        }
        for (parts[0..n]) |pt| {
            if (pt.s1 <= pt.s0 or pt.a <= 0) continue;
            var o = std.mem.zeroes(c.struct_wlr_render_texture_options);
            o.texture = tex;
            o.src_box = .{ .x = src.x + pt.s0 * src.width, .y = src.y, .width = (pt.s1 - pt.s0) * src.width, .height = src.height };
            o.dst_box = .{ .x = @intFromFloat(pt.x), .y = row, .width = @intFromFloat(pt.cols), .height = 1 };
            o.alpha = &pt.a;
            o.filter_mode = c.WLR_SCALE_FILTER_BILINEAR;
            c.wlr_render_pass_add_texture(pass, &o);
        }
    }

    fn finish(p: *anyopaque) void {
        const g: *Genie = @ptrCast(@alignCast(p));
        g.node.node().destroy();
        c.wlr_swapchain_destroy(g.chain);
        g.snap.destroy();
        const done = g.done;
        const ctx = g.ctx;
        gpa.destroy(g);
        done(ctx);
    }
};

/// The genie from `from` to `to`, one of which is `v`'s frame and the
/// other its icon, then `done`; `done` at once when the renderer cannot
/// draw it.
pub fn genie(v: *View, from: Rect, to: Rect, done: anim.Done, ctx: ?*anyopaque) void {
    const s = v.server;
    s.anim.finishNow();
    const win = frameRect(v);
    const shrink = !std.meta.eql(to, win);
    const icon = if (shrink) to else from;
    const scale = s.chromeScale();
    var snap = Snapshot.create(v, scale) orelse return done(ctx);
    const bx: i32 = @intFromFloat(@floor(snap.box.x));
    const by: i32 = @intFromFloat(@floor(snap.box.y));
    const x0 = @min(win.x + bx, icon.x) - 1;
    const y0 = @min(win.y + by, icon.y) - 1;
    const x1 = @max(win.x + bx + @as(i32, @intFromFloat(@ceil(snap.box.w))), icon.x + icon.w) + 1;
    const y1 = @max(win.y + by + @as(i32, @intFromFloat(@ceil(snap.box.h))), icon.y + icon.h) + 1;
    const area: Rect = .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    const dw: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(area.w)) * scale));
    const dh: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(area.h)) * scale));
    var mods = [1]u64{snap.modifier};
    const fmt: c.struct_wlr_drm_format = .{ .format = c.DRM_FORMAT_ARGB8888, .len = 1, .capacity = 1, .modifiers = &mods };
    const chain = c.wlr_swapchain_create(s.allocator, dw, dh, &fmt) orelse {
        snap.destroy();
        return done(ctx);
    };
    const node: *scene.Buffer = scene.Buffer.create(v.tree.node().parent().?, null) orelse {
        c.wlr_swapchain_destroy(chain);
        snap.destroy();
        return done(ctx);
    };
    node.setInputFilter(noInput);
    node.node().placeAbove(v.tree.node());
    node.node().setPosition(area.x, area.y);
    node.setDestSize(area.w, area.h);
    const g = gpa.create(Genie) catch {
        node.node().destroy();
        c.wlr_swapchain_destroy(chain);
        snap.destroy();
        return done(ctx);
    };
    g.* = .{
        .snap = snap,
        .v = v,
        .win = win,
        .icon = icon,
        .shrink = shrink,
        .clock = Clock.init(v.server, genie_ms),
        .scale = scale,
        .area = area,
        .chain = chain,
        .node = node,
        .done = done,
        .ctx = ctx,
    };
    s.anim.run(.{ .ctx = g, .step = Genie.step, .finish = Genie.finish });
}

// ---- morph ----

/// How far from each side of the frame an edge keeps its distance from
/// that side when the copy stretches. Every edge of a frame lies this
/// close to a side: the buttons, the title bar and resize bar, the
/// resize bar's grips and the shadow's corners, which reach into it.
const band = 80;

/// Stretches the copy onto `r` as a nine-slice scale: edges within `band`
/// of a side keep their distance from it, so the title bar, resize bar,
/// buttons and shadow keep their size; the rest scales.
const Stretch = struct {
    base: RectF,
    r: RectF,

    fn axis(p: f32, old: f32, new: f32) f32 {
        const b = @min(band, old / 2 - 1);
        // Too small to keep the bands: everything scales.
        if (b <= 0 or new <= 2 * b) return p * new / @max(1, old);
        if (p <= b) return p;
        if (p >= old - b) return new - (old - p);
        return b + (p - b) * (new - 2 * b) / (old - 2 * b);
    }

    fn box(s: *const Stretch, p: *const Piece) [4]f32 {
        return .{
            s.r.x + axis(p.x, s.base.w, s.r.w),
            s.r.y + axis(p.y, s.base.h, s.r.h),
            s.r.x + axis(p.x + p.w, s.base.w, s.r.w),
            s.r.y + axis(p.y + p.h, s.base.h, s.r.h),
        };
    }
};

pub const Morph = struct {
    copy: Copy,
    v: *View,
    stretch: Stretch,
    to: Rect = undefined,
    clock: Clock = undefined,
    phase: enum { move, wait, fade } = .move,
    waited: u32 = 0,
    shown: bool = false,

    fn step(p: *anyopaque) ?u32 {
        const m: *Morph = @ptrCast(@alignCast(p));
        const v = m.v;
        if (!m.shown) frameDone(v);
        if (m.phase == .move) {
            if (m.clock.next()) |t| {
                m.stretch.r = RectF.lerp(RectF.of(m.copy.base), RectF.of(m.to), easeOutBack(t));
                m.copy.place(&m.stretch, 1);
                return stepUs(v.server);
            }
            // The window, at its new size, goes under the copy.
            m.showWindow();
            m.phase = .wait;
        }
        if (m.phase == .wait) {
            // Until the client draws at its new size, the window would
            // show its old contents in the new frame.
            if (v.pending_serial != null and m.waited < morph_max_wait) {
                m.waited += 1;
                return stepUs(v.server);
            }
            m.phase = .fade;
            m.clock = Clock.init(v.server, morph_fade_ms);
        }
        const t = m.clock.next() orelse return null;
        m.copy.place(&m.stretch, 1 - easeOutCubic(t));
        return stepUs(v.server);
    }

    fn showWindow(m: *Morph) void {
        if (m.shown) return;
        m.shown = true;
        m.v.tree.node().setEnabled(m.v.isVisible());
    }

    fn finish(p: *anyopaque) void {
        const m: *Morph = @ptrCast(@alignCast(p));
        m.showWindow();
        m.copy.destroy();
        gpa.destroy(m);
    }
};

/// Copies `v` before its geometry changes, and hides it until the morph
/// that `run` starts shows it again. Null when there is no animation.
pub fn begin(v: *View) ?*Morph {
    const s = v.server;
    s.anim.finishNow();
    if (anim.disabled(s) or !v.isVisible() or v.shaded or !s.icons.ready) return null;
    var copy = Copy.create(v) orelse return null;
    const m = gpa.create(Morph) catch {
        copy.destroy();
        return null;
    };
    m.* = .{ .copy = copy, .v = v, .stretch = .{ .base = RectF.of(copy.base), .r = RectF.of(copy.base) } };
    v.tree.node().setEnabled(false);
    return m;
}

/// Morphs the copy `begin` made into `v`'s new geometry.
pub fn run(morph: ?*Morph) void {
    const m = morph orelse return;
    if (!aim(m)) return;
    m.v.server.anim.run(.{ .ctx = m, .step = Morph.step, .finish = Morph.finish });
}

/// Aims the copy at `m.v`'s new geometry, or ends the morph and returns
/// false when the window did not move.
fn aim(m: *Morph) bool {
    const v = m.v;
    m.to = frameRect(v);
    if (std.meta.eql(m.to, m.copy.base) or !v.isVisible()) {
        Morph.finish(m);
        return false;
    }
    // The window may have changed stacking level meanwhile.
    m.copy.tree.node().reparent(v.tree.node().parent().?);
    m.copy.tree.node().placeAbove(v.tree.node());
    m.clock = Clock.init(v.server, morph_move_ms);
    return true;
}

/// Morphs several windows at once, as one animation: each copy `begin`
/// made goes to its window's new geometry.
pub fn runAll(s: *Server, morphs: []const *Morph) void {
    var n: usize = 0;
    const list = gpa.alloc(?*Morph, morphs.len) catch {
        for (morphs) |m| Morph.finish(m);
        return;
    };
    for (morphs) |m| if (aim(m)) {
        list[n] = m;
        n += 1;
    };
    if (n == 0) return gpa.free(list);
    const g = gpa.create(Morphs) catch {
        for (list[0..n]) |m| Morph.finish(m.?);
        return gpa.free(list);
    };
    g.* = .{ .list = list, .n = n };
    s.anim.run(.{ .ctx = g, .step = Morphs.step, .finish = Morphs.finish });
}

const Morphs = struct {
    /// `n` morphs, each null once it ended.
    list: []?*Morph,
    n: usize,

    fn step(p: *anyopaque) ?u32 {
        const g: *Morphs = @ptrCast(@alignCast(p));
        var next: ?u32 = null;
        for (g.list[0..g.n]) |*slot| {
            const m = slot.* orelse continue;
            if (Morph.step(m)) |us| {
                next = @min(next orelse us, us);
            } else {
                Morph.finish(m);
                slot.* = null;
            }
        }
        return next;
    }

    fn finish(p: *anyopaque) void {
        const g: *Morphs = @ptrCast(@alignCast(p));
        for (g.list[0..g.n]) |slot| if (slot) |m| Morph.finish(m);
        gpa.free(g.list);
        gpa.destroy(g);
    }
};

// ---- opening and closing ----

/// A window opening grows from `zoom_from` of its size as it fades in; a
/// window closing shrinks to it as it fades out, as GNOME, KDE, macOS and
/// Windows do.
const open_ms = 180;
const close_ms = 150;
const zoom_from = 0.9;

/// Scales the copy by `k` about its centre.
const Zoom = struct {
    base: RectF,
    k: f32 = 1,

    fn box(z: *const Zoom, p: *const Piece) [4]f32 {
        const cx = z.base.x + z.base.w / 2;
        const cy = z.base.y + z.base.h / 2;
        return .{
            cx + (z.base.x + p.x - cx) * z.k,
            cy + (z.base.y + p.y - cy) * z.k,
            cx + (z.base.x + p.x + p.w - cx) * z.k,
            cy + (z.base.y + p.y + p.h - cy) * z.k,
        };
    }
};

const Fade = struct {
    copy: Copy,
    server: *Server,
    /// The window opening, shown at the end; null when it closed.
    opening: ?*View,
    zoom: Zoom,
    clock: Clock,

    fn create(v: *View, opening: bool) ?*Fade {
        var copy = Copy.create(v) orelse return null;
        const f = gpa.create(Fade) catch {
            copy.destroy();
            return null;
        };
        f.* = .{
            .copy = copy,
            .server = v.server,
            .opening = if (opening) v else null,
            .zoom = .{ .base = RectF.of(copy.base) },
            .clock = Clock.init(v.server, if (opening) open_ms else close_ms),
        };
        return f;
    }

    fn step(p: *anyopaque) ?u32 {
        const f: *Fade = @ptrCast(@alignCast(p));
        const t = f.clock.next() orelse return null;
        const e = easeOutCubic(t);
        // How much of the window shows: all of it once it has opened.
        const u = if (f.opening != null) e else 1 - e;
        f.zoom.k = mix(zoom_from, 1, u);
        f.copy.place(&f.zoom, u);
        if (f.opening) |v| frameDone(v);
        return stepUs(f.server);
    }

    fn finish(p: *anyopaque) void {
        const f: *Fade = @ptrCast(@alignCast(p));
        if (f.opening) |v| v.tree.node().setEnabled(v.isVisible());
        f.copy.destroy();
        gpa.destroy(f);
    }
};

fn fades(v: *View) bool {
    const s = v.server;
    return !anim.disabled(s) and v.isVisible() and s.icons.ready;
}

/// Fades the newly shown `v` in. It stays hidden until the fade ends.
pub fn open(v: *View) void {
    if (!fades(v)) return;
    const s = v.server;
    s.anim.finishNow();
    const f = Fade.create(v, true) orelse return;
    v.tree.node().setEnabled(false);
    s.anim.run(.{ .ctx = f, .step = Fade.step, .finish = Fade.finish });
}

/// Fades out a copy of `v` where it was, before it unmaps. The copy
/// outlives the window, so the fade runs beside the other animations.
pub fn close(v: *View) void {
    if (!fades(v)) return;
    const s = v.server;
    // An opening fade of the window shows it first.
    s.anim.finishNow();
    // wlroots hid the client's surfaces as they unmapped, before this
    // runs: they are shown for the copy. A shaded window's stay hidden.
    var hidden: [8]*scene.Node = undefined;
    var n: usize = 0;
    if (!v.shaded) {
        var next = v.surface_tree.bottom();
        while (next) |child| : (next = child.above()) {
            if (n == hidden.len) break;
            if (child.isEnabled()) continue;
            hidden[n] = child;
            n += 1;
        }
    }
    for (hidden[0..n]) |node| node.setEnabled(true);
    const fade = Fade.create(v, false);
    for (hidden[0..n]) |node| node.setEnabled(false);
    const f = fade orelse return;
    s.anim.runDetached(.{ .ctx = f, .step = Fade.step, .finish = Fade.finish });
}

// ---- tests ----

const testing = std.testing;

test "the nine-slice stretch keeps the bands and scales the middle" {
    // A 300 wide frame stretched to 1000: edges near a side keep their
    // distance from it, inside the frame or outside (the shadow).
    try testing.expectEqual(@as(f32, 5), Stretch.axis(5, 300, 1000));
    try testing.expectEqual(@as(f32, -12), Stretch.axis(-12, 300, 1000));
    try testing.expectEqual(@as(f32, 70), Stretch.axis(70, 300, 1000));
    try testing.expectEqual(@as(f32, 990), Stretch.axis(290, 300, 1000));
    try testing.expectEqual(@as(f32, 1015), Stretch.axis(315, 300, 1000));
    // The middle: 140 old pixels become 840.
    try testing.expectEqual(@as(f32, 80 + 70 * 840.0 / 140.0), Stretch.axis(150, 300, 1000));
    // Too small to keep both bands: a plain scale.
    try testing.expectEqual(@as(f32, 15), Stretch.axis(150, 300, 30));
}

test "the genie funnel narrows rows nearer the icon first, and ends on it" {
    const w: RectF = .{ .x = 300, .y = 100, .w = 400, .h = 300 };
    const i: RectF = .{ .x = 0, .y = 700, .w = 64, .h = 64 };
    // At the start the window is untouched.
    const s0 = GenieShape.at(w, i, 0);
    try testing.expectEqual([2]f32{ 300, 700 }, s0.edges(103));
    try testing.expectEqual([2]f32{ 300, 700 }, s0.edges(397));
    try testing.expectEqual(@as(f32, 100), s0.screenY(0));
    try testing.expectApproxEqAbs(@as(f32, 150), s0.localY(250), 0.001);
    // Part way, the bottom row is narrower than the top one.
    const s1 = GenieShape.at(w, i, 0.4);
    const top = s1.edges(s1.screenY(3));
    const bottom = s1.edges(s1.screenY(297));
    try testing.expect(bottom[1] - bottom[0] < top[1] - top[0]);
    // At the end the window fills the icon.
    const s2 = GenieShape.at(w, i, 1);
    try testing.expectApproxEqAbs(i.y, s2.screenY(0), 0.01);
    try testing.expectApproxEqAbs(i.y + i.h, s2.screenY(w.h), 0.01);
    for ([_]f32{ 0, w.h }) |y| {
        const e = s2.edges(s2.screenY(y));
        try testing.expect(@abs(e[0] - i.x) < 0.01 and @abs(e[1] - (i.x + i.w)) < 0.01);
    }
}
