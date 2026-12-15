//! The scene graph waystep draws: a tree of nodes (trees, solid
//! rectangles and buffers), the trees that show client surfaces, and the
//! outputs it is rendered to. Every module goes through this API, never
//! through wlr_scene, so the graph underneath can be replaced.
//!
//! -Dscene picks the implementation: wlroots' wlr_scene (scene/wlr.zig)
//! or WayStep's own graph (scene/own.zig), which draws with wlroots'
//! render passes and so works with every wlroots renderer. Both have the
//! same public declarations.

const build_options = @import("build_options");

pub const Point = struct { x: i32, y: i32 };
pub const Size = struct { w: i32, h: i32 };

const impl = if (build_options.own_scene) @import("scene/own.zig") else @import("scene/wlr.zig");

pub const Node = impl.Node;
pub const Tree = impl.Tree;
pub const Rect = impl.Rect;
pub const Buffer = impl.Buffer;
pub const LayerSurface = impl.LayerSurface;
pub const Scene = impl.Scene;
pub const OutputLayout = impl.OutputLayout;
pub const Output = impl.Output;
pub const subsurfaceTree = impl.subsurfaceTree;
pub const xdgSurfaceTree = impl.xdgSurfaceTree;
pub const dragIcon = impl.dragIcon;
