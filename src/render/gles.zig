//! Effects drawn with our own shaders on wlroots' GLES2 renderer. Each
//! draws inside a wlroots render pass on a buffer of our own: the pass
//! makes the renderer's context current and binds the buffer, and our
//! draw leaves the GL state each of wlroots' draws sets for itself.
//! Other renderers draw the same effects through render passes alone.

const std = @import("std");
const c = @import("c");

/// The genie's shape on one frame (see morph.zig's GenieShape), in
/// layout coordinates unless noted.
pub const Genie = struct {
    /// The window's frame: x, width and height.
    win_x: f32,
    win_w: f32,
    win_h: f32,
    /// The icon: x and width.
    icon_x: f32,
    icon_w: f32,
    funnel: f32,
    wide_y: f32,
    narrow_y: f32,
    top: f32,
    bottom: f32,
    /// What the snapshot covers, from the frame's corner.
    box: [4]f32,
    /// The buffer's corner, and device pixels per layout pixel.
    ox: f32,
    oy: f32,
    scale: f32,
    alpha: f32,
};

const vertex_src =
    \\attribute vec2 pos;
    \\void main() {
    \\    gl_Position = vec4(pos, 0.0, 1.0);
    \\}
;

/// Works out, for each device pixel, what the row-by-row path in
/// morph.zig draws there: the window's rows the pixel's row shows, how
/// much of the row they fill, and how much of the pixel the row's span
/// covers.
const fragment_src =
    \\#ifdef GL_FRAGMENT_PRECISION_HIGH
    \\precision highp float;
    \\#else
    \\precision mediump float;
    \\#endif
    \\uniform sampler2D tex;
    \\uniform vec3 win;      // x, w, h
    \\uniform vec2 icon;     // x, w
    \\uniform vec4 shape;    // funnel, wide_y, narrow_y, top
    \\uniform float bottom;
    \\uniform vec4 box;      // x, y, w, h
    \\uniform vec4 place;    // ox, oy, scale, alpha
    \\
    \\float localY(float sy) {
    \\    return (sy - shape.w) / max(0.001, bottom - shape.w) * win.z;
    \\}
    \\
    \\vec2 edges(float sy) {
    \\    float span = shape.z - shape.y;
    \\    float q = abs(span) < 1.0 ? 1.0 : clamp((sy - shape.y) / span, 0.0, 1.0);
    \\    float k = shape.x * q * q * (3.0 - 2.0 * q);
    \\    return vec2(mix(win.x, icon.x, k), mix(win.x + win.y, icon.x + icon.y, k));
    \\}
    \\
    \\void main() {
    \\    float sc = place.z;
    \\    float r = floor(gl_FragCoord.y);
    \\    float px = floor(gl_FragCoord.x);
    \\    float sy0 = place.y + r / sc;
    \\    float sy1 = place.y + (r + 1.0) / sc;
    \\    float ly0 = localY(sy0);
    \\    float ly1 = localY(sy1);
    \\    float c0 = clamp(min(ly0, ly1), box.y, box.y + box.w);
    \\    float c1 = clamp(max(ly0, ly1), box.y, box.y + box.w);
    \\    if (c1 <= c0) discard;
    \\    float cover = (c1 - c0) / max(0.0001, abs(ly1 - ly0));
    \\    vec2 e = edges((sy0 + sy1) / 2.0);
    \\    float k = (e.y - e.x) / max(1.0, win.y);
    \\    float dx0 = (e.x + box.x * k - place.x) * sc;
    \\    float dx1 = dx0 + box.z * k * sc;
    \\    float w = dx1 - dx0;
    \\    if (w <= 0.0) discard;
    \\    float a = ceil(dx0);
    \\    float b = floor(dx1);
    \\    float s;
    \\    float xa;
    \\    if (floor(dx0) == floor(dx1) || b < a) {
    \\        // Narrower than one pixel.
    \\        if (px != floor(dx0)) discard;
    \\        s = 0.5;
    \\        xa = w;
    \\    } else if (px == a - 1.0 && a > dx0) {
    \\        s = (a - dx0) / w / 2.0;
    \\        xa = a - dx0;
    \\    } else if (px >= a && px < b) {
    \\        s = (px + 0.5 - dx0) / w;
    \\        xa = 1.0;
    \\    } else if (px == b && dx1 > b) {
    \\        s = ((b - dx0) / w + 1.0) / 2.0;
    \\        xa = dx1 - b;
    \\    } else {
    \\        discard;
    \\    }
    \\    float t = ((c0 + c1) / 2.0 - box.y) / box.w;
    \\    gl_FragColor = texture2D(tex, vec2(s, t)) * (place.w * cover * xa);
    \\}
;

const Program = struct {
    id: c.GLuint,
    pos: c.GLint,
    tex: c.GLint,
    win: c.GLint,
    icon: c.GLint,
    shape: c.GLint,
    bottom: c.GLint,
    box: c.GLint,
    place: c.GLint,
};

/// The genie's program and the renderer it was built for. It lives as
/// long as the renderer's context, so it is never deleted.
var genie_prog: ?struct { renderer: *c.struct_wlr_renderer, p: Program } = null;

fn compile(kind: c.GLenum, src: []const u8) ?c.GLuint {
    const sh = c.glCreateShader(kind);
    const ptr: [*c]const u8 = src.ptr;
    const len: c.GLint = @intCast(src.len);
    c.glShaderSource(sh, 1, &ptr, &len);
    c.glCompileShader(sh);
    var ok: c.GLint = 0;
    c.glGetShaderiv(sh, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log: [1024]u8 = undefined;
        var n: c.GLsizei = 0;
        c.glGetShaderInfoLog(sh, log.len, &n, &log);
        std.log.err("genie shader: {s}", .{log[0..@intCast(n)]});
        c.glDeleteShader(sh);
        return null;
    }
    return sh;
}

fn program(renderer: *c.struct_wlr_renderer) ?Program {
    if (genie_prog) |g| if (g.renderer == renderer) return g.p;
    const vs = compile(c.GL_VERTEX_SHADER, vertex_src) orelse return null;
    defer c.glDeleteShader(vs);
    const fs = compile(c.GL_FRAGMENT_SHADER, fragment_src) orelse return null;
    defer c.glDeleteShader(fs);
    const id = c.glCreateProgram();
    c.glAttachShader(id, vs);
    c.glAttachShader(id, fs);
    c.glLinkProgram(id);
    var ok: c.GLint = 0;
    c.glGetProgramiv(id, c.GL_LINK_STATUS, &ok);
    if (ok == 0) {
        std.log.err("genie shader: link failed", .{});
        c.glDeleteProgram(id);
        return null;
    }
    const p: Program = .{
        .id = id,
        .pos = c.glGetAttribLocation(id, "pos"),
        .tex = c.glGetUniformLocation(id, "tex"),
        .win = c.glGetUniformLocation(id, "win"),
        .icon = c.glGetUniformLocation(id, "icon"),
        .shape = c.glGetUniformLocation(id, "shape"),
        .bottom = c.glGetUniformLocation(id, "bottom"),
        .box = c.glGetUniformLocation(id, "box"),
        .place = c.glGetUniformLocation(id, "place"),
    };
    genie_prog = .{ .renderer = renderer, .p = p };
    return p;
}

/// Whether `genie` can draw `tex` on `renderer`.
pub fn canDrawGenie(renderer: *c.struct_wlr_renderer, tex: *c.struct_wlr_texture) bool {
    if (!c.wlr_renderer_is_gles2(renderer) or !c.wlr_texture_is_gles2(tex)) return false;
    var attribs: c.struct_wlr_gles2_texture_attribs = undefined;
    c.wlr_gles2_texture_get_attribs(tex, &attribs);
    return attribs.target == c.GL_TEXTURE_2D;
}

/// Draws the window snapshot `tex` bent to `g` over the whole buffer of
/// the render pass that is open on `renderer`, in one draw. False when the
/// shader cannot be built; the caller then draws it another way.
pub fn genie(renderer: *c.struct_wlr_renderer, tex: *c.struct_wlr_texture, g: *const Genie) bool {
    const p = program(renderer) orelse return false;
    var attribs: c.struct_wlr_gles2_texture_attribs = undefined;
    c.wlr_gles2_texture_get_attribs(tex, &attribs);

    c.glUseProgram(p.id);
    c.glDisable(c.GL_BLEND);
    c.glActiveTexture(c.GL_TEXTURE0);
    c.glBindTexture(c.GL_TEXTURE_2D, attribs.tex);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glUniform1i(p.tex, 0);
    c.glUniform3f(p.win, g.win_x, g.win_w, g.win_h);
    c.glUniform2f(p.icon, g.icon_x, g.icon_w);
    c.glUniform4f(p.shape, g.funnel, g.wide_y, g.narrow_y, g.top);
    c.glUniform1f(p.bottom, g.bottom);
    c.glUniform4f(p.box, g.box[0], g.box[1], g.box[2], g.box[3]);
    c.glUniform4f(p.place, g.ox, g.oy, g.scale, g.alpha);

    const quad = [8]c.GLfloat{ -1, -1, 1, -1, -1, 1, 1, 1 };
    const pos: c.GLuint = @intCast(p.pos);
    c.glEnableVertexAttribArray(pos);
    c.glVertexAttribPointer(pos, 2, c.GL_FLOAT, c.GL_FALSE, 0, &quad);
    c.glDrawArrays(c.GL_TRIANGLE_STRIP, 0, 4);
    c.glDisableVertexAttribArray(pos);
    c.glBindTexture(c.GL_TEXTURE_2D, 0);
    return true;
}
