//! XDND drops on application icons (Window Maker's xdnd.c, built with
//! USE_DOCK_XDND): a file dropped on a Dock or current Clip tile runs
//! its DropCommand with %d replaced by the file names.
//!
//! Window Maker makes every appicon's core window XdndAware. waystep's
//! tiles are not X windows, and wlroots' window manager connection drops
//! the client messages it does not know, so waystep opens a client
//! connection of its own with an input-only XdndAware window per tile,
//! where the tile is. Those windows stay at the bottom of the X stack, so
//! they never take pointer input from X windows. A dockapp tile is
//! already an X window (dockapps.zig): it gets XdndAware and an XdndProxy
//! naming the tile's window here.

const std = @import("std");
const c = @import("c");
const icons_mod = @import("icons.zig");
const Icons = icons_mod.Icons;
const AppIcon = icons_mod.AppIcon;
const XWayland = @import("xwayland.zig").XWayland;

const gpa = @import("alloc.zig").gpa;

/// XDND_VERSION.
const xdnd_version: u32 = 3;

const atom_names = [_][]const u8{
    "XdndAware",
    "XdndEnter",
    "XdndLeave",
    "XdndPosition",
    "XdndStatus",
    "XdndDrop",
    "XdndFinished",
    "XdndSelection",
    "XdndTypeList",
    "XdndActionCopy",
    "XdndProxy",
    "_WINDOWMAKER_XDNDEXCHANGE",
    "text/uri-list",
};

const Atom = enum { aware, enter, leave, position, status, drop, finished, selection, type_list, action_copy, proxy, exchange, uri_list };

/// An appicon's drop window.
pub const Proxy = struct {
    window: c.xcb_window_t = 0,
    x: i32 = std.math.minInt(i32),
    y: i32 = std.math.minInt(i32),
    mapped: bool = false,
    /// The dockapp tile window that names this one in XdndProxy.
    proxied: c.xcb_window_t = 0,
};

pub const Xdnd = struct {
    owner: *XWayland,
    xc: *c.xcb_connection_t,
    root: c.xcb_window_t,
    source: ?*c.struct_wl_event_source = null,
    atoms: [atom_names.len]c.xcb_atom_t = @splat(0),
    /// selected_typelist: the first type of the last XdndEnter.
    selected: c.xcb_atom_t = 0,

    pub fn create(owner: *XWayland) ?*Xdnd {
        const xc = c.xcb_connect(owner.wlr.display_name, null) orelse return null;
        if (c.xcb_connection_has_error(xc) != 0) {
            c.xcb_disconnect(xc);
            return null;
        }
        const x = gpa.create(Xdnd) catch {
            c.xcb_disconnect(xc);
            return null;
        };
        x.* = .{ .owner = owner, .xc = xc, .root = c.xcb_setup_roots_iterator(c.xcb_get_setup(xc)).data.*.root };
        var cookies: [atom_names.len]c.xcb_intern_atom_cookie_t = undefined;
        for (atom_names, 0..) |n, i| cookies[i] = c.xcb_intern_atom(xc, 0, @intCast(n.len), n.ptr);
        for (cookies, 0..) |ck, i| {
            const r = c.xcb_intern_atom_reply(xc, ck, null) orelse continue;
            defer c.free(r);
            x.atoms[i] = r.*.atom;
        }
        if (c.xcb_connection_has_error(xc) != 0) {
            x.destroy();
            return null;
        }
        x.source = c.wl_event_loop_add_fd(owner.server.loop, c.xcb_get_file_descriptor(xc), c.WL_EVENT_READABLE, onReadable, x) orelse {
            x.destroy();
            return null;
        };
        return x;
    }

    pub fn destroy(x: *Xdnd) void {
        if (x.source) |s| _ = c.wl_event_source_remove(s);
        // Drop windows belong to this connection. A new X server may
        // reuse their IDs, even for windows belonging to other clients.
        if (x.owner.xdnd == x) {
            x.owner.xdnd = null;
            for (x.owner.server.icons.appicons.items) |ai| ai.dnd = .{};
        }
        c.xcb_disconnect(x.xc);
        gpa.destroy(x);
    }

    fn atom(x: *const Xdnd, a: Atom) c.xcb_atom_t {
        return x.atoms[@backingInt(a)];
    }

    /// wXDNDMakeAwareness, appending to XdndAware as Window Maker does.
    fn makeAware(x: *Xdnd, w: c.xcb_window_t) void {
        _ = c.xcb_change_property(x.xc, c.XCB_PROP_MODE_APPEND, w, x.atom(.aware), c.XCB_ATOM_ATOM, 32, 1, &xdnd_version);
    }

    /// Keeps an appicon's drop window where its tile is, mapped while the
    /// tile is; a dockapp tile window proxies to it instead.
    pub fn sync(x: *Xdnd, ai: *AppIcon, size: i32) void {
        const p = &ai.dnd;
        const xc = x.xc;
        if (p.window == 0) {
            p.window = c.xcb_generate_id(xc);
            const values = [_]u32{1};
            _ = c.xcb_create_window(xc, 0, p.window, x.root, 0, 0, @intCast(size), @intCast(size), 0, c.XCB_WINDOW_CLASS_INPUT_ONLY, c.XCB_COPY_FROM_PARENT, c.XCB_CW_OVERRIDE_REDIRECT, &values);
            x.makeAware(p.window);
            _ = c.xcb_change_property(xc, c.XCB_PROP_MODE_REPLACE, p.window, x.atom(.proxy), c.XCB_ATOM_WINDOW, 32, 1, &p.window);
        }
        const tile: c.xcb_window_t = if (ai.icon.dockapp) |d| d.tile_window else 0;
        if (tile != p.proxied) {
            p.proxied = tile;
            if (tile != 0) {
                // The tile window is the window manager connection's: let
                // the server create it first.
                if (ai.icon.dockapp.?.xw.conn()) |wc|
                    if (c.xcb_get_input_focus_reply(wc, c.xcb_get_input_focus(wc), null)) |r| c.free(r);
                x.makeAware(tile);
                _ = c.xcb_change_property(xc, c.XCB_PROP_MODE_REPLACE, tile, x.atom(.proxy), c.XCB_ATOM_WINDOW, 32, 1, &p.window);
            }
        }
        const mapped = ai.icon.mapped and tile == 0;
        if (ai.icon.x != p.x or ai.icon.y != p.y) {
            p.x = ai.icon.x;
            p.y = ai.icon.y;
            const v = [_]u32{ @bitCast(clamp16(p.x)), @bitCast(clamp16(p.y)), c.XCB_STACK_MODE_BELOW };
            _ = c.xcb_configure_window(xc, p.window, c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_STACK_MODE, &v);
        }
        if (mapped != p.mapped) {
            p.mapped = mapped;
            if (mapped) {
                const v = [_]u32{c.XCB_STACK_MODE_BELOW};
                _ = c.xcb_configure_window(xc, p.window, c.XCB_CONFIG_WINDOW_STACK_MODE, &v);
                _ = c.xcb_map_window(xc, p.window);
            } else _ = c.xcb_unmap_window(xc, p.window);
        }
        _ = c.xcb_flush(xc);
    }

    pub fn forget(x: *Xdnd, ai: *AppIcon) void {
        if (ai.dnd.window == 0) return;
        _ = c.xcb_destroy_window(x.xc, ai.dnd.window);
        _ = c.xcb_flush(x.xc);
        ai.dnd = .{};
    }

    /// The appicon of a drop window or a proxied dockapp tile window.
    fn iconFor(window: c.xcb_window_t) ?*AppIcon {
        const ic = icons_mod.the_icons orelse return null;
        if (window == 0) return null;
        for (ic.appicons.items) |ai| if (ai.dnd.window == window or ai.dnd.proxied == window) return ai;
        return null;
    }

    fn onReadable(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
        const x: *Xdnd = @ptrCast(@alignCast(data));
        if (mask & (c.WL_EVENT_HANGUP | c.WL_EVENT_ERROR) != 0) {
            x.destroy();
            return 0;
        }
        while (c.xcb_poll_for_event(x.xc)) |ev| {
            defer c.free(ev);
            switch (ev.*.response_type & 0x7f) {
                c.XCB_CLIENT_MESSAGE => x.clientMessage(@ptrCast(@alignCast(ev))),
                c.XCB_SELECTION_NOTIFY => x.selectionNotify(@ptrCast(@alignCast(ev))),
                else => {},
            }
        }
        if (c.xcb_connection_has_error(x.xc) != 0) x.destroy();
        return 0;
    }

    fn send(x: *Xdnd, to: c.xcb_window_t, typ: Atom, d: [5]u32) void {
        var ev: c.xcb_client_message_event_t = std.mem.zeroes(c.xcb_client_message_event_t);
        ev.response_type = c.XCB_CLIENT_MESSAGE;
        ev.format = 32;
        ev.window = to;
        ev.type = x.atom(typ);
        ev.data.data32 = d;
        _ = c.xcb_send_event(x.xc, 0, to, 0, @ptrCast(&ev));
        _ = c.xcb_flush(x.xc);
    }

    fn selectionOwner(x: *Xdnd) c.xcb_window_t {
        const r = c.xcb_get_selection_owner_reply(x.xc, c.xcb_get_selection_owner(x.xc, x.atom(.selection)), null) orelse return 0;
        defer c.free(r);
        return r.*.owner;
    }

    /// wXDNDProcessClientMessage.
    fn clientMessage(x: *Xdnd, ev: *const c.xcb_client_message_event_t) void {
        const d = ev.data.data32;
        const t = ev.type;
        if (t == x.atom(.enter)) {
            if (d[1] & 1 == 0) {
                x.selected = d[2];
            } else x.typeList(d[0]);
        } else if (t == x.atom(.drop)) {
            const ai = iconFor(ev.window) orelse return;
            if (d[0] == x.selectionOwner())
                _ = c.xcb_convert_selection(x.xc, ai.dnd.window, x.atom(.selection), x.selected, x.atom(.exchange), c.XCB_CURRENT_TIME);
            _ = c.xcb_flush(x.xc);
        } else if (t == x.atom(.position)) {
            if (x.selected != x.atom(.uri_list)) return;
            const ai = iconFor(ev.window) orelse return;
            const accept: u32 = @intFromBool(x.accepts(ai));
            x.send(d[0], .status, .{ ev.window, accept | 2, 0, 0, x.atom(.action_copy) });
        }
    }

    /// wXDNDGetTypeList: text/uri-list when the source offers it.
    fn typeList(x: *Xdnd, source: c.xcb_window_t) void {
        const r = c.xcb_get_property_reply(x.xc, c.xcb_get_property(x.xc, 0, source, x.atom(.type_list), c.XCB_ATOM_ATOM, 0, 0x8000000), null) orelse return;
        defer c.free(r);
        if (r.*.type != c.XCB_ATOM_ATOM or r.*.format != 32) return;
        const n: usize = @intCast(c.xcb_get_property_value_length(r));
        const list: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(r)));
        for (list[0 .. n / 4]) |a| if (a == x.atom(.uri_list)) {
            x.selected = a;
            break;
        };
    }

    /// acceptXDND, but for the icon window's XdndAware.
    fn accepts(x: *Xdnd, ai: *AppIcon) bool {
        const ic = icons_mod.the_icons orelse return false;
        if (!ic.takesDrops(ai)) return false;
        if (ai.icon.dockapp) |da| if (x.isAware(da.icon_window)) return false;
        return ai.dnd_command != null;
    }

    fn isAware(x: *Xdnd, w: c.xcb_window_t) bool {
        if (w == 0) return false;
        const r = c.xcb_get_property_reply(x.xc, c.xcb_get_property(x.xc, 0, w, x.atom(.aware), c.XCB_ATOM_ATOM, 0, 0x8000000), null) orelse return false;
        defer c.free(r);
        return r.*.type == c.XCB_ATOM_ATOM and r.*.format == 32 and c.xcb_get_property_value_length(r) > 0;
    }

    /// wXDNDProcessSelection.
    fn selectionNotify(x: *Xdnd, ev: *const c.xcb_selection_notify_event_t) void {
        const ai = iconFor(ev.requestor);
        const r = c.xcb_get_property_reply(x.xc, c.xcb_get_property(x.xc, 1, ev.requestor, x.atom(.exchange), x.selected, 0, 65536), null);
        defer if (r) |p| c.free(p);
        const target = if (ai) |a| (if (a.dnd.proxied != 0) a.dnd.proxied else a.dnd.window) else ev.requestor;
        const owner = x.selectionOwner();
        x.send(owner, .finished, .{ target, 0, 0, 0, 0 });
        const p = r orelse return;
        if (p.*.type == c.XCB_ATOM_NONE) return;
        const bytes: [*]const u8 = @ptrCast(c.xcb_get_property_value(p));
        const text = bytes[0..@intCast(c.xcb_get_property_value_length(p))];
        const names = dropText(text) catch return;
        defer gpa.free(names);
        if (names.len == 0) return;
        const a = ai orelse return;
        const ic = icons_mod.the_icons orelse return;
        ic.receiveDrop(a, names);
    }
};

/// The file names of a text/uri-list as wXDNDProcessSelection packs
/// them: ` "path"` for each file: URI, percent-decoded.
pub fn dropText(text: []const u8) ![]u8 {
    var s = text;
    if (std.mem.indexOfScalar(u8, s, 0)) |n| s = s[0..n];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line0| {
        // Every \r goes, not only the one ending a line.
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        for (line0) |ch| if (ch != '\r') try line.append(gpa, ch);
        if (!std.mem.startsWith(u8, line.items, "file://")) continue;
        try out.appendSlice(gpa, " \"");
        try out.appendSlice(gpa, decodeUri(line.items[7..]));
        try out.append(gpa, '"');
    }
    return out.toOwnedSlice(gpa);
}

/// wXDNDDecodeURI, in place: %XX becomes the byte, up to two characters
/// from the end.
fn decodeUri(s: []u8) []u8 {
    var last = s.len;
    var i: usize = 0;
    while (i + 2 < last) : (i += 1) {
        if (s[i] != '%') continue;
        const h = hexPrefix(s[i + 1 .. @min(i + 3, last)]) orelse break;
        s[i] = h;
        std.mem.copyForwards(u8, s[i + 1 .. last - 2], s[i + 3 .. last]);
        last -= 2;
    }
    return s[0..last];
}

/// sscanf "%2X" of one or two hex digits.
fn hexPrefix(s: []const u8) ?u8 {
    var v: u8 = 0;
    var n: usize = 0;
    for (s) |ch| {
        const d = std.fmt.charToDigit(ch, 16) catch break;
        v = v * 16 + d;
        n += 1;
    }
    return if (n == 0) null else v;
}

fn clamp16(n: i32) i32 {
    return std.math.clamp(n, std.math.minInt(i16), std.math.maxInt(i16));
}

test "dropText keeps file URIs in order and decodes them" {
    const t = try dropText("file:///tmp/a%20b\r\nhttp://x/y\r\nfile:///c%25d\r\n");
    defer gpa.free(t);
    try std.testing.expectEqualStrings(" \"/tmp/a b\" \"/c%d\"", t);
}
