//! The overview, as macOS's Mission Control shows windows: a four-finger
//! swipe (up, unless SwipeUpAction says otherwise) or OverviewKey (the
//! window overview key) hides the windows on the current workspace and
//! shows copies of them side by side over the dimmed desktop, each head's
//! on that head. Each has its window's title under it. Clicking one closes
//! the overview and raises and focuses its window, as Return does for the
//! one the arrow keys or the pointer chose; Escape, OverviewKey, another
//! swipe or a click anywhere else closes it. The copies show what the
//! windows showed when it opened. wm/overview.zig lays them out.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const morph = @import("morph.zig");
const layout = @import("wm/overview.zig");
const Server = @import("server.zig").Server;
const keybind = @import("keybind.zig");
const View = @import("view.zig").View;
const gpa = @import("alloc.zig").gpa;
const buffer = @import("render/buffer.zig");
const font = @import("wstk").font;
const wings = @import("wstk").wings;
const widgets = @import("wstk").widgets;

const Rect = layout.Rect;

const anim_ms = 250;
/// The dimming rectangle's alpha once open.
const dim_alpha = 0.5;
/// The width of the border, in the accent colour, around the thumbnail
/// under the pointer.
const highlight_width = 4;
/// A title's space from its thumbnail, and its padding.
const label_gap = 8;
const label_pad_x = 8;
const label_pad_y = 3;

const RectF = struct { x: f32, y: f32, w: f32, h: f32 };

/// Puts the pieces of a copy of a window whose frame was `base` into `r`,
/// all scaled alike.
const Scaled = struct {
    base: Rect,
    r: RectF,

    pub fn box(m: Scaled, p: *const morph.Piece) [4]f32 {
        const kx = m.r.w / @as(f32, @floatFromInt(@max(m.base.w, 1)));
        const ky = m.r.h / @as(f32, @floatFromInt(@max(m.base.h, 1)));
        return .{ m.r.x + p.x * kx, m.r.y + p.y * ky, m.r.x + (p.x + p.w) * kx, m.r.y + (p.y + p.h) * ky };
    }
};

const Thumb = struct {
    v: *View,
    copy: morph.Copy,
    /// The window's frame when it was copied.
    frame: Rect,
    slot: Rect = .{},
    /// Its title, under the slot, shown once the overview is open.
    label: ?*scene.Buffer = null,

    /// Where it shows `at` of the way from its window to its slot.
    fn rect(t: *const Thumb, at: f32) RectF {
        const a = t.frame;
        const b = t.slot;
        return .{
            .x = mix(a.x, b.x, at),
            .y = mix(a.y, b.y, at),
            .w = mix(a.w, b.w, at),
            .h = mix(a.h, b.h, at),
        };
    }

    fn contains(t: *const Thumb, at: f32, x: f64, y: f64) bool {
        const r = t.rect(at);
        return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
    }
};

fn mix(a: i32, b: i32, t: f32) f32 {
    const fa: f32 = @floatFromInt(a);
    return fa + (@as(f32, @floatFromInt(b)) - fa) * t;
}

pub const Overview = struct {
    server: *Server,
    phase: enum { idle, opening, open, closing } = .idle,
    tree: ?*scene.Tree = null,
    dim: ?*scene.Rect = null,
    /// The border's top, bottom, left and right edges, drawn over the
    /// thumbnail's shadow.
    highlight: ?*scene.Tree = null,
    edges: [4]*scene.Rect = undefined,
    thumbs: std.ArrayList(Thumb) = .empty,
    /// How far the thumbnails are from their windows (0) to their slots
    /// (1), and where the running animation started and goes.
    at: f32 = 0,
    from: f32 = 0,
    to: f32 = 0,
    clock: morph.Clock = undefined,
    timer: ?*c.struct_wl_event_source = null,
    /// The thumbnail under the pointer or chosen with the arrow keys.
    hover: ?usize = null,
    /// The window to raise and focus once the overview is gone.
    chosen: ?*View = null,
    reply: [2048]u8 = undefined,

    pub fn init(o: *Overview, s: *Server) void {
        o.* = .{ .server = s };
        o.timer = c.wl_event_loop_add_timer(s.loop, onTimer, o);
    }

    /// At exit: frees the copies and leaves the windows, which are going
    /// too, alone.
    pub fn deinit(o: *Overview) void {
        if (o.timer) |t| _ = c.wl_event_source_remove(t);
        o.timer = null;
        for (o.thumbs.items) |*t| t.copy.destroy();
        o.thumbs.deinit(gpa);
        if (o.tree) |t| t.node().destroy();
        o.* = .{ .server = o.server };
    }

    pub fn active(o: *const Overview) bool {
        return o.phase != .idle;
    }

    /// Shows the windows on the current workspace; while closing, goes
    /// back to showing them.
    pub fn open(o: *Overview) void {
        const s = o.server;
        switch (o.phase) {
            .opening, .open => return,
            .closing => {
                o.chosen = null;
                o.phase = .opening;
                return o.animate(1);
            },
            .idle => {},
        }
        if (s.protocols.locked or s.protocols.overlayHoldsKeyboard()) return;
        // Copies of windows still morphing would show the old geometry.
        s.anim.finishNow();
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, null, &box);
        const tree = scene.Tree.create(s.level(.overlay)) orelse return;
        o.tree = tree;
        const clear = [4]f32{ 0, 0, 0, 0 };
        o.dim = scene.Rect.create(tree, box.width, box.height, &clear);
        if (o.dim) |d| d.node().setPosition(box.x, box.y);
        if (scene.Tree.create(tree)) |h| {
            o.highlight = h;
            h.node().setEnabled(false);
            for (&o.edges) |*e| e.* = scene.Rect.create(h, 0, 0, &clear) orelse {
                h.node().destroy();
                o.highlight = null;
                break;
            };
        }
        // Least recently focused first, so the focused one is on top.
        for (s.views.items) |v| {
            if (!v.isVisible()) continue;
            var copy = morph.Copy.create(v) orelse continue;
            const f = copy.base;
            o.thumbs.append(gpa, .{ .v = v, .copy = copy, .frame = .{ .x = f.x, .y = f.y, .w = f.w, .h = f.h } }) catch {
                copy.destroy();
                continue;
            };
            copy.tree.node().reparent(tree);
        }
        if (o.thumbs.items.len == 0) return o.teardown();
        const heads = s.heads();
        for (0..heads.count()) |h| {
            var idx: [layout.max_windows]usize = undefined;
            var frames: [layout.max_windows]Rect = undefined;
            var n: usize = 0;
            for (o.thumbs.items, 0..) |*t, i| {
                if (n == idx.len or s.viewHead(t.v) != h) continue;
                idx[n] = i;
                frames[n] = t.frame;
                n += 1;
            }
            var slots: [layout.max_windows]Rect = undefined;
            const a = s.windowArea(h);
            layout.layout(.{ .x1 = a.x1, .y1 = a.y1, .x2 = a.x2, .y2 = a.y2 }, frames[0..n], o.labelHeight() + label_gap, slots[0..n]);
            for (idx[0..n], slots[0..n]) |i, r| o.thumbs.items[i].slot = r;
        }
        // Past the most a head shows: they stay where they are.
        for (o.thumbs.items) |*t| {
            if (t.slot.w == 0) t.slot = t.frame;
            t.v.tree.node().setEnabled(false);
            o.makeLabel(t);
        }
        c.wlr_seat_pointer_clear_focus(s.seat);
        o.at = 0;
        o.hover = null;
        o.chosen = null;
        o.phase = .opening;
        o.animate(1);
    }

    /// Slides the copies back to their windows, then raises and focuses
    /// `chosen`.
    pub fn close(o: *Overview, chosen: ?*View) void {
        if (o.phase == .idle or o.phase == .closing) return;
        o.chosen = chosen;
        if (chosen) |v| for (o.thumbs.items) |*t| {
            if (t.v == v) t.copy.tree.node().raiseToTop();
        };
        o.hover = null;
        o.phase = .closing;
        o.animate(0);
    }

    /// Ends it at once, without choosing a window.
    pub fn closeNow(o: *Overview) void {
        if (o.phase == .idle) return;
        o.chosen = null;
        o.teardown();
    }

    /// The window is going away.
    pub fn viewGone(o: *Overview, v: *View) void {
        if (o.chosen == v) o.chosen = null;
        for (o.thumbs.items, 0..) |*t, i| {
            if (t.v != v) continue;
            t.copy.destroy();
            if (t.label) |l| l.node().destroy();
            _ = o.thumbs.orderedRemove(i);
            o.hover = null;
            break;
        }
        if (o.phase != .idle and o.thumbs.items.len == 0) o.closeNow();
    }

    fn animate(o: *Overview, to: f32) void {
        o.from = o.at;
        o.to = to;
        o.clock = morph.Clock.init(o.server, anim_ms);
        o.step();
    }

    fn step(o: *Overview) void {
        const t = o.clock.next() orelse return o.settled();
        o.at = o.from + (o.to - o.from) * morph.easeOutCubic(t);
        o.show();
        const ms = @max(1, morph.stepUs(o.server) / 1000);
        if (o.timer) |tm| _ = c.wl_event_source_timer_update(tm, @intCast(ms));
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const o: *Overview = @ptrCast(@alignCast(data));
        if (o.phase == .opening or o.phase == .closing) o.step();
        return 0;
    }

    fn settled(o: *Overview) void {
        switch (o.phase) {
            .opening => {
                o.phase = .open;
                o.updateHover();
                o.show();
            },
            .closing => o.teardown(),
            else => {},
        }
    }

    /// Shows the windows again and frees the copies.
    fn teardown(o: *Overview) void {
        const s = o.server;
        if (o.timer) |t| _ = c.wl_event_source_timer_update(t, 0);
        for (o.thumbs.items) |*t| {
            t.v.tree.node().setEnabled(t.v.isVisible());
            t.copy.destroy();
        }
        o.thumbs.clearRetainingCapacity();
        if (o.tree) |t| t.node().destroy();
        o.tree = null;
        o.dim = null;
        o.highlight = null;
        o.hover = null;
        o.at = 0;
        o.phase = .idle;
        const chosen = o.chosen;
        o.chosen = null;
        if (chosen) |v| s.menus.makeWindowVisible(v);
        s.processMotion(nowMs());
    }

    fn labelFont(o: *const Overview) *font.WMFont {
        return o.server.ui.info_font;
    }

    fn labelHeight(o: *const Overview) i32 {
        return @as(i32, @intCast(o.labelFont().height)) + 2 * label_pad_y;
    }

    /// The title under the thumbnail, white on a dark plate no wider than
    /// the thumbnail, shortened with an ellipsis to fit.
    fn makeLabel(o: *Overview, t: *Thumb) void {
        const tree = o.tree orelse return;
        const f = o.labelFont();
        const title: []const u8 = if (t.v.frame.title) |s| s else "";
        var short_buf: [256]u8 = undefined;
        const short = widgets.fit(f, title, @max(t.slot.w - 2 * label_pad_x, 1), &short_buf);
        const w = @min(wings.textWidth(f, short) + 2 * label_pad_x, @max(t.slot.w, 2 * label_pad_x));
        const h = o.labelHeight();
        const x = t.slot.x + @divTrunc(t.slot.w - w, 2);
        const y = t.slot.y + t.slot.h + label_gap;
        const chrome = buffer.chromeFor(x, y, w, h);
        const pb = chrome.create(@intCast(w), @intCast(h)) catch return;
        defer pb.drop();
        const cv = pb.canvas();
        cv.fill(.{ .w = w, .h = h }, .{ .r = 0x20, .g = 0x20, .b = 0x24 });
        wings.drawString(cv, f, .{ .r = 0xff, .g = 0xff, .b = 0xff }, label_pad_x, label_pad_y, short);
        const node = scene.Buffer.create(tree, null) orelse return;
        pb.present(node);
        chrome.place(node.node(), x, y);
        node.node().setEnabled(false);
        t.label = node;
    }

    fn show(o: *Overview) void {
        if (o.dim) |d| {
            const a: f32 = dim_alpha * o.at;
            d.setColor(&.{ 0, 0, 0, a });
        }
        for (o.thumbs.items) |*t| {
            t.copy.place(Scaled{ .base = t.frame, .r = t.rect(o.at) }, 1);
            if (t.label) |l| l.node().setEnabled(o.phase == .open);
        }
        const h = o.highlight orelse return;
        const i = o.hover orelse return h.node().setEnabled(false);
        const r = o.thumbs.items[i].rect(o.at);
        const x: i32 = @intFromFloat(@round(r.x));
        const y: i32 = @intFromFloat(@round(r.y));
        // The frame's size leaves out its border, which the copy shows at
        // the thumbnail's scale.
        const t = &o.thumbs.items[i];
        const border: f32 = @floatFromInt(2 * t.v.frame.borderWidth());
        const scale = r.w / @as(f32, @floatFromInt(@max(t.frame.w, 1)));
        const w: i32 = @intFromFloat(@round(r.w + border * scale));
        const ht: i32 = @intFromFloat(@round(r.h + border * scale));
        const bw = highlight_width;
        // The edges go around the frame, over its shadow, which reaches
        // further on some sides than others.
        const boxes = [4][4]i32{
            .{ x - bw, y - bw, w + 2 * bw, bw },
            .{ x - bw, y + ht, w + 2 * bw, bw },
            .{ x - bw, y, bw, ht },
            .{ x + w, y, bw, ht },
        };
        const a = o.server.ui.palette.accent_bottom;
        const col = [4]f32{ @as(f32, @floatFromInt(a.r)) / 255, @as(f32, @floatFromInt(a.g)) / 255, @as(f32, @floatFromInt(a.b)) / 255, 1 };
        for (o.edges, boxes) |e, b| {
            e.setColor(&col);
            e.setSize(b[2], b[3]);
            e.node().setPosition(b[0], b[1]);
        }
        h.node().placeAbove(o.thumbs.items[i].copy.tree.node());
        h.node().setEnabled(true);
    }

    /// The thumbnail under the pointer, the top one where they overlap.
    fn thumbAt(o: *const Overview) ?usize {
        const x = o.server.cursor.x;
        const y = o.server.cursor.y;
        var i = o.thumbs.items.len;
        while (i > 0) {
            i -= 1;
            if (o.thumbs.items[i].contains(o.at, x, y)) return i;
        }
        return null;
    }

    fn setHover(o: *Overview, i: ?usize) void {
        if (i == o.hover) return;
        o.hover = i;
        o.show();
    }

    fn updateHover(o: *Overview) void {
        o.setHover(if (o.phase == .open) o.thumbAt() else null);
    }

    // ---- input, which the overview takes while it shows ----

    pub fn handleMotion(o: *Overview) bool {
        if (o.phase == .idle) return false;
        o.updateHover();
        return true;
    }

    /// A press on a thumbnail chooses its window; any other closes it.
    pub fn handleButton(o: *Overview, button: u32, pressed: bool) bool {
        if (o.phase == .idle) return false;
        if (!pressed or o.phase == .closing) return true;
        const i = o.thumbAt();
        o.close(if (button == c.BTN_LEFT and i != null) o.thumbs.items[i.?].v else null);
        return true;
    }

    pub fn handleAxis(o: *Overview) bool {
        return o.phase != .idle;
    }

    /// Escape and the key that opens it (OverviewKey) close it; the arrow
    /// keys move the choice, starting from the focused window; Return
    /// chooses it, else the focused window.
    pub fn handleKey(o: *Overview, kb: *c.struct_wlr_keyboard, keycode: u32, pressed: bool) bool {
        if (o.phase == .idle) return false;
        if (!pressed) return true;
        const st = kb.xkb_state orelse return true;
        const ks = c.xkb_state_key_get_one_sym(st, keycode + 8);
        if (kb.keymap) |keymap| {
            const mods = c.wlr_keyboard_get_modifiers(kb) & keybind.modifiers_mask;
            if (keybind.lookup(&o.server.settings.defaults, keymap, keycode + 8, mods) == .overview) {
                o.close(null);
                return true;
            }
        }
        const dir: ?layout.Dir = switch (ks) {
            c.XKB_KEY_Left, c.XKB_KEY_KP_Left => .left,
            c.XKB_KEY_Right, c.XKB_KEY_KP_Right => .right,
            c.XKB_KEY_Up, c.XKB_KEY_KP_Up => .up,
            c.XKB_KEY_Down, c.XKB_KEY_KP_Down => .down,
            else => null,
        };
        if (ks == c.XKB_KEY_Escape) {
            o.close(null);
        } else if (ks == c.XKB_KEY_Return or ks == c.XKB_KEY_KP_Enter) {
            o.close(if (o.hover) |i| o.thumbs.items[i].v else o.server.focused);
        } else if (dir) |d| {
            if (o.phase == .open) o.move(d);
        }
        return true;
    }

    /// Moves the choice to the next thumbnail in `dir`; with none chosen,
    /// chooses the focused window's, else the top one.
    fn move(o: *Overview, dir: layout.Dir) void {
        const items = o.thumbs.items;
        const from = o.hover orelse {
            for (items, 0..) |*t, i| if (t.v == o.server.focused) return o.setHover(i);
            return o.setHover(items.len - 1);
        };
        var slots: [layout.max_windows]Rect = undefined;
        const n = @min(items.len, slots.len);
        if (from >= n) return;
        for (items[0..n], 0..) |*t, i| slots[i] = t.slot;
        if (layout.neighbour(slots[0..n], from, dir)) |i| o.setHover(i);
    }

    // ---- the control socket ----

    /// `overview` lists each thumbnail's window frame and slot, from the
    /// bottom one up, as `X Y W H X Y W H` separated by commas, or
    /// `closed`; `overview chosen` the chosen one's window frame as `X Y`,
    /// or `none`; `overview open` and `overview close` open and close it.
    pub fn runCommand(o: *Overview, it: anytype) []const u8 {
        if (it.next()) |sub| {
            if (std.mem.eql(u8, sub, "open")) {
                o.open();
            } else if (std.mem.eql(u8, sub, "close")) {
                o.close(null);
            } else if (std.mem.eql(u8, sub, "chosen")) {
                const i = o.hover orelse return "none";
                const f = o.thumbs.items[i].frame;
                return std.fmt.bufPrint(&o.reply, "{d} {d}", .{ f.x, f.y }) catch "error";
            } else return "error: usage: overview [open|close|chosen]";
            return "ok";
        }
        if (o.phase == .idle) return "closed";
        var w: std.Io.Writer = .fixed(&o.reply);
        for (o.thumbs.items, 0..) |*t, i| {
            const f = t.frame;
            const r = t.slot;
            w.print("{s}{d} {d} {d} {d} {d} {d} {d} {d}", .{ if (i > 0) ", " else "", f.x, f.y, f.w, f.h, r.x, r.y, r.w, r.h }) catch return "error: too many windows";
        }
        return w.buffered();
    }
};

fn nowMs() u32 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @truncate(@as(u64, @intCast(ts.tv_sec)) * 1000 + @as(u64, @intCast(ts.tv_nsec)) / 1_000_000);
}
