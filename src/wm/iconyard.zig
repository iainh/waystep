//! The icon yard and the other pure pieces of Window Maker's icon code:
//! PlaceIcon's slot map (placement.c), wArrangeIcons' slot walk
//! (actions.c), the iconify animation frames (animateResizeZoom, Twist and
//! Flip), the WM_CLASS escaping that names docked icons in State
//! (EscapeWM_CLASS, UnescapeWM_CLASS) and WINGs' command tokenizer
//! (wtokensplit, wtokenjoin).

const std = @import("std");
const defaults = @import("wstk").defaults;
const Allocator = std.mem.Allocator;

/// IconPosition: IY_VERT, IY_TOP and IY_RIGHT.
pub const Yard = defaults.IconPosition;

pub const Point = struct { x: i32, y: i32 };

/// A usable area, x2 and y2 exclusive (WArea).
pub const Area = struct { x1: i32, y1: i32, x2: i32, y2: i32 };

/// The part of the screen icons go in: the usable area without the
/// Dock's column (`dock_side` null when there is no Dock).
pub fn yardArea(usable: Area, icon_size: i32, dock_on_right: ?bool) Area {
    var a = usable;
    if (dock_on_right) |right| {
        // DOCK_EXTRA_SPACE is 0.
        if (right) a.x2 -= icon_size else a.x1 += icon_size;
    }
    return a;
}

/// The slot walk shared by PlaceIcon and wArrangeIcons: the yard's origin
/// corner, its direction and its primary and secondary axes.
pub const Walk = struct {
    yard: Yard,
    size: i32,
    pf: i32,
    sf: i32,
    xo: i32,
    yo: i32,
    xs: i32,
    ys: i32,
    pi: i32 = 0,
    si: i32 = 0,

    pub fn init(area: Area, size: i32, yard: Yard) Walk {
        const full_w = @divTrunc(area.x2 - area.x1, size);
        const full_h = @divTrunc(area.y2 - area.y1, size);
        return .{
            .yard = yard,
            .size = size,
            .pf = if (yard.vertical) full_h else full_w,
            .sf = if (yard.vertical) full_w else full_h,
            .xo = if (yard.right) area.x2 - size else area.x1,
            .xs = if (yard.right) -1 else 1,
            .yo = if (yard.top) area.y1 else area.y2 - size,
            .ys = if (yard.top) 1 else -1,
        };
    }

    /// The slot at primary index `p` and secondary index `s`.
    pub fn at(w: *const Walk, p: i32, s: i32) Point {
        return if (w.yard.vertical)
            .{ .x = w.xo + w.xs * (s * w.size), .y = w.yo + w.ys * (p * w.size) }
        else
            .{ .x = w.xo + w.xs * (p * w.size), .y = w.yo + w.ys * (s * w.size) };
    }

    /// wArrangeIcons' X and Y for the current slot.
    pub fn current(w: *const Walk) Point {
        return w.at(w.pi, w.si);
    }

    /// Moves to the next slot (pi++, wrapping onto the next row).
    pub fn advance(w: *Walk) void {
        w.pi += 1;
        if (w.pi >= w.pf) {
            w.pi = 0;
            w.si += 1;
        }
    }
};

/// PlaceIcon: the first free slot of the yard, given the positions of the
/// icons already on screen (iconPosition's candidates: undocked appicons,
/// mapped miniwindows of this workspace, windows whose icon was moved).
/// Returns (0, 0) when every slot is taken, or there is none: with no
/// output the usable area is empty, and less than nothing once the Dock's
/// column is taken from it.
pub fn placeIcon(gpa: Allocator, area: Area, size: i32, yard: Yard, occupied: []const Point) !Point {
    if (area.x2 - area.x1 < size or area.y2 - area.y1 < size) return .{ .x = 0, .y = 0 };
    const sx1 = area.x1;
    const sy1 = area.y1;
    const sx2 = area.x2;
    const sy2 = area.y2;
    const sw = size * @divTrunc(sx2 - sx1, size);
    const sh = size * @divTrunc(sy2 - sy1, size);
    // The C code allocates a (sw+2) x (sh+2) byte map and indexes it with
    // slot coordinates; mirror that so an icon partly off screen lands in
    // the same cell.
    const stride: usize = @intCast(sw + 2);
    const map = try gpa.alloc(bool, stride * @as(usize, @intCast(sh + 2)));
    defer gpa.free(map);
    @memset(map, false);
    const Mark = struct {
        fn set(m: []bool, st: usize, x: i32, y: i32) void {
            const i = (y + 1) * @as(i32, @intCast(st)) + x + 1;
            if (i >= 0 and i < m.len) m[@intCast(i)] = true;
        }
        fn get(m: []const bool, st: usize, x: i32, y: i32) bool {
            const i = (y + 1) * @as(i32, @intCast(st)) + x + 1;
            return i >= 0 and i < m.len and m[@intCast(i)];
        }
    };
    for (occupied) |p| {
        // Check that it is inside the screen.
        if (p.x < sx1 - size or p.x > sx2) continue;
        if (p.y < sy1 - size or p.y > sy2) continue;
        const xdi = @divTrunc(p.x, size);
        const ydi = @divTrunc(p.y, size);
        const xui = @divTrunc(p.x + @divTrunc(size, 2), size);
        const yui = @divTrunc(p.y + @divTrunc(size, 2), size);
        Mark.set(map, stride, xdi, ydi);
        Mark.set(map, stride, xdi, yui);
        Mark.set(map, stride, xui, ydi);
        Mark.set(map, stride, xui, yui);
    }
    const w = Walk.init(area, size, yard);
    var si: i32 = 0;
    while (si < w.sf) : (si += 1) {
        var pi: i32 = 0;
        while (pi < w.pf) : (pi += 1) {
            const p = w.at(pi, si);
            if (!Mark.get(map, stride, @divTrunc(p.x, size), @divTrunc(p.y, size))) return p;
        }
    }
    return .{ .x = 0, .y = 0 };
}

// ---- WM_CLASS escaping (misc.c) ----

fn escapeInto(out: *std.ArrayList(u8), gpa: Allocator, s: []const u8) !void {
    for (s) |ch| {
        if (ch == '\\' or ch == '.') try out.append(gpa, '\\');
        try out.append(gpa, ch);
    }
}

/// EscapeWM_CLASS: "instance.class" with dots and backslashes escaped.
/// Null when both are null.
pub fn escapeWMClass(gpa: Allocator, instance: ?[]const u8, class: ?[]const u8) !?[]u8 {
    if (instance == null and class == null) return null;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (instance) |n| try escapeInto(&out, gpa, n);
    if (instance != null and class != null) try out.append(gpa, '.');
    if (class) |cl| try escapeInto(&out, gpa, cl);
    return try out.toOwnedSlice(gpa);
}

pub const WMClass = struct {
    instance: ?[]u8,
    class: ?[]u8,

    pub fn deinit(w: WMClass, gpa: Allocator) void {
        if (w.instance) |s| gpa.free(s);
        if (w.class) |s| gpa.free(s);
    }
};

/// UnescapeWM_CLASS, quirks included: without an unescaped dot the
/// instance is "" and the whole string (backslashes dropped) is the class.
pub fn unescapeWMClass(gpa: Allocator, str: []const u8) !WMClass {
    const j: i32 = @intCast(str.len);
    var length_of_name: i32 = 0;
    var dot: i32 = -1;
    var i: i32 = 0;
    while (i < j) : ({
        i += 1;
        length_of_name += 1;
    }) {
        const ch = str[@intCast(i)];
        if (ch == '\\') {
            i += 1;
            continue;
        } else if (ch == '.') {
            dot = i;
            break;
        }
    }
    var res: WMClass = .{ .instance = null, .class = null };
    errdefer res.deinit(gpa);
    if (length_of_name > 0) {
        var name: std.ArrayList(u8) = .empty;
        errdefer name.deinit(gpa);
        i = 0;
        while (i < dot) : (i += 1) {
            if (str[@intCast(i)] != '\\') try name.append(gpa, str[@intCast(i)]);
        }
        res.instance = try name.toOwnedSlice(gpa);
    }
    if (dot < j - 1) {
        var cls: std.ArrayList(u8) = .empty;
        errdefer cls.deinit(gpa);
        i = dot + 1;
        while (i < j) : (i += 1) {
            if (str[@intCast(i)] != '\\') try cls.append(gpa, str[@intCast(i)]);
        }
        res.class = try cls.toOwnedSlice(gpa);
    }
    return res;
}

// ---- WINGs tokenizer (string.c) ----

const Ctype = enum(u3) { alpha = 0, blank = 1, escape = 2, dquote = 3, eos = 4, squote = 5 };
const Dfa = struct { nstate: i8, output: i8 };
const mtable = [9][6]Dfa{
    .{ .{ .nstate = 3, .output = 1 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 4, .output = 0 }, .{ .nstate = 1, .output = 0 }, .{ .nstate = 8, .output = 0 }, .{ .nstate = 6, .output = 0 } },
    .{ .{ .nstate = 1, .output = 1 }, .{ .nstate = 1, .output = 1 }, .{ .nstate = 2, .output = 0 }, .{ .nstate = 3, .output = 0 }, .{ .nstate = 5, .output = 0 }, .{ .nstate = 1, .output = 1 } },
    .{ .{ .nstate = 1, .output = 1 }, .{ .nstate = 1, .output = 1 }, .{ .nstate = 1, .output = 1 }, .{ .nstate = 1, .output = 1 }, .{ .nstate = 5, .output = 0 }, .{ .nstate = 1, .output = 1 } },
    .{ .{ .nstate = 3, .output = 1 }, .{ .nstate = 5, .output = 0 }, .{ .nstate = 4, .output = 0 }, .{ .nstate = 1, .output = 0 }, .{ .nstate = 5, .output = 0 }, .{ .nstate = 6, .output = 0 } },
    .{ .{ .nstate = 3, .output = 1 }, .{ .nstate = 3, .output = 1 }, .{ .nstate = 3, .output = 1 }, .{ .nstate = 3, .output = 1 }, .{ .nstate = 5, .output = 0 }, .{ .nstate = 3, .output = 1 } },
    .{ .{ .nstate = -1, .output = -1 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 } },
    .{ .{ .nstate = 6, .output = 1 }, .{ .nstate = 6, .output = 1 }, .{ .nstate = 7, .output = 0 }, .{ .nstate = 6, .output = 1 }, .{ .nstate = 5, .output = 0 }, .{ .nstate = 3, .output = 0 } },
    .{ .{ .nstate = 6, .output = 1 }, .{ .nstate = 6, .output = 1 }, .{ .nstate = 6, .output = 1 }, .{ .nstate = 6, .output = 1 }, .{ .nstate = 5, .output = 0 }, .{ .nstate = 6, .output = 1 } },
    .{ .{ .nstate = -1, .output = -1 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 }, .{ .nstate = 0, .output = 0 } },
};

/// wtokensplit: the command's words, honouring quotes and backslashes.
/// Free with `freeTokens`.
pub fn tokenSplit(gpa: Allocator, command: []const u8) ![][:0]u8 {
    var list: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (list.items) |word| gpa.free(word);
        list.deinit(gpa);
    }
    var pos: usize = 0;
    var more = true;
    while (more) {
        // wtokennext
        var tok: std.ArrayList(u8) = .empty;
        errdefer tok.deinit(gpa);
        var state: usize = 0;
        var ctype: Ctype = .eos;
        while (true) {
            const ch: u8 = if (pos < command.len) command[pos] else 0;
            ctype = switch (ch) {
                0 => .eos,
                '\\' => .escape,
                '"' => .dquote,
                '\'' => .squote,
                ' ', '\t' => .blank,
                else => .alpha,
            };
            const e = mtable[state][@backingInt(ctype)];
            if (e.output != 0) try tok.append(gpa, ch);
            state = @intCast(e.nstate);
            pos += 1;
            if (mtable[state][0].output < 0) break;
        }
        if (ctype == .eos) more = false;
        if (tok.items.len == 0) {
            tok.deinit(gpa);
            break;
        }
        try list.ensureUnusedCapacity(gpa, 1);
        list.appendAssumeCapacity(try tok.toOwnedSliceSentinel(gpa, 0));
    }
    return list.toOwnedSlice(gpa);
}

pub fn freeTokens(gpa: Allocator, tokens: []const [:0]u8) void {
    for (tokens) |t| gpa.free(t);
    gpa.free(tokens);
}

/// Join the NUL-separated words of WM_COMMAND or /proc/PID/cmdline as
/// wtokenjoin does. A blank in a word calls for double quotes.
pub fn joinCommand(gpa: Allocator, data: []const u8) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var words = std.mem.splitScalar(u8, data, 0);
    var i: usize = 0;
    while (words.next()) |w| : (i += 1) {
        if (w.len == 0) continue;
        if (i > 0) try out.append(gpa, ' ');
        const quote = std.mem.indexOfAny(u8, w, " \t") != null;
        if (quote) try out.append(gpa, '"');
        try out.appendSlice(gpa, w);
        if (quote) try out.append(gpa, '"');
    }
    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(gpa);
}

// ---- iconify animations (actions.c, wconfig.h) ----

pub const Style = defaults.IconificationStyle;

pub const zoom_frames = 7;
pub const zoom_steps = 16;
pub const zoom_delay_ms = 10;
pub const twist_frames = 12;
pub const twist_steps = 16;
pub const twist_delay_ms = 20;
pub const flip_frames = 12;
pub const flip_steps = 16;
pub const flip_delay_ms = 20;
const twist_turns: f32 = 0.5;
const wm_pi: f32 = 3.14159265358979323846;

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

/// One drawing of an animation: up to zoom_frames rectangles, or one
/// closed polygon of 5 points (twist and flip).
pub const Frame = union(enum) {
    rects: struct { n: u8, r: [zoom_frames]Rect },
    poly: [5]Point,
};

/// XPoint coordinates are shorts: C truncates the float toward zero.
fn short(v: f32) i32 {
    const t: i32 = @intFromFloat(@trunc(v));
    return @as(i16, @truncate(t));
}

/// The frames animateResize draws, in order, and the delay between them.
pub fn animate(gpa: Allocator, style: Style, from: Rect, to: Rect) !struct { frames: []Frame, delay_ms: u32 } {
    var frames: std.ArrayList(Frame) = .empty;
    errdefer frames.deinit(gpa);
    switch (style) {
        .none => {},
        .twist => {
            const x: f32 = @floatFromInt(from.x + @divTrunc(from.w, 2));
            const y: f32 = @floatFromInt(from.y + @divTrunc(from.h, 2));
            const fx: f32 = @floatFromInt(to.x + @divTrunc(to.w, 2));
            const fy: f32 = @floatFromInt(to.y + @divTrunc(to.h, 2));
            const steps: f32 = twist_steps;
            const xstep = (fx - x) / steps;
            const ystep = (fy - y) / steps;
            const wstep = @as(f32, @floatFromInt(to.w - from.w)) / steps;
            const hstep = @as(f32, @floatFromInt(to.h - from.h)) / steps;
            var cx = x;
            var cy = y;
            var cw: f32 = @floatFromInt(from.w);
            var ch: f32 = @floatFromInt(from.h);
            const final_angle: f32 = 2 * wm_pi * twist_turns;
            const delta: f32 = final_angle / twist_frames;
            var angle: f32 = 0;
            while (true) : (angle += delta) {
                if (angle > final_angle) angle = final_angle;
                const a = std.math.atan2(ch, cw);
                const d = @sqrt((cw / 2) * (cw / 2) + (ch / 2) * (ch / 2));
                var p: [5]Point = undefined;
                p[0] = .{ .x = short(cx + @cos(angle - a) * d), .y = short(cy + @sin(angle - a) * d) };
                p[1] = .{ .x = short(cx + @cos(angle + a) * d), .y = short(cy + @sin(angle + a) * d) };
                p[2] = .{ .x = short(cx + @cos(angle - a + wm_pi) * d), .y = short(cy + @sin(angle - a + wm_pi) * d) };
                p[3] = .{ .x = short(cx + @cos(angle + a + wm_pi) * d), .y = short(cy + @sin(angle + a + wm_pi) * d) };
                p[4] = p[0];
                try frames.append(gpa, .{ .poly = p });
                cx += xstep;
                cy += ystep;
                cw += wstep;
                ch += hstep;
                if (angle >= final_angle) break;
            }
            return .{ .frames = try frames.toOwnedSlice(gpa), .delay_ms = twist_delay_ms };
        },
        .flip => {
            const steps: f32 = flip_steps;
            const xstep = @as(f32, @floatFromInt(to.x - from.x)) / steps;
            const ystep = @as(f32, @floatFromInt(to.y - from.y)) / steps;
            const wstep = @as(f32, @floatFromInt(to.w - from.w)) / steps;
            const hstep = @as(f32, @floatFromInt(to.h - from.h)) / steps;
            var cx: f32 = @floatFromInt(from.x);
            var cy: f32 = @floatFromInt(from.y);
            var cw: f32 = @floatFromInt(from.w);
            var ch: f32 = @floatFromInt(from.h);
            const final_angle: f32 = 2 * wm_pi * twist_turns;
            const delta: f32 = final_angle / flip_frames;
            var angle: f32 = 0;
            while (true) : (angle += delta) {
                if (angle > final_angle) angle = final_angle;
                const dx = (cw / 10) - ((cw / 5) * @sin(angle));
                const dch = (ch / 2) * @cos(angle);
                const midy = cy + (ch / 2);
                var p: [5]Point = undefined;
                p[0] = .{ .x = short(cx + dx), .y = short(midy - dch) };
                p[1] = .{ .x = short(cx + cw - dx), .y = p[0].y };
                p[2] = .{ .x = short(cx + cw + dx), .y = short(midy + dch) };
                p[3] = .{ .x = short(cx - dx), .y = p[2].y };
                p[4] = p[0];
                try frames.append(gpa, .{ .poly = p });
                cx += xstep;
                cy += ystep;
                cw += wstep;
                ch += hstep;
                if (angle >= final_angle) break;
            }
            return .{ .frames = try frames.toOwnedSlice(gpa), .delay_ms = flip_delay_ms };
        },
        else => {
            // Zoom (and anything unknown, as the C default case).
            const steps: f32 = zoom_steps;
            const xstep = @as(f32, @floatFromInt(to.x - from.x)) / steps;
            const ystep = @as(f32, @floatFromInt(to.y - from.y)) / steps;
            const wstep = @as(f32, @floatFromInt(to.w - from.w)) / steps;
            const hstep = @as(f32, @floatFromInt(to.h - from.h)) / steps;
            var cx: [zoom_frames]f32 = @splat(@floatFromInt(from.x));
            var cy: [zoom_frames]f32 = @splat(@floatFromInt(from.y));
            var cw: [zoom_frames]f32 = @splat(@floatFromInt(from.w));
            var ch: [zoom_frames]f32 = @splat(@floatFromInt(from.h));
            const snap = struct {
                fn f(xs: []const f32, ys: []const f32, ws: []const f32, hs: []const f32) Frame {
                    var fr: Frame = .{ .rects = .{ .n = zoom_frames, .r = undefined } };
                    for (0..zoom_frames) |j| fr.rects.r[j] = .{
                        .x = @intFromFloat(@trunc(xs[j])),
                        .y = @intFromFloat(@trunc(ys[j])),
                        .w = @intFromFloat(@trunc(ws[j])),
                        .h = @intFromFloat(@trunc(hs[j])),
                    };
                    return fr;
                }
            }.f;
            for (0..zoom_steps) |_| {
                try frames.append(gpa, snap(&cx, &cy, &cw, &ch));
                for (0..zoom_frames) |j| {
                    if (j < zoom_frames - 1) {
                        cx[j] = cx[j + 1];
                        cy[j] = cy[j + 1];
                        cw[j] = cw[j + 1];
                        ch[j] = ch[j + 1];
                    } else {
                        cx[j] += xstep;
                        cy[j] += ystep;
                        cw[j] += wstep;
                        ch[j] += hstep;
                    }
                }
            }
            try frames.append(gpa, snap(&cx, &cy, &cw, &ch));
            return .{ .frames = try frames.toOwnedSlice(gpa), .delay_ms = zoom_delay_ms };
        },
    }
    return .{ .frames = try frames.toOwnedSlice(gpa), .delay_ms = 0 };
}

// ---- tests ----

const testing = std.testing;
const blh: Yard = .{ .vertical = false, .top = false, .right = false };

test "PlaceIcon fills the bottom left yard left to right, skipping the Dock" {
    const area = yardArea(.{ .x1 = 0, .y1 = 0, .x2 = 1024, .y2 = 768 }, 64, true);
    try testing.expectEqual(@as(i32, 960), area.x2);
    var p = try placeIcon(testing.allocator, area, 64, blh, &.{});
    try testing.expectEqual(Point{ .x = 0, .y = 704 }, p);
    p = try placeIcon(testing.allocator, area, 64, blh, &.{ .{ .x = 0, .y = 704 }, .{ .x = 64, .y = 704 } });
    try testing.expectEqual(Point{ .x = 128, .y = 704 }, p);
    // An icon half way between two slots takes both.
    p = try placeIcon(testing.allocator, area, 64, blh, &.{.{ .x = 40, .y = 704 }});
    try testing.expectEqual(Point{ .x = 128, .y = 704 }, p);
    // A full bottom row moves up a row (15 slots: 960 / 64).
    var row: [15]Point = undefined;
    for (&row, 0..) |*r, i| r.* = .{ .x = @intCast(i * 64), .y = 704 };
    p = try placeIcon(testing.allocator, area, 64, blh, &row);
    try testing.expectEqual(Point{ .x = 0, .y = 640 }, p);
}

test "PlaceIcon with no room, as with no output and the Dock" {
    for ([_]bool{ true, false }) |right| {
        const area = yardArea(.{ .x1 = 0, .y1 = 0, .x2 = 0, .y2 = 0 }, 64, right);
        try testing.expectEqual(Point{ .x = 0, .y = 0 }, try placeIcon(testing.allocator, area, 64, blh, &.{}));
    }
}

test "PlaceIcon with a top right vertical yard" {
    const area = yardArea(.{ .x1 = 0, .y1 = 0, .x2 = 1024, .y2 = 768 }, 64, false);
    const trv: Yard = .{ .vertical = true, .top = true, .right = true };
    const p = try placeIcon(testing.allocator, area, 64, trv, &.{.{ .x = 960, .y = 0 }});
    try testing.expectEqual(Point{ .x = 960, .y = 64 }, p);
}

test "the arrange walk wraps onto the next row" {
    var w = Walk.init(.{ .x1 = 0, .y1 = 0, .x2 = 192, .y2 = 768 }, 64, blh);
    try testing.expectEqual(Point{ .x = 0, .y = 704 }, w.current());
    w.advance();
    w.advance();
    try testing.expectEqual(Point{ .x = 128, .y = 704 }, w.current());
    w.advance();
    try testing.expectEqual(Point{ .x = 0, .y = 640 }, w.current());
}

test "WM_CLASS escaping round trips and keeps the C quirks" {
    const gpa = testing.allocator;
    const e = (try escapeWMClass(gpa, "a.b", "C\\D")).?;
    defer gpa.free(e);
    try testing.expectEqualStrings("a\\.b.C\\\\D", e);
    const u = try unescapeWMClass(gpa, e);
    defer u.deinit(gpa);
    try testing.expectEqualStrings("a.b", u.instance.?);
    // The class loses every backslash, escaped or not.
    try testing.expectEqualStrings("CD", u.class.?);
    // No dot: an empty instance and the whole string as the class.
    const n = try unescapeWMClass(gpa, "xterm");
    defer n.deinit(gpa);
    try testing.expectEqualStrings("", n.instance.?);
    try testing.expectEqualStrings("xterm", n.class.?);
    // A trailing dot: no class.
    const t = try unescapeWMClass(gpa, "Logo.");
    defer t.deinit(gpa);
    try testing.expectEqualStrings("Logo", t.instance.?);
    try testing.expect(t.class == null);
}

test "wtokensplit honours quotes and escapes" {
    const gpa = testing.allocator;
    const toks = try tokenSplit(gpa, "  xsolid -t \"two words\" it\\'s 'a b'c ");
    defer freeTokens(gpa, toks);
    try testing.expectEqual(@as(usize, 5), toks.len);
    try testing.expectEqualStrings("xsolid", toks[0]);
    try testing.expectEqualStrings("-t", toks[1]);
    try testing.expectEqualStrings("two words", toks[2]);
    try testing.expectEqualStrings("it's", toks[3]);
    try testing.expectEqualStrings("a bc", toks[4]);
}

test "joinCommand skips empty words and quotes words with blanks" {
    const gpa = testing.allocator;
    const joined = (try joinCommand(gpa, "xsolid\x00-t\x00\x00two words")).?;
    defer gpa.free(joined);
    try testing.expectEqualStrings("xsolid -t \"two words\"", joined);
    try testing.expect(try joinCommand(gpa, "\x00") == null);
}

test "the zoom animation has steps + 1 drawings that end on the icon" {
    const gpa = testing.allocator;
    const r = try animate(gpa, .zoom, .{ .x = 360, .y = 256, .w = 302, .h = 232 }, .{ .x = 0, .y = 704, .w = 64, .h = 64 });
    defer gpa.free(r.frames);
    try testing.expectEqual(@as(usize, zoom_steps + 1), r.frames.len);
    const first = r.frames[0].rects.r[0];
    try testing.expectEqual(Rect{ .x = 360, .y = 256, .w = 302, .h = 232 }, first);
    // The leading rectangle moves 16 steps of (to - from) / 16 in f32.
    const last = r.frames[zoom_steps].rects.r[zoom_frames - 1];
    try testing.expect(@abs(last.x - 0) <= 1 and @abs(last.y - 704) <= 1);
}

test "twist turns half a circle in 14 drawings" {
    const gpa = testing.allocator;
    const r = try animate(gpa, .twist, .{ .x = 0, .y = 0, .w = 100, .h = 50 }, .{ .x = 500, .y = 500, .w = 64, .h = 64 });
    defer gpa.free(r.frames);
    // 12 steps of pi/12 in f32 fall just short of pi, so one more drawing
    // clamps to pi.
    try testing.expectEqual(@as(usize, 14), r.frames.len);
    const f0 = r.frames[0].poly;
    try testing.expectEqual(f0[0], f0[4]);
}

test {
    std.testing.refAllDecls(@This());
}
