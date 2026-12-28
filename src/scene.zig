//! The scene graph waystep draws: a tree of nodes (trees, solid
//! rectangles and buffers), the trees that show client surfaces, and the
//! outputs it is rendered to. Every module goes through this API.
//!
//! It began as a port of wlroots 0.20's wlr_scene. Each node keeps
//! the part of it no opaque node above covers,
//! changes damage what they uncover or cover on each output, and outputs
//! draw their damage with wlroots render passes, which every wlroots
//! renderer (Pixman, GLES2, Vulkan) implements.
//!
//! Client buffers with explicit sync (linux-drm-syncobj) are waited for
//! before they are drawn or scanned out, and released when the frame that
//! used them is done, as wlr_scene does.
//!
//! Left out, because WayStep does not use them: color management, gamma
//! LUTs applied by the scene, timers and the WLR_SCENE_DEBUG_DAMAGE options.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const NodeTag = @import("frame.zig").NodeTag;
const gles = @import("render/gles.zig");

pub const Point = struct { x: i32, y: i32 };
pub const Size = struct { w: i32, h: i32 };

const gpa = std.heap.c_allocator;
const Region = c.pixman_region32_t;
const Box = c.struct_wlr_box;
const FBox = c.struct_wlr_fbox;
const OutputTransform = @FieldType(c.struct_wlr_output, "transform");

/// A point on a DRM syncobj timeline.
/// The farthest a client may place or size a surface, in either
/// direction. wlroots takes any int32, and sums of those overflow.
const max_client_coord = 1 << 20;

pub fn clientCoord(v: i32) i32 {
    return std.math.clamp(v, -max_client_coord, max_client_coord);
}

const log = std.log.scoped(.scene);

/// A size no caller should make negative. One that slipped through from
/// a client's values is drawn empty, and logged, rather than ending the
/// session.
fn nonNegative(v: i32) i32 {
    if (v >= 0) return v;
    log.warn("a size of {d} was held to 0", .{v});
    return 0;
}

const SyncPoint = struct { timeline: *c.struct_wlr_drm_syncobj_timeline, point: u64 };

// --- Regions ---------------------------------------------------------

fn regionEmpty(r: *const Region) bool {
    return c.pixman_region32_empty(r) != 0;
}

/// A width or height for pixman, which takes them unsigned.
fn dim(v: c_int) c_uint {
    return @intCast(@max(v, 0));
}

fn regionArea(r: *const Region) u32 {
    var area: u32 = 0;
    var n: c_int = 0;
    const rects = c.pixman_region32_rectangles(r, &n);
    for (0..@intCast(n)) |i| {
        const b = rects[i];
        area +%= @intCast((b.x2 - b.x1) * (b.y2 - b.y1));
    }
    return area;
}

fn isFractional(scale: f32) bool {
    return @floor(scale) != scale;
}

fn scaleRegion(r: *Region, scale: f32, round_up: bool) void {
    c.wlr_region_scale(r, r, scale);
    if (round_up and isFractional(scale)) c.wlr_region_expand(r, r, 1);
}

// --- Nodes -----------------------------------------------------------

fn linkNode(l: [*c]c.struct_wl_list) *Node {
    return @alignCast(@fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(l))));
}

/// A node: a tree, a rectangle or a buffer.
pub const Node = struct {
    kind_: Kind,
    parent_tree: ?*Tree,
    /// In the parent's children, bottom to top.
    link: c.struct_wl_list = undefined,
    x: i32 = 0,
    y: i32 = 0,
    enabled: bool = true,
    /// Shown but passed through by hit testing, with what it holds.
    no_input: bool = false,
    data: ?*NodeTag = null,
    /// The part of a rect or buffer no opaque node above covers, in layout
    /// coordinates; empty when the node is disabled.
    visible: Region = undefined,
    /// Emitted first when the node is destroyed.
    events_destroy: c.struct_wl_signal = undefined,

    pub const Kind = enum { tree, rect, buffer, pieces };

    fn init(n: *Node, k: Kind, parent_tree: ?*Tree) void {
        n.* = .{ .kind_ = k, .parent_tree = parent_tree };
        c.wl_list_init(&n.link);
        c.wl_signal_init(&n.events_destroy);
        c.pixman_region32_init(&n.visible);
        if (parent_tree) |p| {
            c.wl_list_insert(p.children.prev, &n.link);
            p.node_.root().changes +%= 1;
        }
    }

    pub fn kind(n: *const Node) Kind {
        return n.kind_;
    }

    /// Destroys the node and everything under it.
    pub fn destroy(n: *Node) void {
        // Destroy listeners run first, so they may still remove children.
        c.wl_signal_emit_mutable(&n.events_destroy, null);
        // Then what tracks a client surface lets go, before the node
        // disappears, so the surface gets no leave events for it.
        switch (n.kind_) {
            .buffer => if (n.asBuffer().surface_) |ss| ss.finish(),
            .tree => if (n.asTree().subsurface) |st| st.finish(),
            .rect, .pieces => {},
        }
        n.setEnabled(false);

        const scn = n.root();
        switch (n.kind_) {
            .buffer => {
                const b = n.asBuffer();
                b.setRawBuffer(null);
                b.setTexture(null);
                b.setWait(null);
                c.pixman_region32_fini(&b.opaque_region);
            },
            .tree => {
                const t = n.asTree();
                if (t == &scn.tree_) {
                    var it = scn.outputIter();
                    while (it.next()) |o| o.destroy();
                }
                var l = t.children.next;
                while (l != &t.children) {
                    const child = linkNode(l);
                    l = l.*.next;
                    child.destroy();
                }
            },
            .pieces => if (n.asPieces().image_) |img| img.unref(),
            .rect => {},
        }

        c.wl_list_remove(&n.link);
        c.pixman_region32_fini(&n.visible);
        switch (n.kind_) {
            .tree => {
                const t = n.asTree();
                if (t == &scn.tree_) gpa.destroy(scn) else gpa.destroy(t);
            },
            .rect => gpa.destroy(n.asRect()),
            .buffer => gpa.destroy(n.asBuffer()),
            .pieces => gpa.destroy(n.asPieces()),
        }
    }

    pub fn setEnabled(n: *Node, enabled: bool) void {
        if (n.enabled == enabled) return;
        var x: i32 = 0;
        var y: i32 = 0;
        var vis: Region = undefined;
        c.pixman_region32_init(&vis);
        if (n.coords(&x, &y)) visibility(n, &vis);
        n.enabled = enabled;
        update(n, &vis);
    }

    /// Whether the node itself is enabled (its parents may not be).
    pub fn isEnabled(n: *const Node) bool {
        return n.enabled;
    }

    /// Sets the position relative to the parent.
    pub fn setPosition(n: *Node, x: i32, y: i32) void {
        if (n.x == x and n.y == y) return;
        n.x = x;
        n.y = y;
        update(n, null);
    }

    /// The position relative to the parent.
    pub fn pos(n: *const Node) Point {
        return .{ .x = n.x, .y = n.y };
    }

    /// The position in layout coordinates; false when the node or one of
    /// its parents is disabled.
    pub fn coords(n: *const Node, lx: *i32, ly: *i32) bool {
        var x: i32 = 0;
        var y: i32 = 0;
        var enabled = true;
        var cur = n;
        while (true) {
            // Saturating: nested subsurfaces can add up past an i32.
            x +|= cur.x;
            y +|= cur.y;
            enabled = enabled and cur.enabled;
            cur = &(cur.parent_tree orelse break).node_;
        }
        // Held far off every output (they lie within 2^20), where the
        // callers can still negate it and scale it by an output's scale.
        const far = 1 << 24;
        lx.* = std.math.clamp(x, -far, far);
        ly.* = std.math.clamp(y, -far, far);
        return enabled;
    }

    pub fn placeAbove(n: *Node, sibling: *Node) void {
        std.debug.assert(n != sibling and n.parent_tree == sibling.parent_tree);
        if (n.link.prev == &sibling.link) return;
        c.wl_list_remove(&n.link);
        c.wl_list_insert(&sibling.link, &n.link);
        update(n, null);
    }

    pub fn placeBelow(n: *Node, sibling: *Node) void {
        std.debug.assert(n != sibling and n.parent_tree == sibling.parent_tree);
        if (n.link.next == &sibling.link) return;
        c.wl_list_remove(&n.link);
        c.wl_list_insert(sibling.link.prev, &n.link);
        update(n, null);
    }

    pub fn raiseToTop(n: *Node) void {
        const t = n.parent_tree.?.top().?;
        if (t != n) n.placeAbove(t);
    }

    pub fn lowerToBottom(n: *Node) void {
        const b = n.parent_tree.?.bottom().?;
        if (b != n) n.placeBelow(b);
    }

    pub fn reparent(n: *Node, new_parent: *Tree) void {
        if (n.parent_tree == new_parent) return;
        // A node cannot become its own ancestor.
        var anc: ?*Tree = new_parent;
        while (anc) |a| : (anc = a.node_.parent_tree) std.debug.assert(&a.node_ != n);

        var x: i32 = 0;
        var y: i32 = 0;
        var vis: Region = undefined;
        c.pixman_region32_init(&vis);
        if (n.coords(&x, &y)) visibility(n, &vis);

        c.wl_list_remove(&n.link);
        n.parent_tree = new_parent;
        c.wl_list_insert(new_parent.children.prev, &n.link);
        update(n, &vis);
    }

    /// The tree the node is in; null only for the scene's own tree.
    pub fn parent(n: *const Node) ?*Tree {
        return n.parent_tree;
    }

    /// The sibling stacked right above, or null at the top.
    pub fn above(n: *const Node) ?*Node {
        const p = n.parent_tree orelse return null;
        if (n.link.next == &p.children) return null;
        return linkNode(n.link.next);
    }

    /// The sibling stacked right below, or null at the bottom.
    pub fn below(n: *const Node) ?*Node {
        const p = n.parent_tree orelse return null;
        if (n.link.prev == &p.children) return null;
        return linkNode(n.link.prev);
    }

    /// What a click on this node, or a node under it without a tag of its
    /// own, lands on.
    pub fn tag(n: *const Node) ?*NodeTag {
        return n.data;
    }

    pub fn setTag(n: *Node, t: ?*NodeTag) void {
        n.data = t;
    }

    /// The topmost enabled node under (lx, ly) that takes input, searching
    /// this node's subtree; (sx, sy) get the point in that node's
    /// coordinates.
    pub fn at(n: *Node, lx: f64, ly: f64, sx: *f64, sy: *f64) ?*Node {
        const Ctx = struct {
            lx: f64,
            ly: f64,
            /// Read by nodesInBoxAt: hit testing skips no_input subtrees.
            hit_test: void = {},
            rx: f64 = 0,
            ry: f64 = 0,
            found: ?*Node = null,

            fn visit(d: *@This(), node: *Node, x: i32, y: i32) bool {
                var rx = d.lx - @as(f64, @floatFromInt(x));
                var ry = d.ly - @as(f64, @floatFromInt(y));
                // Pieces are decoration: clicks go through them.
                if (node.kind_ == .pieces) return false;
                if (node.kind_ == .buffer) {
                    const b = node.asBuffer();
                    if (b.input_filter) |f| if (!f(b, &rx, &ry)) return false;
                }
                d.rx = rx;
                d.ry = ry;
                d.found = node;
                return true;
            }
        };
        // The whole scene's, while hits are held: the last one again
        // when nothing changed since.
        const held: ?*Scene = if (n.parent_tree == null) n.root() else null;
        if (held) |scn| if (scn.hits_held) if (scn.last_hit) |h|
            if (h.lx == lx and h.ly == ly and h.changes == scn.changes) {
                if (h.node != null) {
                    sx.* = h.sx;
                    sy.* = h.sy;
                }
                return h.node;
            };
        const box = Box{ .x = @intFromFloat(@floor(lx)), .y = @intFromFloat(@floor(ly)), .width = 1, .height = 1 };
        var ctx = Ctx{ .lx = lx, .ly = ly };
        const found = nodesInBox(n, &box, &ctx);
        if (held) |scn| if (scn.hits_held) {
            scn.last_hit = .{ .lx = lx, .ly = ly, .changes = scn.changes, .node = ctx.found, .sx = ctx.rx, .sy = ctx.ry };
        };
        if (!found) return null;
        sx.* = ctx.rx;
        sy.* = ctx.ry;
        return ctx.found;
    }

    pub const BufferIterator = *const fn (buffer: *Buffer, sx: c_int, sy: c_int, data: ?*anyopaque) callconv(.c) void;

    /// Calls `iterator` on each enabled buffer under the node, with its
    /// position in layout coordinates.
    pub fn forEachBuffer(n: *Node, iterator: BufferIterator, data: ?*anyopaque) void {
        forEachBufferAt(n, 0, 0, iterator, data);
    }

    fn forEachBufferAt(n: *Node, x: i32, y: i32, iterator: BufferIterator, data: ?*anyopaque) void {
        if (!n.enabled) return;
        const lx = x +| n.x;
        const ly = y +| n.y;
        switch (n.kind_) {
            .buffer => iterator(n.asBuffer(), lx, ly, data),
            .tree => {
                const t = n.asTree();
                var l = t.children.next;
                while (l != &t.children) : (l = l.*.next) forEachBufferAt(linkNode(l), lx, ly, iterator, data);
            },
            .rect, .pieces => {},
        }
    }

    /// Clips a surface tree (from `subsurfaceTree` or `xdgSurfaceTree`) to
    /// `clip`, in the main surface's coordinates; null removes the clip.
    pub fn setSurfaceClip(n: *Node, clip_: ?*const Box) void {
        // Callers clip to a client's window geometry, which may be any
        // int32: hold it as client places and sizes are.
        var held: Box = undefined;
        const clip: ?*const Box = if (clip_) |b| blk: {
            held = .{ .x = clientCoord(b.x), .y = clientCoord(b.y), .width = clientCoord(b.width), .height = clientCoord(b.height) };
            break :blk &held;
        } else null;
        const found = SubsurfaceTree.setClipUnder(n, clip);
        std.debug.assert(found);
    }

    pub fn asTree(n: *Node) *Tree {
        std.debug.assert(n.kind_ == .tree);
        return @fieldParentPtr("node_", n);
    }

    pub fn asRect(n: *Node) *Rect {
        std.debug.assert(n.kind_ == .rect);
        return @fieldParentPtr("node_", n);
    }

    pub fn asBuffer(n: *Node) *Buffer {
        std.debug.assert(n.kind_ == .buffer);
        return @fieldParentPtr("node_", n);
    }

    pub fn asPieces(n: *Node) *Pieces {
        std.debug.assert(n.kind_ == .pieces);
        return @fieldParentPtr("node_", n);
    }

    fn root(n: *Node) *Scene {
        var t: *Tree = if (n.kind_ == .tree) n.asTree() else n.parent_tree.?;
        while (t.node_.parent_tree) |p| t = p;
        return @fieldParentPtr("tree_", t);
    }

    /// The size drawn: 0 x 0 for a tree.
    fn size(n: *Node) Size {
        switch (n.kind_) {
            .tree => return .{ .w = 0, .h = 0 },
            .rect => {
                const r = n.asRect();
                return .{ .w = r.width, .h = r.height };
            },
            .buffer => {
                const b = n.asBuffer();
                if (b.dst_width > 0 and b.dst_height > 0) return .{ .w = b.dst_width, .h = b.dst_height };
                var w: c_int = b.buffer_width;
                var h: c_int = b.buffer_height;
                c.wlr_output_transform_coords(b.transform_, &w, &h);
                return .{ .w = w, .h = h };
            },
            .pieces => {
                const p = n.asPieces();
                return .{ .w = p.width, .h = p.height };
            },
        }
    }

    /// Sets `out` (an initialised, empty region) to the part of the node
    /// at (x, y) that is opaque.
    fn opaqueAt(n: *Node, x: i32, y: i32, out: *Region) void {
        const s = n.size();
        switch (n.kind_) {
            .tree, .pieces => return,
            .rect => if (n.asRect().color_[3] != 1) return,
            .buffer => {
                const b = n.asBuffer();
                if (b.buffer_ == null or b.opacity_ != 1) return;
                if (!b.buffer_is_opaque) {
                    _ = c.pixman_region32_copy(out, &b.opaque_region);
                    _ = c.pixman_region32_intersect_rect(out, out, 0, 0, dim(s.w), dim(s.h));
                    c.pixman_region32_translate(out, x, y);
                    return;
                }
            },
        }
        c.pixman_region32_fini(out);
        c.pixman_region32_init_rect(out, x, y, dim(s.w), dim(s.h));
    }
};

/// Calls `ctx.visit(node, lx, ly)` on each enabled rect and buffer under
/// `n` that meets `box`, top to bottom, until it returns true.
fn nodesInBox(n: *Node, box: *const Box, ctx: anytype) bool {
    var x: i32 = 0;
    var y: i32 = 0;
    _ = n.coords(&x, &y);
    return nodesInBoxAt(n, box, x, y, ctx);
}

fn nodesInBoxAt(n: *Node, box: *const Box, lx: i32, ly: i32, ctx: anytype) bool {
    if (!n.enabled) return false;
    if (@hasField(@TypeOf(ctx.*), "hit_test") and n.no_input) return false;
    switch (n.kind_) {
        .tree => {
            const t = n.asTree();
            var l = t.children.prev;
            while (l != &t.children) : (l = l.*.prev) {
                const child = linkNode(l);
                if (nodesInBoxAt(child, box, lx +| child.x, ly +| child.y, ctx)) return true;
            }
        },
        .rect, .buffer, .pieces => {
            const s = n.size();
            var nb = Box{ .x = lx, .y = ly, .width = s.w, .height = s.h };
            if (c.wlr_box_intersection(&nb, &nb, box) and ctx.visit(n, lx, ly)) return true;
        },
    }
    return false;
}

/// Adds the visible regions of the rects and buffers under `n` to `out`.
fn visibility(n: *Node, out: *Region) void {
    if (!n.enabled) return;
    if (n.kind_ == .tree) {
        const t = n.asTree();
        var l = t.children.next;
        while (l != &t.children) : (l = l.*.next) visibility(linkNode(l), out);
        return;
    }
    _ = c.pixman_region32_union(out, out, &n.visible);
}

/// Adds the boxes of the rects and buffers under `n`, at (x, y), to `out`.
fn bounds(n: *Node, x: i32, y: i32, out: *Region) void {
    if (!n.enabled) return;
    if (n.kind_ == .tree) {
        const t = n.asTree();
        var l = t.children.next;
        while (l != &t.children) : (l = l.*.next) {
            const child = linkNode(l);
            bounds(child, x +| child.x, y +| child.y, out);
        }
        return;
    }
    const s = n.size();
    _ = c.pixman_region32_union_rect(out, out, x, y, dim(s.w), dim(s.h));
}

/// Recomputes the visible regions, outputs and Xwayland stacking of the
/// nodes in `update_region`.
fn updateRegion(scn: *Scene, update_region: *const Region) void {
    const Ctx = struct {
        visible: Region,
        update_region: *const Region,
        update_box: Box,
        scene: *Scene,
        restack_above: ?*c.struct_wlr_xwayland_surface = null,

        fn visit(d: *@This(), n: *Node, lx: i32, ly: i32) bool {
            const s = n.size();
            const box = Box{ .x = lx, .y = ly, .width = s.w, .height = s.h };
            _ = c.pixman_region32_subtract(&n.visible, &n.visible, d.update_region);
            _ = c.pixman_region32_union(&n.visible, &n.visible, &d.visible);
            _ = c.pixman_region32_intersect_rect(&n.visible, &n.visible, lx, ly, dim(s.w), dim(s.h));

            if (d.scene.calculate_visibility) {
                var opaque_region: Region = undefined;
                c.pixman_region32_init(&opaque_region);
                n.opaqueAt(lx, ly, &opaque_region);
                _ = c.pixman_region32_subtract(&d.visible, &d.visible, &opaque_region);
                c.pixman_region32_fini(&opaque_region);
            }

            updateOutputs(n, d.scene, null, null);
            if (d.scene.restack_xwayland) d.restack(n, &box);
            return false;
        }

        fn restack(d: *@This(), n: *Node, box: *const Box) void {
            const xs = managedXwayland(n) orelse return;
            // Only a node wholly inside the update region can be placed.
            if (c.wlr_box_contains_box(&d.update_box, box)) {
                if (d.restack_above) |a|
                    c.wlr_xwayland_surface_restack(xs, a, c.XCB_STACK_MODE_BELOW)
                else
                    c.wlr_xwayland_surface_restack(xs, null, c.XCB_STACK_MODE_ABOVE);
            }
            d.restack_above = xs;
        }
    };
    const e = c.pixman_region32_extents(update_region);
    var ctx = Ctx{
        .visible = undefined,
        .update_region = update_region,
        .update_box = .{ .x = e.*.x1, .y = e.*.y1, .width = e.*.x2 - e.*.x1, .height = e.*.y2 - e.*.y1 },
        .scene = scn,
    };
    c.pixman_region32_init(&ctx.visible);
    _ = c.pixman_region32_copy(&ctx.visible, update_region);
    _ = nodesInBox(&scn.tree_.node_, &ctx.update_box, &ctx);
    c.pixman_region32_fini(&ctx.visible);
}

/// The managed (not override-redirect) Xwayland surface a buffer shows.
fn managedXwayland(n: *Node) ?*c.struct_wlr_xwayland_surface {
    if (n.kind_ != .buffer) return null;
    const ss = n.asBuffer().surface_ orelse return null;
    const xs = c.wlr_xwayland_surface_try_from_wlr_surface(ss.surface) orelse return null;
    if (xs.*.override_redirect) return null;
    return xs;
}

fn cleanupWhenDisabled(n: *Node, scn: *Scene) void {
    if (n.kind_ == .tree) {
        const t = n.asTree();
        var l = t.children.next;
        while (l != &t.children) : (l = l.*.next) {
            const child = linkNode(l);
            if (child.enabled) cleanupWhenDisabled(child, scn);
        }
        return;
    }
    c.pixman_region32_clear(&n.visible);
    updateOutputs(n, scn, null, null);
    if (scn.restack_xwayland) {
        if (managedXwayland(n)) |xs| c.wlr_xwayland_surface_restack(xs, null, c.XCB_STACK_MODE_BELOW);
    }
}

/// After `n` changed: updates visibility, outputs and Xwayland stacking,
/// and damages the outputs. `damage` (finished here) is what the node
/// covered before; null takes its current visible region, right for
/// changes that leave it enabled and in place in the tree.
fn update(n: *Node, damage_in: ?*Region) void {
    const scn = n.root();
    scn.changes +%= 1;
    var x: i32 = 0;
    var y: i32 = 0;
    if (!n.coords(&x, &y)) {
        // Damage for a disabled node means it was just disabled.
        if (damage_in) |d| {
            cleanupWhenDisabled(n, scn);
            updateRegion(scn, d);
            scn.damageOutputs(d);
            c.pixman_region32_fini(d);
        }
        return;
    }

    var own: Region = undefined;
    const damage = damage_in orelse blk: {
        c.pixman_region32_init(&own);
        visibility(n, &own);
        break :blk &own;
    };

    var upd: Region = undefined;
    c.pixman_region32_init(&upd);
    _ = c.pixman_region32_copy(&upd, damage);
    bounds(n, x, y, &upd);
    updateRegion(scn, &upd);
    c.pixman_region32_fini(&upd);

    visibility(n, damage);
    scn.damageOutputs(damage);
    c.pixman_region32_fini(damage);
}

fn outputBit(o: *const Output) u64 {
    return @as(u64, 1) << o.index;
}

/// Recomputes which outputs show buffer `n` (more than a tenth of its
/// visible area each) and its primary output, the one showing most;
/// tells the surface it shows when they change, or when `force` shows it.
fn updateOutputs(n: *Node, scn: *Scene, ignore: ?*Output, force: ?*Output) void {
    if (n.kind_ != .buffer) return;
    const b = n.asBuffer();
    const ss = b.surface_ orelse return;

    var largest: u32 = 0;
    const old_primary = b.primary_output;
    b.primary_output = null;
    var active: u64 = 0;

    if (!regionEmpty(&n.visible)) {
        var on_outputs: Region = undefined;
        c.pixman_region32_init(&on_outputs);
        var it = scn.outputIter();
        while (it.next()) |so| {
            const r = so.effectiveBox();
            _ = c.pixman_region32_union_rect(&on_outputs, &on_outputs, r.x, r.y, dim(r.width), dim(r.height));
        }
        _ = c.pixman_region32_intersect(&on_outputs, &on_outputs, &n.visible);
        const visible_area = regionArea(&on_outputs);
        c.pixman_region32_fini(&on_outputs);

        it = scn.outputIter();
        while (it.next()) |so| {
            if (ignore) |i| if (i == so) continue;
            if (!so.wlr_output.enabled) continue;
            const r = so.effectiveBox();
            var inter: Region = undefined;
            c.pixman_region32_init(&inter);
            _ = c.pixman_region32_intersect_rect(&inter, &n.visible, r.x, r.y, dim(r.width), dim(r.height));
            const overlap = regionArea(&inter);
            c.pixman_region32_fini(&inter);
            if (@as(f64, @floatFromInt(overlap)) > 0.1 * @as(f64, @floatFromInt(visible_area))) {
                if (overlap >= largest) {
                    largest = overlap;
                    b.primary_output = so;
                }
                active |= outputBit(so);
            }
        }
    }

    const old_active = b.active_outputs;
    b.active_outputs = active;
    if (old_primary != b.primary_output) {
        if (old_primary) |o| if (o.candidate == ss) o.clearFeedback();
    }
    const forced = if (force) |f| active & outputBit(f) != 0 else false;
    if (old_active == active and !forced and old_primary == b.primary_output) return;

    var list: [64]*Output = undefined;
    var count: usize = 0;
    var it = scn.outputIter();
    while (it.next()) |so| if (active & outputBit(so) != 0) {
        list[count] = so;
        count += 1;
    };
    ss.outputsUpdate(list[0..count]);
}

/// A node that holds other nodes, stacked bottom to top.
pub const Tree = struct {
    node_: Node,
    children: c.struct_wl_list = undefined,
    /// Only the outer tree of a managed window, for stacking walks.
    frame: ?*@import("frame.zig").Frame = null,
    /// Set when the tree shows a surface and its subsurfaces.
    subsurface: ?*SubsurfaceTree = null,

    fn init(t: *Tree, parent_tree: ?*Tree) void {
        t.* = .{ .node_ = undefined };
        t.node_.init(.tree, parent_tree);
        c.wl_list_init(&t.children);
    }

    pub fn create(parent_tree: *Tree) ?*Tree {
        const t = gpa.create(Tree) catch return null;
        t.init(parent_tree);
        return t;
    }

    pub fn node(t: *const Tree) *Node {
        return @constCast(&t.node_);
    }

    /// The bottom child, or null when the tree is empty; Node.above walks
    /// up from it.
    pub fn bottom(t: *const Tree) ?*Node {
        if (t.children.next == &t.children) return null;
        return linkNode(t.children.next);
    }

    /// The top child, or null when the tree is empty.
    pub fn top(t: *const Tree) ?*Node {
        if (t.children.prev == &t.children) return null;
        return linkNode(t.children.prev);
    }
};

/// A solid rectangle.
pub const Rect = struct {
    node_: Node,
    width: i32,
    height: i32,
    color_: [4]f32,

    pub fn create(parent_tree: *Tree, width: i32, height: i32, col: *const [4]f32) ?*Rect {
        const r = gpa.create(Rect) catch return null;
        r.* = .{ .node_ = undefined, .width = nonNegative(width), .height = nonNegative(height), .color_ = col.* };
        r.node_.init(.rect, parent_tree);
        update(&r.node_, null);
        return r;
    }

    pub fn node(r: *const Rect) *Node {
        return @constCast(&r.node_);
    }

    pub fn setSize(r: *Rect, width_: i32, height_: i32) void {
        const width = nonNegative(width_);
        const height = nonNegative(height_);
        if (r.width == width and r.height == height) return;
        r.width = width;
        r.height = height;
        update(&r.node_, null);
    }

    pub fn size(r: *const Rect) Size {
        return .{ .w = r.width, .h = r.height };
    }

    pub fn setColor(r: *Rect, col: *const [4]f32) void {
        if (std.mem.eql(f32, &r.color_, col)) return;
        r.color_ = col.*;
        update(&r.node_, null);
    }

    /// Premultiplied RGBA.
    pub fn color(r: *const Rect) [4]f32 {
        return r.color_;
    }
};

/// A picture any number of Pieces and Buffer nodes draw: a buffer each
/// renderer uploads once, or a texture whose buffer is gone, kept until
/// the last node and owner let it go.
pub const Image = struct {
    /// Locked by the image; null for an image of a texture.
    buf: ?*c.struct_wlr_buffer,
    width: c_int,
    height: c_int,
    /// Worked out once: wlroots maps the buffer to find out, and mapping
    /// a PixelBuffer with alpha converts all its pixels.
    is_opaque: bool,
    tex: ?*c.struct_wlr_texture = null,
    refs: u32 = 1,
    renderer_destroy: c.struct_wl_listener = .{},

    /// An image of `buf` with one reference, the caller's.
    pub fn create(buf: *c.struct_wlr_buffer) ?*Image {
        const img = gpa.create(Image) catch return null;
        img.* = .{ .buf = c.wlr_buffer_lock(buf), .width = buf.width, .height = buf.height, .is_opaque = c.wlr_buffer_is_opaque(buf) };
        return img;
    }

    /// An image that takes over `tex`, with one reference, the caller's.
    /// Once its renderer goes it shows nothing.
    fn fromTexture(tex: *c.struct_wlr_texture, is_opaque: bool) ?*Image {
        const img = gpa.create(Image) catch return null;
        img.* = .{ .buf = null, .width = @intCast(tex.width), .height = @intCast(tex.height), .is_opaque = is_opaque, .tex = tex };
        wl.connect(&tex.renderer.*.events.destroy, Image, "renderer_destroy", img, onRendererDestroy);
        return img;
    }

    pub fn ref(img: *Image) *Image {
        img.refs += 1;
        return img;
    }

    pub fn unref(img: *Image) void {
        img.refs -= 1;
        if (img.refs > 0) return;
        img.dropTexture();
        if (img.buf) |b| c.wlr_buffer_unlock(b);
        gpa.destroy(img);
    }

    pub fn texture(img: *Image, renderer: *c.struct_wlr_renderer) ?*c.struct_wlr_texture {
        if (img.tex) |t| if (t.renderer == renderer) return t;
        const buf = img.buf orelse return null;
        img.dropTexture();
        const t: *c.struct_wlr_texture = c.wlr_texture_from_buffer(renderer, buf) orelse return null;
        img.tex = t;
        wl.connect(&renderer.events.destroy, Image, "renderer_destroy", img, onRendererDestroy);
        return t;
    }

    fn dropTexture(img: *Image) void {
        wl.disconnect(&img.renderer_destroy);
        if (img.tex) |t| c.wlr_texture_destroy(t);
        img.tex = null;
    }

    fn onRendererDestroy(img: *Image, _: ?*anyopaque) void {
        img.dropTexture();
    }
};

/// A node that draws pieces of one Image, each stretched over its own
/// box. Clicks go through it.
pub const Pieces = struct {
    node_: Node,
    image_: ?*Image = null,
    /// The box the pieces lie in, from the node's position.
    width: i32 = 0,
    height: i32 = 0,
    pieces: [max]Piece = undefined,
    count: usize = 0,
    /// What the GLES2 renderer draws in the pieces instead of the image.
    shader: ?gles.Shadow = null,

    pub const max = 8;

    pub const Piece = struct {
        /// Where it is drawn, from the node's position.
        dst: Box,
        /// The part of the image shown, in buffer pixels.
        src: FBox,
    };

    pub fn create(parent_tree: *Tree) ?*Pieces {
        const p = gpa.create(Pieces) catch return null;
        p.* = .{ .node_ = undefined };
        p.node_.init(.pieces, parent_tree);
        return p;
    }

    pub fn node(p: *const Pieces) *Node {
        return @constCast(&p.node_);
    }

    /// Draws `pieces` of `img` (null: nothing), inside a box `w` x `h`;
    /// on GLES2 `shader`, when given, fills the pieces instead.
    pub fn set(p: *Pieces, img: ?*Image, w: i32, h: i32, pieces: []const Piece, shader: ?gles.Shadow) void {
        std.debug.assert(pieces.len <= max);
        if (img) |i| _ = i.ref();
        if (p.image_) |old| old.unref();
        p.image_ = img;
        p.width = nonNegative(w);
        p.height = nonNegative(h);
        @memcpy(p.pieces[0..pieces.len], pieces);
        p.count = pieces.len;
        p.shader = shader;
        update(&p.node_, null);
    }

    pub fn image(p: *const Pieces) ?*Image {
        return p.image_;
    }

    pub fn list(p: *const Pieces) []const Piece {
        return p.pieces[0..p.count];
    }
};

/// A node that shows a wlr_buffer.
pub const Buffer = struct {
    node_: Node,
    /// Null once the renderer uploaded a buffer only the node held and
    /// its owner released it; `texture_` or `image_` is left then.
    buffer_: ?*c.struct_wlr_buffer = null,
    /// Whether the node holds a lock on `buffer_`.
    own_buffer: bool = false,
    texture_: ?*c.struct_wlr_texture = null,
    /// Set when the node draws an Image's texture, shared with the other
    /// nodes that draw it, instead of `texture_`.
    image_: ?*Image = null,
    buffer_width: c_int = 0,
    buffer_height: c_int = 0,
    buffer_is_opaque: bool = false,
    opaque_region: Region = undefined,
    src_box: FBox = std.mem.zeroes(FBox),
    dst_width: c_int = 0,
    dst_height: c_int = 0,
    transform_: Transform = c.WL_OUTPUT_TRANSFORM_NORMAL,
    opacity_: f32 = 1,
    filter_mode: FilterMode = c.WLR_SCALE_FILTER_BILINEAR,
    input_filter: ?InputFilter = null,
    is_single_pixel: bool = false,
    /// A single-pixel buffer's colour, kept after the buffer is gone.
    single_pixel_color: [4]u32 = .{ 0, 0, 0, 0 },
    transfer_function: TransferFunction = 0,
    primaries: Primaries = 0,
    /// Bits by Output.index.
    active_outputs: u64 = 0,
    primary_output: ?*Output = null,
    /// Set when the buffer shows a client surface.
    surface_: ?*SceneSurface = null,
    /// The point to wait for before reading the buffer: the client's
    /// acquire point under explicit sync. Holds a reference.
    wait: ?SyncPoint = null,
    buffer_release: c.struct_wl_listener = .{},
    renderer_destroy: c.struct_wl_listener = .{},

    pub const Transform = @FieldType(c.struct_wlr_render_texture_options, "transform");
    pub const FilterMode = @FieldType(c.struct_wlr_render_texture_options, "filter_mode");
    const TransferFunction = @FieldType(c.struct_wlr_render_texture_options, "transfer_function");
    const Primaries = c.enum_wlr_color_named_primaries;
    /// Whether the point (sx, sy), in the buffer node's coordinates, takes
    /// input; it may move the point.
    pub const InputFilter = *const fn (buffer: *Buffer, sx: *f64, sy: *f64) callconv(.c) bool;

    pub fn create(parent_tree: *Tree, buf: ?*c.struct_wlr_buffer) ?*Buffer {
        const b = gpa.create(Buffer) catch return null;
        b.* = .{ .node_ = undefined };
        b.node_.init(.buffer, parent_tree);
        c.pixman_region32_init(&b.opaque_region);
        b.setRawBuffer(buf);
        update(&b.node_, null);
        return b;
    }

    /// A buffer node that draws `img` (not a client buffer). The image
    /// keeps its buffer for the node.
    pub fn createImage(parent_tree: *Tree, img: *Image) ?*Buffer {
        const b = gpa.create(Buffer) catch return null;
        b.* = .{
            .node_ = undefined,
            .image_ = img.ref(),
            .buffer_ = img.buf,
            .buffer_width = img.width,
            .buffer_height = img.height,
            .buffer_is_opaque = img.is_opaque,
        };
        b.node_.init(.buffer, parent_tree);
        c.pixman_region32_init(&b.opaque_region);
        update(&b.node_, null);
        return b;
    }

    /// What the node shows, as an image that shares its texture, with a
    /// reference for the caller; null for a client buffer or nothing. The
    /// node draws the image from then on.
    pub fn shareImage(b: *Buffer) ?*Image {
        if (b.image_ == null) {
            if (b.texture_) |tex| {
                b.image_ = Image.fromTexture(tex, b.buffer_is_opaque) orelse return null;
                wl.disconnect(&b.renderer_destroy);
                b.texture_ = null;
            } else if (b.buffer_) |buf| {
                if (c.wlr_client_buffer_get(buf) != null) return null;
                b.image_ = Image.create(buf) orelse return null;
            }
        }
        const img = b.image_ orelse return null;
        return img.ref();
    }

    pub fn node(b: *const Buffer) *Node {
        return @constCast(&b.node_);
    }

    fn setRawBuffer(b: *Buffer, buf: ?*c.struct_wlr_buffer) void {
        if (b.image_) |img| img.unref();
        b.image_ = null;
        wl.disconnect(&b.buffer_release);
        if (b.own_buffer) c.wlr_buffer_unlock(b.buffer_);
        b.buffer_ = null;
        b.own_buffer = false;
        b.buffer_width = 0;
        b.buffer_height = 0;
        b.buffer_is_opaque = false;
        const nb = buf orelse return;
        b.own_buffer = true;
        b.buffer_ = c.wlr_buffer_lock(nb);
        b.buffer_width = nb.width;
        b.buffer_height = nb.height;
        b.buffer_is_opaque = c.wlr_buffer_is_opaque(nb);
        wl.connect(&nb.events.release, Buffer, "buffer_release", b, onBufferRelease);
    }

    fn onBufferRelease(b: *Buffer, _: ?*anyopaque) void {
        b.buffer_ = null;
        wl.disconnect(&b.buffer_release);
    }

    fn setTexture(b: *Buffer, tex: ?*c.struct_wlr_texture) void {
        wl.disconnect(&b.renderer_destroy);
        if (b.texture_) |t| c.wlr_texture_destroy(t);
        b.texture_ = tex;
        if (tex) |t| wl.connect(&t.renderer.*.events.destroy, Buffer, "renderer_destroy", b, onRendererDestroy);
    }

    fn onRendererDestroy(b: *Buffer, _: ?*anyopaque) void {
        b.setTexture(null);
    }

    /// The texture to draw: a client buffer's own, or one uploaded once.
    fn getTexture(b: *Buffer, renderer: *c.struct_wlr_renderer) ?*c.struct_wlr_texture {
        if (b.image_) |img| return img.texture(renderer);
        const buf = b.buffer_ orelse return b.texture_;
        if (b.texture_ != null) return b.texture_;
        if (c.wlr_client_buffer_get(buf)) |cb| return cb.*.texture;
        const tex: ?*c.struct_wlr_texture = c.wlr_texture_from_buffer(renderer, buf);
        if (tex != null and b.own_buffer) {
            b.own_buffer = false;
            c.wlr_buffer_unlock(buf);
        }
        b.setTexture(tex);
        return tex;
    }

    pub fn setBuffer(b: *Buffer, buf: ?*c.struct_wlr_buffer) void {
        b.setBufferWithDamage(buf, null, null);
    }

    fn setWait(b: *Buffer, wait: ?SyncPoint) void {
        const old = b.wait;
        b.wait = if (wait) |w| .{ .timeline = c.wlr_drm_syncobj_timeline_ref(w.timeline), .point = w.point } else null;
        if (old) |w| c.wlr_drm_syncobj_timeline_unref(w.timeline);
    }

    /// Shows `buf`, of the shown buffer's size, which differs from it
    /// only in the rectangle at (x, y), in buffer pixels.
    pub fn setBufferDamaged(b: *Buffer, buf: *c.struct_wlr_buffer, x: i32, y: i32, w: u32, h: u32) void {
        var r: Region = undefined;
        c.pixman_region32_init_rect(&r, x, y, w, h);
        defer c.pixman_region32_fini(&r);
        b.setBufferWithDamage(buf, &r, null);
    }

    /// Shows `buf`, once `wait` is signalled when it is set; `damage`, in
    /// buffer pixels, is the part that changed when the buffer keeps its
    /// size (null: all of it).
    fn setBufferWithDamage(b: *Buffer, buf: ?*c.struct_wlr_buffer, damage_in: ?*const Region, wait: ?SyncPoint) void {
        std.debug.assert(buf != null or damage_in == null);
        const mapped = buf != null;
        const prev_mapped = b.buffer_ != null or b.texture_ != null or b.image_ != null;
        if (!mapped and !prev_mapped) return;

        // The node needs a full update when it appears or disappears, or
        // when a buffer of another size changes the size it is drawn at.
        var full = mapped != prev_mapped;
        if (buf) |nb| if (b.dst_width == 0 and b.dst_height == 0) {
            full = full or b.buffer_width != nb.width or b.buffer_height != nb.height;
        };

        // Cache whether a new buffer is a single pixel, which stays known
        // after the buffer is freed once uploaded.
        if (buf != b.buffer_) {
            b.is_single_pixel = false;
            if (buf) |nb| if (c.wlr_client_buffer_get(nb)) |cb| if (cb.*.source) |src| {
                if (c.wlr_single_pixel_buffer_v1_try_from_buffer(src)) |spb| {
                    b.is_single_pixel = true;
                    b.single_pixel_color = .{ spb.*.r, spb.*.g, spb.*.b, spb.*.a };
                }
            };
        }

        b.setRawBuffer(buf);
        b.setTexture(null);
        b.setWait(wait);

        if (full) {
            // That damages the whole node already.
            update(&b.node_, null);
            return;
        }

        var lx: i32 = 0;
        var ly: i32 = 0;
        if (!b.node_.coords(&lx, &ly)) return;
        const nb = buf.?;

        var fallback: Region = undefined;
        c.pixman_region32_init_rect(&fallback, 0, 0, dim(nb.width), dim(nb.height));
        defer c.pixman_region32_fini(&fallback);
        const damage = damage_in orelse &fallback;

        var box = b.src_box;
        if (c.wlr_fbox_empty(&box)) box = .{ .x = 0, .y = 0, .width = @floatFromInt(nb.width), .height = @floatFromInt(nb.height) };
        c.wlr_fbox_transform(&box, &box, b.transform_, nb.width, nb.height);

        var scale_x: f32 = undefined;
        var scale_y: f32 = undefined;
        if (b.dst_width != 0 or b.dst_height != 0) {
            scale_x = @floatCast(@as(f64, @floatFromInt(b.dst_width)) / box.width);
            scale_y = @floatCast(@as(f64, @floatFromInt(b.dst_height)) / box.height);
        } else {
            scale_x = @floatCast(@as(f64, @floatFromInt(nb.width)) / box.width);
            scale_y = @floatCast(@as(f64, @floatFromInt(nb.height)) / box.height);
        }

        var trans: Region = undefined;
        c.pixman_region32_init(&trans);
        defer c.pixman_region32_fini(&trans);
        c.wlr_region_transform(&trans, damage, b.transform_, nb.width, nb.height);
        // pixman_region32_intersect_rect takes ints: C truncates the box.
        _ = c.pixman_region32_intersect_rect(&trans, &trans, @intFromFloat(box.x), @intFromFloat(box.y), @intFromFloat(box.width), @intFromFloat(box.height));
        c.pixman_region32_translate(&trans, @intFromFloat(-box.x), @intFromFloat(-box.y));

        const scn = b.node_.root();
        var it = scn.outputIter();
        while (it.next()) |so| {
            const output_scale = so.wlr_output.scale;
            const osx = output_scale * scale_x;
            const osy = output_scale * scale_y;
            var od: Region = undefined;
            c.pixman_region32_init(&od);
            c.wlr_region_scale_xy(&od, &trans, osx, osy);

            // Linear filtering bleeds an upscaled buffer, or one scaled by
            // a fraction, into the output pixels next to the damage.
            const bsx = 1.0 / osx;
            const bsy = 1.0 / osy;
            const dist_x: c_int = if (@floor(bsx) != bsx) @intFromFloat(@ceil(osx / 2.0)) else 0;
            const dist_y: c_int = if (@floor(bsy) != bsy) @intFromFloat(@ceil(osy / 2.0)) else 0;
            c.wlr_region_expand(&od, &od, @max(dist_x, dist_y));

            var cull: Region = undefined;
            c.pixman_region32_init(&cull);
            _ = c.pixman_region32_copy(&cull, &b.node_.visible);
            scaleRegion(&cull, output_scale, true);
            c.pixman_region32_translate(&cull, @intFromFloat(@as(f32, @floatFromInt(-lx)) * output_scale), @intFromFloat(@as(f32, @floatFromInt(-ly)) * output_scale));
            _ = c.pixman_region32_intersect(&od, &od, &cull);
            c.pixman_region32_fini(&cull);

            c.pixman_region32_translate(&od, @intFromFloat(@round(@as(f32, @floatFromInt(lx - so.x)) * output_scale)), @intFromFloat(@round(@as(f32, @floatFromInt(ly - so.y)) * output_scale)));
            so.outputToBufferCoords(&od);
            so.damage(&od);
            c.pixman_region32_fini(&od);
        }
    }

    fn setOpaqueRegion(b: *Buffer, region: *const Region) void {
        if (c.pixman_region32_equal(&b.opaque_region, region) != 0) return;
        _ = c.pixman_region32_copy(&b.opaque_region, region);
        var x: i32 = 0;
        var y: i32 = 0;
        if (!b.node_.coords(&x, &y)) return;
        var upd: Region = undefined;
        c.pixman_region32_init(&upd);
        bounds(&b.node_, x, y, &upd);
        updateRegion(b.node_.root(), &upd);
        c.pixman_region32_fini(&upd);
    }

    /// The size it is drawn at; 0 x 0 draws it at the buffer's size.
    pub fn setDestSize(b: *Buffer, width_: i32, height_: i32) void {
        const width = nonNegative(width_);
        const height = nonNegative(height_);
        if (b.dst_width == width and b.dst_height == height) return;
        b.dst_width = width;
        b.dst_height = height;
        update(&b.node_, null);
    }

    /// The part of the buffer shown, in buffer pixels; null or an empty
    /// box shows all of it.
    pub fn setSourceBox(b: *Buffer, box: ?*const FBox) void {
        var nb = if (box) |p| p.* else std.mem.zeroes(FBox);
        // A box worked out from a client's sizes may round a hair below
        // 0 (or be NaN, which @max also takes to 0).
        nb = .{ .x = @max(nb.x, 0), .y = @max(nb.y, 0), .width = @max(nb.width, 0), .height = @max(nb.height, 0) };
        if (c.wlr_fbox_equal(&b.src_box, &nb)) return;
        b.src_box = nb;
        update(&b.node_, null);
    }

    pub fn setTransform(b: *Buffer, tf: Transform) void {
        if (b.transform_ == tf) return;
        b.transform_ = tf;
        update(&b.node_, null);
    }

    pub fn setOpacity(b: *Buffer, alpha_: f32) void {
        const alpha = std.math.clamp(alpha_, 0, 1);
        if (b.opacity_ == alpha) return;
        b.opacity_ = alpha;
        update(&b.node_, null);
    }

    pub fn setFilterMode(b: *Buffer, mode: FilterMode) void {
        if (b.filter_mode == mode) return;
        b.filter_mode = mode;
        update(&b.node_, null);
    }

    fn setColorDescription(b: *Buffer, tf: TransferFunction, primaries: Primaries) void {
        if (b.transfer_function == tf and b.primaries == primaries) return;
        b.transfer_function = tf;
        b.primaries = primaries;
        update(&b.node_, null);
    }

    /// Decides which points of the buffer take input; null: all of them.
    pub fn setInputFilter(b: *Buffer, filter: ?InputFilter) void {
        b.input_filter = filter;
        b.node_.root().changes +%= 1;
    }

    /// The buffer shown, if the scene still holds it: once a GPU renderer
    /// has uploaded a buffer nothing else holds, only its texture is left.
    pub fn buffer(b: *const Buffer) ?*c.struct_wlr_buffer {
        return b.buffer_;
    }

    /// Whether the buffer has no transparent pixels.
    pub fn isOpaque(b: *const Buffer) bool {
        return b.buffer_is_opaque;
    }

    /// The part the client declared opaque, in the node's coordinates.
    pub fn opaqueRegion(b: *const Buffer) *const Region {
        return &b.opaque_region;
    }

    pub fn sourceBox(b: *const Buffer) FBox {
        return b.src_box;
    }

    /// The size set with setDestSize.
    pub fn destSize(b: *const Buffer) Size {
        return .{ .w = b.dst_width, .h = b.dst_height };
    }

    pub fn transform(b: *const Buffer) Transform {
        return b.transform_;
    }

    pub fn opacity(b: *const Buffer) f32 {
        return b.opacity_;
    }

    /// The client surface the buffer shows, if it belongs to a surface
    /// tree.
    pub fn surface(b: *Buffer) ?*c.struct_wlr_surface {
        return if (b.surface_) |s| s.surface else null;
    }
};

// --- Client surfaces -------------------------------------------------

/// A buffer node showing a wlr_surface, kept up to date as the client
/// commits.
const SceneSurface = struct {
    buffer: *Buffer,
    surface: *c.struct_wlr_surface,
    /// The part of the surface shown, in its coordinates; empty: all.
    clip: Box = std.mem.zeroes(Box),
    surface_destroy: c.struct_wl_listener = .{},
    surface_commit: c.struct_wl_listener = .{},

    fn create(parent_tree: *Tree, surf: *c.struct_wlr_surface) ?*SceneSurface {
        const ss = gpa.create(SceneSurface) catch return null;
        const b = Buffer.create(parent_tree, null) orelse {
            gpa.destroy(ss);
            return null;
        };
        ss.* = .{ .buffer = b, .surface = surf };
        b.surface_ = ss;
        b.input_filter = acceptsInput;
        wl.connect(&surf.events.destroy, SceneSurface, "surface_destroy", ss, onSurfaceDestroy);
        wl.connect(&surf.events.commit, SceneSurface, "surface_commit", ss, onCommit);
        ss.reconfigure();
        return ss;
    }

    /// When its buffer node is destroyed.
    fn finish(ss: *SceneSurface) void {
        if (ss.buffer.primary_output) |o| if (o.candidate == ss) o.clearFeedback();
        ss.unmarkClientBuffer();
        wl.disconnect(&ss.surface_destroy);
        wl.disconnect(&ss.surface_commit);
        ss.buffer.surface_ = null;
        ss.buffer.input_filter = null;
        gpa.destroy(ss);
    }

    fn onSurfaceDestroy(ss: *SceneSurface, _: ?*anyopaque) void {
        ss.buffer.node_.destroy();
    }

    fn acceptsInput(b: *Buffer, sx: *f64, sy: *f64) callconv(.c) bool {
        const ss = b.surface_.?;
        sx.* += @floatFromInt(ss.clip.x);
        sy.* += @floatFromInt(ss.clip.y);
        return c.wlr_surface_point_accepts_input(ss.surface, sx.*, sy.*);
    }

    /// Drops the mark that let wlroots update the last buffer in place.
    fn unmarkClientBuffer(ss: *SceneSurface) void {
        const buf = ss.buffer.buffer_ orelse return;
        const cb: ?*c.struct_wlr_client_buffer = c.wlr_client_buffer_get(buf);
        const client = cb orelse return;
        // A single-pixel buffer was never marked.
        if (client.WLR_PRIVATE.n_ignore_locks > 0) client.WLR_PRIVATE.n_ignore_locks -= 1;
    }

    /// The output that paces the surface's frames: the fastest one it
    /// shows on, among those not suspended.
    fn framePacingOutput(ss: *SceneSurface) ?*c.struct_wlr_output {
        var best: ?*c.struct_wlr_output = null;
        var it = wl.ListIter(c.struct_wlr_surface_output, "link").init(&ss.surface.current_outputs);
        while (it.next()) |so| {
            if (so.WLR_PRIVATE.suspended) continue;
            const out: *c.struct_wlr_output = so.output;
            if (best == null or out.refresh > best.?.refresh) best = out;
        }
        return best;
    }

    /// The outputs showing the surface changed to `active`. Hiding the
    /// surface suspends the outputs it entered instead of leaving them,
    /// so showing it on the same outputs again sends nothing.
    fn outputsUpdate(ss: *SceneSurface, active: []const *Output) void {
        const scn = ss.buffer.node_.root();
        const suspend_ = active.len == 0;
        var it = wl.ListIter(c.struct_wlr_surface_output, "link").init(&ss.surface.current_outputs);
        while (it.next()) |entered| {
            const out: *c.struct_wlr_output = entered.output;
            const is_active = for (active) |a| {
                if (a.wlr_output == out) break true;
            } else false;
            var oit = scn.outputIter();
            while (oit.next()) |so| if (so.wlr_output == out) {
                entered.WLR_PRIVATE.suspended = suspend_;
                if (!suspend_ and !is_active) c.wlr_surface_send_leave(ss.surface, out);
                break;
            };
        }
        if (suspend_) return;

        for (active) |a| c.wlr_surface_send_enter(ss.surface, a.wlr_output);

        var scale: f64 = 1;
        var sit = wl.ListIter(c.struct_wlr_surface_output, "link").init(&ss.surface.current_outputs);
        while (sit.next()) |so| scale = @max(scale, @as(f64, so.output.*.scale));
        c.wlr_fractional_scale_v1_notify_scale(ss.surface, scale);
        c.wlr_surface_set_preferred_buffer_scale(ss.surface, @intFromFloat(@ceil(scale)));
    }

    /// The surface was drawn on `so`, or scanned out there, by work that
    /// signals `release` when it no longer reads the buffer (null: work
    /// that is done when it returns).
    fn sampled(ss: *SceneSurface, so: *Output, scanout: bool, release: ?SyncPoint) void {
        const out = so.wlr_output;
        if (ss.framePacingOutput() != out) return;
        if (scanout)
            c.wlr_presentation_surface_scanned_out_on_output(ss.surface, out)
        else
            c.wlr_presentation_surface_textured_on_output(ss.surface, out);
        // The client's release point is signalled once every frame that
        // read the buffer is done with it and another buffer replaced it.
        const r = release orelse return;
        if (c.wlr_linux_drm_syncobj_v1_get_surface_state(ss.surface)) |sync|
            _ = c.wlr_linux_drm_syncobj_v1_state_add_release_point(sync, r.timeline, r.point, out.event_loop);
    }

    fn frameDone(ss: *SceneSurface, so: *Output, now: *const c.struct_timespec) void {
        if (ss.framePacingOutput() == so.wlr_output) c.wlr_surface_send_frame_done(ss.surface, now);
    }

    fn setClip(ss: *SceneSurface, clip: ?*const Box) void {
        if (c.wlr_box_equal(clip, &ss.clip)) return;
        ss.clip = if (clip) |p| p.* else std.mem.zeroes(Box);
        ss.reconfigure();
    }

    fn reconfigure(ss: *SceneSurface) void {
        const b = ss.buffer;
        const surf = ss.surface;
        const state = &surf.current;

        var src_box: FBox = undefined;
        c.wlr_surface_get_buffer_source_box(surf, &src_box);
        var opaque_region: Region = undefined;
        c.pixman_region32_init(&opaque_region);
        defer c.pixman_region32_fini(&opaque_region);
        _ = c.pixman_region32_copy(&opaque_region, &surf.opaque_region);

        var width: c_int = @min(state.width, max_client_coord);
        var height: c_int = @min(state.height, max_client_coord);
        if (!c.wlr_box_empty(&ss.clip)) {
            const clip = ss.clip;
            var bw: c_int = state.buffer_width;
            var bh: c_int = state.buffer_height;
            width = @min(clip.width, width - clip.x);
            height = @min(clip.height, height - clip.y);

            c.wlr_fbox_transform(&src_box, &src_box, state.transform, bw, bh);
            c.wlr_output_transform_coords(state.transform, &bw, &bh);
            // The size it is drawn at, as `width` and `height` are held.
            const sw: f64 = @floatFromInt(@min(state.width, max_client_coord));
            const sh: f64 = @floatFromInt(@min(state.height, max_client_coord));
            src_box.x += @as(f64, @floatFromInt(clip.x)) * src_box.width / sw;
            src_box.y += @as(f64, @floatFromInt(clip.y)) * src_box.height / sh;
            src_box.width *= @as(f64, @floatFromInt(width)) / sw;
            src_box.height *= @as(f64, @floatFromInt(height)) / sh;
            // Flipping back computes bw - x - w, which rounding can take a
            // hair below 0: setSourceBox holds it to 0.
            c.wlr_fbox_transform(&src_box, &src_box, c.wlr_output_transform_invert(state.transform), bw, bh);

            c.pixman_region32_translate(&opaque_region, -clip.x, -clip.y);
            _ = c.pixman_region32_intersect_rect(&opaque_region, &opaque_region, 0, 0, dim(width), dim(height));
        }

        if (width <= 0 or height <= 0) {
            b.setBuffer(null);
            return;
        }

        var opacity_: f32 = 1;
        const am: ?*const c.struct_wlr_alpha_modifier_surface_v1_state = c.wlr_alpha_modifier_v1_get_surface_state(surf);
        if (am) |s| opacity_ = @floatCast(s.multiplier);

        b.setOpaqueRegion(&opaque_region);
        b.setSourceBox(&src_box);
        b.setDestSize(width, height);
        b.setTransform(state.transform);
        b.setOpacity(opacity_);
        // WayStep has no color manager: every surface is sRGB, gamma 2.2.
        b.setColorDescription(c.WLR_COLOR_TRANSFER_FUNCTION_GAMMA22, c.WLR_COLOR_NAMED_PRIMARIES_SRGB);

        ss.unmarkClientBuffer();
        const cb: ?*c.struct_wlr_client_buffer = surf.buffer;
        if (cb) |client| {
            // A single-pixel buffer's colour is cached, so its texture
            // must not change in place.
            const src: ?*c.struct_wlr_buffer = client.source;
            const single = if (src) |s| c.wlr_single_pixel_buffer_v1_try_from_buffer(s) != null else false;
            if (!single) client.WLR_PRIVATE.n_ignore_locks += 1;
            // Under explicit sync the buffer is ready at the client's
            // acquire point, not when it is committed.
            const sync: ?*c.struct_wlr_linux_drm_syncobj_surface_v1_state = c.wlr_linux_drm_syncobj_v1_get_surface_state(surf);
            const wait: ?SyncPoint = if (sync) |st| if (st.acquire_timeline) |t| .{ .timeline = t, .point = st.acquire_point } else null else null;
            b.setBufferWithDamage(&client.base, &surf.buffer_damage, wait);
        } else b.setBuffer(null);
    }

    fn onCommit(ss: *SceneSurface, _: ?*anyopaque) void {
        ss.reconfigure();
        // Frame callbacks only reach a surface that is shown somewhere.
        var lx: i32 = 0;
        var ly: i32 = 0;
        const enabled = ss.buffer.node_.coords(&lx, &ly);
        const cbs = &ss.surface.current.frame_callback_list;
        if (cbs.next != cbs and enabled) if (ss.framePacingOutput()) |out| c.wlr_output_schedule_frame(out);
    }
};

fn subsurfaceAt(l: [*c]c.struct_wl_list) *c.struct_wlr_subsurface {
    const ps: *c.struct_wlr_subsurface_parent_state = @alignCast(@fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(l))));
    return @alignCast(@fieldParentPtr("current", ps));
}

/// A tree with a surface's buffer node and a tree like it for each of its
/// subsurfaces, stacked as the client asks.
const SubsurfaceTree = struct {
    tree: *Tree,
    surface: *c.struct_wlr_surface,
    scene_surface: *SceneSurface,
    /// Null for the main surface.
    parent: ?*SubsurfaceTree = null,
    /// In the surface's coordinates; empty: no clip.
    clip: Box = std.mem.zeroes(Box),
    surface_destroy: c.struct_wl_listener = .{},
    surface_commit: c.struct_wl_listener = .{},
    surface_map: c.struct_wl_listener = .{},
    surface_unmap: c.struct_wl_listener = .{},
    surface_new_subsurface: c.struct_wl_listener = .{},
    subsurface_destroy: c.struct_wl_listener = .{},

    fn create(parent_tree: *Tree, surf: *c.struct_wlr_surface) ?*SubsurfaceTree {
        const st = gpa.create(SubsurfaceTree) catch return null;
        const t = Tree.create(parent_tree) orelse {
            gpa.destroy(st);
            return null;
        };
        const ss = SceneSurface.create(t, surf) orelse {
            t.node_.destroy();
            gpa.destroy(st);
            return null;
        };
        st.* = .{ .tree = t, .surface = surf, .scene_surface = ss };
        for ([_]*c.struct_wl_list{ &surf.current.subsurfaces_below, &surf.current.subsurfaces_above }) |head| {
            var l = head.next;
            while (l != head) : (l = l.*.next) if (!st.createChild(subsurfaceAt(l))) {
                t.node_.destroy();
                gpa.destroy(st);
                return null;
            };
        }
        st.reconfigure();
        t.subsurface = st;

        wl.connect(&surf.events.destroy, SubsurfaceTree, "surface_destroy", st, onDestroy);
        wl.connect(&surf.events.commit, SubsurfaceTree, "surface_commit", st, onCommit);
        wl.connect(&surf.events.map, SubsurfaceTree, "surface_map", st, onMap);
        wl.connect(&surf.events.unmap, SubsurfaceTree, "surface_unmap", st, onUnmap);
        wl.connect(&surf.events.new_subsurface, SubsurfaceTree, "surface_new_subsurface", st, onNewSubsurface);
        t.node_.setEnabled(surf.mapped);
        return st;
    }

    /// When its tree is destroyed.
    fn finish(st: *SubsurfaceTree) void {
        wl.disconnect(&st.surface_destroy);
        wl.disconnect(&st.surface_commit);
        wl.disconnect(&st.surface_map);
        wl.disconnect(&st.surface_unmap);
        wl.disconnect(&st.surface_new_subsurface);
        wl.disconnect(&st.subsurface_destroy);
        st.tree.subsurface = null;
        gpa.destroy(st);
    }

    fn createChild(st: *SubsurfaceTree, sub: *c.struct_wlr_subsurface) bool {
        const child = create(st.tree, sub.surface) orelse return false;
        child.parent = st;
        wl.connect(&sub.events.destroy, SubsurfaceTree, "subsurface_destroy", child, onDestroy);
        return true;
    }

    /// The child tree showing subsurface `sub`.
    fn childFor(st: *SubsurfaceTree, sub: *c.struct_wlr_subsurface) ?*SubsurfaceTree {
        var l = st.tree.children.next;
        while (l != &st.tree.children) : (l = l.*.next) {
            const n = linkNode(l);
            if (n.kind_ != .tree) continue;
            const child = n.asTree().subsurface orelse continue;
            if (child.parent == st and child.surface == sub.surface) return child;
        }
        return null;
    }

    /// Applies the clip (a subsurface's follows its parent's); whether
    /// there is one.
    fn reconfigureClip(st: *SubsurfaceTree) bool {
        if (st.parent) |p| st.clip = .{
            .x = p.clip.x -| st.tree.node_.x,
            .y = p.clip.y -| st.tree.node_.y,
            .width = p.clip.width,
            .height = p.clip.height,
        };
        const bn = &st.scene_surface.buffer.node_;
        if (c.wlr_box_empty(&st.clip)) {
            st.scene_surface.setClip(null);
            bn.setEnabled(true);
            bn.setPosition(0, 0);
            return false;
        }
        var clip = st.clip;
        const surface_box = Box{ .x = 0, .y = 0, .width = st.surface.current.width, .height = st.surface.current.height };
        const intersects = c.wlr_box_intersection(&clip, &clip, &surface_box);
        bn.setEnabled(intersects);
        if (intersects) {
            bn.setPosition(clip.x, clip.y);
            st.scene_surface.setClip(&clip);
        }
        return true;
    }

    fn reconfigure(st: *SubsurfaceTree) void {
        const has_clip = st.reconfigureClip();
        const cur = &st.surface.current;
        var prev: ?*Node = null;
        var l = cur.subsurfaces_below.next;
        while (l != &cur.subsurfaces_below) : (l = l.*.next) {
            const sub = subsurfaceAt(l);
            const child = st.childFor(sub) orelse continue;
            if (prev) |p| child.tree.node_.placeAbove(p);
            prev = &child.tree.node_;
            child.tree.node_.setPosition(clientCoord(sub.current.x), clientCoord(sub.current.y));
            if (has_clip) _ = child.reconfigureClip();
        }
        const own = &st.scene_surface.buffer.node_;
        if (prev) |p| own.placeAbove(p);
        prev = own;
        l = cur.subsurfaces_above.next;
        while (l != &cur.subsurfaces_above) : (l = l.*.next) {
            const sub = subsurfaceAt(l);
            const child = st.childFor(sub) orelse continue;
            child.tree.node_.placeAbove(prev.?);
            prev = &child.tree.node_;
            child.tree.node_.setPosition(clientCoord(sub.current.x), clientCoord(sub.current.y));
            if (has_clip) _ = child.reconfigureClip();
        }
    }

    fn onDestroy(st: *SubsurfaceTree, _: ?*anyopaque) void {
        st.tree.node_.destroy();
    }

    fn onCommit(st: *SubsurfaceTree, _: ?*anyopaque) void {
        st.reconfigure();
    }

    fn onMap(st: *SubsurfaceTree, _: ?*anyopaque) void {
        st.tree.node_.setEnabled(true);
    }

    fn onUnmap(st: *SubsurfaceTree, _: ?*anyopaque) void {
        st.tree.node_.setEnabled(false);
    }

    fn onNewSubsurface(st: *SubsurfaceTree, data: ?*anyopaque) void {
        const sub: *c.struct_wlr_subsurface = @ptrCast(@alignCast(data.?));
        if (!st.createChild(sub)) c.wl_resource_post_no_memory(sub.resource);
    }

    /// Sets the clip of the main surface trees under `n`; whether there
    /// were any surface trees.
    fn setClipUnder(n: *Node, clip: ?*const Box) bool {
        if (n.kind_ != .tree) return false;
        const t = n.asTree();
        var found = false;
        if (t.subsurface) |st| {
            if (st.parent == null) {
                if (c.wlr_box_equal(&st.clip, clip)) return true;
                st.clip = if (clip) |p| p.* else std.mem.zeroes(Box);
            }
            found = true;
            _ = st.reconfigureClip();
        }
        var l = t.children.next;
        while (l != &t.children) : (l = l.*.next) {
            if (setClipUnder(linkNode(l), clip)) found = true;
        }
        return found;
    }
};

/// A tree showing `surface` and its subsurfaces, kept up to date as the
/// client commits.
pub fn subsurfaceTree(parent_tree: *Tree, surface: *c.struct_wlr_surface) ?*Tree {
    const st = SubsurfaceTree.create(parent_tree, surface) orelse return null;
    return st.tree;
}

const XdgSurfaceTree = struct {
    tree: *Tree,
    xdg_surface: *c.struct_wlr_xdg_surface,
    surface_tree: *Tree,
    tree_destroy: c.struct_wl_listener = .{},
    xdg_surface_destroy: c.struct_wl_listener = .{},
    xdg_surface_commit: c.struct_wl_listener = .{},

    fn onTreeDestroy(x: *XdgSurfaceTree, _: ?*anyopaque) void {
        wl.disconnect(&x.tree_destroy);
        wl.disconnect(&x.xdg_surface_destroy);
        wl.disconnect(&x.xdg_surface_commit);
        gpa.destroy(x);
    }

    fn onXdgDestroy(x: *XdgSurfaceTree, _: ?*anyopaque) void {
        x.tree.node_.destroy();
    }

    fn onCommit(x: *XdgSurfaceTree, _: ?*anyopaque) void {
        x.updatePosition();
    }

    fn updatePosition(x: *XdgSurfaceTree) void {
        const xs = x.xdg_surface;
        x.surface_tree.node_.setPosition(-clientCoord(xs.geometry.x), -clientCoord(xs.geometry.y));
        if (xs.role == c.WLR_XDG_SURFACE_ROLE_POPUP) {
            const popup: ?*c.struct_wlr_xdg_popup = xs.unnamed_0.popup;
            if (popup) |p| x.tree.node_.setPosition(clientCoord(p.current.geometry.x), clientCoord(p.current.geometry.y));
        }
    }
};

/// A tree showing an xdg surface, its subsurfaces and its popups.
pub fn xdgSurfaceTree(parent_tree: *Tree, xdg_surface: *c.struct_wlr_xdg_surface) ?*Tree {
    const x = gpa.create(XdgSurfaceTree) catch return null;
    const t = Tree.create(parent_tree) orelse {
        gpa.destroy(x);
        return null;
    };
    const st = subsurfaceTree(t, xdg_surface.surface) orelse {
        t.node_.destroy();
        gpa.destroy(x);
        return null;
    };
    x.* = .{ .tree = t, .xdg_surface = xdg_surface, .surface_tree = st };
    wl.connect(&t.node_.events_destroy, XdgSurfaceTree, "tree_destroy", x, XdgSurfaceTree.onTreeDestroy);
    wl.connect(&xdg_surface.events.destroy, XdgSurfaceTree, "xdg_surface_destroy", x, XdgSurfaceTree.onXdgDestroy);
    wl.connect(&xdg_surface.surface.*.events.commit, XdgSurfaceTree, "xdg_surface_commit", x, XdgSurfaceTree.onCommit);
    x.updatePosition();
    return t;
}

const DragIcon = struct {
    tree: *Tree,
    surface_tree: *Tree,
    icon: *c.struct_wlr_drag_icon,
    tree_destroy: c.struct_wl_listener = .{},
    surface_commit: c.struct_wl_listener = .{},
    icon_destroy: c.struct_wl_listener = .{},

    fn onCommit(d: *DragIcon, _: ?*anyopaque) void {
        const s = d.icon.surface;
        const n = &d.surface_tree.node_;
        n.setPosition(clientCoord(n.x +| s.*.current.dx), clientCoord(n.y +| s.*.current.dy));
    }

    fn onTreeDestroy(d: *DragIcon, _: ?*anyopaque) void {
        wl.disconnect(&d.tree_destroy);
        wl.disconnect(&d.surface_commit);
        wl.disconnect(&d.icon_destroy);
        gpa.destroy(d);
    }

    fn onIconDestroy(d: *DragIcon, _: ?*anyopaque) void {
        d.tree.node_.destroy();
    }
};

/// A tree showing a drag icon.
pub fn dragIcon(parent_tree: *Tree, icon: *c.struct_wlr_drag_icon) ?*Tree {
    const d = gpa.create(DragIcon) catch return null;
    const t = Tree.create(parent_tree) orelse {
        gpa.destroy(d);
        return null;
    };
    const st = subsurfaceTree(t, icon.surface) orelse {
        t.node_.destroy();
        gpa.destroy(d);
        return null;
    };
    d.* = .{ .tree = t, .surface_tree = st, .icon = icon };
    wl.connect(&t.node_.events_destroy, DragIcon, "tree_destroy", d, DragIcon.onTreeDestroy);
    wl.connect(&icon.surface.*.events.commit, DragIcon, "surface_commit", d, DragIcon.onCommit);
    wl.connect(&icon.events.destroy, DragIcon, "icon_destroy", d, DragIcon.onIconDestroy);
    return t;
}

/// A layer-shell surface's tree.
pub const LayerSurface = struct {
    tree_: *Tree,
    layer_surface: *c.struct_wlr_layer_surface_v1,
    tree_destroy: c.struct_wl_listener = .{},
    layer_surface_destroy: c.struct_wl_listener = .{},

    pub fn create(parent_tree: *Tree, ls: *c.struct_wlr_layer_surface_v1) ?*LayerSurface {
        const l = gpa.create(LayerSurface) catch return null;
        const t = Tree.create(parent_tree) orelse {
            gpa.destroy(l);
            return null;
        };
        _ = subsurfaceTree(t, ls.surface) orelse {
            t.node_.destroy();
            gpa.destroy(l);
            return null;
        };
        l.* = .{ .tree_ = t, .layer_surface = ls };
        wl.connect(&t.node_.events_destroy, LayerSurface, "tree_destroy", l, onTreeDestroy);
        wl.connect(&ls.events.destroy, LayerSurface, "layer_surface_destroy", l, onLayerDestroy);
        return l;
    }

    fn onTreeDestroy(l: *LayerSurface, _: ?*anyopaque) void {
        wl.disconnect(&l.tree_destroy);
        wl.disconnect(&l.layer_surface_destroy);
        gpa.destroy(l);
    }

    fn onLayerDestroy(l: *LayerSurface, _: ?*anyopaque) void {
        l.tree_.node_.destroy();
    }

    pub fn tree(l: *const LayerSurface) *Tree {
        return l.tree_;
    }

    /// Places the surface in `full` as its anchors ask and takes its
    /// exclusive zone from `usable`.
    pub fn configure(l: *LayerSurface, full: *const Box, usable: *Box) void {
        const ls = l.layer_surface;
        const st = &ls.current;
        const bnd = if (st.exclusive_zone == -1) full.* else usable.*;
        var box = Box{
            .x = 0,
            .y = 0,
            .width = @intCast(@min(st.desired_width, max_client_coord)),
            .height = @intCast(@min(st.desired_height, max_client_coord)),
        };
        const ml = clientCoord(st.margin.left);
        const mr = clientCoord(st.margin.right);
        const mt = clientCoord(st.margin.top);
        const mb = clientCoord(st.margin.bottom);
        const left = st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_LEFT != 0;
        const right = st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_RIGHT != 0;
        const top_ = st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_TOP != 0;
        const bottom_ = st.anchor & c.ZWLR_LAYER_SURFACE_V1_ANCHOR_BOTTOM != 0;

        if (box.width == 0) {
            box.x = bnd.x + ml;
            box.width = bnd.width - (ml + mr);
        } else if (left and right) {
            box.x = bnd.x + @divTrunc(bnd.width, 2) - @divTrunc(box.width, 2);
        } else if (left) {
            box.x = bnd.x + ml;
        } else if (right) {
            box.x = bnd.x + bnd.width - box.width - mr;
        } else {
            box.x = bnd.x + @divTrunc(bnd.width, 2) - @divTrunc(box.width, 2);
        }

        if (box.height == 0) {
            box.y = bnd.y + mt;
            box.height = bnd.height - (mt + mb);
        } else if (top_ and bottom_) {
            box.y = bnd.y + @divTrunc(bnd.height, 2) - @divTrunc(box.height, 2);
        } else if (top_) {
            box.y = bnd.y + mt;
        } else if (bottom_) {
            box.y = bnd.y + bnd.height - box.height - mb;
        } else {
            box.y = bnd.y + @divTrunc(bnd.height, 2) - @divTrunc(box.height, 2);
        }

        // Margins wider than the output leave no room: the client gets
        // the smallest size there is, not a negative one.
        l.tree_.node_.setPosition(box.x, box.y);
        _ = c.wlr_layer_surface_v1_configure(ls, @intCast(@max(1, box.width)), @intCast(@max(1, box.height)));

        // Each zone takes part of what the panels before it left, never
        // more and never less than nothing, so `usable` stays on the
        // output however many surfaces there are.
        if (ls.surface.*.mapped and st.exclusive_zone > 0) {
            const zone = clientCoord(st.exclusive_zone);
            switch (c.wlr_layer_surface_v1_get_exclusive_edge(ls)) {
                c.WLR_EDGE_TOP => {
                    const d = std.math.clamp(zone + mt, 0, usable.height);
                    usable.y += d;
                    usable.height -= d;
                },
                c.WLR_EDGE_BOTTOM => usable.height -= std.math.clamp(zone + mb, 0, usable.height),
                c.WLR_EDGE_LEFT => {
                    const d = std.math.clamp(zone + ml, 0, usable.width);
                    usable.x += d;
                    usable.width -= d;
                },
                c.WLR_EDGE_RIGHT => usable.width -= std.math.clamp(zone + mr, 0, usable.width),
                else => return,
            }
        }
    }
};

// --- Scene and outputs -----------------------------------------------

fn envSet(name: [*:0]const u8) bool {
    const v = c.getenv(name) orelse return false;
    return std.mem.eql(u8, std.mem.span(v), "1");
}

/// The whole graph and its outputs.
pub const Scene = struct {
    tree_: Tree,
    /// Output.link, by index.
    outputs: c.struct_wl_list = undefined,
    restack_xwayland: bool = true,
    direct_scanout: bool = true,
    dmabuf: ?*c.struct_wlr_linux_dmabuf_v1 = null,
    calculate_visibility: bool = true,
    /// Counts the changes to the scene that can change what a point hits.
    changes: u64 = 0,
    /// `holdHits`: a hit test on the whole scene at the point of the last
    /// one gives its answer again while `changes` stays the same.
    hits_held: bool = false,
    last_hit: ?struct { lx: f64, ly: f64, changes: u64, node: ?*Node, sx: f64, sy: f64 } = null,

    pub fn create() ?*Scene {
        const s = gpa.create(Scene) catch return null;
        s.* = .{
            .tree_ = undefined,
            .direct_scanout = !envSet("WLR_SCENE_DISABLE_DIRECT_SCANOUT"),
            .calculate_visibility = !envSet("WLR_SCENE_DISABLE_VISIBILITY"),
        };
        s.tree_.init(null);
        c.wl_list_init(&s.outputs);
        return s;
    }

    const linear_impl = c.struct_wlr_addon_interface{ .name = "waystep_linear_xr24", .destroy = destroyLinear };

    fn destroyLinear(addon: [*c]c.struct_wlr_addon) callconv(.c) void {
        c.wlr_addon_finish(addon);
        gpa.destroy(@as(*c.struct_wlr_addon, addon));
    }

    pub fn linearXR24(s: *Scene, surf: *c.struct_wlr_surface, renderer: *c.struct_wlr_renderer) void {
        var fb: c.struct_wlr_linux_dmabuf_feedback_v1 = .{};
        if (!c.wlr_linux_dmabuf_feedback_v1_init_with_options(&fb, &.{ .main_renderer = renderer })) return;
        defer c.wlr_linux_dmabuf_feedback_v1_finish(&fb);
        // Renderer-only feedback owns a single fallback tranche. Keep every
        // other format intact and never advertise a modifier we can't import.
        const tranche: *c.struct_wlr_linux_dmabuf_feedback_v1_tranche = @ptrCast(@alignCast(fb.tranches.data));
        const formats = &tranche.formats;
        if (!c.wlr_drm_format_set_has(formats, c.DRM_FORMAT_XRGB8888, 0)) return;
        for (formats.formats[0..formats.len]) |*fmt| {
            if (fmt.format != c.DRM_FORMAT_XRGB8888) continue;
            fmt.modifiers[0] = 0;
            fmt.len = 1;
            break;
        }
        const marker = gpa.create(c.struct_wlr_addon) catch return;
        if (!c.wlr_linux_dmabuf_v1_set_surface_feedback(s.dmabuf.?, surf, &fb)) {
            gpa.destroy(marker);
            return;
        }
        c.wlr_addon_init(marker, &surf.addons, s, &linear_impl);
    }

    /// Until `releaseHits`, hit tests on the whole scene at one point share
    /// a walk of it while the scene stays the same. Hold them only while
    /// no client request can run, as within the handling of one event:
    /// a surface's input region changes without the scene knowing.
    /// Returns what `releaseHits` takes.
    pub fn holdHits(s: *Scene) bool {
        const was = s.hits_held;
        s.hits_held = true;
        return was;
    }

    pub fn releaseHits(s: *Scene, was: bool) void {
        s.hits_held = was;
        if (!was) s.last_hit = null;
    }

    /// The root tree.
    pub fn tree(s: *const Scene) *Tree {
        return @constCast(&s.tree_);
    }

    /// The scene's output for `output`, if it has one.
    pub fn output(s: *Scene, wlr_output: *c.struct_wlr_output) ?*Output {
        const a: ?*c.struct_wlr_addon = c.wlr_addon_find(&wlr_output.addons, s, &Output.addon_impl);
        const p = a orelse return null;
        const o: *Output = @alignCast(@fieldParentPtr("addon", p));
        return o;
    }

    /// Keeps the outputs' positions in the scene those of the layout.
    pub fn attachOutputLayout(s: *Scene, layout: *c.struct_wlr_output_layout) ?*OutputLayout {
        const l = gpa.create(OutputLayout) catch return null;
        l.* = .{ .layout = layout, .scene = s };
        c.wl_list_init(&l.outputs);
        wl.connect(&layout.events.destroy, OutputLayout, "layout_destroy", l, OutputLayout.onGone);
        wl.connect(&layout.events.change, OutputLayout, "layout_change", l, OutputLayout.onChange);
        wl.connect(&s.tree_.node_.events_destroy, OutputLayout, "scene_destroy", l, OutputLayout.onGone);
        return l;
    }

    fn outputIter(s: *Scene) wl.ListIter(Output, "link") {
        return wl.ListIter(Output, "link").init(&s.outputs);
    }

    /// Damages `damage`, in layout coordinates, on every output.
    fn damageOutputs(s: *Scene, damage: *const Region) void {
        if (regionEmpty(damage)) return;
        var it = s.outputIter();
        while (it.next()) |so| {
            var od: Region = undefined;
            c.pixman_region32_init(&od);
            _ = c.pixman_region32_copy(&od, damage);
            c.pixman_region32_translate(&od, -so.x, -so.y);
            scaleRegion(&od, so.wlr_output.scale, true);
            so.outputToBufferCoords(&od);
            so.damage(&od);
            c.pixman_region32_fini(&od);
        }
    }
};

pub const OutputLayout = struct {
    layout: *c.struct_wlr_output_layout,
    scene: *Scene,
    /// Entry.link
    outputs: c.struct_wl_list = undefined,
    layout_change: c.struct_wl_listener = .{},
    layout_destroy: c.struct_wl_listener = .{},
    scene_destroy: c.struct_wl_listener = .{},

    const Entry = struct {
        layout_output: *c.struct_wlr_output_layout_output,
        scene_output: *Output,
        link: c.struct_wl_list = undefined,
        layout_output_destroy: c.struct_wl_listener = .{},
        scene_output_destroy: c.struct_wl_listener = .{},

        fn destroy(e: *Entry) void {
            wl.disconnect(&e.layout_output_destroy);
            wl.disconnect(&e.scene_output_destroy);
            c.wl_list_remove(&e.link);
            gpa.destroy(e);
        }

        fn onGone(e: *Entry, _: ?*anyopaque) void {
            e.destroy();
        }
    };

    fn onGone(l: *OutputLayout, _: ?*anyopaque) void {
        var it = wl.ListIter(Entry, "link").init(&l.outputs);
        while (it.next()) |e| e.destroy();
        wl.disconnect(&l.layout_change);
        wl.disconnect(&l.layout_destroy);
        wl.disconnect(&l.scene_destroy);
        gpa.destroy(l);
    }

    fn onChange(l: *OutputLayout, _: ?*anyopaque) void {
        var it = wl.ListIter(Entry, "link").init(&l.outputs);
        while (it.next()) |e| e.scene_output.setPosition(e.layout_output.x, e.layout_output.y);
    }

    /// Ties `so`'s position to the layout output `lo`.
    pub fn addOutput(l: *OutputLayout, lo: *c.struct_wlr_output_layout_output, so: *Output) void {
        std.debug.assert(lo.output == so.wlr_output);
        var it = wl.ListIter(Entry, "link").init(&l.outputs);
        while (it.next()) |e| if (e.scene_output == so) return;
        const e = gpa.create(Entry) catch return;
        e.* = .{ .layout_output = lo, .scene_output = so };
        wl.connect(&lo.events.destroy, Entry, "layout_output_destroy", e, Entry.onGone);
        wl.connect(&so.events_destroy, Entry, "scene_output_destroy", e, Entry.onGone);
        c.wl_list_insert(&l.outputs, &e.link);
        so.setPosition(lo.x, lo.y);
    }
};

/// Recomputes which outputs show each buffer under `n`.
fn outputUpdateTree(n: *Node, scn: *Scene, ignore: ?*Output, force: ?*Output) void {
    if (n.kind_ == .tree) {
        const t = n.asTree();
        var l = t.children.next;
        while (l != &t.children) : (l = l.*.next) outputUpdateTree(linkNode(l), scn, ignore, force);
        return;
    }
    updateOutputs(n, scn, ignore, force);
}

fn frameDoneUnder(n: *Node, o: *Output, now: *const c.struct_timespec) void {
    if (!n.enabled) return;
    switch (n.kind_) {
        .buffer => if (!regionEmpty(&n.visible)) {
            if (n.asBuffer().surface_) |ss| ss.frameDone(o, now);
        },
        .tree => {
            const t = n.asTree();
            var l = t.children.next;
            while (l != &t.children) : (l = l.*.next) frameDoneUnder(linkNode(l), o, now);
        },
        .rect, .pieces => {},
    }
}

/// Where and how an output draws a frame.
const RenderData = struct {
    transform: OutputTransform,
    scale: f32,
    /// The output's box in layout coordinates.
    logical: Box,
    trans_width: c_int = 0,
    trans_height: c_int = 0,
    /// The output pixel the buffer drawn into starts at: not the corner
    /// for a region drawn on its own.
    origin_x: c_int = 0,
    origin_y: c_int = 0,
    pass: *c.struct_wlr_render_pass = undefined,
    /// The size of the buffer the pass draws into.
    buf_w: c_int = 0,
    buf_h: c_int = 0,
    /// In buffer pixels.
    damage: Region = undefined,
    /// The point the pass signals when it is done: client buffers it
    /// draws are released then. Null when the pass is done on return.
    release: ?SyncPoint = null,

    fn logicalToBuffer(rd: *const RenderData, r: *Region, round_up: bool) void {
        scaleRegion(r, rd.scale, round_up);
        c.wlr_region_transform(r, r, c.wlr_output_transform_invert(rd.transform), rd.trans_width, rd.trans_height);
        c.pixman_region32_translate(r, -rd.origin_x, -rd.origin_y);
    }

    /// Draws `sh` in the pieces of `p`, a node at (x, y) on the output,
    /// inside `clip` (buffer pixels). False when the renderer cannot.
    fn drawShadow(rd: *const RenderData, renderer: *c.struct_wlr_renderer, p: *const Pieces, sh: *const gles.Shadow, x: i32, y: i32, clip: *const Region) bool {
        if (!c.wlr_renderer_is_gles2(renderer)) return false;
        // The output's scaled pixels go to the buffer's by a rotation or
        // flip, B = A S + t; A is orthogonal, so S = A^T (B - t).
        const inv = c.wlr_output_transform_invert(rd.transform);
        var pts: [3]Box = .{ .{ .x = 0, .y = 0, .width = 0, .height = 0 }, .{ .x = 1, .y = 0, .width = 0, .height = 0 }, .{ .x = 0, .y = 1, .width = 0, .height = 0 } };
        for (&pts) |*b| c.wlr_box_transform(b, b, inv, rd.trans_width, rd.trans_height);
        const t = [2]f32{ @floatFromInt(pts[0].x - rd.origin_x), @floatFromInt(pts[0].y - rd.origin_y) };
        const ex = [2]f32{ @floatFromInt(pts[1].x - pts[0].x), @floatFromInt(pts[1].y - pts[0].y) };
        const ey = [2]f32{ @floatFromInt(pts[2].x - pts[0].x), @floatFromInt(pts[2].y - pts[0].y) };
        // Logical, from the node's corner: S / scale - (x, y).
        const m = [4]f32{ ex[0] / rd.scale, ex[1] / rd.scale, ey[0] / rd.scale, ey[1] / rd.scale };
        const off = [2]f32{
            -(m[0] * t[0] + m[1] * t[1]) - @as(f32, @floatFromInt(x)),
            -(m[2] * t[0] + m[3] * t[1]) - @as(f32, @floatFromInt(y)),
        };
        var r: Region = undefined;
        c.pixman_region32_init(&r);
        defer c.pixman_region32_fini(&r);
        for (p.list()) |piece| {
            var d = Box{ .x = x + piece.dst.x, .y = y + piece.dst.y, .width = piece.dst.width, .height = piece.dst.height };
            rd.transformBox(&d);
            _ = c.pixman_region32_union_rect(&r, &r, d.x, d.y, dim(d.width), dim(d.height));
        }
        _ = c.pixman_region32_intersect(&r, &r, clip);
        var n: c_int = 0;
        const rects = c.pixman_region32_rectangles(&r, &n);
        return gles.shadow(renderer, sh, m, off, rd.buf_w, rd.buf_h, rects[0..@intCast(n)]);
    }

    fn transformBox(rd: *const RenderData, box: *Box) void {
        const s = rd.scale;
        const x = box.x;
        const y = box.y;
        box.width = scaleLength(box.width, x, s);
        box.height = scaleLength(box.height, y, s);
        box.x = @intFromFloat(@round(@as(f32, @floatFromInt(x)) * s));
        box.y = @intFromFloat(@round(@as(f32, @floatFromInt(y)) * s));
        c.wlr_box_transform(box, box, c.wlr_output_transform_invert(rd.transform), rd.trans_width, rd.trans_height);
        box.x -= rd.origin_x;
        box.y -= rd.origin_y;
    }

    // Clients round the buffer size once. We round both edges so adjacent
    // surfaces meet, which can give us one more or one fewer pixel. Only
    // correct full, native-resolution viewports, never crops or zooms.
    fn roundingMismatch(rd: *const RenderData, b: *const Buffer, dst: Box) bool {
        const ss = b.surface_ orelse return false;
        if (!isFractional(rd.scale) or !ss.surface.current.viewport.has_dst or
            b.src_box.width != @as(f64, @floatFromInt(b.buffer_width)) or
            b.src_box.height != @as(f64, @floatFromInt(b.buffer_height))) return false;

        var w = b.buffer_width;
        var h = b.buffer_height;
        c.wlr_output_transform_coords(b.transform_, &w, &h);
        var dw = dst.width;
        var dh = dst.height;
        c.wlr_output_transform_coords(rd.transform, &dw, &dh);
        if (dw == w and dh == h) return false;
        return dw > 0 and dh > 0 and @abs(dw - w) <= 1 and @abs(dh - h) <= 1 and
            @abs(@as(f64, @floatFromInt(b.dst_width)) * rd.scale - @as(f64, @floatFromInt(w))) < 1 and
            @abs(@as(f64, @floatFromInt(b.dst_height)) * rd.scale - @as(f64, @floatFromInt(h))) < 1;
    }

    fn drawAligned(rd: *const RenderData, b: *const Buffer, opts: *c.struct_wlr_render_texture_options) void {
        const dst = opts.dst_box;
        var w = b.buffer_width;
        var h = b.buffer_height;
        c.wlr_output_transform_coords(b.transform_, &w, &h);
        var dw = dst.width;
        var dh = dst.height;
        c.wlr_output_transform_coords(rd.transform, &dw, &dh);

        // Keep the outer border. Repeat the last pixel or skip the one
        // just inside it rather than filtering every pixel in the window.
        const right = dw - @as(i32, @intFromBool(dw != w));
        const bottom = dh - @as(i32, @intFromBool(dh != h));
        for ([_]i32{ 0, bottom }, [_]i32{ bottom, dh - bottom }) |y, height| {
            if (height == 0) continue;
            for ([_]i32{ 0, right }, [_]i32{ right, dw - right }) |x, width| {
                if (width == 0) continue;
                var piece = Box{ .x = x, .y = y, .width = width, .height = height };
                var src = piece;
                if (x == right) src.x = w - 1;
                if (y == bottom) src.y = h - 1;
                c.wlr_box_transform(&src, &src, c.wlr_output_transform_invert(b.transform_), w, h);
                c.wlr_box_transform(&piece, &piece, c.wlr_output_transform_invert(rd.transform), dw, dh);
                piece.x += dst.x;
                piece.y += dst.y;
                opts.src_box = .{ .x = @floatFromInt(src.x), .y = @floatFromInt(src.y), .width = @floatFromInt(src.width), .height = @floatFromInt(src.height) };
                opts.dst_box = piece;
                c.wlr_render_pass_add_texture(rd.pass, opts);
            }
        }
    }
};

fn scaleLength(length: c_int, offset: c_int, scale: f32) c_int {
    return @intFromFloat(@round(@as(f32, @floatFromInt(offset + length)) * scale) - @round(@as(f32, @floatFromInt(offset)) * scale));
}

/// Whether a buffer's colours can go to the output unconverted.
fn scanoutColorAllowed(img: ?*const c.struct_wlr_output_image_description, b: *const Buffer) bool {
    if (b.transfer_function == 0 and b.primaries == 0) return img == null;
    if (img) |d| return d.transfer_function == b.transfer_function and d.primaries == b.primaries;
    return b.transfer_function == c.WLR_COLOR_TRANSFER_FUNCTION_GAMMA22 and b.primaries == c.WLR_COLOR_NAMED_PRIMARIES_SRGB;
}

/// The scene as one wlr_output shows it.
pub const Output = struct {
    wlr_output: *c.struct_wlr_output,
    scene: *Scene,
    addon: c.struct_wlr_addon = undefined,
    /// In Scene.outputs.
    link: c.struct_wl_list = undefined,
    /// The lowest not taken by another output; buffers keep their outputs
    /// as bits by index.
    index: u6 = 0,
    x: i32 = 0,
    y: i32 = 0,
    damage_ring: c.struct_wlr_damage_ring = undefined,
    /// Damage not yet committed, in buffer pixels.
    pending_commit_damage: Region = undefined,
    in_timeline: ?*c.struct_wlr_drm_syncobj_timeline = null,
    out_timeline: ?*c.struct_wlr_drm_syncobj_timeline = null,
    in_point: u64 = 0,
    out_point: u64 = 0,
    candidate: ?*SceneSurface = null,
    feedback_frames: u8 = 0,
    feedback: enum { unavailable, default, linear, scanout, failed } = .unavailable,
    pending: Frame = .{},
    last: Frame = .{},
    commits: u64 = 0,
    direct: u64 = 0,
    last_present_ns: i64 = 0,
    intervals: [120]u32 = undefined,
    interval_count: usize = 0,
    interval_index: usize = 0,
    render_list: std.ArrayList(Entry) = .empty,
    events_destroy: c.struct_wl_signal = undefined,
    output_commit: c.struct_wl_listener = .{},
    output_present: c.struct_wl_listener = .{},
    output_damage: c.struct_wl_listener = .{},
    output_needs_frame: c.struct_wl_listener = .{},

    /// A rect or buffer to draw, at (x, y) in layout coordinates.
    const Entry = struct { node: *Node, x: i32, y: i32 };

    const Scanout = enum {
        no_frame,
        disabled,
        empty,
        multiple,
        non_buffer,
        modeset,
        locked,
        no_buffer,
        transform,
        colour,
        copy_failed,
        rejected,
        direct,
    };

    const Frame = struct {
        reason: Scanout = .no_frame,
        entries: usize = 0,
        width: i32 = 0,
        height: i32 = 0,
        format: u32 = 0,
        modifier: u64 = 0,
        explicit_sync: bool = false,
    };

    fn clearFeedback(o: *Output) void {
        if (o.feedback == .scanout) {
            _ = c.wlr_linux_dmabuf_v1_set_surface_feedback(o.scene.dmabuf.?, o.candidate.?.surface, null);
        }
        o.candidate = null;
        o.feedback_frames = 0;
        if (o.feedback != .unavailable) o.feedback = .default;
    }

    // As in wlroots, wait 30 frames in either direction so a brief overlay
    // doesn't make the client rebuild its swapchain. A failed plane test is
    // exactly when the client may need a different format or modifier.
    fn updateFeedback(o: *Output, target: ?*SceneSurface) void {
        if (o.feedback == .unavailable) return;
        if (target == null) {
            if (o.candidate == null) return;
            o.feedback_frames -= 1;
            if (o.feedback_frames == 0) o.clearFeedback();
            return;
        }
        if (o.candidate != target) {
            o.clearFeedback();
            o.candidate = target;
            // Keep the initial allocation policy through fullscreen transitions.
            if (c.wlr_addon_find(&target.?.surface.addons, o.scene, &Scene.linear_impl) != null) o.feedback = .linear;
        }
        const threshold = 30;
        if (o.feedback_frames == threshold) return;
        o.feedback_frames += 1;
        if (o.feedback_frames < threshold or o.feedback == .scanout or o.feedback == .linear) return;

        var fb: c.struct_wlr_linux_dmabuf_feedback_v1 = .{};
        o.feedback = .failed;
        if (!c.wlr_linux_dmabuf_feedback_v1_init_with_options(&fb, &.{
            .main_renderer = o.wlr_output.renderer,
            .scanout_primary_output = o.wlr_output,
        })) return;
        defer c.wlr_linux_dmabuf_feedback_v1_finish(&fb);
        // A secondary GPU may only provide the renderer's fallback tranche.
        if (fb.tranches.size <= @sizeOf(c.struct_wlr_linux_dmabuf_feedback_v1_tranche)) return;
        if (c.wlr_linux_dmabuf_v1_set_surface_feedback(o.scene.dmabuf.?, target.?.surface, &fb)) o.feedback = .scanout;
    }

    const addon_impl = c.struct_wlr_addon_interface{ .name = "waystep_scene_output", .destroy = onAddonDestroy };

    fn onAddonDestroy(a: [*c]c.struct_wlr_addon) callconv(.c) void {
        const o: *Output = @alignCast(@fieldParentPtr("addon", @as(*c.struct_wlr_addon, @ptrCast(a))));
        o.destroy();
    }

    pub fn create(s: *Scene, wlr_output: *c.struct_wlr_output) ?*Output {
        const o = gpa.create(Output) catch return null;
        o.* = .{ .wlr_output = wlr_output, .scene = s };

        var prev_index: i32 = -1;
        var prev_link: *c.struct_wl_list = &s.outputs;
        var it = s.outputIter();
        while (it.next()) |cur| {
            if (prev_index + 1 != cur.index) break;
            prev_index = cur.index;
            prev_link = &cur.link;
        }

        const drm_fd = c.wlr_backend_get_drm_fd(wlr_output.backend);
        if (drm_fd >= 0 and s.dmabuf != null) o.feedback = .default;
        const renderer: ?*c.struct_wlr_renderer = wlr_output.renderer;
        if (drm_fd >= 0 and wlr_output.backend.*.features.timeline and renderer != null and renderer.?.features.timeline) {
            o.in_timeline = c.wlr_drm_syncobj_timeline_create(drm_fd);
            o.out_timeline = c.wlr_drm_syncobj_timeline_create(drm_fd);
            if (o.in_timeline == null or o.out_timeline == null) {
                if (o.in_timeline) |t| c.wlr_drm_syncobj_timeline_unref(t);
                if (o.out_timeline) |t| c.wlr_drm_syncobj_timeline_unref(t);
                gpa.destroy(o);
                return null;
            }
        }

        std.debug.assert(prev_index + 1 < 64);
        o.index = @intCast(prev_index + 1);
        c.wlr_addon_init(&o.addon, &wlr_output.addons, s, &addon_impl);
        c.wlr_damage_ring_init(&o.damage_ring);
        c.pixman_region32_init(&o.pending_commit_damage);
        c.wl_list_insert(prev_link, &o.link);
        c.wl_signal_init(&o.events_destroy);
        wl.connect(&wlr_output.events.commit, Output, "output_commit", o, onCommit);
        wl.connect(&wlr_output.events.present, Output, "output_present", o, onPresent);
        wl.connect(&wlr_output.events.damage, Output, "output_damage", o, onDamage);
        wl.connect(&wlr_output.events.needs_frame, Output, "output_needs_frame", o, onNeedsFrame);
        o.updateGeometry(false);
        return o;
    }

    fn destroy(o: *Output) void {
        c.wl_signal_emit_mutable(&o.events_destroy, null);
        outputUpdateTree(&o.scene.tree_.node_, o.scene, o, null);
        c.wlr_addon_finish(&o.addon);
        c.wlr_damage_ring_finish(&o.damage_ring);
        c.pixman_region32_fini(&o.pending_commit_damage);
        c.wl_list_remove(&o.link);
        wl.disconnect(&o.output_commit);
        wl.disconnect(&o.output_present);
        wl.disconnect(&o.output_damage);
        wl.disconnect(&o.output_needs_frame);
        for ([_]?*c.struct_wlr_drm_syncobj_timeline{ o.in_timeline, o.out_timeline }) |tl| if (tl) |t| {
            _ = c.wlr_drm_syncobj_timeline_signal(t, std.math.maxInt(u64));
            c.wlr_drm_syncobj_timeline_unref(t);
        };
        o.render_list.deinit(gpa);
        gpa.destroy(o);
    }

    /// The output's top left in layout coordinates.
    pub fn pos(o: *const Output) Point {
        return .{ .x = o.x, .y = o.y };
    }

    fn setPosition(o: *Output, lx: i32, ly: i32) void {
        if (o.x == lx and o.y == ly) return;
        o.x = lx;
        o.y = ly;
        o.updateGeometry(false);
    }

    /// The output's box in layout coordinates.
    fn effectiveBox(o: *const Output) Box {
        var b = Box{ .x = o.x, .y = o.y, .width = 0, .height = 0 };
        c.wlr_output_effective_resolution(o.wlr_output, &b.width, &b.height);
        return b;
    }

    fn updateGeometry(o: *Output, force: bool) void {
        o.damageAll();
        outputUpdateTree(&o.scene.tree_.node_, o.scene, null, if (force) o else null);
    }

    fn outputToBufferCoords(o: *const Output, r: *Region) void {
        var w: c_int = 0;
        var h: c_int = 0;
        c.wlr_output_transformed_resolution(o.wlr_output, &w, &h);
        c.wlr_region_transform(r, r, c.wlr_output_transform_invert(o.wlr_output.transform), w, h);
    }

    /// Damages `region`, in buffer pixels, and asks for a frame.
    fn damage(o: *Output, region: *const Region) void {
        var clipped: Region = undefined;
        c.pixman_region32_init(&clipped);
        defer c.pixman_region32_fini(&clipped);
        _ = c.pixman_region32_intersect_rect(&clipped, region, 0, 0, dim(o.wlr_output.width), dim(o.wlr_output.height));
        if (regionEmpty(&clipped)) return;
        c.wlr_output_schedule_frame(o.wlr_output);
        c.wlr_damage_ring_add(&o.damage_ring, &clipped);
        _ = c.pixman_region32_union(&o.pending_commit_damage, &o.pending_commit_damage, &clipped);
    }

    fn damageAll(o: *Output) void {
        var r: Region = undefined;
        c.pixman_region32_init_rect(&r, 0, 0, dim(o.wlr_output.width), dim(o.wlr_output.height));
        o.damage(&r);
        c.pixman_region32_fini(&r);
    }

    fn onPresent(o: *Output, data: ?*anyopaque) void {
        const ev: *const c.struct_wlr_output_event_present = @ptrCast(@alignCast(data.?));
        if (!ev.presented) return;
        const now = ev.when.tv_sec * std.time.ns_per_s + ev.when.tv_nsec;
        const delta = now - o.last_present_ns;
        if (delta <= 0) return;
        o.last_present_ns = now;
        if (delta >= std.time.ns_per_s) {
            o.interval_count = 0;
            o.interval_index = 0;
            return;
        }
        o.intervals[o.interval_index] = @intCast(delta);
        o.interval_index = (o.interval_index + 1) % o.intervals.len;
        o.interval_count = @min(o.interval_count + 1, o.intervals.len);
    }

    fn onCommit(o: *Output, data: ?*anyopaque) void {
        const event: *c.struct_wlr_output_event_commit = @ptrCast(@alignCast(data.?));
        const state: *const c.struct_wlr_output_state = event.state;
        // Damage committed with a buffer reached the backend.
        if (state.committed & c.WLR_OUTPUT_STATE_BUFFER != 0) {
            const direct = o.pending.reason == .direct;
            if ((o.last.reason == .direct) != direct)
                c._wlr_log(c.WLR_DEBUG, if (direct) "Direct scan-out enabled" else "Direct scan-out disabled");
            o.last = o.pending;
            o.pending = .{};
            o.commits += 1;
            if (direct) o.direct += 1;
            if (state.committed & c.WLR_OUTPUT_STATE_DAMAGE != 0) {
                _ = c.pixman_region32_subtract(&o.pending_commit_damage, &o.pending_commit_damage, &state.damage);
            } else {
                c.pixman_region32_fini(&o.pending_commit_damage);
                c.pixman_region32_init(&o.pending_commit_damage);
            }
        }
        const force = state.committed & (c.WLR_OUTPUT_STATE_TRANSFORM | c.WLR_OUTPUT_STATE_SCALE | c.WLR_OUTPUT_STATE_SUBPIXEL) != 0;
        if (force or state.committed & (c.WLR_OUTPUT_STATE_MODE | c.WLR_OUTPUT_STATE_ENABLED) != 0) o.updateGeometry(force);
    }

    fn onDamage(o: *Output, data: ?*anyopaque) void {
        const event: *c.struct_wlr_output_event_damage = @ptrCast(@alignCast(data.?));
        var w: c_int = 0;
        var h: c_int = 0;
        c.wlr_output_transformed_resolution(o.wlr_output, &w, &h);
        var r: Region = undefined;
        c.pixman_region32_init(&r);
        defer c.pixman_region32_fini(&r);
        _ = c.pixman_region32_copy(&r, event.damage);
        c.wlr_region_transform(&r, &r, c.wlr_output_transform_invert(o.wlr_output.transform), w, h);
        o.damage(&r);
    }

    fn onNeedsFrame(o: *Output, _: ?*anyopaque) void {
        c.wlr_output_schedule_frame(o.wlr_output);
    }

    fn needsFrame(o: *const Output) bool {
        return o.wlr_output.needs_frame or !regionEmpty(&o.pending_commit_damage);
    }

    pub const CommitOptions = struct {
        /// Turns adaptive sync on or off with this frame.
        adaptive_sync: ?bool = null,
        /// Shows the frame without waiting for the display's refresh.
        tearing: bool = false,
    };

    /// Renders a frame if anything changed, or adaptive sync is to
    /// change, and commits it. A tearing flip or an adaptive sync change
    /// the display refuses is left out of the commit.
    pub fn commit(o: *Output, opts: CommitOptions) bool {
        if (!o.needsFrame() and opts.adaptive_sync == null) return true;
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        if (!o.buildState(&state)) return false;
        if (opts.adaptive_sync) |on| c.wlr_output_state_set_adaptive_sync_enabled(&state, on);
        state.tearing_page_flip = opts.tearing;
        // Tearing goes first: the display may refuse it for one frame,
        // as when the cursor plane changes too.
        if ((opts.tearing or opts.adaptive_sync != null) and !c.wlr_output_test_state(o.wlr_output, &state)) {
            state.tearing_page_flip = false;
            if (!opts.tearing or !c.wlr_output_test_state(o.wlr_output, &state))
                state.committed &= ~@as(@TypeOf(state.committed), c.WLR_OUTPUT_STATE_ADAPTIVE_SYNC_ENABLED);
        }
        return c.wlr_output_commit_state(o.wlr_output, &state);
    }

    /// Adds the rects and buffers to draw, top to bottom.
    const ListBuilder = struct {
        o: *Output,
        box: c.pixman_box32_t,
        calculate_visibility: bool,
        fractional: bool,

        fn visit(d: *@This(), n: *Node, lx: i32, ly: i32) bool {
            switch (n.kind_) {
                .tree => return false,
                .rect => if (n.asRect().color_[3] == 0) return false,
                .buffer => {
                    const b = n.asBuffer();
                    if (b.buffer_ == null and b.texture_ == null and b.image_ == null) return false;
                },
                .pieces => if (n.asPieces().image_ == null) return false,
            }
            // The output starts black, so black opaque rects need no
            // drawing; with a fractional scale only the bottom one, which
            // keeps damage expansion simple.
            if (d.calculate_visibility and (!d.fractional or d.o.render_list.items.len == 0)) {
                switch (n.kind_) {
                    .rect => if (std.mem.eql(f32, &n.asRect().color_, &.{ 0, 0, 0, 1 })) return false,
                    .buffer => {
                        const b = n.asBuffer();
                        const px = b.single_pixel_color;
                        if (b.is_single_pixel and px[0] == 0 and px[1] == 0 and px[2] == 0 and px[3] == std.math.maxInt(u32) and b.opacity_ == 1) return false;
                    },
                    .tree, .pieces => {},
                }
            }
            if (c.pixman_region32_contains_rectangle(&n.visible, &d.box) == c.PIXMAN_REGION_OUT) return false;
            d.o.render_list.append(gpa, .{ .node = n, .x = lx, .y = ly }) catch {};
            return false;
        }
    };

    fn buildRenderList(o: *Output, box: *const Box, fractional: bool) []const Entry {
        o.render_list.clearRetainingCapacity();
        var builder = ListBuilder{
            .o = o,
            .box = .{ .x1 = box.x, .y1 = box.y, .x2 = box.x +| box.width, .y2 = box.y +| box.height },
            .calculate_visibility = o.scene.calculate_visibility,
            .fractional = fractional,
        };
        _ = nodesInBox(&o.scene.tree_.node_, box, &builder);
        return o.render_list.items;
    }

    /// Renders a frame into `state` without committing it.
    pub fn buildState(o: *Output, state: *c.struct_wlr_output_state) bool {
        // Nothing to draw for an output being disabled.
        if (state.committed & c.WLR_OUTPUT_STATE_ENABLED != 0 and !state.enabled) return true;
        const output = o.wlr_output;
        const scn = o.scene;

        var rd = RenderData{
            .transform = output.transform,
            .scale = output.scale,
            .logical = .{ .x = o.x, .y = o.y, .width = 0, .height = 0 },
        };
        var res_w: c_int = output.width;
        var res_h: c_int = output.height;
        if (state.committed & c.WLR_OUTPUT_STATE_MODE != 0) {
            if (state.mode_type == c.WLR_OUTPUT_STATE_MODE_FIXED) {
                res_w = state.mode.*.width;
                res_h = state.mode.*.height;
            } else {
                res_w = state.custom_mode.width;
                res_h = state.custom_mode.height;
            }
        }
        if (state.committed & c.WLR_OUTPUT_STATE_TRANSFORM != 0) {
            if (rd.transform != state.transform) o.damageAll();
            rd.transform = state.transform;
        }
        if (state.committed & c.WLR_OUTPUT_STATE_SCALE != 0) {
            if (rd.scale != state.scale) o.damageAll();
            rd.scale = state.scale;
        }
        rd.trans_width = res_w;
        rd.trans_height = res_h;
        c.wlr_output_transform_coords(rd.transform, &rd.trans_width, &rd.trans_height);
        rd.logical.width = @intFromFloat(@as(f32, @floatFromInt(rd.trans_width)) / rd.scale);
        rd.logical.height = @intFromFloat(@as(f32, @floatFromInt(rd.trans_height)) / rd.scale);

        const fractional = isFractional(rd.scale);
        const list = o.buildRenderList(&rd.logical, fractional);

        c.wlr_output_state_set_damage(state, &o.pending_commit_damage);

        // A lone buffer can go to the display as it is.
        o.pending = .{ .entries = list.len };
        o.pending.reason = if (!scn.direct_scanout) .disabled else switch (list.len) {
            0 => .empty,
            1 => o.tryScanout(&list[0], state, &rd),
            else => .multiple,
        };
        if (o.pending.reason == .direct or o.pending.reason == .rejected) {
            const b = list[0].node.asBuffer();
            o.updateFeedback(if (b.primary_output == o) b.surface_ else null);
        } else {
            o.updateFeedback(null);
        }
        if (o.pending.reason == .direct) return true;

        if (!c.wlr_output_configure_primary_swapchain(output, state, &output.swapchain)) return false;
        const buffer: *c.struct_wlr_buffer = c.wlr_swapchain_acquire(output.swapchain) orelse return false;
        std.debug.assert(buffer.width == res_w and buffer.height == res_h);

        o.in_point += 1;
        var pass_opts = std.mem.zeroes(c.struct_wlr_buffer_pass_options);
        pass_opts.signal_timeline = o.in_timeline;
        pass_opts.signal_point = o.in_point;
        if (o.in_timeline) |t| rd.release = .{ .timeline = t, .point = o.in_point };
        const pass: *c.struct_wlr_render_pass = c.wlr_renderer_begin_buffer_pass(output.renderer, buffer, &pass_opts) orelse {
            c.wlr_buffer_unlock(buffer);
            return false;
        };
        rd.pass = pass;
        rd.buf_w = buffer.width;
        rd.buf_h = buffer.height;

        c.pixman_region32_init(&rd.damage);
        defer c.pixman_region32_fini(&rd.damage);
        c.wlr_damage_ring_rotate_buffer(&o.damage_ring, buffer, &rd.damage);

        // Black under the damage, except where opaque nodes cover it.
        var background: Region = undefined;
        c.pixman_region32_init(&background);
        _ = c.pixman_region32_copy(&background, &rd.damage);
        if (scn.calculate_visibility) {
            var i = list.len;
            while (i > 0 and !regionEmpty(&background)) {
                i -= 1;
                const e = list[i];
                // Only the visible part: a black rect left out of the list
                // still needs its background.
                var op: Region = undefined;
                c.pixman_region32_init(&op);
                e.node.opaqueAt(e.x, e.y, &op);
                _ = c.pixman_region32_intersect(&op, &op, &e.node.visible);
                c.pixman_region32_translate(&op, -o.x, -o.y);
                rd.logicalToBuffer(&op, false);
                _ = c.pixman_region32_subtract(&background, &background, &op);
                c.pixman_region32_fini(&op);
            }
            if (fractional) {
                c.wlr_region_expand(&background, &background, 1);
                _ = c.pixman_region32_intersect(&background, &background, &rd.damage);
            }
        }
        var bg = std.mem.zeroes(c.struct_wlr_render_rect_options);
        bg.box = .{ .x = 0, .y = 0, .width = buffer.width, .height = buffer.height };
        bg.color = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
        bg.clip = &background;
        c.wlr_render_pass_add_rect(pass, &bg);
        c.pixman_region32_fini(&background);

        var i = list.len;
        while (i > 0) {
            i -= 1;
            o.renderEntry(&list[i], &rd);
        }

        c.wlr_output_add_software_cursors_to_render_pass(output, pass, &rd.damage);

        if (!c.wlr_render_pass_submit(pass)) {
            c.wlr_buffer_unlock(buffer);
            // The buffer's contents are undefined now.
            c.wlr_damage_ring_add_whole(&o.damage_ring);
            return false;
        }

        c.wlr_output_state_set_buffer(state, buffer);
        c.wlr_buffer_unlock(buffer);

        if (o.in_timeline) |in_tl| {
            c.wlr_output_state_set_wait_timeline(state, in_tl, o.in_point);
            o.out_point += 1;
            c.wlr_output_state_set_signal_timeline(state, o.out_timeline, o.out_point);
        }
        return true;
    }

    /// Draws what the output shows from its pixel (x, y), without its
    /// transform, into `buffer`, pixel for pixel as the output draws it.
    /// The output's own frames and damage are left alone.
    pub fn renderRegion(o: *Output, x: c_int, y: c_int, buffer: *c.struct_wlr_buffer) bool {
        const output = o.wlr_output;
        var rd = RenderData{
            .transform = c.WL_OUTPUT_TRANSFORM_NORMAL,
            .scale = output.scale,
            .logical = .{ .x = o.x, .y = o.y, .width = 0, .height = 0 },
            .trans_width = output.width,
            .trans_height = output.height,
            .origin_x = x,
            .origin_y = y,
        };
        c.wlr_output_transform_coords(output.transform, &rd.trans_width, &rd.trans_height);
        // The layout area the pixels cover.
        const s: f64 = output.scale;
        const lx0: c_int = @intFromFloat(@floor(@as(f64, @floatFromInt(x)) / s));
        const ly0: c_int = @intFromFloat(@floor(@as(f64, @floatFromInt(y)) / s));
        const lx1: c_int = @intFromFloat(@ceil(@as(f64, @floatFromInt(x + buffer.width)) / s));
        const ly1: c_int = @intFromFloat(@ceil(@as(f64, @floatFromInt(y + buffer.height)) / s));
        const box = Box{ .x = o.x + lx0, .y = o.y + ly0, .width = lx1 - lx0, .height = ly1 - ly0 };

        const list = o.buildRenderList(&box, isFractional(rd.scale));

        const pass: *c.struct_wlr_render_pass = c.wlr_renderer_begin_buffer_pass(output.renderer, buffer, null) orelse return false;
        rd.pass = pass;
        rd.buf_w = buffer.width;
        rd.buf_h = buffer.height;
        c.pixman_region32_init_rect(&rd.damage, 0, 0, dim(buffer.width), dim(buffer.height));
        defer c.pixman_region32_fini(&rd.damage);
        var bg = std.mem.zeroes(c.struct_wlr_render_rect_options);
        bg.box = .{ .x = 0, .y = 0, .width = buffer.width, .height = buffer.height };
        bg.color = .{ .r = 0, .g = 0, .b = 0, .a = 1 };
        bg.blend_mode = c.WLR_RENDER_BLEND_MODE_NONE;
        c.wlr_render_pass_add_rect(pass, &bg);
        var i = list.len;
        while (i > 0) {
            i -= 1;
            o.renderEntry(&list[i], &rd);
        }
        return c.wlr_render_pass_submit(pass);
    }

    fn tryScanout(o: *Output, e: *const Entry, state: *c.struct_wlr_output_state, rd: *const RenderData) Scanout {
        if (e.node.kind_ != .buffer) return .non_buffer;
        // Legacy DRM breaks on a modeset with a scanout buffer.
        if (state.committed & (c.WLR_OUTPUT_STATE_MODE | c.WLR_OUTPUT_STATE_ENABLED | c.WLR_OUTPUT_STATE_RENDER_FORMAT) != 0) return .modeset;
        if (!c.wlr_output_is_direct_scanout_allowed(o.wlr_output)) return .locked;

        const b = e.node.asBuffer();
        const buf = b.buffer_ orelse return .no_buffer;
        var dw: c_int = buf.width;
        var dh: c_int = buf.height;
        c.wlr_output_transform_coords(b.transform_, &dw, &dh);
        const default_box = FBox{ .x = 0, .y = 0, .width = @floatFromInt(dw), .height = @floatFromInt(dh) };
        if (b.transform_ != rd.transform) return .transform;

        const img: ?*const c.struct_wlr_output_image_description = if (state.committed & c.WLR_OUTPUT_STATE_IMAGE_DESCRIPTION != 0) state.image_description else o.wlr_output.image_description;
        if (!scanoutColorAllowed(img, b)) return .colour;

        var pending: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&pending);
        defer c.wlr_output_state_finish(&pending);
        if (!c.wlr_output_state_copy(&pending, state)) return .copy_failed;

        if (!c.wlr_fbox_empty(&b.src_box) and !c.wlr_fbox_equal(&b.src_box, &default_box)) pending.buffer_src_box = b.src_box;
        const s = e.node.size();
        pending.buffer_dst_box = .{ .x = e.x - o.x, .y = e.y - o.y, .width = s.w, .height = s.h };
        rd.transformBox(&pending.buffer_dst_box);
        if (rd.roundingMismatch(b, pending.buffer_dst_box)) return .transform;

        var out_buf: *c.struct_wlr_buffer = buf;
        const cb: ?*c.struct_wlr_client_buffer = c.wlr_client_buffer_get(buf);
        if (cb) |client| {
            const src: ?*c.struct_wlr_buffer = client.source;
            if (src) |sb| if (sb.n_locks > 0) {
                out_buf = sb;
            };
        }
        o.pending.width = out_buf.width;
        o.pending.height = out_buf.height;
        o.pending.explicit_sync = b.wait != null;
        var attrs: c.struct_wlr_dmabuf_attributes = undefined;
        if (c.wlr_buffer_get_dmabuf(out_buf, &attrs)) {
            o.pending.format = attrs.format;
            o.pending.modifier = attrs.modifier;
        }
        c.wlr_output_state_set_buffer(&pending, out_buf);
        if (b.wait) |w| c.wlr_output_state_set_wait_timeline(&pending, w.timeline, w.point);
        if (o.out_timeline) |t| {
            o.out_point += 1;
            c.wlr_output_state_set_signal_timeline(&pending, t, o.out_point);
        }
        if (!c.wlr_output_test_state(o.wlr_output, &pending)) return .rejected;

        if (!c.wlr_output_state_copy(state, &pending)) return .copy_failed;
        // Released at the point the commit signals, as in wlr_scene.
        const release: ?SyncPoint = if (o.out_timeline) |t| .{ .timeline = t, .point = o.out_point } else null;
        if (b.surface_) |ss| ss.sampled(o, true, release);
        return .direct;
    }

    fn renderEntry(o: *Output, e: *const Entry, rd: *RenderData) void {
        const n = e.node;
        var region: Region = undefined;
        c.pixman_region32_init(&region);
        defer c.pixman_region32_fini(&region);
        _ = c.pixman_region32_copy(&region, &n.visible);
        c.pixman_region32_translate(&region, -rd.logical.x, -rd.logical.y);
        rd.logicalToBuffer(&region, true);
        _ = c.pixman_region32_intersect(&region, &region, &rd.damage);
        if (regionEmpty(&region)) return;

        const x = e.x - rd.logical.x;
        const y = e.y - rd.logical.y;
        const s = n.size();
        var dst = Box{ .x = x, .y = y, .width = s.w, .height = s.h };
        rd.transformBox(&dst);

        switch (n.kind_) {
            .tree => unreachable,
            .rect => {
                const r = n.asRect();
                var opts = std.mem.zeroes(c.struct_wlr_render_rect_options);
                opts.box = dst;
                opts.color = .{ .r = r.color_[0], .g = r.color_[1], .b = r.color_[2], .a = r.color_[3] };
                opts.clip = &region;
                c.wlr_render_pass_add_rect(rd.pass, &opts);
            },
            .buffer => {
                const b = n.asBuffer();
                if (b.is_single_pixel) {
                    // Cheaper drawn as a rect.
                    const max: f32 = @floatFromInt(std.math.maxInt(u32));
                    const px = b.single_pixel_color;
                    var opts = std.mem.zeroes(c.struct_wlr_render_rect_options);
                    opts.box = dst;
                    opts.color = .{
                        .r = @as(f32, @floatFromInt(px[0])) / max,
                        .g = @as(f32, @floatFromInt(px[1])) / max,
                        .b = @as(f32, @floatFromInt(px[2])) / max,
                        .a = @as(f32, @floatFromInt(px[3])) / max * b.opacity_,
                    };
                    opts.clip = &region;
                    c.wlr_render_pass_add_rect(rd.pass, &opts);
                    return;
                }
                const tex = b.getTexture(o.wlr_output.renderer) orelse {
                    o.damage(&region);
                    return;
                };
                var primaries = std.mem.zeroes(c.struct_wlr_color_primaries);
                if (b.primaries != 0) c.wlr_color_primaries_from_named(&primaries, b.primaries);
                // Every transfer function WayStep's buffers use has sRGB's
                // default luminances, so wlr_scene's multiplier is 1.
                const luminance: f32 = 1;
                var opts = std.mem.zeroes(c.struct_wlr_render_texture_options);
                opts.texture = tex;
                opts.src_box = b.src_box;
                opts.dst_box = dst;
                opts.transform = c.wlr_output_transform_compose(c.wlr_output_transform_invert(b.transform_), rd.transform);
                opts.clip = &region;
                opts.alpha = &b.opacity_;
                opts.filter_mode = b.filter_mode;
                opts.blend_mode = c.WLR_RENDER_BLEND_MODE_PREMULTIPLIED;
                if (o.scene.calculate_visibility) {
                    var transparent: Region = undefined;
                    c.pixman_region32_init(&transparent);
                    defer c.pixman_region32_fini(&transparent);
                    n.opaqueAt(x, y, &transparent);
                    rd.logicalToBuffer(&transparent, false);
                    _ = c.pixman_region32_subtract(&transparent, &region, &transparent);
                    if (regionEmpty(&transparent)) opts.blend_mode = c.WLR_RENDER_BLEND_MODE_NONE;
                }
                opts.transfer_function = b.transfer_function;
                opts.primaries = if (b.primaries != 0) &primaries else null;
                opts.luminance_multiplier = &luminance;
                if (b.wait) |w| {
                    opts.wait_timeline = w.timeline;
                    opts.wait_point = w.point;
                }
                if (rd.roundingMismatch(b, dst))
                    rd.drawAligned(b, &opts)
                else
                    c.wlr_render_pass_add_texture(rd.pass, &opts);
                if (b.surface_) |ss| ss.sampled(o, false, rd.release);
            },
            .pieces => {
                const p = n.asPieces();
                if (p.shader) |*sh| if (rd.drawShadow(o.wlr_output.renderer, p, sh, x, y, &region)) return;
                const tex = p.image_.?.texture(o.wlr_output.renderer) orelse {
                    o.damage(&region);
                    return;
                };
                // Drawn as a buffer node would draw each piece: never
                // opaque, so blended.
                const alpha: f32 = 1;
                const luminance: f32 = 1;
                for (p.list()) |piece| {
                    var d = Box{ .x = x + piece.dst.x, .y = y + piece.dst.y, .width = piece.dst.width, .height = piece.dst.height };
                    rd.transformBox(&d);
                    var opts = std.mem.zeroes(c.struct_wlr_render_texture_options);
                    opts.texture = tex;
                    opts.src_box = piece.src;
                    opts.dst_box = d;
                    opts.transform = c.wlr_output_transform_compose(c.WL_OUTPUT_TRANSFORM_NORMAL, rd.transform);
                    opts.clip = &region;
                    opts.alpha = &alpha;
                    opts.filter_mode = c.WLR_SCALE_FILTER_BILINEAR;
                    opts.blend_mode = c.WLR_RENDER_BLEND_MODE_PREMULTIPLIED;
                    opts.luminance_multiplier = &luminance;
                    c.wlr_render_pass_add_texture(rd.pass, &opts);
                }
            },
        }
    }

    /// Sends frame done to every surface shown on the output.
    pub fn sendFrameDone(o: *Output, now: *c.struct_timespec) void {
        frameDoneUnder(&o.scene.tree_.node_, o, now);
    }

    /// Makes the next frame render all of the output.
    pub fn damageWhole(o: *Output) void {
        c.wlr_damage_ring_add_whole(&o.damage_ring);
    }

    /// Makes the next frame render `box`, in the output's buffer pixels.
    pub fn damageBox(o: *Output, box: *const Box) void {
        c.wlr_damage_ring_add_box(&o.damage_ring, box);
    }

    /// Options for a render pass that draws over a frame `buildState`
    /// rendered: with explicit sync it signals the next point on the
    /// output's timeline, which `waitForExtraPass` then makes the output
    /// wait for instead of the scene's own pass.
    pub fn extraPassOptions(o: *Output) c.struct_wlr_buffer_pass_options {
        var opts = std.mem.zeroes(c.struct_wlr_buffer_pass_options);
        if (o.in_timeline != null) {
            o.in_point += 1;
            opts.signal_timeline = o.in_timeline;
            opts.signal_point = o.in_point;
        }
        return opts;
    }

    /// After the pass from `extraPassOptions` is submitted.
    pub fn waitForExtraPass(o: *Output, state: *c.struct_wlr_output_state) void {
        if (o.in_timeline) |t| c.wlr_output_state_set_wait_timeline(state, t, o.in_point);
    }
};
