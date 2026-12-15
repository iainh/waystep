//! The scene graph waystep draws: a tree of nodes (trees, solid
//! rectangles and buffers), the trees that show client surfaces, and the
//! outputs it is rendered to. Every module goes through this API, never
//! through wlr_scene, so the graph underneath can be replaced. For now it
//! is wlroots' wlr_scene: each type here is the wlroots struct it names.

const std = @import("std");
const c = @import("c");
const NodeTag = @import("frame.zig").NodeTag;

pub const Point = struct { x: i32, y: i32 };
pub const Size = struct { w: i32, h: i32 };

/// A node: a tree, a rectangle or a buffer.
pub const Node = opaque {
    fn raw(n: *const Node) *c.struct_wlr_scene_node {
        return @ptrCast(@alignCast(@constCast(n)));
    }

    fn of(p: *c.struct_wlr_scene_node) *Node {
        return @ptrCast(p);
    }

    fn ofOpt(p: ?*c.struct_wlr_scene_node) ?*Node {
        return if (p) |q| of(q) else null;
    }

    pub const Kind = enum { tree, rect, buffer };

    pub fn kind(n: *const Node) Kind {
        return switch (n.raw().type) {
            c.WLR_SCENE_NODE_TREE => .tree,
            c.WLR_SCENE_NODE_RECT => .rect,
            else => .buffer,
        };
    }

    /// Destroys the node and everything under it.
    pub fn destroy(n: *Node) void {
        c.wlr_scene_node_destroy(n.raw());
    }

    pub fn setEnabled(n: *Node, enabled: bool) void {
        c.wlr_scene_node_set_enabled(n.raw(), enabled);
    }

    /// Whether the node itself is enabled (its parents may not be).
    pub fn isEnabled(n: *const Node) bool {
        return n.raw().enabled;
    }

    /// Sets the position relative to the parent.
    pub fn setPosition(n: *Node, x: i32, y: i32) void {
        c.wlr_scene_node_set_position(n.raw(), x, y);
    }

    /// The position relative to the parent.
    pub fn pos(n: *const Node) Point {
        return .{ .x = n.raw().x, .y = n.raw().y };
    }

    /// The position in layout coordinates; false when the node or one of
    /// its parents is disabled.
    pub fn coords(n: *const Node, lx: *i32, ly: *i32) bool {
        return c.wlr_scene_node_coords(n.raw(), lx, ly);
    }

    pub fn placeAbove(n: *Node, sibling: *Node) void {
        c.wlr_scene_node_place_above(n.raw(), sibling.raw());
    }

    pub fn placeBelow(n: *Node, sibling: *Node) void {
        c.wlr_scene_node_place_below(n.raw(), sibling.raw());
    }

    pub fn raiseToTop(n: *Node) void {
        c.wlr_scene_node_raise_to_top(n.raw());
    }

    pub fn lowerToBottom(n: *Node) void {
        c.wlr_scene_node_lower_to_bottom(n.raw());
    }

    pub fn reparent(n: *Node, parent_tree: *Tree) void {
        c.wlr_scene_node_reparent(n.raw(), parent_tree.raw());
    }

    /// The tree the node is in; null only for the scene's own tree.
    pub fn parent(n: *const Node) ?*Tree {
        return if (n.raw().parent) |p| Tree.of(p) else null;
    }

    /// The sibling stacked right above, or null at the top.
    pub fn above(n: *const Node) ?*Node {
        const p = n.raw().parent orelse return null;
        const next = n.raw().link.next;
        if (next == &p.*.children) return null;
        return of(@fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(next))));
    }

    /// The sibling stacked right below, or null at the bottom.
    pub fn below(n: *const Node) ?*Node {
        const p = n.raw().parent orelse return null;
        const prev = n.raw().link.prev;
        if (prev == &p.*.children) return null;
        return of(@fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(prev))));
    }

    /// What a click on this node, or a node under it without a tag of its
    /// own, lands on.
    pub fn tag(n: *const Node) ?*NodeTag {
        return @ptrCast(@alignCast(n.raw().data));
    }

    pub fn setTag(n: *Node, t: ?*NodeTag) void {
        n.raw().data = t;
    }

    /// The topmost enabled node under (lx, ly) that takes input, searching
    /// this node's subtree; (sx, sy) get the point in that node's
    /// coordinates.
    pub fn at(n: *Node, lx: f64, ly: f64, sx: *f64, sy: *f64) ?*Node {
        return ofOpt(c.wlr_scene_node_at(n.raw(), lx, ly, sx, sy));
    }

    pub const BufferIterator = *const fn (buffer: *Buffer, sx: c_int, sy: c_int, data: ?*anyopaque) callconv(.c) void;

    /// Calls `iterator` on each enabled buffer under the node, with its
    /// position in layout coordinates.
    pub fn forEachBuffer(n: *Node, iterator: BufferIterator, data: ?*anyopaque) void {
        c.wlr_scene_node_for_each_buffer(n.raw(), @ptrCast(iterator), data);
    }

    /// Clips a surface tree (from `subsurfaceTree` or `xdgSurfaceTree`) to
    /// `clip`, in the main surface's coordinates; null removes the clip.
    pub fn setSurfaceClip(n: *Node, clip: ?*const c.struct_wlr_box) void {
        c.wlr_scene_subsurface_tree_set_clip(n.raw(), clip);
    }

    pub fn asTree(n: *Node) *Tree {
        std.debug.assert(n.kind() == .tree);
        return Tree.of(c.wlr_scene_tree_from_node(n.raw()));
    }

    pub fn asRect(n: *Node) *Rect {
        std.debug.assert(n.kind() == .rect);
        return @ptrCast(c.wlr_scene_rect_from_node(n.raw()));
    }

    pub fn asBuffer(n: *Node) *Buffer {
        std.debug.assert(n.kind() == .buffer);
        return @ptrCast(c.wlr_scene_buffer_from_node(n.raw()));
    }
};

/// A node that holds other nodes, stacked bottom to top.
pub const Tree = opaque {
    fn raw(t: *const Tree) *c.struct_wlr_scene_tree {
        return @ptrCast(@alignCast(@constCast(t)));
    }

    fn of(p: *c.struct_wlr_scene_tree) *Tree {
        return @ptrCast(p);
    }

    fn ofOpt(p: ?*c.struct_wlr_scene_tree) ?*Tree {
        return if (p) |q| of(q) else null;
    }

    pub fn create(parent: *Tree) ?*Tree {
        return ofOpt(c.wlr_scene_tree_create(parent.raw()));
    }

    pub fn node(t: *const Tree) *Node {
        return Node.of(&t.raw().node);
    }

    /// The bottom child, or null when the tree is empty; Node.above walks
    /// up from it.
    pub fn bottom(t: *const Tree) ?*Node {
        const head = &t.raw().children;
        if (head.next == head) return null;
        return Node.of(@fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(head.next))));
    }

    /// The top child, or null when the tree is empty.
    pub fn top(t: *const Tree) ?*Node {
        const head = &t.raw().children;
        if (head.prev == head) return null;
        return Node.of(@fieldParentPtr("link", @as(*c.struct_wl_list, @ptrCast(head.prev))));
    }
};

/// A solid rectangle.
pub const Rect = opaque {
    fn raw(r: *const Rect) *c.struct_wlr_scene_rect {
        return @ptrCast(@alignCast(@constCast(r)));
    }

    pub fn create(parent: *Tree, width: i32, height: i32, col: *const [4]f32) ?*Rect {
        return @ptrCast(c.wlr_scene_rect_create(parent.raw(), width, height, col));
    }

    pub fn node(r: *const Rect) *Node {
        return Node.of(&r.raw().node);
    }

    pub fn setSize(r: *Rect, width: i32, height: i32) void {
        c.wlr_scene_rect_set_size(r.raw(), width, height);
    }

    pub fn size(r: *const Rect) Size {
        return .{ .w = r.raw().width, .h = r.raw().height };
    }

    pub fn setColor(r: *Rect, col: *const [4]f32) void {
        c.wlr_scene_rect_set_color(r.raw(), col);
    }

    /// Premultiplied RGBA.
    pub fn color(r: *const Rect) [4]f32 {
        return r.raw().color;
    }
};

/// A node that shows a wlr_buffer.
pub const Buffer = opaque {
    fn raw(b: *const Buffer) *c.struct_wlr_scene_buffer {
        return @ptrCast(@alignCast(@constCast(b)));
    }

    pub const Transform = @FieldType(c.struct_wlr_scene_buffer, "transform");
    pub const FilterMode = @FieldType(c.struct_wlr_scene_buffer, "filter_mode");
    /// Whether the point (sx, sy), in the buffer node's coordinates, takes
    /// input; it may move the point.
    pub const InputFilter = *const fn (buffer: *Buffer, sx: *f64, sy: *f64) callconv(.c) bool;

    pub fn create(parent: *Tree, buf: ?*c.struct_wlr_buffer) ?*Buffer {
        return @ptrCast(c.wlr_scene_buffer_create(parent.raw(), buf));
    }

    pub fn node(b: *const Buffer) *Node {
        return Node.of(&b.raw().node);
    }

    pub fn setBuffer(b: *Buffer, buf: ?*c.struct_wlr_buffer) void {
        c.wlr_scene_buffer_set_buffer(b.raw(), buf);
    }

    /// The size it is drawn at; 0 x 0 draws it at the buffer's size.
    pub fn setDestSize(b: *Buffer, width: i32, height: i32) void {
        c.wlr_scene_buffer_set_dest_size(b.raw(), width, height);
    }

    /// The part of the buffer shown, in buffer pixels; null or an empty
    /// box shows all of it.
    pub fn setSourceBox(b: *Buffer, box: ?*const c.struct_wlr_fbox) void {
        c.wlr_scene_buffer_set_source_box(b.raw(), box);
    }

    pub fn setTransform(b: *Buffer, tf: Transform) void {
        c.wlr_scene_buffer_set_transform(b.raw(), tf);
    }

    pub fn setOpacity(b: *Buffer, alpha: f32) void {
        c.wlr_scene_buffer_set_opacity(b.raw(), alpha);
    }

    pub fn setFilterMode(b: *Buffer, mode: FilterMode) void {
        c.wlr_scene_buffer_set_filter_mode(b.raw(), mode);
    }

    /// Decides which points of the buffer take input; null: all of them.
    pub fn setInputFilter(b: *Buffer, filter: ?InputFilter) void {
        b.raw().point_accepts_input = @ptrCast(filter);
    }

    /// The buffer shown, if the scene still holds it: once a GPU renderer
    /// has uploaded a buffer nothing else holds, only `texture` is left.
    pub fn buffer(b: *const Buffer) ?*c.struct_wlr_buffer {
        return b.raw().buffer;
    }

    /// The texture the renderer uploaded the buffer to, if any.
    pub fn texture(b: *const Buffer) ?*c.struct_wlr_texture {
        return b.raw().WLR_PRIVATE.texture;
    }

    /// Whether the buffer has no transparent pixels.
    pub fn isOpaque(b: *const Buffer) bool {
        return b.raw().WLR_PRIVATE.buffer_is_opaque;
    }

    /// The part the client declared opaque, in the node's coordinates.
    pub fn opaqueRegion(b: *const Buffer) *const c.pixman_region32_t {
        return &b.raw().opaque_region;
    }

    pub fn sourceBox(b: *const Buffer) c.struct_wlr_fbox {
        return b.raw().src_box;
    }

    /// The size set with setDestSize.
    pub fn destSize(b: *const Buffer) Size {
        return .{ .w = b.raw().dst_width, .h = b.raw().dst_height };
    }

    pub fn transform(b: *const Buffer) Transform {
        return b.raw().transform;
    }

    pub fn opacity(b: *const Buffer) f32 {
        return b.raw().opacity;
    }

    /// The client surface the buffer shows, if it belongs to a surface
    /// tree.
    pub fn surface(b: *Buffer) ?*c.struct_wlr_surface {
        const ss = c.wlr_scene_surface_try_from_buffer(b.raw()) orelse return null;
        return ss.*.surface;
    }
};

/// A tree showing `surface` and its subsurfaces, kept up to date as the
/// client commits.
pub fn subsurfaceTree(parent: *Tree, surface: *c.struct_wlr_surface) ?*Tree {
    return Tree.ofOpt(c.wlr_scene_subsurface_tree_create(parent.raw(), surface));
}

/// A tree showing an xdg surface, its subsurfaces and its popups.
pub fn xdgSurfaceTree(parent: *Tree, xdg_surface: *c.struct_wlr_xdg_surface) ?*Tree {
    return Tree.ofOpt(c.wlr_scene_xdg_surface_create(parent.raw(), xdg_surface));
}

/// A tree showing a drag icon.
pub fn dragIcon(parent: *Tree, icon: *c.struct_wlr_drag_icon) ?*Tree {
    return Tree.ofOpt(c.wlr_scene_drag_icon_create(parent.raw(), icon));
}

/// A layer-shell surface's tree.
pub const LayerSurface = opaque {
    fn raw(l: *const LayerSurface) *c.struct_wlr_scene_layer_surface_v1 {
        return @ptrCast(@alignCast(@constCast(l)));
    }

    pub fn create(parent: *Tree, layer_surface: *c.struct_wlr_layer_surface_v1) ?*LayerSurface {
        return @ptrCast(c.wlr_scene_layer_surface_v1_create(parent.raw(), layer_surface));
    }

    pub fn tree(l: *const LayerSurface) *Tree {
        return Tree.of(l.raw().tree);
    }

    /// Places the surface in `full` as its anchors ask and takes its
    /// exclusive zone from `usable`.
    pub fn configure(l: *LayerSurface, full: *const c.struct_wlr_box, usable: *c.struct_wlr_box) void {
        c.wlr_scene_layer_surface_v1_configure(l.raw(), full, usable);
    }
};

/// The whole graph and its outputs.
pub const Scene = opaque {
    fn raw(s: *const Scene) *c.struct_wlr_scene {
        return @ptrCast(@alignCast(@constCast(s)));
    }

    pub fn create() ?*Scene {
        return @ptrCast(c.wlr_scene_create());
    }

    /// Destroys the scene and every node in it.
    pub fn destroy(s: *Scene) void {
        s.tree().node().destroy();
    }

    /// The root tree.
    pub fn tree(s: *const Scene) *Tree {
        return Tree.of(&s.raw().tree);
    }

    /// The scene's output for `output`, if it has one.
    pub fn output(s: *Scene, wlr_output: *c.struct_wlr_output) ?*Output {
        return @ptrCast(c.wlr_scene_get_scene_output(s.raw(), wlr_output));
    }

    /// Keeps the outputs' positions in the scene those of the layout.
    pub fn attachOutputLayout(s: *Scene, layout: *c.struct_wlr_output_layout) ?*OutputLayout {
        return @ptrCast(c.wlr_scene_attach_output_layout(s.raw(), layout));
    }
};

pub const OutputLayout = opaque {
    fn raw(l: *const OutputLayout) *c.struct_wlr_scene_output_layout {
        return @ptrCast(@alignCast(@constCast(l)));
    }

    /// Ties `so`'s position to the layout output `lo`.
    pub fn addOutput(l: *OutputLayout, lo: *c.struct_wlr_output_layout_output, so: *Output) void {
        c.wlr_scene_output_layout_add_output(l.raw(), lo, so.raw());
    }
};

/// The scene as one wlr_output shows it.
pub const Output = opaque {
    fn raw(o: *const Output) *c.struct_wlr_scene_output {
        return @ptrCast(@alignCast(@constCast(o)));
    }

    pub fn create(s: *Scene, wlr_output: *c.struct_wlr_output) ?*Output {
        return @ptrCast(c.wlr_scene_output_create(s.raw(), wlr_output));
    }

    /// The output's top left in layout coordinates.
    pub fn pos(o: *const Output) Point {
        return .{ .x = o.raw().x, .y = o.raw().y };
    }

    /// Renders a frame if anything changed, and commits it.
    pub fn commit(o: *Output) bool {
        return c.wlr_scene_output_commit(o.raw(), null);
    }

    /// Renders a frame into `state` without committing it, into a buffer
    /// from `swapchain` instead of the output's own when one is given.
    pub fn buildState(o: *Output, state: *c.struct_wlr_output_state, swapchain: ?*c.struct_wlr_swapchain) bool {
        if (swapchain) |sc| {
            var opts = std.mem.zeroes(c.struct_wlr_scene_output_state_options);
            opts.swapchain = sc;
            return c.wlr_scene_output_build_state(o.raw(), state, &opts);
        }
        return c.wlr_scene_output_build_state(o.raw(), state, null);
    }

    /// Sends frame done to every surface shown on the output.
    pub fn sendFrameDone(o: *Output, now: *c.struct_timespec) void {
        c.wlr_scene_output_send_frame_done(o.raw(), now);
    }

    /// Makes the next frame render all of the output.
    pub fn damageWhole(o: *Output) void {
        c.wlr_damage_ring_add_whole(&o.raw().damage_ring);
    }

    /// Makes the next frame render `box`, in the output's buffer pixels.
    pub fn damageBox(o: *Output, box: *const c.struct_wlr_box) void {
        c.wlr_damage_ring_add_box(&o.raw().damage_ring, box);
    }

    /// Options for a render pass that draws over a frame `buildState`
    /// rendered: with explicit sync it signals the next point on the
    /// output's timeline, which `waitForExtraPass` then makes the output
    /// wait for instead of the scene's own pass.
    pub fn extraPassOptions(o: *Output) c.struct_wlr_buffer_pass_options {
        const priv = &o.raw().WLR_PRIVATE;
        var opts = std.mem.zeroes(c.struct_wlr_buffer_pass_options);
        if (priv.in_timeline != null) {
            priv.in_point += 1;
            opts.signal_timeline = priv.in_timeline;
            opts.signal_point = priv.in_point;
        }
        return opts;
    }

    /// After the pass from `extraPassOptions` is submitted.
    pub fn waitForExtraPass(o: *Output, state: *c.struct_wlr_output_state) void {
        const priv = &o.raw().WLR_PRIVATE;
        if (priv.in_timeline != null) c.wlr_output_state_set_wait_timeline(state, priv.in_timeline, priv.in_point);
    }
};
