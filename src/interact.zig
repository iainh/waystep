//! Interactive window operations: the event loops of Window Maker's
//! moveres.c (wMouseMoveWindow, wMouseResizeWindow,
//! wKeyboardMoveResizeWindow, InteractivePlaceWindow, wSelectWindows) driven
//! by the compositor's pointer and key events, with the arithmetic in
//! wm/moveres.zig.
//!
//! X draws outlines by XORing the root window under a server grab. Here
//! the outline is a list of rectangles XORed into each rendered frame after
//! the scene is drawn, so it inverts exactly the pixels X would. The
//! geometry display (geomview.c) is a scene buffer on the overlay level.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const View = @import("view.zig").View;
const moveres = @import("wm/moveres.zig");
const cursors = @import("cursors.zig");
const maximize = @import("wm/maximize.zig");
const xinerama = @import("wm/xinerama.zig");
const tiling = @import("wm/tiling.zig");
const font = @import("wstk").font;
const buffer_mod = @import("render/buffer.zig");
const gles = @import("render/gles.zig");
const look = @import("wstk").ui.look;
const defaults = @import("wstk").defaults;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.interact);
const Max = moveres.Max;
const Dir = moveres.Dir;
const XorRect = moveres.XorRect;

const ShiftMask: u32 = 1 << 0;
const ControlMask: u32 = 1 << 2;

/// The frame GC's foreground: DEF_FRAME_COLOR (white) on a TrueColor
/// screen, XORed in.
const xor_pattern: u32 = 0xffffff;

const Move = struct {
    view: *View,
    /// The evdev button that ends the move (0: any).
    button: u32,
    press_x: i32,
    press_y: i32,
    data: moveres.MoveData,
    started: bool = false,
    /// The pointer was just warped to another workspace's side.
    warped: bool = false,
    opaque_move: bool,
    group: bool,
    /// Started by the client (xdg_toplevel.move): the release goes to it.
    client: bool,
};

const Resize = struct {
    view: *View,
    button: u32,
    st: moveres.ResizeState,
    original_fw: i32,
    original_fh: i32,
    started: bool = false,
    resizebar: bool,
    shift: bool,
    /// The edges an xdg_toplevel.resize request or a grabbed edge asked
    /// for.
    forced: ?u32 = null,
    /// The window follows the pointer (OpaqueResize when it started).
    live: bool,
    /// Ctrl resizes from the centre: the frame was last placed so.
    centre: bool = false,
    /// Tiled windows sharing the dragged edges, which move together.
    group: ?*TileGroup = null,
};

/// The split lines a resize of a tiled window drags, and the tiled
/// windows on them: `views[0]` is the window being resized, and `rects`
/// their frames, borders included, when the resize began.
const TileGroup = struct {
    views: [tiling.max_windows]*View,
    rects: [tiling.max_windows]tiling.Rect,
    mins: [tiling.max_windows][2]i32,
    /// Each frame's border on both sides together.
    borders: [tiling.max_windows]i32,
    n: usize,
    /// Across, the line through the left or right edge; down, the top or
    /// bottom one.
    across: ?tiling.Line,
    down: ?tiling.Line,
    /// How far each line (across, down) is to move, held to the windows'
    /// minimum sizes.
    delta: [2]i32 = .{ 0, 0 },
    /// The dragged window's frame, for an axis without a line.
    target0: tiling.Rect = .{},
    /// The drag ended: the sizes are the last ones.
    final: bool = false,
    /// Another resize began: stop waiting for the growing windows.
    force: bool = false,

    /// Aims the lines at the dragged window's frame at `fx`, `fy`, `fw` x
    /// `fh` (its border excluded from the size).
    fn aim(g: *TileGroup, fx: i32, fy: i32, fw: i32, fh: i32) void {
        const bw2 = g.borders[0];
        g.target0 = .{ .x = fx, .y = fy, .w = fw + bw2, .h = fh + bw2 };
        var scratch: [tiling.max_windows]tiling.Rect = undefined;
        for ([2]?tiling.Line{ g.across, g.down }, 0..) |line, axis| {
            const l = line orelse continue;
            @memcpy(scratch[0..g.n], g.rects[0..g.n]);
            const edge = if (axis == 0) (if (l.after & 1 != 0) fx else fx + fw + bw2) else (if (l.after & 1 != 0) fy else fy + fh + bw2);
            g.delta[axis] = tiling.moveLine(l, scratch[0..g.n], g.mins[0..g.n], edge - l.pos);
        }
    }

    /// Where the windows on line `l` (on `axis`) can be counted on to
    /// show their edges on it: the farthest the windows before it reach,
    /// and the nearest the windows after it start, each taken as the
    /// nearer to its own side of what it shows now and the size it was
    /// last sent, which it may show at any moment.
    fn shown(g: *const TileGroup, l: tiling.Line, axis: usize) [2]i32 {
        var before_end: i32 = std.math.minInt(i32);
        var after_start: i32 = std.math.maxInt(i32);
        for (g.views[0..g.n], 0..) |v, i| {
            const b = @as(u64, 1) << @intCast(i);
            if (!l.has(i)) continue;
            var start = if (axis == 0) v.frame_x else v.frame_y;
            var end = start + (if (axis == 0) v.frame.width else v.frame.height) + g.borders[i];
            if (v.pending_serial != null) if (v.live_sent) |sent| {
                const size = if (axis == 0) sent[0] else sent[1] + v.frame.top_width + v.frame.bottom_width;
                const a = g.anchor(i);
                const lo = if (axis == 0) a.x1 else a.y1;
                const hi = if (axis == 0) a.x2 else a.y2;
                const s = a.axes[axis].place(lo, hi, size);
                start = @max(start, s);
                end = @min(end, s + size + g.borders[i]);
            };
            if (l.before & b != 0) before_end = @max(before_end, end);
            if (l.after & b != 0) after_start = @min(after_start, start);
        }
        return .{ before_end, after_start };
    }

    /// The edge on line `l` that a window before it (`before`) or after
    /// it is given: the line's aim, but never back past where the other
    /// side shows its edge now, so the desktop never shows between them
    /// while the other side catches up.
    fn heldEdge(g: *const TileGroup, l: tiling.Line, axis: usize, before: bool) i32 {
        const aim_at = l.pos + g.delta[axis];
        const s = g.shown(l, axis);
        return if (before) @max(aim_at, s[1]) else @min(aim_at, s[0]);
    }

    /// Window `i`'s frame, borders included: where the lines take it, or
    /// with `held` only as far as the growing windows have reached.
    fn rectFor(g: *const TileGroup, i: usize, held: bool) tiling.Rect {
        var r = g.rects[i];
        for ([2]?tiling.Line{ g.across, g.down }, 0..) |line, axis| {
            const l = line orelse {
                if (i == 0 and axis == 0) {
                    r.x = g.target0.x;
                    r.w = g.target0.w;
                } else if (i == 0) {
                    r.y = g.target0.y;
                    r.h = g.target0.h;
                }
                continue;
            };
            if (!l.has(i)) continue;
            const before = l.before & (@as(u64, 1) << @intCast(i)) != 0;
            const dd = if (held) g.heldEdge(l, axis, before) - l.pos else g.delta[axis];
            if (axis == 0) {
                if (before) r.w += dd else {
                    r.x += dd;
                    r.w -= dd;
                }
            } else {
                if (before) r.h += dd else {
                    r.y += dd;
                    r.h -= dd;
                }
            }
        }
        return r;
    }

    /// Whether every window has been given the edge the lines aim at.
    fn settled(g: *const TileGroup) bool {
        for ([2]?tiling.Line{ g.across, g.down }, 0..) |line, axis| {
            const l = line orelse continue;
            const aim_at = l.pos + g.delta[axis];
            if (g.heldEdge(l, axis, true) != aim_at or g.heldEdge(l, axis, false) != aim_at) return false;
        }
        return true;
    }

    /// Where window `i` keeps its edges still while its client catches up.
    fn anchor(g: *const TileGroup, i: usize) View.ResizeAnchor {
        const r = g.rects[i];
        const bw2 = g.borders[i];
        const bit = @as(u64, 1) << @intCast(i);
        const after = struct {
            fn f(l: ?tiling.Line, b: u64) bool {
                return if (l) |x| x.after & b != 0 else false;
            }
        }.f;
        return .{
            .axes = .{ if (after(g.across, bit)) .end else .start, if (after(g.down, bit)) .end else .start },
            .x1 = r.x,
            .y1 = r.y,
            .x2 = r.x + r.w - bw2 - 1,
            .y2 = r.y + r.h - bw2 - 1,
        };
    }
};

const Keyboard = struct {
    view: *View,
    st: moveres.KeyboardState,
    group: bool,
};

const Place = struct {
    view: *View,
    x: i32,
    y: i32,
    /// The client size PlaceWindow was given, and the frame size and
    /// titlebar height the outline uses.
    client_w: i32,
    client_h: i32,
    height: i32,
    h: i32,
};

const Select = struct { button: u32, xp: i32, yp: i32, x: i32, y: i32, w: i32 = 0, h: i32 = 0 };

const Session = union(enum) {
    none,
    move: Move,
    resize: Resize,
    keyboard: Keyboard,
    place: Place,
    select: Select,
};

/// What the geometry view shows (WGeometryView).
const GView = struct {
    mapped: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    show_position: bool = true,
    a: i32 = 0,
    b: i32 = 0,
};

pub const Interact = struct {
    server: *Server,
    prefs: moveres.Prefs,
    session: Session = .none,
    /// The outline XORed into every frame.
    rects: std.ArrayList(XorRect) = .empty,
    /// What an animation (anim.zig) XORs into every frame, apart from the
    /// outline: X draws both onto the root window.
    anim_rects: std.ArrayList(XorRect) = .empty,
    /// Frames still to render whole after the outline went away.
    xor_cleanup: u8 = 0,
    warned_xor: bool = false,
    gview_font: ?*font.WMFont = null,
    gview_w: i32 = 0,
    gview_h: i32 = 0,
    gview_text_w: i32 = 0,
    gview_node: *scene.Buffer,
    gview: GView = .{},
    gview_painted: ?GView = null,
    gview_scale: f32 = 0,
    /// The rubber band from a root window press, drawn as the toolkit
    /// draws one, and the rectangle last painted on it.
    band_node: *scene.Buffer,
    band_painted: ?[4]i32 = null,
    /// scr->selected_windows.
    selected: std.ArrayList(*View) = .empty,
    last_motion: u32 = 0,
    /// The last button pressed: what ends a client-initiated move.
    last_button: u32 = 0,
    /// scr->bfs_focused_window.
    bfs_focused: ?*View = null,
    /// A tiled group whose resize ended while windows on it were still
    /// catching up (see `applyGroup`).
    settling: ?*TileGroup = null,
    reply: [160]u8 = undefined,

    pub fn init(s: *Server) !Interact {
        var self: Interact = .{
            .server = s,
            .prefs = moveres.Prefs.fromDefaults(&s.settings.defaults),
            .gview_node = scene.Buffer.create(s.level(.overlay), null) orelse return error.OutOfMemory,
            .band_node = scene.Buffer.create(s.level(.overlay), null) orelse return error.OutOfMemory,
        };
        self.gview_node.node().setEnabled(false);
        self.band_node.node().setEnabled(false);
        // WMSystemFontOfSize(scr, 12).
        if (s.fonts.getFont("sans serif:pixelsize=12")) |f| {
            self.gview_font = f;
            self.gview_text_w = f.widthOfString("+0000,  +0000") catch 0;
            const size = moveres.geomViewSize(self.gview_text_w, @intCast(f.height));
            self.gview_w = size[0];
            self.gview_h = size[1];
        } else |_| {}
        return self;
    }

    pub fn deinit(self: *Interact) void {
        self.endSession();
        self.dropSettling();
        self.rects.deinit(gpa);
        self.anim_rects.deinit(gpa);
        self.selected.deinit(gpa);
        if (self.gview_font) |f| f.release();
    }

    // ---- screen facts ----

    fn screenBox(self: *Interact) c.struct_wlr_box {
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(self.server.output_layout, null, &box);
        return box;
    }

    /// wGetRectForHead of the head under the pointer.
    pub fn headRect(self: *Interact) moveres.Rect {
        const s = self.server;
        var out = c.wlr_output_layout_output_at(s.output_layout, s.cursor.x, s.cursor.y);
        if (out == null and s.outputs.items.len > 0) out = s.outputs.items[0].wlr_output;
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, out, &box);
        return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
    }

    /// wGetRectForHead of the head that holds most of the window.
    fn viewHeadRect(self: *Interact, v: *const View) moveres.Rect {
        const s = self.server;
        return s.heads().rectFor(s.viewHead(v));
    }

    /// scr->totalUsableArea of the head under the pointer.
    fn usable(self: *Interact) moveres.Area {
        const s = self.server;
        return s.headUsable(s.heads().forPointer()).windows;
    }

    fn screenSize(self: *Interact) moveres.ScreenSize {
        const b = self.screenBox();
        return .{ .w = b.width, .h = b.height, .icon_size = self.prefs.icon_size };
    }

    /// What maximizing `v` needs to know; `buf` holds each head's area.
    pub fn maxEnv(self: *Interact, v: *const View, buf: *[xinerama.max_heads]moveres.Area) maximize.Env {
        const s = self.server;
        const b = self.screenBox();
        const heads = s.heads();
        for (0..heads.count()) |i| {
            const a = s.windowArea(i);
            buf[i] = .{ .x1 = a.x1, .y1 = a.y1, .x2 = a.x2, .y2 = a.y2 };
        }
        return .{
            .heads = s.heads(),
            .areas = buf[0..heads.count()],
            .win_head = s.viewHead(v),
            .total = .{ .x1 = 0, .y1 = 0, .x2 = b.width, .y2 = b.height },
            .border_width = self.server.style.borderWidth(),
            .scr_w = b.width,
            .scr_h = b.height,
            .prefs = self.prefs,
        };
    }

    fn pointer(self: *Interact) [2]i32 {
        return .{ @intFromFloat(@floor(self.server.cursor.x)), @intFromFloat(@floor(self.server.cursor.y)) };
    }

    /// HAS_BORDER_WITH_SELECT.
    fn borderOf(self: *Interact, v: *const View) i32 {
        return if (!v.frame.decorations.border and !v.selected) 0 else self.server.style.borderWidth();
    }

    /// The window's frame with its border, as MoveData sees it.
    fn edgesOf(self: *Interact, v: *const View) moveres.Edges {
        const b = self.borderOf(v);
        return .{ .x = v.frame_x, .y = v.frame_y, .w = v.frame.width + 2 * b, .h = v.frame.height + 2 * b };
    }

    /// drawTransparentFrame's view of the window.
    fn outlineStyle(self: *Interact, v: *const View) moveres.OutlineStyle {
        return .{
            .border = self.borderOf(v),
            .title = if (v.frame.top_width > 0 and !v.shaded) self.server.style.titleHeight() else 0,
            .bottom = if (v.frame.bottom_width > 0 and !v.shaded) moveres.RESIZEBAR_HEIGHT else 0,
        };
    }

    /// updateMoveData's windows: those on the screen other than `v`, from
    /// the focused one back through the focus list, without sunken ones.
    fn collectOthers(self: *Interact, v: *const View, buf: []moveres.Edges) []moveres.Edges {
        const views = self.server.views.items;
        var n: usize = 0;
        var i = views.len;
        while (i > 0 and n < buf.len) {
            i -= 1;
            const o = views[i];
            if (o == v or !o.isVisible() or o.level == .sunken) continue;
            buf[n] = self.edgesOf(o);
            n += 1;
        }
        return buf[0..n];
    }

    fn setCursor(self: *Interact, kind: cursors.Kind) void {
        cursors.set(self.server, kind);
    }

    // ---- selection (wSelectWindow, wUnselectWindows) ----

    pub fn selectWindow(self: *Interact, v: *View, on: bool) void {
        if (on == v.selected) return;
        v.setSelected(on);
        if (on) {
            self.selected.append(gpa, v) catch {};
        } else if (std.mem.indexOfScalar(*View, self.selected.items, v)) |i| {
            _ = self.selected.orderedRemove(i);
        }
    }

    pub fn toggleSelect(self: *Interact, v: *View) void {
        self.selectWindow(v, !v.selected);
    }

    pub fn unselectAll(self: *Interact) void {
        while (self.selected.items.len > 0) self.selectWindow(self.selected.items[0], false);
    }

    /// doWindowMove.
    fn doWindowMove(self: *Interact, v: *View, group: bool, dx: i32, dy: i32) void {
        if (!group) return v.moveTo(v.frame_x + dx, v.frame_y + dy);
        const b = self.screenBox();
        for (self.selected.items) |w| {
            const p = moveres.groupPosition(w.frame_x + dx, w.frame_y + dy, w.frame.width, w.frame.height, b.width, b.height);
            w.moveTo(p[0], p[1]);
        }
    }

    /// drawFrames.
    fn drawFrames(self: *Interact, v: *View, group: bool, dx: i32, dy: i32) void {
        if (!group) {
            moveres.transparentFrame(&self.rects, gpa, self.outlineStyle(v), v.frame_x + dx, v.frame_y + dy, v.frame.width, v.frame.height) catch {};
            return;
        }
        const b = self.screenBox();
        for (self.selected.items) |w| {
            const p = moveres.groupPosition(w.frame_x + dx, w.frame_y + dy, w.frame.width, w.frame.height, b.width, b.height);
            moveres.transparentFrame(&self.rects, gpa, self.outlineStyle(w), p[0], p[1], w.frame.width, w.frame.height) catch {};
        }
    }

    // ---- the geometry display ----

    fn gviewMapAt(self: *Interact, display: moveres.Display, v: *View, x: i32, y: i32, w: i32, h: i32) bool {
        const b = self.screenBox();
        const pos = moveres.geomViewPosition(display, self.viewHeadRect(v), self.gview_w, self.gview_h, b.width, b.height, x, y, w, h) orelse return false;
        self.gview.x = pos[0];
        self.gview.y = pos[1];
        self.gview.mapped = true;
        return true;
    }

    fn gviewCenter(self: *Interact, x: i32, y: i32) void {
        const b = self.screenBox();
        const pos = moveres.geomViewCentered(self.gview_w, self.gview_h, b.width, b.height, x, y);
        self.gview.x = pos[0];
        self.gview.y = pos[1];
    }

    /// mapPositionDisplay.
    fn mapPositionDisplay(self: *Interact, v: *View, x: i32, y: i32, w: i32, h: i32) void {
        if (self.gviewMapAt(self.prefs.move_display, v, x, y, w, h)) self.showPosition(x, y);
    }

    /// showPosition (the line display draws nothing in 0.96.0).
    fn showPosition(self: *Interact, x: i32, y: i32) void {
        if (self.prefs.move_display == .line) return;
        self.gview.show_position = true;
        self.gview.a = x;
        self.gview.b = y;
    }

    /// mapGeometryDisplay.
    fn mapGeometryDisplay(self: *Interact, v: *View, x: i32, y: i32, w: i32, h: i32) void {
        if (self.gviewMapAt(self.prefs.size_display, v, x, y, w, h)) self.showGeometry(v, x, y, x + w, y + h);
    }

    /// showGeometry for the geometry view. The line display (WDIS_NEW)
    /// is not drawn yet.
    fn showGeometry(self: *Interact, v: *View, x1: i32, y1: i32, x2: i32, y2: i32) void {
        if (self.prefs.size_display == .line) return;
        const size = moveres.geometrySize(v.sizeHints(), v.frame.top_width, v.frame.bottom_width, x1, y1, x2, y2);
        self.gview.show_position = false;
        self.gview.a = size[0];
        self.gview.b = size[1];
    }

    /// cyclePositionDisplay.
    fn cyclePositionDisplay(self: *Interact, v: *View, x: i32, y: i32, w: i32, h: i32) void {
        self.prefs.move_display = moveres.nextMoveDisplay(self.prefs.move_display);
        if (self.prefs.move_display == .none) {
            self.gview.mapped = false;
        } else {
            _ = self.gviewMapAt(self.prefs.move_display, v, x, y, w, h);
        }
    }

    /// cycleGeometryDisplay.
    fn cycleGeometryDisplay(self: *Interact, v: *View, x: i32, y: i32, w: i32, h: i32) void {
        self.prefs.size_display = moveres.nextSizeDisplay(self.prefs.size_display);
        if (self.prefs.size_display == .line or self.prefs.size_display == .none) {
            self.gview.mapped = false;
        } else {
            _ = self.gviewMapAt(self.prefs.size_display, v, x, y, w, h);
            self.showGeometry(v, x, y, x + w, y + h);
        }
    }

    /// geomview.c's paint: the text centred on the background, in white,
    /// and a black WRSimple relief.
    fn paintGView(self: *Interact, chrome: buffer_mod.Chrome) void {
        const f = self.gview_font orelse return;
        const pb = chrome.create(@intCast(self.gview_w), @intCast(self.gview_h)) catch return;
        defer pb.drop();
        const cv = pb.canvas();
        const bg = moveres.GEOMVIEW_BG;
        const all: font.Rect = .{ .x = 0, .y = 0, .w = self.gview_w, .h = self.gview_h };
        cv.fill(all, .{ .r = bg[0], .g = bg[1], .b = bg[2] });
        var buf: [64]u8 = undefined;
        const text = moveres.geomViewText(&buf, self.gview.show_position, self.gview.a, self.gview.b);
        const text_w = f.widthOfString(text) catch self.gview_text_w;
        f.drawString(cv, font.Color.rgb8(0xff, 0xff, 0xff), @divTrunc(self.gview_w - text_w, 2), @divTrunc(self.gview_h - @as(i32, @intCast(f.height)), 2), text) catch {};
        cv.outline(all, .gray(0));
        pb.present(self.gview_node);
        self.gview_scale = chrome.scale;
    }

    // ---- redrawing ----

    pub fn chromeChanged(self: *Interact) void {
        if (!self.active()) return;
        self.band_painted = null;
        self.sync();
    }

    /// Rebuilds the outline from the session and updates the geometry view.
    fn sync(self: *Interact) void {
        var old: std.ArrayList(XorRect) = .empty;
        defer old.deinit(gpa);
        old.appendSlice(gpa, self.rects.items) catch {};
        self.rects.clearRetainingCapacity();
        switch (self.session) {
            .none => {},
            .move => |*m| {
                if (m.started and !m.opaque_move) self.drawFrames(m.view, m.group, m.data.real_x - m.view.frame_x, m.data.real_y - m.view.frame_y);
            },
            .resize => |*r| if (r.started and !self.prefs.opaque_resize) {
                moveres.transparentFrame(&self.rects, gpa, self.outlineStyle(r.view), r.st.fx, r.st.fy, r.st.fw, r.st.fh) catch {};
            },
            .keyboard => |*k| if (!self.prefs.opaque_move_resize_keyboard) {
                const st = &k.st;
                if (k.group) {
                    self.drawFrames(k.view, true, st.off_x, st.off_y);
                } else if (k.view.shaded) {
                    moveres.transparentFrame(&self.rects, gpa, self.outlineStyle(k.view), st.src_x + st.off_x, st.src_y + st.off_y, st.w, st.h) catch {};
                } else {
                    moveres.transparentFrame(&self.rects, gpa, self.outlineStyle(k.view), st.src_x + st.off_x, st.src_y + st.off_y, st.ww, st.wh) catch {};
                }
            },
            .place => |*p| {
                const style: moveres.OutlineStyle = .{
                    .border = self.server.style.borderWidth(),
                    .title = p.h,
                    .bottom = if (p.view.frame.bottom_width > 0) moveres.RESIZEBAR_HEIGHT else 0,
                };
                moveres.transparentFrame(&self.rects, gpa, style, p.x - @divTrunc(p.client_w, 2), p.y - @divTrunc(p.h, 2), p.client_w, p.height) catch {};
            },
            .select => {},
        }
        self.syncBand();
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(old.items), std.mem.sliceAsBytes(self.rects.items))) {
            if (self.rects.items.len == 0) self.xor_cleanup = 1;
            self.scheduleFrames();
        }

        const g = self.gview;
        if (!g.mapped) {
            self.gview_node.node().setEnabled(false);
        } else {
            const p = self.gview_painted;
            const chrome = buffer_mod.chromeFor(g.x, g.y, self.gview_w, self.gview_h);
            if (self.gview_scale != chrome.scale or p == null or p.?.show_position != g.show_position or p.?.a != g.a or p.?.b != g.b or !p.?.mapped) self.paintGView(chrome);
            chrome.place(self.gview_node.node(), g.x, g.y);
            self.gview_node.node().raiseToTop();
            self.gview_node.node().setEnabled(true);
        }
        self.gview_painted = g;
    }

    /// Shows the rubber band while a selection runs: the accent seen
    /// through, edged in it, with rounded corners, as the file manager's.
    /// It also shows where a window dragged to the screen's edge will
    /// tile when it is let go.
    fn syncBand(self: *Interact) void {
        const r: [4]i32 = switch (self.session) {
            // From the press to the pointer, both pixels included, as the
            // outline was drawn.
            .select => |sl| .{ sl.x, sl.y, sl.w + 1, sl.h + 1 },
            .move => |m| if (m.data.snap != .none) blk: {
                // Where maximize puts it: on the usable area of the head
                // under the pointer.
                const a = self.usable();
                const t = moveres.snapRect(self.prefs, .{ .x = a.x1, .y = a.y1, .w = a.x2 - a.x1, .h = a.y2 - a.y1 }, m.data.snap);
                break :blk .{ t.x, t.y, t.w, t.h };
            } else null,
            else => null,
        } orelse {
            self.band_node.node().setEnabled(false);
            self.band_painted = null;
            return;
        };
        if (r[2] <= 0 or r[3] <= 0) return;
        const chrome = buffer_mod.chromeFor(r[0], r[1], r[2], r[3]);
        if (self.band_painted == null or !std.mem.eql(i32, &self.band_painted.?, &r)) {
            const pb = chrome.createAlpha(@intCast(r[2]), @intCast(r[3])) catch return;
            defer pb.drop();
            look.selectionBand(pb.canvas(), &self.server.ui.palette, .{ .w = r[2], .h = r[3] });
            pb.present(self.band_node);
            self.band_painted = r;
        }
        chrome.place(self.band_node.node(), r[0], r[1]);
        self.band_node.node().raiseToTop();
        self.band_node.node().setEnabled(true);
    }

    fn scheduleFrames(self: *Interact) void {
        for (self.server.outputs.items) |o| c.wlr_output_schedule_frame(o.wlr_output);
    }

    /// The outline must be drawn into the next frames.
    pub fn overlayActive(self: *const Interact) bool {
        return self.rects.items.len > 0 or self.anim_rects.items.len > 0 or self.xor_cleanup > 0;
    }

    /// Replaces what animations XOR into each frame.
    pub fn setAnimRects(self: *Interact, rects: []const XorRect) void {
        if (std.mem.eql(u8, std.mem.sliceAsBytes(self.anim_rects.items), std.mem.sliceAsBytes(rects))) return;
        self.anim_rects.clearRetainingCapacity();
        self.anim_rects.appendSlice(gpa, rects) catch {};
        if (rects.len == 0) self.xor_cleanup = 1;
        self.scheduleFrames();
    }

    /// Where an output's last frame XORed the outline, in its buffer's
    /// pixels: the buffers it rendered still hold it there.
    pub const Drawn = struct {
        boxes: std.ArrayList(c.struct_wlr_box) = .empty,
        /// The boxes could not be kept: damage the whole output.
        whole: bool = false,

        pub fn deinit(d: *Drawn) void {
            d.boxes.deinit(gpa);
        }
    };

    /// Renders and commits a frame with the outline XORed in. Damage
    /// tracking knows nothing of the outline, so the frame damages where
    /// the output last drew it and where it draws it now; the damage
    /// ring carries that to buffers rendered before.
    pub fn commitFrame(self: *Interact, output: *c.struct_wlr_output, so: *scene.Output, drawn: *Drawn) void {
        if (drawn.whole) so.damageWhole();
        for (drawn.boxes.items) |*b| so.damageBox(b);
        drawn.boxes.clearRetainingCapacity();
        drawn.whole = false;
        if (drawn.boxes.ensureUnusedCapacity(gpa, self.rects.items.len + self.anim_rects.items.len)) {
            for ([_][]const XorRect{ self.rects.items, self.anim_rects.items }) |list| for (list) |r| {
                const d = moveres.deviceBox(r, output.width, output.height, so.pos().x, so.pos().y, output.scale) orelse continue;
                const b: c.struct_wlr_box = .{ .x = d.x, .y = d.y, .width = d.w, .height = d.h };
                drawn.boxes.appendAssumeCapacity(b);
                so.damageBox(&b);
            };
        } else |_| {
            so.damageWhole();
            drawn.whole = true;
        }
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        if (!Server.buildRendered(output, so, &state)) return;
        self.renderOverlay(so, &state, output.scale);
        _ = c.wlr_output_commit_state(output, &state);
        if (self.rects.items.len == 0 and self.anim_rects.items.len == 0 and self.xor_cleanup > 0) self.xor_cleanup -= 1;
    }

    /// XORs the outline into the frame `state` holds for scene output `so`.
    pub fn renderOverlay(self: *Interact, so: *scene.Output, state: *c.struct_wlr_output_state, scale: f32) void {
        if (self.rects.items.len == 0 and self.anim_rects.items.len == 0) return;
        const buffer = state.buffer orelse return;
        var ptr: ?*anyopaque = null;
        var format: u32 = 0;
        var stride: usize = 0;
        if (!c.wlr_buffer_begin_data_ptr_access(buffer, c.WLR_BUFFER_DATA_PTR_ACCESS_READ | c.WLR_BUFFER_DATA_PTR_ACCESS_WRITE, &ptr, &format, &stride)) {
            if (!self.xorThroughRenderer(so, state, scale) and !self.warned_xor) {
                log.err("cannot draw move and resize outlines: the renderer cannot read the output buffer", .{});
                self.warned_xor = true;
            }
            return;
        }
        defer c.wlr_buffer_end_data_ptr_access(buffer);
        const o = so.pos();
        moveres.xorRects(@ptrCast(ptr.?), stride, buffer.*.width, buffer.*.height, o.x, o.y, scale, self.rects.items, xor_pattern);
        moveres.xorRects(@ptrCast(ptr.?), stride, buffer.*.width, buffer.*.height, o.x, o.y, scale, self.anim_rects.items, xor_pattern);
    }

    /// renderOverlay for a buffer the CPU cannot map, such as a GPU's: the
    /// renderer reads back the pixels under the outline, they are XORed
    /// here, and a second render pass draws them back. False when the
    /// renderer cannot read the buffer.
    fn xorThroughRenderer(self: *Interact, so: *scene.Output, state: *c.struct_wlr_output_state, scale: f32) bool {
        const renderer = self.server.renderer;
        const buffer = state.buffer;
        var boxes: std.ArrayList(XorRect) = .empty;
        defer boxes.deinit(gpa);
        for ([_][]const XorRect{ self.rects.items, self.anim_rects.items }) |list| for (list) |r| {
            const b = moveres.deviceBox(r, buffer.*.width, buffer.*.height, so.pos().x, so.pos().y, scale) orelse continue;
            boxes.append(gpa, b) catch return true;
        };
        var total: usize = 0;
        for (boxes.items) |b| total += @intCast(b.w * b.h);
        if (total == 0) return true;

        // On GLES the boxes are inverted where they are, with no read-back.
        if (c.wlr_renderer_is_gles2(renderer)) gl: {
            const opts = so.extraPassOptions();
            const pass = c.wlr_renderer_begin_buffer_pass(renderer, buffer, &opts) orelse break :gl;
            const ok = gles.invert(renderer, buffer.*.width, buffer.*.height, boxes.items);
            if (c.wlr_render_pass_submit(pass)) so.waitForExtraPass(state);
            if (ok) return true;
        }
        const px = gpa.alloc(u32, total) catch return true;
        defer gpa.free(px);

        // Every strip is read before any is drawn back, and each is XORed
        // with every rectangle over it, so overlaps cancel as in X.
        const tex = c.wlr_texture_from_buffer(renderer, buffer) orelse return false;
        var off: usize = 0;
        for (boxes.items) |b| {
            const ok = c.wlr_texture_read_pixels(tex, &.{
                .data = px[off..].ptr,
                .format = c.DRM_FORMAT_XRGB8888,
                .stride = @intCast(b.w * 4),
                .dst_x = 0,
                .dst_y = 0,
                .src_box = .{ .x = b.x, .y = b.y, .width = b.w, .height = b.h },
            });
            if (!ok) {
                c.wlr_texture_destroy(tex);
                return false;
            }
            off += @intCast(b.w * b.h);
        }
        c.wlr_texture_destroy(tex);
        off = 0;
        for (boxes.items) |b| {
            moveres.xorRects(@ptrCast(px[off..].ptr), @intCast(b.w * 4), b.w, b.h, b.x, b.y, 1, boxes.items, xor_pattern);
            off += @intCast(b.w * b.h);
        }

        const opts = so.extraPassOptions();
        const pass = c.wlr_renderer_begin_buffer_pass(renderer, buffer, &opts) orelse return false;
        var textures: std.ArrayList(*c.struct_wlr_texture) = .empty;
        defer {
            for (textures.items) |t| c.wlr_texture_destroy(t);
            textures.deinit(gpa);
        }
        off = 0;
        for (boxes.items) |b| {
            const data = px[off..].ptr;
            off += @intCast(b.w * b.h);
            const t = c.wlr_texture_from_pixels(renderer, c.DRM_FORMAT_XRGB8888, @intCast(b.w * 4), @intCast(b.w), @intCast(b.h), data) orelse continue;
            textures.append(gpa, t) catch {
                c.wlr_texture_destroy(t);
                continue;
            };
            var o = std.mem.zeroes(c.struct_wlr_render_texture_options);
            o.texture = t;
            o.dst_box = .{ .x = b.x, .y = b.y, .width = b.w, .height = b.h };
            o.blend_mode = c.WLR_RENDER_BLEND_MODE_NONE;
            o.filter_mode = c.WLR_SCALE_FILTER_NEAREST;
            c.wlr_render_pass_add_texture(pass, &o);
        }
        if (c.wlr_render_pass_submit(pass)) so.waitForExtraPass(state);
        return true;
    }

    // ---- sessions ----

    pub fn active(self: *const Interact) bool {
        return self.session != .none;
    }

    fn endSession(self: *Interact) void {
        switch (self.session) {
            .move => |*m| {
                m.view.frame.setLifted(false);
                m.data.deinit(gpa);
            },
            .resize => |r| if (r.group) |g| gpa.destroy(g),
            else => {},
        }
        self.session = .none;
        self.gview.mapped = false;
        self.sync();
        self.setCursor(.root);
    }

    /// The view is going away or hiding: drop what refers to it.
    pub fn viewGone(self: *Interact, v: *View) void {
        const involved = switch (self.session) {
            .none, .select => false,
            .resize => |r| r.view == v or if (r.group) |g| std.mem.indexOfScalar(*View, g.views[0..g.n], v) != null else false,
            inline else => |s| s.view == v,
        };
        if (involved) self.endSession();
        if (self.settling) |g| if (std.mem.indexOfScalar(*View, g.views[0..g.n], v) != null) self.dropSettling();
        if (std.mem.indexOfScalar(*View, self.selected.items, v)) |i| {
            _ = self.selected.orderedRemove(i);
            v.selected = false;
        }
        if (self.bfs_focused == v) self.bfs_focused = null;
    }

    /// wMouseMoveWindow, from a press at the pointer with `button`.
    pub fn beginMove(self: *Interact, v: *View, button: u32) void {
        self.startMove(v, button, false);
    }

    fn startMove(self: *Interact, v: *View, button: u32, client: bool) void {
        if (self.active() or !v.isMovable()) return;
        if (!v.selected) self.unselectAll();
        var buf: [256]moveres.Edges = undefined;
        const others = self.collectOthers(v, &buf);
        var data = moveres.MoveData.init(gpa, self.edgesOf(v), others) catch return;
        const p = self.pointer();
        data.mouse_x = p[0];
        data.mouse_y = p[1];
        self.session = .{ .move = .{
            .view = v,
            .button = button,
            .press_x = p[0],
            .press_y = p[1],
            .data = data,
            .opaque_move = self.prefs.opaque_move,
            .group = self.selected.items.len > 0,
            .client = client,
        } };
        c.wlr_seat_pointer_clear_focus(self.server.seat);
    }

    /// wMouseResizeWindow. `resizebar` says the press was on the resizebar
    /// and `shift` that Shift was held.
    pub fn beginResize(self: *Interact, v: *View, button: u32, resizebar: bool, shift: bool) void {
        self.startResize(v, button, resizebar, shift, null);
    }

    /// A drag on the window's edge strips, resizing the edges `dirs`.
    pub fn beginEdgeResize(self: *Interact, v: *View, button: u32, dirs: u32) void {
        if (dirs != 0) self.startResize(v, button, false, false, dirs);
    }

    fn startResize(self: *Interact, v: *View, button: u32, resizebar: bool, shift: bool, forced: ?u32) void {
        if (self.active() or !v.isResizable() or v.shaded) return;
        self.unselectAll();
        const p = self.pointer();
        self.session = .{ .resize = .{
            .view = v,
            .button = button,
            .st = moveres.ResizeState.init(v.frame_x, v.frame_y, v.frame.width, v.frame.height, p[0], p[1]),
            .original_fw = v.frame.width,
            .original_fh = v.frame.height,
            .resizebar = resizebar,
            .shift = shift,
            .forced = forced,
            .live = self.prefs.opaque_resize,
        } };
        c.wlr_seat_pointer_clear_focus(self.server.seat);
    }

    /// xdg_toplevel.move: Window Maker leaves _NET_WM_MOVERESIZE
    /// unimplemented, so this behaves as a titlebar drag with the button
    /// the client saw pressed.
    pub fn clientMove(self: *Interact, v: *View) void {
        self.startMove(v, self.last_button, true);
    }

    /// xdg_toplevel.resize with the client's edges.
    pub fn clientResize(self: *Interact, v: *View, edges: u32) void {
        var res: u32 = 0;
        if (edges & c.WLR_EDGE_LEFT != 0) res |= Dir.left;
        if (edges & c.WLR_EDGE_RIGHT != 0) res |= Dir.right;
        if (edges & c.WLR_EDGE_TOP != 0) res |= Dir.up;
        if (edges & c.WLR_EDGE_BOTTOM != 0) res |= Dir.down;
        if (res == 0) return;
        self.startResize(v, self.last_button, false, false, res);
    }

    /// wKeyboardMoveResizeWindow.
    pub fn beginKeyboardMoveResize(self: *Interact, v: *View) void {
        if (self.active()) return;
        const movable = v.isMovable();
        const resizable = v.isResizable();
        if (!movable and !resizable) return;
        if (!v.selected) self.unselectAll();
        const group = self.selected.items.len > 0;
        self.session = .{ .keyboard = .{
            .view = v,
            .st = moveres.KeyboardState.init(v.frame_x, v.frame_y, v.frame.width, v.frame.height, movable, resizable),
            .group = group,
        } };
        if (v.shaded and !group) self.mapPositionDisplay(v, v.frame_x, v.frame_y, v.frame.width, v.frame.height);
        c.wlr_seat_pointer_clear_focus(self.server.seat);
        self.sync();
    }

    /// InteractivePlaceWindow for a new window when WindowPlacement is
    /// manual. Returns false when the window is placed automatically.
    pub fn beginPlace(self: *Interact, v: *View) bool {
        if (self.prefs.window_placement != .manual or self.active()) return false;
        const h = if (v.frame.top_width > 0) self.server.style.titleHeight() else 0;
        var height = v.client_h + h;
        if (v.frame.bottom_width > 0) height += moveres.RESIZEBAR_HEIGHT;
        const p = self.pointer();
        self.session = .{ .place = .{ .view = v, .x = p[0], .y = p[1], .client_w = v.client_w, .client_h = v.client_h, .height = height, .h = h } };
        self.mapPositionDisplay(v, p[0] - @divTrunc(v.client_w, 2), p[1] - @divTrunc(h, 2), v.client_w, height);
        c.wlr_seat_pointer_clear_focus(self.server.seat);
        self.sync();
        return true;
    }

    /// wSelectWindows: the rubber band from a root window press.
    pub fn beginSelect(self: *Interact, button: u32) void {
        if (self.active()) return;
        const p = self.pointer();
        self.unselectAll();
        self.session = .{ .select = .{ .button = button, .xp = p[0], .yp = p[1], .x = p[0], .y = p[1] } };
        self.sync();
    }

    // ---- events ----

    /// Pointer motion. Returns true when a session took it.
    pub fn motion(self: *Interact, time: u32) bool {
        if (!self.active()) return false;
        const p = self.pointer();
        switch (self.session) {
            .none, .keyboard => {},
            .move => {
                if (!moveres.acceptMotion(&self.last_motion, time)) return true;
                self.moveMotion(p[0], p[1]);
            },
            .resize => {
                if (!moveres.acceptMotion(&self.last_motion, time)) return true;
                self.resizeMotion(p[0], p[1]);
            },
            .place => |*pl| {
                if (!moveres.acceptMotion(&self.last_motion, time)) return true;
                pl.x = p[0];
                pl.y = p[1];
                if (self.prefs.move_display == .floating) self.gviewCenter(pl.x, pl.y + @divTrunc(pl.height - pl.h, 2));
                self.showPosition(pl.x - @divTrunc(pl.client_w, 2), pl.y - @divTrunc(pl.h, 2));
            },
            .select => |*sl| {
                if (p[0] < sl.xp) {
                    sl.x = p[0];
                    sl.w = sl.xp - p[0];
                } else {
                    sl.w = p[0] - sl.xp;
                    sl.x = sl.xp;
                }
                if (p[1] < sl.yp) {
                    sl.y = p[1];
                    sl.h = sl.yp - p[1];
                } else {
                    sl.h = p[1] - sl.yp;
                    sl.y = sl.yp;
                }
            },
        }
        self.sync();
        return true;
    }

    fn moveMotion(self: *Interact, px: i32, py: i32) void {
        const m = &self.session.move;
        const v = m.view;
        const b = self.screenBox();
        // Snapping looks at the pointer position of the previous motion.
        const snap = moveres.motionSnap(self.prefs, v.isResizable(), b.width, b.height, m.data.mouse_x, m.data.mouse_y);
        m.data.snap = snap;
        if (m.started) {
            const do_resistance = !m.group and self.prefs.edge_resistance > 0;
            if (m.data.updatePosition(self.prefs, self.headRect(), self.usable(), do_resistance, px, py)) {
                if (m.opaque_move) self.doWindowMove(v, m.group, m.data.real_x - v.frame_x, m.data.real_y - v.frame_y);
                if (!m.group and self.prefs.move_display == .floating)
                    self.gviewCenter(m.data.real_x + @divTrunc(m.data.win_width, 2), m.data.real_y + @divTrunc(m.data.win_height, 2));
                if (!m.group) self.showPosition(m.data.real_x, m.data.real_y);
            }
            // checkWorkspaceChange: against the screen edge the window
            // goes to the next or previous workspace, and the pointer
            // warps to the other side; the warped position is the next
            // motion, which is not checked again.
            if (!m.warped and !self.prefs.no_autowrap) {
                const d = &m.data;
                const old = self.server.workspaces.current;
                if (self.server.workspaces.checkEdgeChange(v, &d.rub_count, d.mouse_x, d.mouse_y, d.omouse_x, d.omouse_y, m.opaque_move)) {
                    if (self.server.workspaces.current != old and self.prefs.edge_resistance > 0 and !m.group) {
                        var buf: [256]moveres.Edges = undefined;
                        // Out of memory keeps resisting the old windows.
                        d.setOthers(gpa, self.edgesOf(v), self.collectOthers(v, &buf)) catch {};
                    }
                    m.warped = true;
                    const q = self.pointer();
                    return self.moveMotion(q[0], q[1]);
                }
            } else m.warped = false;
        } else if (@abs(m.press_x - px) >= moveres.MOVE_THRESHOLD or @abs(m.press_y - py) >= moveres.MOVE_THRESHOLD) {
            if (v.max.maximized != 0) {
                switch (self.prefs.drag_maximized_window) {
                    .restore_geometry => {
                        // Where along the frame the pointer is; a client
                        // can make its window 0 wide.
                        const ratio = std.math.clamp(@as(f32, @floatFromInt(m.data.mouse_x - v.frame_x)) / @as(f32, @floatFromInt(@max(1, v.frame.width))), 0, 1);
                        const new_y = v.frame_y;
                        v.unmaximize();
                        const new_x: i32 = @intFromFloat(@as(f32, @floatFromInt(m.data.mouse_x)) - ratio * @as(f32, @floatFromInt(v.frame.width)));
                        v.moveTo(new_x, new_y);
                        m.data.real_x = v.frame_x;
                        m.data.calc_x = v.frame_x;
                        m.data.real_y = v.frame_y;
                        m.data.calc_y = v.frame_y;
                    },
                    .unmaximize => {
                        v.max.maximized = 0;
                        v.max.old_maximized = 0;
                    },
                    else => {},
                }
            }
            m.started = true;
            if (m.opaque_move) v.frame.setLifted(true);
            self.setCursor(.move);
            if (!m.group) self.mapPositionDisplay(v, m.data.real_x, m.data.real_y, m.data.win_width, m.data.win_height);
        }
    }

    fn resizeMotion(self: *Interact, px: i32, py: i32) void {
        const r = &self.session.resize;
        const v = r.view;
        const vert = v.frame.top_width + v.frame.bottom_width;
        if (r.started) {
            const ow = r.st.fw;
            const oh = r.st.fh;
            const hints = v.sizeHints();
            const maximized = v.max.maximized != 0;
            r.st.motion(px, py, vert, hints, maximized, self.screenSize());
            if (r.group) |g| {
                // Tiled windows: the split lines move, and every window on
                // them follows.
                g.aim(r.st.fx, r.st.fy, r.st.fw, r.st.fh);
                const t = g.rectFor(0, false);
                r.st.fx = t.x;
                r.st.fy = t.y;
                r.st.fw = t.w - g.borders[0];
                r.st.fh = t.h - g.borders[0];
            } else {
                // Ctrl resizes from the centre and Shift keeps the shape, as
                // on macOS, unless the modifier key is Ctrl or Shift on the
                // resizebar asked for a horizontal resize.
                const mods = self.server.modifiers();
                r.centre = mods & ControlMask != 0 and self.server.modMask() & ControlMask == 0;
                const aspect = mods & ShiftMask != 0 and !(r.resizebar and r.shift);
                r.st.shape(vert, r.centre, aspect, hints, maximized, self.screenSize());
                if (!r.centre and !aspect) self.snapResize(r, vert, hints, maximized);
            }
            if (self.prefs.size_display == .floating) self.gviewCenter(r.st.fx + @divTrunc(r.st.fw, 2), r.st.fy + @divTrunc(r.st.fh, 2));
            if (r.st.fw != ow or r.st.fh != oh) self.showGeometry(v, r.st.fx, r.st.fy, r.st.fx + r.st.fw, r.st.fy + r.st.fh);
            if (r.live) {
                self.gviewCenter(r.st.fx + @divTrunc(r.st.fw, 2), r.st.fy + @divTrunc(r.st.fh, 2));
                if (r.group) |g| applyGroup(g) else v.resizeLive(r.st.fx, r.st.fy, r.st.fw, r.st.fh - vert, liveAnchor(r));
            }
        } else if (@abs(r.st.orig_x - px) >= moveres.MOVE_THRESHOLD or @abs(r.st.orig_y - py) >= moveres.MOVE_THRESHOLD) {
            if (r.forced) |f| {
                r.st.res = f;
            } else {
                const bw = v.frame.borderWidth();
                const tx = r.st.orig_x - v.frame_x - bw;
                const ty = r.st.orig_y - v.frame_y - bw;
                var flags: u32 = if (r.resizebar) moveres.RESIZEBAR else 0;
                if (r.resizebar and (r.shift or @abs(r.st.orig_y - py) < moveres.HRESIZE_THRESHOLD)) flags |= moveres.HCONSTRAIN;
                r.st.res = moveres.resizeDirection(v.frame.width, v.frame.resizebar_corner_width, v.client_w, v.client_h, tx, ty, r.st.orig_y - py, flags);
            }
            if (cursors.forResize(r.st.res)) |kind| self.setCursor(kind);
            self.mapGeometryDisplay(v, r.st.fx, r.st.fy, r.st.fw, r.st.fh);
            r.group = self.tileGroup(v, r.st.res);
            r.started = true;
        }
    }

    /// The tiled windows on the split lines through the edges `res` of
    /// tiled window `v`, or null when it is not tiled or nothing tiled is
    /// across those edges.
    fn tileGroup(self: *Interact, v: *View, res: u32) ?*TileGroup {
        self.finishSettling();
        if (!v.isTiled()) return null;
        const g = gpa.create(TileGroup) catch return null;
        g.* = .{ .views = undefined, .rects = undefined, .mins = undefined, .borders = undefined, .n = 1, .across = null, .down = null };
        g.views[0] = v;
        for (self.server.views.items) |o| {
            if (g.n == g.views.len) break;
            if (o == v or !o.isTiled()) continue;
            g.views[g.n] = o;
            g.n += 1;
        }
        for (g.views[0..g.n], 0..) |o, i| {
            const bw = o.frame.borderWidth();
            const hints = o.sizeHints();
            g.borders[i] = 2 * bw;
            g.rects[i] = .{ .x = o.frame_x, .y = o.frame_y, .w = o.frame.width + 2 * bw, .h = o.frame.height + 2 * bw };
            g.mins[i] = .{
                @max(hints.min_w, moveres.MIN_WINDOW_SIZE) + 2 * bw,
                @max(hints.min_h, moveres.MIN_WINDOW_SIZE) + o.frame.top_width + o.frame.bottom_width + 2 * bw,
            };
        }
        const rects = g.rects[0..g.n];
        g.across = if (res & Dir.right != 0) tiling.splitLine(rects, 0, true, true) else if (res & Dir.left != 0) tiling.splitLine(rects, 0, true, false) else null;
        g.down = if (res & Dir.down != 0) tiling.splitLine(rects, 0, false, true) else if (res & Dir.up != 0) tiling.splitLine(rects, 0, false, false) else null;
        if (g.across == null and g.down == null) {
            gpa.destroy(g);
            return null;
        }
        return g;
    }

    /// Resizes the windows on the group's lines towards where the lines
    /// are aimed: the ones growing all the way, the ones shrinking only
    /// as far as the growing ones have drawn, so they overlap for a moment
    /// instead of showing the desktop between them. Once the drag ends
    /// the sizes are the final ones.
    fn applyGroup(g: *const TileGroup) void {
        const on = struct {
            fn f(l: ?tiling.Line, j: usize) bool {
                return if (l) |x| x.has(j) else false;
            }
        }.f;
        for (g.views[0..g.n], 0..) |v, i| {
            if (i != 0 and !on(g.across, i) and !on(g.down, i)) continue;
            const r = g.rectFor(i, !g.force);
            const w = r.w - g.borders[i];
            const h = r.h - g.borders[i] - v.frame.top_width - v.frame.bottom_width;
            const a = g.anchor(i);
            if (g.final) v.endLiveResize(r.x, r.y, w, h, a) else v.resizeLive(r.x, r.y, w, h, a);
        }
    }

    /// The tiled group a resize is moving, or one still settling after it.
    fn activeGroup(self: *Interact) ?*TileGroup {
        return switch (self.session) {
            .resize => |r| (if (r.live) r.group else null) orelse self.settling,
            else => self.settling,
        };
    }

    /// Gives the shrinking windows of a group still settling their final
    /// sizes, without waiting any longer.
    fn finishSettling(self: *Interact) void {
        const g = self.settling orelse return;
        g.force = true;
        applyGroup(g);
        self.dropSettling();
    }

    /// A window committed a size: windows giving up room to it on a split
    /// line may now give up more. A group that has settled is let go.
    pub fn tileCommitted(self: *Interact) void {
        const g = self.activeGroup() orelse return;
        applyGroup(g);
        if (g == self.settling and g.settled()) self.dropSettling();
    }

    fn dropSettling(self: *Interact) void {
        const g = self.settling orelse return;
        self.settling = null;
        gpa.destroy(g);
    }

    /// The frame edges a live resize keeps in place while the client
    /// catches up, and the box they were in.
    fn liveAnchor(r: *const Resize) View.ResizeAnchor {
        return .{ .axes = r.st.anchors(r.centre), .x1 = r.st.rx1, .y1 = r.st.ry1, .x2 = r.st.rx2, .y2 = r.st.ry2 };
    }

    /// Sticks the edges being dragged to the usable area's edges and to
    /// the edges of windows beside them, when they come within
    /// ResizeSnapDistance and the client takes the size. Clients that
    /// resize in steps, such as terminals, are left to their steps.
    fn snapResize(self: *Interact, r: *Resize, vert: i32, hints: moveres.Hints, maximized: bool) void {
        const dist = self.prefs.resize_snap;
        if (dist <= 0 or (!maximized and (hints.w_inc > 1 or hints.h_inc > 1))) return;
        const s = self.server;
        const v = r.view;
        const bw = v.frame.borderWidth();
        const st = &r.st;
        const ow = st.fw + 2 * bw;
        const oh = st.fh + 2 * bw;
        var xs: [64]i32 = undefined;
        var ys: [64]i32 = undefined;
        var nx: usize = 2;
        var ny: usize = 2;
        const head = s.heads().forRect(.{ .x = st.fx, .y = st.fy, .w = ow, .h = oh });
        const a = s.headUsable(head).windows;
        xs[0..2].* = .{ a.x1, a.x2 };
        ys[0..2].* = .{ a.y1, a.y2 };
        for (s.views.items) |o| {
            if (o == v or !o.isVisible()) continue;
            const obw = o.frame.borderWidth();
            const ox = o.frame_x;
            const oy = o.frame_y;
            const ow2 = o.frame.width + 2 * obw;
            const oh2 = o.frame.height + 2 * obw;
            // Only windows beside it on the other axis.
            if (nx + 2 <= xs.len and oy < st.fy + oh + dist and oy + oh2 > st.fy - dist) {
                xs[nx..][0..2].* = .{ ox, ox + ow2 };
                nx += 2;
            }
            if (ny + 2 <= ys.len and ox < st.fx + ow + dist and ox + ow2 > st.fx - dist) {
                ys[ny..][0..2].* = .{ oy, oy + oh2 };
                ny += 2;
            }
        }
        const before = st.*;
        st.snap(bw, dist, xs[0..nx], ys[0..ny]);
        var w = st.fw;
        var h = st.fh - vert;
        moveres.constrainSize(hints, maximized, self.screenSize(), &w, &h);
        if (w != st.fw or h + vert != st.fh) st.* = before;
    }

    /// The keyboard's modifiers changed: a resize takes up Ctrl and Shift
    /// at once.
    pub fn modifiersChanged(self: *Interact) void {
        if (self.session != .resize or !self.session.resize.started) return;
        const p = self.pointer();
        self.resizeMotion(p[0], p[1]);
        self.sync();
    }

    /// A button press or release. A press during a session belongs to it
    /// (returns true). A release returns true when it ended a session.
    pub fn buttonEvent(self: *Interact, button: u32, pressed: bool) bool {
        if (pressed and !self.active()) {
            self.last_button = button;
            return false;
        }
        switch (self.session) {
            .none => return false,
            .keyboard => {
                // Any button ends a keyboard move without applying it.
                self.finishKeyboard(false);
                return pressed;
            },
            .place => |pl| {
                if (!pressed) return false;
                const v = pl.view;
                var x = pl.x - @divTrunc(pl.client_w, 2);
                var y = pl.y - @divTrunc(pl.h, 2);
                // PlaceWindow clips the result to the usable area with the
                // client size.
                const a = self.server.windowArea(self.server.heads().forPointer());
                if (x + pl.client_w > a.x2) x = a.x2 - pl.client_w;
                if (x < a.x1) x = a.x1;
                if (y + pl.client_h > a.y2) y = a.y2 - pl.client_h;
                if (y < a.y1) y = a.y1;
                self.endSession();
                v.frame_x = x;
                v.frame_y = y;
                v.show();
                return true;
            },
            .move => |*m| {
                if (pressed) return true;
                if (m.button != 0 and button != m.button) return false;
                const v = m.view;
                const started = m.started;
                const snap = m.data.snap;
                if (started) {
                    if (snap != .none) {
                        m.data.snap = .none;
                    } else if (!m.opaque_move) {
                        self.doWindowMove(v, m.group, m.data.real_x - v.frame_x, m.data.real_y - v.frame_y);
                    }
                }
                const opaque_move = m.opaque_move;
                self.endSession();
                if (started) {
                    const dirs = moveres.snapDirections(self.prefs, snap);
                    if (dirs != 0) v.handleMaximize(dirs);
                    if (!opaque_move) self.server.focusView(v);
                    v.updateSavedGeometry();
                }
                return true;
            },
            .resize => |*r| {
                if (pressed) return true;
                if (r.button != 0 and button != r.button) return false;
                const v = r.view;
                const st = r.st;
                const started = r.started;
                // Tiled windows stay tiled along the lines they moved, so
                // dragging one away still restores its old size.
                const group = r.group;
                r.group = null;
                const across = if (group) |g| g.across != null else false;
                const down = if (group) |g| g.down != null else false;
                const cleared = moveres.resizeClearsMax(st.fw != r.original_fw and !across, st.fh != r.original_fh and !down);
                const live = r.live;
                const anchor = liveAnchor(r);
                self.endSession();
                if (started) {
                    v.max.maximized &= ~cleared;
                    const h = st.fh - v.frame.top_width - v.frame.bottom_width;
                    if (group) |g| {
                        // The shrinking windows keep waiting for the
                        // growing ones after the button goes up.
                        g.final = true;
                        applyGroup(g);
                        if (g.settled()) gpa.destroy(g) else self.settling = g;
                    } else if (live) v.endLiveResize(st.fx, st.fy, st.fw, h, anchor) else v.configure(st.fx, st.fy, st.fw, h);
                } else if (group) |g| gpa.destroy(g);
                return true;
            },
            .select => |sl| {
                if (pressed) return true;
                if (button != sl.button) return false;
                self.endSession();
                self.selectInside(sl.x, sl.y, sl.x + sl.w, sl.y + sl.h);
                return true;
            },
        }
    }

    /// selectWindowsInside.
    fn selectInside(self: *Interact, x1: i32, y1: i32, x2: i32, y2: i32) void {
        const views = self.server.views.items;
        var i = views.len;
        while (i > 0) {
            i -= 1;
            const v = views[i];
            if (!v.isVisible()) continue;
            if (v.frame_x >= x1 and v.frame_y >= y1 and v.frame.width + v.frame_x <= x2 and v.frame.height + v.frame_y <= y2)
                self.selectWindow(v, true);
        }
    }

    /// A key event from a keyboard. Keys belong to a running session.
    pub fn keyEvent(self: *Interact, kb: *c.struct_wlr_keyboard, keycode: u32, pressed: bool, time: u32) bool {
        if (!self.active()) return false;
        if (self.server.protocols.overlayHoldsKeyboard()) return false;
        if (!pressed) return true;
        var syms: [*c]const c.xkb_keysym_t = null;
        const n = c.xkb_keymap_key_get_syms_by_level(kb.keymap, keycode + 8, 0, 0, &syms);
        const sym: u32 = if (n > 0) syms[0] else 0;
        const shift = sym == c.XKB_KEY_Shift_L or sym == c.XKB_KEY_Shift_R;
        switch (self.session) {
            .none, .select => {},
            .move => |*m| if (shift and m.started and !m.group) {
                const v = m.view;
                self.cyclePositionDisplay(v, m.data.real_x, m.data.real_y, m.data.win_width, m.data.win_height);
            },
            .resize => |*r| if (shift and r.started and !self.prefs.opaque_resize) {
                self.cycleGeometryDisplay(r.view, r.st.fx, r.st.fy, r.st.fw, r.st.fh);
                self.showGeometry(r.view, r.st.fx, r.st.fy, r.st.fx + r.st.fw, r.st.fy + r.st.fh);
            },
            .place => |*p| if (shift) {
                const x = p.x - @divTrunc(p.client_w, 2);
                const y = p.y - @divTrunc(p.h, 2);
                self.cyclePositionDisplay(p.view, x, y, p.client_w, p.height);
            },
            .keyboard => self.keyboardKey(sym, shift, time),
        }
        self.sync();
        return true;
    }

    fn keyboardKey(self: *Interact, sym: u32, shift: bool, time: u32) void {
        const k = &self.session.keyboard;
        const v = k.view;
        const st = &k.st;
        const key: moveres.KeyboardState.Key = if (shift) .shift else switch (sym) {
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => .enter,
            c.XKB_KEY_Escape => .escape,
            c.XKB_KEY_Up, c.XKB_KEY_KP_Up, c.XKB_KEY_k => .up,
            c.XKB_KEY_Down, c.XKB_KEY_KP_Down, c.XKB_KEY_j => .down,
            c.XKB_KEY_Left, c.XKB_KEY_KP_Left, c.XKB_KEY_h => .left,
            c.XKB_KEY_Right, c.XKB_KEY_KP_Right, c.XKB_KEY_l => .right,
            else => .other,
        };
        const vert = v.frame.top_width + v.frame.bottom_width;
        const control = self.server.modifiers() & ControlMask != 0;
        const was_ctrl = st.ctrlmode;
        const out = st.key(key, time, control, v.shaded, vert, v.sizeHints(), v.max.maximized != 0, self.screenSize(), self.prefs);
        if (st.ctrlmode and !was_ctrl and st.movable and st.resizable) {
            self.unselectAll();
            k.group = false;
        }
        if (out == .cycle_display) {
            if (st.ctrlmode) {
                self.cycleGeometryDisplay(v, st.src_x + st.off_x, st.src_y + st.off_y, st.ww, st.wh);
            } else {
                self.cyclePositionDisplay(v, st.src_x + st.off_x, st.src_y + st.off_y, st.ww, st.wh);
            }
        }
        // CycleWorkspaces would carry the window to the next workspace;
        // without workspaces the offset wraps around the screen.
        if (self.prefs.ws_cycle and out != .cycle_display) _ = st.wrapStep(self.screenBox().width);

        const x = st.src_x + st.off_x;
        const y = st.src_y + st.off_y;
        if (v.shaded and !k.group) {
            self.gviewCenter(x + @divTrunc(st.w, 2), y + @divTrunc(st.h, 2));
        } else if (st.ctrlmode) {
            self.gview.mapped = false;
            self.mapGeometryDisplay(v, x, y, st.ww, st.wh);
        } else if (!k.group) {
            self.gview.mapped = false;
            self.mapPositionDisplay(v, x, y, st.ww, st.wh);
        }
        if (st.ctrlmode) {
            self.showGeometry(v, x, y, x + st.ww, y + st.wh);
        } else if (!k.group) {
            self.showPosition(x, y);
        }
        if (self.prefs.opaque_move_resize_keyboard) v.configure(x, y, st.ww, st.wh - vert);
        switch (out) {
            .accept => self.finishKeyboard(true),
            .cancel => self.finishKeyboard(false),
            else => {},
        }
    }

    fn finishKeyboard(self: *Interact, accept: bool) void {
        const k = self.session.keyboard;
        const v = k.view;
        const st = k.st;
        self.endSession();
        if (accept) {
            const x = st.src_x + st.off_x;
            const y = st.src_y + st.off_y;
            if (v.shaded or k.group) {
                if (!k.group) v.moveTo(x, y) else self.doWindowMove(v, true, st.off_x, st.off_y);
            } else {
                v.max.maximized &= ~moveres.resizeClearsMax(st.ww != st.original_w, st.wh != st.original_h);
                v.configure(x, y, st.ww, st.wh - v.frame.top_width - v.frame.bottom_width);
            }
            self.server.focusView(v);
        }
        v.updateSavedGeometry();
    }

    // ---- window actions for key bindings and menus ----

    /// The WKBD_* window actions of event.c handled here, on the focused
    /// window `v`. Returns false for an unknown action.
    pub fn windowAction(self: *Interact, name: []const u8, v: *View) bool {
        const Action = struct { name: []const u8, dirs: u32 };
        const maxes = [_]Action{
            .{ .name = "maximize", .dirs = Max.vertical | Max.horizontal },
            .{ .name = "vmaximize", .dirs = Max.vertical },
            .{ .name = "hmaximize", .dirs = Max.horizontal },
            .{ .name = "central", .dirs = Max.central },
            .{ .name = "lhmaximize", .dirs = Max.vertical | Max.lefthalf },
            .{ .name = "rhmaximize", .dirs = Max.vertical | Max.righthalf },
            .{ .name = "thmaximize", .dirs = Max.horizontal | Max.tophalf },
            .{ .name = "bhmaximize", .dirs = Max.horizontal | Max.bottomhalf },
            .{ .name = "ltcmaximize", .dirs = Max.lefthalf | Max.tophalf },
            .{ .name = "rtcmaximize", .dirs = Max.righthalf | Max.tophalf },
            .{ .name = "lbcmaximize", .dirs = Max.lefthalf | Max.bottomhalf },
            .{ .name = "rbcmaximize", .dirs = Max.righthalf | Max.bottomhalf },
            .{ .name = "maximus", .dirs = Max.maximus },
        };
        const usable_now = v.mapped and v.focused;
        for (maxes) |a| if (std.mem.eql(u8, name, a.name)) {
            if (usable_now and v.isResizable()) v.handleMaximize(a.dirs | Max.keyboard);
            return true;
        };
        if (std.mem.eql(u8, name, "keep_on_top")) {
            if (usable_now) v.changeLevel(if (v.level != .floating) .floating else .normal);
        } else if (std.mem.eql(u8, name, "keep_at_bottom")) {
            if (usable_now) v.changeLevel(if (v.level != .sunken) .sunken else .normal);
        } else if (std.mem.eql(u8, name, "move_resize")) {
            if (usable_now) self.beginKeyboardMoveResize(v);
        } else if (std.mem.eql(u8, name, "select")) {
            if (usable_now) self.toggleSelect(v);
        } else if (std.mem.eql(u8, name, "fullscreen")) {
            if (v.mapped) v.setFullscreen(!v.fullscreen);
        } else return false;
        self.sync();
        return true;
    }

    // ---- the control socket's `wm` commands ----

    /// `wm action NAME`, `wm set OPTION VALUE`, `wm geometry`.
    pub fn runCommand(self: *Interact, it: anytype) []const u8 {
        const sub = it.next() orelse return "error: usage: wm action|set|geometry ...";
        if (std.mem.eql(u8, sub, "action")) {
            const name = it.next() orelse return "error: usage: wm action NAME";
            const v = self.server.focused orelse return "error: no focused window";
            return if (self.windowAction(name, v)) "ok" else "error: unknown action";
        } else if (std.mem.eql(u8, sub, "set")) {
            const key = it.next() orelse return "error: usage: wm set OPTION VALUE";
            const val = it.next() orelse return "error: usage: wm set OPTION VALUE";
            return self.setOption(key, val);
        } else if (std.mem.eql(u8, sub, "geometry")) {
            const v = self.server.focused orelse return "error: no focused window";
            return std.fmt.bufPrint(&self.reply, "{d} {d} {d} {d} {d}", .{ v.frame_x, v.frame_y, v.client_w, v.client_h, v.max.maximized }) catch "error";
        }
        return "error: unknown wm command";
    }

    fn setOption(self: *Interact, key: []const u8, val: []const u8) []const u8 {
        const p = &self.prefs;
        const yes = std.ascii.eqlIgnoreCase(val, "yes") or std.mem.eql(u8, val, "1");
        const Bool = struct { key: []const u8, field: []const u8 };
        const bools = [_]Bool{
            .{ .key = "OpaqueMove", .field = "opaque_move" },
            .{ .key = "OpaqueResize", .field = "opaque_resize" },
            .{ .key = "OpaqueMoveResizeKeyboard", .field = "opaque_move_resize_keyboard" },
            .{ .key = "Attraction", .field = "attract" },
            .{ .key = "WindowSnapping", .field = "window_snapping" },
            .{ .key = "DontLinkWorkspaces", .field = "no_autowrap" },
            .{ .key = "CycleWorkspaces", .field = "ws_cycle" },
            .{ .key = "AdvanceToNewWorkspace", .field = "ws_advance" },
            .{ .key = "AlternativeHalfMaximized", .field = "alt_half_maximize" },
            .{ .key = "SnapToTopMaximizesFullscreen", .field = "snap_to_top_maximizes_fullscreen" },
        };
        inline for (bools) |b| if (std.mem.eql(u8, key, b.key)) {
            @field(p, b.field) = yes;
            return "ok";
        };
        if (std.mem.eql(u8, key, "EdgeResistance")) {
            const n = std.fmt.parseInt(i32, val, 10) catch return "error: bad number";
            if (n < 0 or n > 1000) return "error: EdgeResistance is 0 to 1000";
            p.edge_resistance = n;
        } else if (std.mem.eql(u8, key, "MoveDisplay") or std.mem.eql(u8, key, "ResizeDisplay")) {
            const d: moveres.Display = if (std.ascii.eqlIgnoreCase(val, "line")) .line else if (std.ascii.eqlIgnoreCase(val, "center")) .center else if (std.ascii.eqlIgnoreCase(val, "corner")) .corner else if (std.ascii.eqlIgnoreCase(val, "floating")) .floating else if (std.ascii.eqlIgnoreCase(val, "none")) .none else return "error: bad display";
            if (key[0] == 'M') p.move_display = d else p.size_display = d;
        } else if (std.mem.eql(u8, key, "WindowPlacement")) {
            p.window_placement = if (std.ascii.eqlIgnoreCase(val, "manual")) .manual else if (std.ascii.eqlIgnoreCase(val, "auto")) .auto else return "error: only manual and auto";
        } else if (std.mem.eql(u8, key, "DragMaximizedWindow")) {
            p.drag_maximized_window = if (std.ascii.eqlIgnoreCase(val, "move")) .move else if (std.ascii.eqlIgnoreCase(val, "restoregeometry")) .restore_geometry else if (std.ascii.eqlIgnoreCase(val, "unmaximize")) .unmaximize else if (std.ascii.eqlIgnoreCase(val, "nomove")) .no_move else return "error: bad value";
        } else return "error: unknown option";
        return "ok";
    }
};
