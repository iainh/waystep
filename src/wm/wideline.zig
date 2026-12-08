//! XDrawLines with a solid line of width 1 or more, butt caps and miter
//! joins, as the X server's mi/miwideline.c draws it (miWideLine), for a
//! raster op that is not idempotent such as the frame GC's GXxor: every
//! segment and join is filled as a polygon of spans, and the union of all
//! spans is drawn once. The iconify animations (twist and flip) draw their
//! polygons this way.
//!
//! The result is a list of one-pixel-high rectangles for moveres.xorRects.

const std = @import("std");
const XorRect = @import("moveres.zig").XorRect;

pub const Point = struct { x: i32, y: i32 };

const Span = struct { y: i32, x: i32, w: i32 };

const PolyEdge = struct {
    height: i32 = 0,
    x: i32 = 0,
    stepx: i32 = 0,
    signdx: i32 = 0,
    e: i32 = 0,
    dy: i32 = 0,
    dx: i32 = 0,
};

const PolyVertex = struct { x: f64, y: f64 };
const PolySlope = struct { dx: i32, dy: i32, k: f64 };

const LineFace = struct {
    xa: f64 = 0,
    ya: f64 = 0,
    dx: i32 = 0,
    dy: i32 = 0,
    x: i32 = 0,
    y: i32 = 0,
    k: f64 = 0,
};

/// 1/sin^2(11/2): the miter limit constant.
const SQSECANT = 108.856472512142;

/// mifpoly.h's ICEIL: C's truncating int conversion, rounded up for
/// positive non-integers.
fn iceil(x: f64) i32 {
    const t: i32 = @intFromFloat(@trunc(x));
    return if (x == @as(f64, @floatFromInt(t)) or x < 0.0) t else t + 1;
}

/// The spans of one XDrawLines request.
const Spans = struct {
    list: std.ArrayList(Span) = .empty,
    gpa: std.mem.Allocator,

    fn add(s: *Spans, y: i32, x: i32, w: i32) !void {
        try s.list.append(s.gpa, .{ .y = y, .x = x, .w = w });
    }
};

fn fillPolyHelper(sp: *Spans, y_: i32, left_: []const PolyEdge, right_: []const PolyEdge) !void {
    var y = y_;
    var left = left_;
    var right = right_;
    var left_x: i32 = 0;
    var left_e: i32 = 0;
    var left_stepx: i32 = 0;
    var left_signdx: i32 = 0;
    var left_dy: i32 = 0;
    var left_dx: i32 = 0;
    var right_x: i32 = 0;
    var right_e: i32 = 0;
    var right_stepx: i32 = 0;
    var right_signdx: i32 = 0;
    var right_dy: i32 = 0;
    var right_dx: i32 = 0;
    var left_height: i32 = 0;
    var right_height: i32 = 0;
    while ((left.len > 0 or left_height != 0) and (right.len > 0 or right_height != 0)) {
        if (left_height == 0 and left.len > 0) {
            const l = left[0];
            left_height = l.height;
            left_x = l.x;
            left_stepx = l.stepx;
            left_signdx = l.signdx;
            left_e = l.e;
            left_dy = l.dy;
            left_dx = l.dx;
            left = left[1..];
        }
        if (right_height == 0 and right.len > 0) {
            const r = right[0];
            right_height = r.height;
            right_x = r.x;
            right_stepx = r.stepx;
            right_signdx = r.signdx;
            right_e = r.e;
            right_dy = r.dy;
            right_dx = r.dx;
            right = right[1..];
        }
        var height = left_height;
        if (height > right_height) height = right_height;
        left_height -= height;
        right_height -= height;
        while (true) {
            height -= 1;
            if (height < 0) break;
            if (right_x >= left_x) try sp.add(y, left_x, right_x - left_x + 1);
            y += 1;
            left_x += left_stepx;
            left_e += left_dx;
            if (left_e > 0) {
                left_x += left_signdx;
                left_e -= left_dy;
            }
            right_x += right_stepx;
            right_e += right_dx;
            if (right_e > 0) {
                right_x += right_signdx;
                right_e -= right_dy;
            }
        }
    }
}

fn fillRectPolyHelper(sp: *Spans, x: i32, y_: i32, w: i32, h_: i32) !void {
    var y = y_;
    var h = h_;
    while (h > 0) : (h -= 1) {
        try sp.add(y, x, w);
        y += 1;
    }
}

fn polyBuildEdge(x0: f64, y0: f64, k_: f64, dx_: i32, dy_: i32, xi: i32, yi: i32, left: i32, edge: *PolyEdge) i32 {
    _ = x0;
    var dx = dx_;
    var dy = dy_;
    var k = k_;
    if (dy < 0) {
        dy = -dy;
        dx = -dx;
        k = -k;
    }
    const y = iceil(y0);
    const xady = iceil(k) + y * dx;
    const x: i32 = if (xady <= 0) -@divTrunc(-xady, dy) - 1 else @divTrunc(xady - 1, dy);
    var e = xady - x * dy;
    if (dx >= 0) {
        edge.signdx = 1;
        edge.stepx = @divTrunc(dx, dy);
        edge.dx = @rem(dx, dy);
    } else {
        edge.signdx = -1;
        edge.stepx = -@divTrunc(-dx, dy);
        edge.dx = @rem(-dx, dy);
        e = dy - e + 1;
    }
    edge.dy = dy;
    edge.x = x + left + xi;
    edge.e = e - dy;
    return y + yi;
}

fn stepAround(v: usize, incr: i32, max: usize) usize {
    const n: i64 = @as(i64, @intCast(v)) + incr;
    if (n < 0) return max - 1;
    if (n == @as(i64, @intCast(max))) return 0;
    return @intCast(n);
}

fn polyBuildPoly(vertices: []const PolyVertex, slopes: []const PolySlope, xi: i32, yi: i32, left: []PolyEdge, right: []PolyEdge, nleft_out: *usize, nright_out: *usize, h_out: *i32) i32 {
    const count = vertices.len;
    var miny = vertices[0].y;
    var maxy = vertices[0].y;
    var top: usize = 0;
    var bottom: usize = 0;
    for (1..count) |i| {
        if (vertices[i].y < miny) {
            top = i;
            miny = vertices[i].y;
        }
        if (vertices[i].y >= maxy) {
            bottom = i;
            maxy = vertices[i].y;
        }
    }
    var clockwise: i32 = 1;
    var slopeoff: i32 = 0;
    var i = top;
    const j = stepAround(top, -1, count);
    if (@as(i64, slopes[j].dy) * slopes[i].dx > @as(i64, slopes[i].dy) * slopes[j].dx) {
        clockwise = -1;
        slopeoff = -1;
    }
    const bottomy = iceil(maxy) + yi;
    var nright: usize = 0;
    var lasty: i32 = 0;
    var topy: i32 = 0;
    var s = stepAround(top, slopeoff, count);
    i = top;
    while (i != bottom) {
        if (slopes[s].dy != 0) {
            const y = polyBuildEdge(vertices[i].x, vertices[i].y, slopes[s].k, slopes[s].dx, slopes[s].dy, xi, yi, 0, &right[nright]);
            if (nright != 0) right[nright - 1].height = y - lasty else topy = y;
            nright += 1;
            lasty = y;
        }
        i = stepAround(i, clockwise, count);
        s = stepAround(s, clockwise, count);
    }
    if (nright != 0) right[nright - 1].height = bottomy - lasty;

    slopeoff = if (slopeoff == 0) -1 else 0;
    var nleft: usize = 0;
    s = stepAround(top, slopeoff, count);
    i = top;
    while (i != bottom) {
        if (slopes[s].dy != 0) {
            const y = polyBuildEdge(vertices[i].x, vertices[i].y, slopes[s].k, slopes[s].dx, slopes[s].dy, xi, yi, 1, &left[nleft]);
            if (nleft != 0) left[nleft - 1].height = y - lasty;
            nleft += 1;
            lasty = y;
        }
        i = stepAround(i, -clockwise, count);
        s = stepAround(s, -clockwise, count);
    }
    if (nleft != 0) left[nleft - 1].height = bottomy - lasty;
    nleft_out.* = nleft;
    nright_out.* = nright;
    h_out.* = bottomy - topy;
    return topy;
}

/// miLineJoin with JoinMiter, which falls back to a bevel past the miter
/// limit, and span data (the raster op is not idempotent).
fn lineJoin(sp: *Spans, lw: i32, pLeft: *LineFace, pRight: *LineFace) !void {
    var join_miter = true;
    const denom = -@as(f64, @floatFromInt(pLeft.dx)) * @as(f64, @floatFromInt(pRight.dy)) +
        @as(f64, @floatFromInt(pRight.dx)) * @as(f64, @floatFromInt(pLeft.dy));
    if (denom == 0.0) return;
    var swapslopes = false;
    if (denom > 0) {
        pLeft.xa = -pLeft.xa;
        pLeft.ya = -pLeft.ya;
        pLeft.dx = -pLeft.dx;
        pLeft.dy = -pLeft.dy;
    } else {
        swapslopes = true;
        pRight.xa = -pRight.xa;
        pRight.ya = -pRight.ya;
        pRight.dx = -pRight.dx;
        pRight.dy = -pRight.dy;
    }
    var vertices: [4]PolyVertex = undefined;
    var slopes: [4]PolySlope = undefined;
    vertices[0] = .{ .x = pRight.xa, .y = pRight.ya };
    slopes[0] = .{ .dx = -pRight.dy, .dy = pRight.dx, .k = 0 };
    vertices[1] = .{ .x = 0, .y = 0 };
    slopes[1] = .{ .dx = pLeft.dy, .dy = -pLeft.dx, .k = 0 };
    vertices[2] = .{ .x = pLeft.xa, .y = pLeft.ya };

    var mx: f64 = 0;
    var my: f64 = 0;
    const ldx: f64 = @floatFromInt(pLeft.dx);
    const ldy: f64 = @floatFromInt(pLeft.dy);
    const rdx: f64 = @floatFromInt(pRight.dx);
    const rdy: f64 = @floatFromInt(pRight.dy);
    {
        my = (ldy * (pRight.xa * rdy - pRight.ya * rdx) - rdy * (pLeft.xa * ldy - pLeft.ya * ldx)) / denom;
        if (pLeft.dy != 0) {
            mx = pLeft.xa + (my - pLeft.ya) * ldx / ldy;
        } else {
            mx = pRight.xa + (my - pRight.ya) * rdx / rdy;
        }
        const flw: f64 = @floatFromInt(lw * lw);
        if ((mx * mx + my * my) * 4 > SQSECANT * flw) join_miter = false;
    }
    var edgecount: usize = undefined;
    if (join_miter) {
        slopes[2] = .{ .dx = pLeft.dx, .dy = pLeft.dy, .k = pLeft.k };
        if (swapslopes) slopes[2] = .{ .dx = -slopes[2].dx, .dy = -slopes[2].dy, .k = -slopes[2].k };
        vertices[3] = .{ .x = mx, .y = my };
        slopes[3] = .{ .dx = pRight.dx, .dy = pRight.dy, .k = pRight.k };
        if (swapslopes) slopes[3] = .{ .dx = -slopes[3].dx, .dy = -slopes[3].dy, .k = -slopes[3].k };
        edgecount = 4;
    } else {
        const dx = pRight.xa - pLeft.xa;
        const dy = pRight.ya - pLeft.ya;
        const adx = @abs(dx);
        const ady = @abs(dy);
        var scale = ady;
        if (adx > ady) scale = adx;
        slopes[2].dx = @intFromFloat(@trunc((dx * 65536) / scale));
        slopes[2].dy = @intFromFloat(@trunc((dy * 65536) / scale));
        slopes[2].k = ((pLeft.xa + pRight.xa) * @as(f64, @floatFromInt(slopes[2].dy)) -
            (pLeft.ya + pRight.ya) * @as(f64, @floatFromInt(slopes[2].dx))) / 2.0;
        edgecount = 3;
    }
    var left: [4]PolyEdge = @splat(.{});
    var right: [4]PolyEdge = @splat(.{});
    var nleft: usize = 0;
    var nright: usize = 0;
    var height: i32 = 0;
    const y = polyBuildPoly(vertices[0..edgecount], slopes[0..edgecount], pLeft.x, pLeft.y, &left, &right, &nleft, &nright, &height);
    try fillPolyHelper(sp, y, left[0..nleft], right[0..nright]);
}

/// miWideSegment with butt caps.
fn wideSegment(sp: *Spans, lw: i32, x1_: i32, y1_: i32, x2_: i32, y2_: i32, leftFace_: *LineFace, rightFace_: *LineFace) !void {
    var x1 = x1_;
    var y1 = y1_;
    var x2 = x2_;
    var y2 = y2_;
    var leftFace = leftFace_;
    var rightFace = rightFace_;
    if (y2 < y1 or (y2 == y1 and x2 < x1)) {
        std.mem.swap(i32, &x1, &x2);
        std.mem.swap(i32, &y1, &y2);
        std.mem.swap(*LineFace, &leftFace, &rightFace);
    }
    var dy = y2 - y1;
    var signdx: i32 = 1;
    var dx = x2 - x1;
    if (dx < 0) signdx = -1;

    leftFace.x = x1;
    leftFace.y = y1;
    leftFace.dx = dx;
    leftFace.dy = dy;
    rightFace.x = x2;
    rightFace.y = y2;
    rightFace.dx = -dx;
    rightFace.dy = -dy;

    const flw: f64 = @floatFromInt(lw);
    if (dy == 0) {
        rightFace.xa = 0;
        rightFace.ya = flw / 2.0;
        rightFace.k = -@as(f64, @floatFromInt(lw * dx)) / 2.0;
        leftFace.xa = 0;
        leftFace.ya = -rightFace.ya;
        leftFace.k = rightFace.k;
        const x = x1;
        const y = y1 - (lw >> 1);
        dx = x2 - x;
        dy = lw;
        try fillRectPolyHelper(sp, x, y, dx, dy);
    } else if (dx == 0) {
        leftFace.xa = flw / 2.0;
        leftFace.ya = 0;
        leftFace.k = @as(f64, @floatFromInt(lw * dy)) / 2.0;
        rightFace.xa = -leftFace.xa;
        rightFace.ya = 0;
        rightFace.k = leftFace.k;
        const y = y1;
        const x = x1 - (lw >> 1);
        dy = y2 - y;
        dx = lw;
        try fillRectPolyHelper(sp, x, y, dx, dy);
    } else {
        var lefts: [4]PolyEdge = @splat(.{});
        var rights: [4]PolyEdge = @splat(.{});
        const l = flw / 2.0;
        const fdx: f64 = @floatFromInt(dx);
        const fdy: f64 = @floatFromInt(dy);
        const L = std.math.hypot(fdx, fdy);
        var right: *PolyEdge = undefined;
        var left: *PolyEdge = undefined;
        var top: *PolyEdge = undefined;
        var bottom: *PolyEdge = undefined;
        if (dx < 0) {
            right = &rights[1];
            left = &lefts[0];
            top = &rights[0];
            bottom = &lefts[1];
        } else {
            right = &rights[0];
            left = &lefts[1];
            top = &lefts[0];
            bottom = &rights[1];
        }
        const r = l / L;
        var ya = -r * fdx;
        var xa = r * fdy;
        var k = l * L;
        leftFace.xa = xa;
        leftFace.ya = ya;
        leftFace.k = k;
        rightFace.xa = -xa;
        rightFace.ya = -ya;
        rightFace.k = k;
        const righty = polyBuildEdge(xa, ya, k, dx, dy, x1, y1, 0, right);
        ya = -ya;
        xa = -xa;
        k = -k;
        const lefty = polyBuildEdge(xa, ya, k, dx, dy, x1, y1, 1, left);
        if (signdx > 0) {
            ya = -ya;
            xa = -xa;
        }
        const topy = polyBuildEdge(xa, ya, 0.0, -dy, dx, x1, y1, @intFromBool(dx > 0), top);
        const bottomy = polyBuildEdge(xa, ya, 0.0, -dy, dx, x2, y2, @intFromBool(dx < 0), bottom);
        const maxy = -ya;
        const finaly = iceil(maxy) + y2;
        if (dx < 0) {
            left.height = bottomy - lefty;
            right.height = finaly - righty;
            top.height = righty - topy;
        } else {
            right.height = bottomy - righty;
            left.height = finaly - lefty;
            top.height = lefty - topy;
        }
        bottom.height = finaly - bottomy;
        try fillPolyHelper(sp, topy, lefts[0..2], rights[0..2]);
    }
}

/// miWideLine for CoordModeOrigin points, a solid line of width `lw`,
/// CapButt and JoinMiter, appending the union of its spans to `out`.
pub fn polyline(gpa: std.mem.Allocator, out: *std.ArrayList(XorRect), lw: i32, pts: []const Point) !void {
    if (pts.len == 0) return;
    var sp: Spans = .{ .gpa = gpa };
    defer sp.list.deinit(gpa);
    var x2 = pts[0].x;
    var y2 = pts[0].y;
    var first = true;
    var self_join = false;
    if (pts.len > 1 and x2 == pts[pts.len - 1].x and y2 == pts[pts.len - 1].y) self_join = true;
    var leftFace: LineFace = .{};
    var rightFace: LineFace = .{};
    var prevRightFace: LineFace = .{};
    var firstFace: LineFace = .{};
    var something_drawn = false;
    var npt = pts.len;
    var idx: usize = 0;
    while (npt > 1) {
        npt -= 1;
        const x1 = x2;
        const y1 = y2;
        idx += 1;
        x2 = pts[idx].x;
        y2 = pts[idx].y;
        if (x1 != x2 or y1 != y2) {
            something_drawn = true;
            try wideSegment(&sp, lw, x1, y1, x2, y2, &leftFace, &rightFace);
            if (first) {
                if (self_join) firstFace = leftFace;
            } else {
                try lineJoin(&sp, lw, &leftFace, &prevRightFace);
            }
            prevRightFace = rightFace;
            first = false;
        }
        if (npt == 1 and something_drawn) {
            if (self_join) try lineJoin(&sp, lw, &firstFace, &rightFace);
        }
    }
    if (!something_drawn) {
        try wideSegment(&sp, lw, x2, y2, x2, y2, &leftFace, &rightFace);
    }
    try unionSpans(gpa, out, sp.list.items);
}

fn lessSpan(_: void, a: Span, b: Span) bool {
    return a.y < b.y or (a.y == b.y and a.x < b.x);
}

/// miFillUniqueSpanGroup: each pixel of the union once.
fn unionSpans(gpa: std.mem.Allocator, out: *std.ArrayList(XorRect), spans: []Span) !void {
    std.mem.sort(Span, spans, {}, lessSpan);
    var i: usize = 0;
    while (i < spans.len) {
        const y = spans[i].y;
        var x1 = spans[i].x;
        var x2 = x1 + spans[i].w;
        i += 1;
        while (i < spans.len and spans[i].y == y) : (i += 1) {
            const s = spans[i];
            if (s.x > x2) {
                if (x2 > x1) try out.append(gpa, .{ .x = x1, .y = y, .w = x2 - x1, .h = 1 });
                x1 = s.x;
                x2 = s.x + s.w;
            } else if (s.x + s.w > x2) x2 = s.x + s.w;
        }
        if (x2 > x1) try out.append(gpa, .{ .x = x1, .y = y, .w = x2 - x1, .h = 1 });
    }
}
