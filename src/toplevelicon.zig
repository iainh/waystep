//! Wayland windows' own icons, which Window Maker has no equivalent of:
//! the xdg-toplevel-icon-v1 icon a client sets (its buffers, else its
//! icon theme name), and otherwise the icon its app_id's desktop entry
//! names. Both become the window's net_icon, as _NET_WM_ICON does for X
//! windows, through the same findBestIcon and EnforceIconMargin.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const Server = @import("server.zig").Server;
const View = @import("view.zig").View;
const raster = @import("wstk").raster;
const clienticon = @import("clienticon.zig");

const gpa = @import("alloc.zig").gpa;

pub const Manager = struct {
    server: *Server,
    wlr: *c.struct_wlr_xdg_toplevel_icon_manager_v1,
    /// Icons set before their window first mapped (clients set them
    /// before the first commit), referenced.
    pending: std.ArrayList(struct { toplevel: *c.struct_wlr_xdg_toplevel, icon: *c.struct_wlr_xdg_toplevel_icon_v1 }) = .empty,
    set_icon: c.struct_wl_listener = .{},

    pub fn init(m: *Manager, s: *Server) !void {
        m.* = .{ .server = s, .wlr = c.wlr_xdg_toplevel_icon_manager_v1_create(s.display, 1) orelse return error.WlrootsFailed };
        wl.connect(&m.wlr.events.set_icon, Manager, "set_icon", m, onSetIcon);
    }

    pub fn deinit(m: *Manager) void {
        wl.disconnect(&m.set_icon);
        for (m.pending.items) |p| c.wlr_xdg_toplevel_icon_v1_unref(p.icon);
        m.pending.deinit(gpa);
    }

    fn onSetIcon(m: *Manager, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xdg_toplevel_icon_manager_v1_set_icon_event = @ptrCast(@alignCast(data));
        const v = for (m.server.views.items) |v| {
            if (v.shell == .xdg and v.shell.xdg == ev.toplevel) break v;
        } else {
            m.forget(ev.toplevel);
            if (ev.icon) |icon| m.pending.append(gpa, .{ .toplevel = ev.toplevel, .icon = c.wlr_xdg_toplevel_icon_v1_ref(icon) }) catch
                c.wlr_xdg_toplevel_icon_v1_unref(icon);
            return;
        };
        const img = if (ev.icon) |icon| iconImage(m.server, icon) else null;
        if (v.net_icon) |i| i.release();
        v.net_icon = img orelse desktopIcon(m.server, v);
        m.server.icons.clientIconChanged(v, false);
    }

    /// The window's icon as it first maps: the one it set, else its
    /// desktop entry's.
    pub fn initialIcon(m: *Manager, v: *View) ?*raster.Image {
        if (v.shell != .xdg) return null;
        for (m.pending.items, 0..) |p, i| if (p.toplevel == v.shell.xdg) {
            _ = m.pending.swapRemove(i);
            defer c.wlr_xdg_toplevel_icon_v1_unref(p.icon);
            if (iconImage(m.server, p.icon)) |img| return img;
            break;
        };
        return desktopIcon(m.server, v);
    }

    /// The toplevel went (or set another icon).
    pub fn forget(m: *Manager, toplevel: *c.struct_wlr_xdg_toplevel) void {
        for (m.pending.items, 0..) |p, i| if (p.toplevel == toplevel) {
            c.wlr_xdg_toplevel_icon_v1_unref(p.icon);
            _ = m.pending.swapRemove(i);
            return;
        };
    }
};

fn bestOf(s: *Server, data: []const u32) ?*raster.Image {
    const d = &s.settings.defaults;
    return clienticon.bestIcon(gpa, data, d.int("IconSize"), d.boolean("EnforceIconMargin"));
}

/// The icon's buffers as a _NET_WM_ICON set, else its theme icon.
fn iconImage(s: *Server, icon: *c.struct_wlr_xdg_toplevel_icon_v1) ?*raster.Image {
    // The scale 1 buffers pick the icon's size; the buffers at every
    // scale are sources for drawing it on a scaled output.
    var data: std.ArrayList(u32) = .empty;
    defer data.deinit(gpa);
    var all: std.ArrayList(u32) = .empty;
    defer all.deinit(gpa);
    var it = wl.ListIter(c.struct_wlr_xdg_toplevel_icon_v1_buffer, "link").init(&icon.buffers);
    while (it.next()) |b| {
        var ptr: ?*anyopaque = null;
        var format: u32 = 0;
        var stride: usize = 0;
        if (!c.wlr_buffer_begin_data_ptr_access(b.buffer, c.WLR_BUFFER_DATA_PTR_ACCESS_READ, &ptr, &format, &stride)) continue;
        defer c.wlr_buffer_end_data_ptr_access(b.buffer);
        if (format != c.DRM_FORMAT_ARGB8888 and format != c.DRM_FORMAT_XRGB8888) continue;
        const w: u32 = @intCast(b.buffer.*.width);
        const h: u32 = @intCast(b.buffer.*.height);
        if (w > clienticon.max_side or h > clienticon.max_side or all.items.len + w * h + 2 > clienticon.max_set_len) continue;
        const opaque_ = format == c.DRM_FORMAT_XRGB8888;
        clienticon.appendArgb(gpa, &all, w, h, stride, @ptrCast(ptr.?), opaque_) catch return null;
        if (b.scale == 1) clienticon.appendArgb(gpa, &data, w, h, stride, @ptrCast(ptr.?), opaque_) catch return null;
    }
    if (all.items.len >= 2) {
        const img = bestOf(s, if (data.items.len >= 2) data.items else all.items) orelse return null;
        clienticon.keepLargest(gpa, img, all.items);
        return img;
    }
    const name = icon.name orelse return null;
    return themeImage(s, std.mem.span(name));
}

/// The icon the app_id's desktop entry names, for a window without one of
/// its own.
pub fn desktopIcon(s: *Server, v: *View) ?*raster.Image {
    if (v.shell != .xdg) return null;
    return appIdIcon(s, std.mem.span(v.shell.xdg.app_id orelse return null));
}

/// The icon the desktop entry `app_id`.desktop names.
pub fn appIdIcon(s: *Server, app_id: []const u8) ?*raster.Image {
    if (app_id.len == 0 or std.mem.indexOfScalar(u8, app_id, '/') != null) return null;
    var dirs = DataDirs.init();
    while (dirs.next()) |dir| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/applications/{s}.desktop", .{ dir, app_id }, 0) catch continue;
        const text = readFile(path) orelse continue;
        defer gpa.free(text);
        const name = entryIcon(text) orelse return null;
        return themeImage(s, name);
    }
    return null;
}

/// The Icon key of a desktop file's [Desktop Entry] group.
fn entryIcon(text: []const u8) ?[]const u8 {
    var in_entry = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            in_entry = std.mem.eql(u8, line, "[Desktop Entry]");
            continue;
        }
        if (!in_entry) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, line[0..eq], " \t"), "Icon")) continue;
        const v = std.mem.trim(u8, line[eq + 1 ..], " \t");
        return if (v.len > 0) v else null;
    }
    return null;
}

/// The hicolor theme's directories and their files' extension, nearest
/// the 64 pixel tile first: larger ones are scaled down, and the scalable
/// SVG comes before the sizes too small for the tile.
const theme_dirs = [_]struct { []const u8, []const u8 }{
    .{ "64x64", "png" },   .{ "48x48", "png" },   .{ "72x72", "png" },   .{ "96x96", "png" },
    .{ "128x128", "png" }, .{ "256x256", "png" }, .{ "512x512", "png" }, .{ "scalable", "svg" },
    .{ "32x32", "png" },   .{ "24x24", "png" },   .{ "22x22", "png" },   .{ "16x16", "png" },
};

/// A theme icon (hicolor, then pixmaps) or an absolute path, in the
/// formats the image loader reads.
pub fn themeImage(s: *Server, name: []const u8) ?*raster.Image {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (name.len > 0 and name[0] == '/') {
        const path = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return null;
        return fileImage(s, path);
    }
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    for (theme_dirs) |td| {
        var dirs = DataDirs.init();
        while (dirs.next()) |dir| {
            const path = std.fmt.bufPrintSentinel(&buf, "{s}/icons/hicolor/{s}/apps/{s}.{s}", .{ dir, td[0], name, td[1] }, 0) catch continue;
            if (fileImage(s, path)) |img| return img;
        }
    }
    var dirs = DataDirs.init();
    while (dirs.next()) |dir| {
        for ([_][]const u8{ "png", "svg", "xpm" }) |ext| {
            const path = std.fmt.bufPrintSentinel(&buf, "{s}/pixmaps/{s}.{s}", .{ dir, name, ext }, 0) catch continue;
            if (fileImage(s, path)) |img| return img;
        }
    }
    return null;
}

/// An image file as a one-icon _NET_WM_ICON set, through findBestIcon.
/// It keeps the file's path, so HiDPI outputs draw from the file at full
/// size instead of enlarging the small copy.
fn fileImage(s: *Server, path: [:0]const u8) ?*raster.Image {
    const res = fileIcon(s, path) orelse return null;
    if (res.source == null) res.source = gpa.dupeSentinel(u8, path, 0) catch null;
    return res;
}

/// Whether `path` is a regular file small enough to read as an icon.
/// Clients name these files, and they are read on the event loop:
/// opening a FIFO waits for a writer, and a huge file takes long to read.
pub fn loadableFile(path: [*:0]const u8) bool {
    var st: c.struct_stat = undefined;
    if (c.stat(path, &st) != 0) return false;
    return (st.st_mode & c.S_IFMT) == c.S_IFREG and st.st_size <= 16 << 20;
}

fn fileIcon(s: *Server, path: [:0]const u8) ?*raster.Image {
    if (c.access(path.ptr, c.R_OK) != 0 or !loadableFile(path.ptr)) return null;
    const img = raster.loadImage(gpa, path, .{}) catch return null;
    defer img.release();
    var data: std.ArrayList(u32) = .empty;
    defer data.deinit(gpa);
    data.ensureTotalCapacity(gpa, @as(usize, img.width) * img.height + 2) catch return null;
    data.appendAssumeCapacity(img.width);
    data.appendAssumeCapacity(img.height);
    const px = img.pixels();
    const ch = img.channels();
    var i: usize = 0;
    while (i < px.len) : (i += ch) {
        const a: u32 = if (ch == 4) px[i + 3] else 0xff;
        data.appendAssumeCapacity(a << 24 | @as(u32, px[i]) << 16 | @as(u32, px[i + 1]) << 8 | px[i + 2]);
    }
    return bestOf(s, data.items);
}

fn readFile(path: [:0]const u8) ?[]u8 {
    const f = c.fopen(path.ptr, "rb") orelse return null;
    defer _ = c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = c.fread(&chunk, 1, chunk.len, f);
        if (n == 0) break;
        out.appendSlice(gpa, chunk[0..n]) catch {
            out.deinit(gpa);
            return null;
        };
        if (out.items.len > 1 << 20) break;
    }
    return out.toOwnedSlice(gpa) catch null;
}

/// $XDG_DATA_HOME, then each of $XDG_DATA_DIRS, with their defaults.
const DataDirs = struct {
    home_buf: [std.fs.max_path_bytes]u8 = undefined,
    rest: std.mem.TokenIterator(u8, .scalar),
    started: bool = false,

    fn init() DataDirs {
        const dirs = if (std.c.getenv("XDG_DATA_DIRS")) |d| std.mem.span(d) else "";
        return .{
            .rest = std.mem.tokenizeScalar(u8, if (dirs.len > 0) dirs else "/usr/local/share:/usr/share", ':'),
        };
    }

    fn next(d: *DataDirs) ?[]const u8 {
        if (!d.started) {
            d.started = true;
            if (std.c.getenv("XDG_DATA_HOME")) |h| if (h[0] != 0) return std.mem.span(h);
            if (std.c.getenv("HOME")) |h|
                return std.fmt.bufPrint(&d.home_buf, "{s}/.local/share", .{std.mem.span(h)}) catch d.rest.next();
        }
        return d.rest.next();
    }
};

test "entryIcon reads Icon from the Desktop Entry group only" {
    const text =
        \\[Desktop Action new]
        \\Icon=other
        \\[Desktop Entry]
        \\Name=Foot
        \\Icon = foot
        \\
    ;
    try std.testing.expectEqualStrings("foot", entryIcon(text).?);
    try std.testing.expect(entryIcon("[Desktop Entry]\nName=x\n") == null);
}
