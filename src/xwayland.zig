//! X11 clients through XWayland: wManageWindow for X windows, with Window
//! Maker's reading of WM_NORMAL_HINTS, WM_HINTS, WM_PROTOCOLS,
//! WM_TRANSIENT_FOR, WM_CLASS, _NET_WM_WINDOW_TYPE, _NET_WM_STATE and
//! _MOTIF_WM_HINTS (the decisions are in wm/client.zig), and
//! wClientConfigure. Override-redirect windows are shown unframed.
//!
//! Properties are read over the XWM's own connection when the window is
//! managed: wlroots refreshes its copies only when the surface is
//! associated, after the MapRequest.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const wl = @import("wl.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const Level = server_mod.Level;
const View = @import("view.zig").View;
const client = @import("wm/client.zig");
const moveres = @import("wm/moveres.zig");
const config = @import("wstk").defaults;
const session = @import("session.zig");
const dockapps = @import("dockapps.zig");
const xdnd = @import("xdnd.zig");
const raster = @import("wstk").raster;
const clienticon = @import("clienticon.zig");

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.xwayland);

/// How long the startup commands wait for XWayland at most.
const ready_timeout_ms = 3000;

const atom_names = [_][]const u8{
    "WM_PROTOCOLS",
    "WM_DELETE_WINDOW",
    "WM_TAKE_FOCUS",
    "WM_CLIENT_LEADER",
    "_NET_WM_NAME",
    "UTF8_STRING",
    "_NET_WM_STATE",
    "_NET_WM_STATE_ABOVE",
    "_NET_WM_STATE_BELOW",
    "_NET_WM_STATE_FULLSCREEN",
    "_NET_WM_WINDOW_TYPE",
    "_MOTIF_WM_HINTS",
    "_NET_WM_ICON",
    "_XWAYLAND_RANDR_EMU_MONITOR_RECTS",
};
const Atom = enum {
    wm_protocols,
    wm_delete_window,
    wm_take_focus,
    wm_client_leader,
    net_wm_name,
    utf8_string,
    net_wm_state,
    net_wm_state_above,
    net_wm_state_below,
    net_wm_state_fullscreen,
    net_wm_window_type,
    motif_wm_hints,
    net_wm_icon,
    xwayland_randr_emu_monitor_rects,
};
const window_types = std.enums.values(client.WindowType);

pub const XWayland = struct {
    server: *Server,
    wlr: *c.struct_wlr_xwayland,
    atoms: [atom_names.len]c.xcb_atom_t = @splat(0),
    type_atoms: [window_types.len]c.xcb_atom_t = @splat(0),
    root: c.xcb_window_t = 0,
    /// Every X window wlroots knows.
    xviews: std.ArrayList(*XView) = .empty,
    /// The applications of withdrawn windows (dockapps.zig).
    dockapps: std.ArrayList(*dockapps.DockApp) = .empty,
    ready_timer: ?*c.struct_wl_event_source = null,
    started: bool = false,
    /// Drops on application icons (xdnd.zig).
    xdnd: ?*xdnd.Xdnd = null,
    /// Xwayland speaks RandR 1.3 or later (syncPrimary).
    randr: bool = false,
    primary_timer: ?*c.struct_wl_event_source = null,
    primary_tries: u8 = 0,

    ready: c.struct_wl_listener = .{},
    new_surface: c.struct_wl_listener = .{},

    /// Starts Xwayland now and sets DISPLAY. The server's startup commands
    /// run once it is ready, or after a timeout.
    pub fn create(server: *Server, compositor: *c.struct_wlr_compositor) !*XWayland {
        const wlr: *c.struct_wlr_xwayland = c.wlr_xwayland_create(server.display, compositor, false) orelse return error.XWaylandFailed;
        const self = try gpa.create(XWayland);
        self.* = .{ .server = server, .wlr = wlr };
        c.wlr_xwayland_set_seat(wlr, server.seat);
        wl.connect(&wlr.events.ready, XWayland, "ready", self, onReady);
        wl.connect(&wlr.events.new_surface, XWayland, "new_surface", self, onNewSurface);
        self.ready_timer = c.wl_event_loop_add_timer(server.loop, onReadyTimeout, self);
        if (self.ready_timer) |t| _ = c.wl_event_source_timer_update(t, ready_timeout_ms);
        _ = c.setenv("DISPLAY", wlr.display_name, 1);
        return self;
    }

    pub fn destroy(self: *XWayland) void {
        if (self.ready_timer) |t| _ = c.wl_event_source_remove(t);
        if (self.primary_timer) |t| _ = c.wl_event_source_remove(t);
        wl.disconnect(&self.ready);
        wl.disconnect(&self.new_surface);
        c.wlr_xwayland_destroy(self.wlr);
        // Destroying the server destroys every surface, and so every XView.
        self.xviews.deinit(gpa);
        dockapps.deinit(self);
        if (self.xdnd) |x| x.destroy();
        gpa.destroy(self);
    }

    pub fn conn(self: *const XWayland) ?*c.xcb_connection_t {
        return c.wlr_xwayland_get_xwm_connection(self.wlr);
    }

    fn atom(self: *const XWayland, a: Atom) c.xcb_atom_t {
        return self.atoms[@backingInt(a)];
    }

    fn onReady(self: *XWayland, _: ?*anyopaque) void {
        // A restart can reach ready before the old drop connection's hangup.
        if (self.xdnd) |x| x.destroy();
        const xc = self.conn() orelse return self.start();
        var cookies: [atom_names.len + window_types.len]c.xcb_intern_atom_cookie_t = undefined;
        for (atom_names, 0..) |n, i| cookies[i] = c.xcb_intern_atom(xc, 0, @intCast(n.len), n.ptr);
        inline for (window_types, 0..) |t, i| {
            const n = "_NET_WM_WINDOW_TYPE_" ++ comptime t.atomSuffix();
            cookies[atom_names.len + i] = c.xcb_intern_atom(xc, 0, n.len, n.ptr);
        }
        for (cookies, 0..) |ck, i| {
            const r = c.xcb_intern_atom_reply(xc, ck, null) orelse continue;
            defer c.free(r);
            if (i < atom_names.len) self.atoms[i] = r.*.atom else self.type_atoms[i - atom_names.len] = r.*.atom;
        }
        self.root = c.xcb_setup_roots_iterator(c.xcb_get_setup(xc)).data.*.root;
        log.info("XWayland ready on DISPLAY={s}", .{std.mem.span(self.wlr.display_name)});
        self.server.protocols.publishWorkarea();
        self.xdnd = xdnd.Xdnd.create(self);
        self.server.icons.syncDrops();
        self.setDefaultCursor();
        if (c.xcb_randr_query_version_reply(xc, c.xcb_randr_query_version(xc, 1, 6), null)) |r| {
            defer c.free(r);
            self.randr = r.*.major_version > 1 or r.*.minor_version >= 3;
        }
        self.syncPrimary();
        self.start();
    }

    /// Makes the primary head's output RandR's primary output, as KWin
    /// and Mutter do, so that X programs open on it. A new output reaches
    /// Xwayland a little after the layout changes, so this tries for up
    /// to two seconds until Xwayland lists it.
    pub fn syncPrimary(self: *XWayland) void {
        if (!self.randr) return;
        if (self.primary_timer == null) self.primary_timer = c.wl_event_loop_add_timer(self.server.loop, onPrimaryTimer, self);
        self.primary_tries = 20;
        if (self.primary_timer) |t| _ = c.wl_event_source_timer_update(t, 50);
    }

    fn onPrimaryTimer(data: ?*anyopaque) callconv(.c) c_int {
        const self: *XWayland = @ptrCast(@alignCast(data));
        if (!self.setPrimary() and self.primary_tries > 0) {
            self.primary_tries -= 1;
            if (self.primary_timer) |t| _ = c.wl_event_source_timer_update(t, 100);
        }
        return 0;
    }

    /// Whether Xwayland lists the primary head's output by its name; it
    /// is then RandR's primary output.
    fn setPrimary(self: *XWayland) bool {
        const xc = self.conn() orelse return false;
        const out = self.server.primaryOutput() orelse return true;
        const name = std.mem.span(out.name);
        const res = c.xcb_randr_get_screen_resources_current_reply(xc, c.xcb_randr_get_screen_resources_current(xc, self.root), null) orelse return false;
        defer c.free(res);
        const outputs = c.xcb_randr_get_screen_resources_current_outputs(res);
        const n: usize = @intCast(c.xcb_randr_get_screen_resources_current_outputs_length(res));
        for (outputs[0..n]) |o| {
            const info = c.xcb_randr_get_output_info_reply(xc, c.xcb_randr_get_output_info(xc, o, res.*.config_timestamp), null) orelse continue;
            defer c.free(info);
            const len: usize = @intCast(c.xcb_randr_get_output_info_name_length(info));
            if (!std.mem.eql(u8, c.xcb_randr_get_output_info_name(info)[0..len], name)) continue;
            _ = c.xcb_randr_set_output_primary(xc, self.root, o);
            _ = c.xcb_flush(xc);
            return true;
        }
        return false;
    }

    /// The cursor X shows over windows that set none: the theme's default
    /// arrow, at scale 1 as Xwayland draws it.
    pub fn setDefaultCursor(self: *XWayland) void {
        const mgr = self.server.cursor_mgr orelse return;
        if (!c.wlr_xcursor_manager_load(mgr, 1)) return;
        const xc = c.wlr_xcursor_manager_get_xcursor(mgr, "default", 1) orelse
            c.wlr_xcursor_manager_get_xcursor(mgr, "left_ptr", 1) orelse return;
        const img = xc.*.images[0];
        c.wlr_xwayland_set_cursor(self.wlr, c.wlr_xcursor_image_get_buffer(img), @intCast(img.*.hotspot_x), @intCast(img.*.hotspot_y));
    }

    fn onReadyTimeout(data: ?*anyopaque) callconv(.c) c_int {
        const self: *XWayland = @ptrCast(@alignCast(data));
        log.err("XWayland did not become ready", .{});
        self.start();
        return 0;
    }

    fn start(self: *XWayland) void {
        if (self.ready_timer) |t| _ = c.wl_event_source_remove(t);
        self.ready_timer = null;
        if (self.started) return;
        self.started = true;
        self.server.runStartup();
    }

    fn onNewSurface(self: *XWayland, data: ?*anyopaque) void {
        const xs: *c.struct_wlr_xwayland_surface = @ptrCast(@alignCast(data));
        XView.create(self, xs) catch |e| log.err("cannot track an X window: {t}", .{e});
    }

    /// wWindowFor: the managed window of an X window.
    pub fn viewFor(self: *const XWayland, window: c.xcb_window_t) ?*View {
        if (window == 0) return null;
        for (self.xviews.items) |xv| if (xv.xs.window_id == window) return xv.view;
        return null;
    }

    // ---- properties ----

    const Props = struct {
        x: i32 = 0,
        y: i32 = 0,
        width: i32 = 1,
        height: i32 = 1,
        delete_window: bool = false,
        take_focus: bool = false,
        normal: client.NormalHints = .{},
        hints: ?c.xcb_icccm_wm_hints_t = null,
        /// WM_TRANSIENT_FOR as XGetTransientForHint and wManageWindow
        /// read it: None or the window itself becomes the root.
        transient_for: c.xcb_window_t = 0,
        window_type: ?client.WindowType = null,
        state_above: bool = false,
        state_below: bool = false,
        state_fullscreen: bool = false,
        mwm: ?client.MWMHints = null,
        client_leader: c.xcb_window_t = 0,
        title: ?[:0]u8 = null,
        instance: ?[]u8 = null,
        class: ?[]u8 = null,

        fn deinit(p: *Props) void {
            inline for (.{ "title", "instance", "class" }) |f| if (@field(p, f)) |s| gpa.free(s);
        }
    };

    fn getProperty(xc: *c.xcb_connection_t, window: c.xcb_window_t, prop: c.xcb_atom_t, typ: c.xcb_atom_t, len: u32) c.xcb_get_property_cookie_t {
        return c.xcb_get_property(xc, 0, window, prop, typ, 0, len);
    }

    /// A property's 32-bit items if it has the given type and format 32.
    fn items32(r: *c.xcb_get_property_reply_t, typ: c.xcb_atom_t) []const u32 {
        if (r.type != typ or r.format != 32) return &.{};
        const n: usize = @intCast(c.xcb_get_property_value_length(r));
        const p: [*]const u32 = @ptrCast(@alignCast(c.xcb_get_property_value(r)));
        return p[0 .. n / 4];
    }

    fn text8(r: *c.xcb_get_property_reply_t) ?[:0]u8 {
        if (r.type == 0 or r.format != 8) return null;
        const n: usize = @intCast(c.xcb_get_property_value_length(r));
        const p: [*]const u8 = @ptrCast(c.xcb_get_property_value(r));
        return gpa.dupeSentinel(u8, p[0..n], 0) catch null;
    }

    /// Everything wManageWindow reads from the client, in one round trip.
    fn readProps(self: *XWayland, window: c.xcb_window_t) Props {
        var p: Props = .{};
        const xc = self.conn() orelse return p;
        const geo_ck = c.xcb_get_geometry(xc, window);
        const prot_ck = c.xcb_icccm_get_wm_protocols(xc, window, self.atom(.wm_protocols));
        const nh_ck = c.xcb_icccm_get_wm_normal_hints(xc, window);
        const wh_ck = c.xcb_icccm_get_wm_hints(xc, window);
        const tf_ck = c.xcb_icccm_get_wm_transient_for(xc, window);
        const class_ck = c.xcb_icccm_get_wm_class(xc, window);
        // wmaker reads one item of _NET_WM_WINDOW_TYPE. _NET_WM_STATE is a
        // set, and fullscreen need not be its first item, so read it all.
        const state_ck = getProperty(xc, window, self.atom(.net_wm_state), c.XCB_ATOM_ATOM, 32);
        const type_ck = getProperty(xc, window, self.atom(.net_wm_window_type), c.XCB_ATOM_ATOM, 1);
        const mwm_ck = getProperty(xc, window, self.atom(.motif_wm_hints), self.atom(.motif_wm_hints), 5);
        const leader_ck = getProperty(xc, window, self.atom(.wm_client_leader), c.XCB_ATOM_WINDOW, 1);
        const netname_ck = getProperty(xc, window, self.atom(.net_wm_name), self.atom(.utf8_string), 4096);
        const name_ck = getProperty(xc, window, c.XCB_ATOM_WM_NAME, c.XCB_GET_PROPERTY_TYPE_ANY, 4096);

        if (c.xcb_get_geometry_reply(xc, geo_ck, null)) |g| {
            defer c.free(g);
            p.x = g.*.x;
            p.y = g.*.y;
            p.width = g.*.width;
            p.height = g.*.height;
        }
        var prot: c.xcb_icccm_get_wm_protocols_reply_t = undefined;
        if (c.xcb_icccm_get_wm_protocols_reply(xc, prot_ck, &prot, null) != 0) {
            for (prot.atoms[0..prot.atoms_len]) |a| {
                if (a == self.atom(.wm_delete_window)) p.delete_window = true;
                if (a == self.atom(.wm_take_focus)) p.take_focus = true;
            }
            c.xcb_icccm_get_wm_protocols_reply_wipe(&prot);
        }
        var nh: c.xcb_size_hints_t = undefined;
        if (c.xcb_icccm_get_wm_normal_hints_reply(xc, nh_ck, &nh, null) != 0) p.normal = .{
            .flags = nh.flags,
            .x = nh.x,
            .y = nh.y,
            .min_width = nh.min_width,
            .min_height = nh.min_height,
            .max_width = nh.max_width,
            .max_height = nh.max_height,
            .width_inc = nh.width_inc,
            .height_inc = nh.height_inc,
            .min_aspect_x = nh.min_aspect_num,
            .min_aspect_y = nh.min_aspect_den,
            .max_aspect_x = nh.max_aspect_num,
            .max_aspect_y = nh.max_aspect_den,
            .base_width = nh.base_width,
            .base_height = nh.base_height,
            .win_gravity = nh.win_gravity,
        };
        var wh: c.xcb_icccm_wm_hints_t = undefined;
        if (c.xcb_icccm_get_wm_hints_reply(xc, wh_ck, &wh, null) != 0) p.hints = wh;
        var tf: c.xcb_window_t = 0;
        if (c.xcb_icccm_get_wm_transient_for_reply(xc, tf_ck, &tf, null) != 0)
            p.transient_for = if (tf == 0 or tf == window) self.root else tf;
        var class: c.xcb_icccm_get_wm_class_reply_t = undefined;
        if (c.xcb_icccm_get_wm_class_reply(xc, class_ck, &class, null) != 0) {
            p.instance = gpa.dupe(u8, std.mem.span(class.instance_name)) catch null;
            p.class = gpa.dupe(u8, std.mem.span(class.class_name)) catch null;
            c.xcb_icccm_get_wm_class_reply_wipe(&class);
        }
        if (c.xcb_get_property_reply(xc, state_ck, null)) |r| {
            defer c.free(r);
            for (items32(r, c.XCB_ATOM_ATOM)) |a| {
                if (a == self.atom(.net_wm_state_above)) p.state_above = true;
                if (a == self.atom(.net_wm_state_below)) p.state_below = true;
                if (a == self.atom(.net_wm_state_fullscreen)) p.state_fullscreen = true;
            }
        }
        if (c.xcb_get_property_reply(xc, type_ck, null)) |r| {
            defer c.free(r);
            const t = items32(r, c.XCB_ATOM_ATOM);
            if (t.len > 0) for (self.type_atoms, 0..) |a, i| {
                if (a != 0 and a == t[0]) p.window_type = window_types[i];
            };
        }
        if (c.xcb_get_property_reply(xc, mwm_ck, null)) |r| {
            defer c.free(r);
            // PropGetCheckProperty fails on the wrong type or format.
            if (r.*.type == self.atom(.motif_wm_hints) and r.*.format == 32)
                p.mwm = client.mwmHintsFromProperty(items32(r, self.atom(.motif_wm_hints)));
        }
        if (c.xcb_get_property_reply(xc, leader_ck, null)) |r| {
            defer c.free(r);
            const l = items32(r, c.XCB_ATOM_WINDOW);
            if (l.len > 0) p.client_leader = l[0];
        }
        // wNETWMGetWindowName, else wFetchName.
        if (c.xcb_get_property_reply(xc, netname_ck, null)) |r| {
            defer c.free(r);
            p.title = text8(r);
        }
        if (c.xcb_get_property_reply(xc, name_ck, null)) |r| {
            defer c.free(r);
            if (p.title == null) p.title = text8(r);
        }
        return p;
    }

    /// get_window_image_from_x11: the best image of a window's _NET_WM_ICON
    /// for IconSize and EnforceIconMargin, or null.
    pub fn netIcon(self: *XWayland, window: c.xcb_window_t) ?*raster.Image {
        const xc = self.conn() orelse return null;
        const ck = c.xcb_get_property(xc, 0, window, self.atom(.net_wm_icon), c.XCB_ATOM_CARDINAL, 0, clienticon.max_set_len);
        const r = c.xcb_get_property_reply(xc, ck, null) orelse return null;
        defer c.free(r);
        const data = items32(r, c.XCB_ATOM_CARDINAL);
        if (data.len < 2) return null;
        const d = &self.server.settings.defaults;
        const img = clienticon.bestIcon(gpa, data, d.int("IconSize"), d.boolean("EnforceIconMargin")) orelse return null;
        clienticon.keepLargest(gpa, img, data);
        return img;
    }

    /// A window's WM_HINTS, read now.
    pub fn wmHints(self: *XWayland, window: c.xcb_window_t) ?c.xcb_icccm_wm_hints_t {
        const xc = self.conn() orelse return null;
        var wh: c.xcb_icccm_wm_hints_t = undefined;
        if (c.xcb_icccm_get_wm_hints_reply(xc, c.xcb_icccm_get_wm_hints(xc, window), &wh, null) == 0) return null;
        return wh;
    }

    /// get_wwindow_image_from_wmhints: the IconPixmapHint pixmap, with
    /// its mask when IconMaskHint is set. Null without the hint or when
    /// the pixmap is gone.
    pub fn hintsImage(self: *XWayland, h: c.xcb_icccm_wm_hints_t) ?*raster.Image {
        if (h.flags & c.XCB_ICCCM_WM_HINT_ICON_PIXMAP == 0 or h.icon_pixmap == 0) return null;
        return self.drawableImage(h.icon_pixmap, if (h.flags & c.XCB_ICCCM_WM_HINT_ICON_MASK != 0) h.icon_mask else 0);
    }

    /// One drawable's contents, as XGetImage(ZPixmap) returns them.
    const Got = struct {
        reply: *c.xcb_get_image_reply_t,
        z: clienticon.ZImage,
    };

    fn getImage(self: *XWayland, d: c.xcb_drawable_t) ?Got {
        const xc = self.conn() orelse return null;
        const g = c.xcb_get_geometry_reply(xc, c.xcb_get_geometry(xc, d), null) orelse return null;
        defer c.free(g);
        const w: u32 = g.*.width;
        const h: u32 = g.*.height;
        const r = c.xcb_get_image_reply(xc, c.xcb_get_image(xc, c.XCB_IMAGE_FORMAT_Z_PIXMAP, d, 0, 0, @intCast(w), @intCast(h), 0xffffffff), null) orelse return null;
        const setup = c.xcb_get_setup(xc);
        var bpp: u32 = r.*.depth;
        var pad: u32 = 32;
        var it = c.xcb_setup_pixmap_formats_iterator(setup);
        while (it.rem > 0) : (c.xcb_format_next(&it)) if (it.data.*.depth == r.*.depth) {
            bpp = it.data.*.bits_per_pixel;
            pad = it.data.*.scanline_pad;
        };
        const stride: usize = ((w * bpp + pad - 1) / pad) * pad / 8;
        const len: usize = @intCast(c.xcb_get_image_data_length(r));
        if (len < stride * h) {
            c.free(r);
            return null;
        }
        const data: [*]const u8 = c.xcb_get_image_data(r);
        return .{ .reply = r, .z = .{
            .width = w,
            .height = h,
            .depth = r.*.depth,
            .bits_per_pixel = @intCast(bpp),
            .stride = stride,
            .data = data[0..len],
            .lsb_first = setup.*.image_byte_order == c.XCB_IMAGE_ORDER_LSB_FIRST,
            .bitmap_lsb_first = setup.*.bitmap_format_bit_order == c.XCB_IMAGE_ORDER_LSB_FIRST,
        } };
    }

    /// RCreateImageFromDrawable.
    fn drawableImage(self: *XWayland, d: c.xcb_drawable_t, mask: c.xcb_pixmap_t) ?*raster.Image {
        const xc = self.conn() orelse return null;
        const img = self.getImage(d) orelse return null;
        defer c.free(img.reply);
        const m = if (mask != 0) self.getImage(mask) else null;
        defer if (m) |x| c.free(x.reply);
        const screen = c.xcb_setup_roots_iterator(c.xcb_get_setup(xc)).data;
        // XGetImage of a pixmap of another depth has no channel masks.
        var masks: [3]u32 = .{ 0, 0, 0 };
        if (img.z.depth == screen.*.root_depth) {
            var dit = c.xcb_screen_allowed_depths_iterator(screen);
            while (dit.rem > 0) : (c.xcb_depth_next(&dit)) {
                var vit = c.xcb_depth_visuals_iterator(dit.data);
                while (vit.rem > 0) : (c.xcb_visualtype_next(&vit)) if (vit.data.*.visual_id == screen.*.root_visual) {
                    masks = .{ vit.data.*.red_mask, vit.data.*.green_mask, vit.data.*.blue_mask };
                };
            }
        }
        return clienticon.fromZImage(gpa, &img.z, if (m) |*x| &x.z else null, screen.*.root_depth, masks);
    }

    /// wlroots reads properties synchronously when it associates a surface,
    /// outside its X event loop, and X events that arrive meanwhile (such
    /// as another window's WL_SURFACE_SERIAL) wait in xcb's queue until the
    /// socket becomes readable again. A round trip makes it readable.
    fn kick(self: *XWayland) void {
        const xc = self.conn() orelse return;
        c.xcb_discard_reply(xc, c.xcb_get_input_focus(xc).sequence);
        _ = c.xcb_flush(xc);
    }
};

/// The level tree for a Window Maker window level.
fn levelFor(l: i32) Level {
    if (l <= client.DESKTOP_LEVEL) return .desktop;
    if (l < client.NORMAL_LEVEL) return .sunken;
    if (l < client.FLOATING_LEVEL) return .normal;
    if (l < client.DOCK_LEVEL) return .floating;
    if (l < client.SUBMENU_LEVEL) return .dock;
    if (l < client.MAIN_MENU_LEVEL) return .submenu;
    if (l < 21) return .main_menu;
    if (l < client.FULLSCREEN_LEVEL) return .status;
    if (l < 100) return .fullscreen;
    if (l < client.POPUP_LEVEL) return .modal;
    if (l < 1000) return .popup;
    return .screensaver;
}

/// One X window: managed with a View, unframed (override-redirect), a
/// dockapp's withdrawn main window or icon window (dockapps.zig), or
/// left alone.
pub const XView = struct {
    xw: *XWayland,
    xs: *c.struct_wlr_xwayland_surface,
    view: ?*View = null,
    /// The client's surface tree inside its view, while the surface is
    /// mapped.
    client_tree: ?*scene.Tree = null,
    /// An override-redirect window's surface tree.
    unmanaged_tree: ?*scene.Tree = null,
    surface_mapped: bool = false,
    /// Started withdrawn (a dockapp): not managed.
    withdrawn: bool = false,
    /// Unmaps the withdrawn window once wlroots has mapped it.
    unmap_idle: ?*c.struct_wl_event_source = null,

    // What manage read.
    hints: client.NormalHints = .{},
    take_focus: bool = false,
    transient_for: c.xcb_window_t = 0,
    level: i32 = client.NORMAL_LEVEL,
    window_type: ?client.WindowType = null,
    instance: ?[]u8 = null,
    class: ?[]u8 = null,
    /// main_window: the WM_HINTS window group, else WM_CLIENT_LEADER (0
    /// for none). Windows with the same one are one application.
    group_leader: c.xcb_window_t = 0,
    /// wwin->wm_hints, kept up to date.
    wm_hints: ?c.xcb_icccm_wm_hints_t = null,

    destroy_l: c.struct_wl_listener = .{},
    associate: c.struct_wl_listener = .{},
    dissociate: c.struct_wl_listener = .{},
    map_request: c.struct_wl_listener = .{},
    request_configure: c.struct_wl_listener = .{},
    request_activate: c.struct_wl_listener = .{},
    request_minimize: c.struct_wl_listener = .{},
    request_fullscreen: c.struct_wl_listener = .{},
    request_close: c.struct_wl_listener = .{},
    set_title: c.struct_wl_listener = .{},
    set_geometry: c.struct_wl_listener = .{},
    set_hints: c.struct_wl_listener = .{},
    set_icon: c.struct_wl_listener = .{},
    surface_map: c.struct_wl_listener = .{},
    surface_unmap: c.struct_wl_listener = .{},

    fn create(xw: *XWayland, xs: *c.struct_wlr_xwayland_surface) !void {
        const self = try gpa.create(XView);
        errdefer gpa.destroy(self);
        try xw.xviews.append(gpa, self);
        self.* = .{ .xw = xw, .xs = xs };
        const e = &xs.events;
        wl.connect(&e.destroy, XView, "destroy_l", self, onDestroy);
        wl.connect(&e.associate, XView, "associate", self, onAssociate);
        wl.connect(&e.dissociate, XView, "dissociate", self, onDissociate);
        wl.connect(&e.map_request, XView, "map_request", self, onMapRequest);
        wl.connect(&e.request_configure, XView, "request_configure", self, onRequestConfigure);
        wl.connect(&e.request_activate, XView, "request_activate", self, onRequestActivate);
        wl.connect(&e.request_minimize, XView, "request_minimize", self, onRequestMinimize);
        wl.connect(&e.request_fullscreen, XView, "request_fullscreen", self, onRequestFullscreen);
        wl.connect(&e.request_close, XView, "request_close", self, onRequestClose);
        wl.connect(&e.set_title, XView, "set_title", self, onSetTitle);
        wl.connect(&e.set_geometry, XView, "set_geometry", self, onSetGeometry);
        wl.connect(&e.set_hints, XView, "set_hints", self, onSetHints);
        wl.connect(&e.set_icon, XView, "set_icon", self, onSetIcon);
    }

    fn server(self: *const XView) *Server {
        return self.xw.server;
    }

    pub fn surface(self: *const XView) ?*c.struct_wlr_surface {
        return self.xs.surface;
    }

    pub fn ownerView(self: *const XView) ?*View {
        if (self.transient_for == self.xw.root) return null;
        return self.xw.viewFor(self.transient_for);
    }

    fn onDestroy(self: *XView, _: ?*anyopaque) void {
        if (self.unmap_idle) |src| _ = c.wl_event_source_remove(src);
        self.unmanage();
        dockapps.destroyed(self);
        _ = self.dropUnmanaged();
        inline for (.{ "destroy_l", "associate", "dissociate", "map_request", "request_configure", "request_activate", "request_minimize", "request_fullscreen", "request_close", "set_title", "set_geometry", "set_hints", "set_icon", "surface_map", "surface_unmap" }) |f|
            wl.disconnect(&@field(self, f));
        const list = &self.xw.xviews;
        for (list.items, 0..) |x, i| if (x == self) {
            _ = list.swapRemove(i);
            break;
        };
        inline for (.{ "instance", "class" }) |f| if (@field(self, f)) |s| gpa.free(s);
        gpa.destroy(self);
    }

    // ---- surface association ----

    fn onAssociate(self: *XView, _: ?*anyopaque) void {
        self.xw.kick();
        const surf = self.xs.surface orelse return;
        wl.connect(&surf.*.events.map, XView, "surface_map", self, onSurfaceMap);
        wl.connect(&surf.*.events.unmap, XView, "surface_unmap", self, onSurfaceUnmap);
        // Xwayland may attach the first buffer before the serial pairs the
        // surface; wlroots maps only on a later commit, which may not come.
        if (surf.*.mapped) {
            self.onSurfaceMap(null);
        } else if (c.wlr_surface_has_buffer(surf)) {
            c.wlr_surface_map(surf);
        }
    }

    fn onDissociate(self: *XView, _: ?*anyopaque) void {
        if (self.surface_mapped) self.onSurfaceUnmap(null);
        wl.disconnect(&self.surface_map);
        wl.disconnect(&self.surface_unmap);
    }

    fn onSurfaceMap(self: *XView, _: ?*anyopaque) void {
        if (self.surface_mapped) return;
        const surf = self.xs.surface orelse return;
        self.surface_mapped = true;
        const s = self.server();
        if (dockapps.surfaceMapped(self)) return;
        if (self.xs.override_redirect) {
            const tree = scene.subsurfaceTree(s.level(.popup), surf) orelse return;
            self.unmanaged_tree = tree;
            tree.node().setPosition(self.xs.x, self.xs.y);
            if (c.wlr_xwayland_surface_override_redirect_wants_focus(self.xs)) s.keyboardEnter(surf);
            return;
        }
        // Mapped before the XWM took over: manage it now, as
        // manageAllWindows does at startup.
        if (self.view == null and !self.withdrawn) self.manage();
        const v = self.view orelse return;
        self.client_tree = scene.subsurfaceTree(v.surface_tree, surf);
        // Xwayland sets _XWAYLAND_RANDR_EMU_MONITOR_RECTS when it maps the
        // window, after manage read the client's state.
        if (v.fullscreen) v.fitFullscreen();
        if (v.focused) {
            self.activate(true);
            s.keyboardEnter(surf);
        }
        if (v.mapped and !v.hidden) self.restack(true);
    }

    fn onSurfaceUnmap(self: *XView, _: ?*anyopaque) void {
        if (!self.surface_mapped) return;
        self.surface_mapped = false;
        if (self.dropUnmanaged()) return;
        if (dockapps.surfaceUnmapped(self)) return;
        // The client withdrew the window: wUnmanageWindow.
        self.unmanage();
    }

    /// Removes an override-redirect window's tree. Returns whether there
    /// was one.
    fn dropUnmanaged(self: *XView) bool {
        const tree = self.unmanaged_tree orelse return false;
        self.unmanaged_tree = null;
        tree.node().destroy();
        self.server().restoreKeyboard();
        return true;
    }

    pub fn unmanage(self: *XView) void {
        const v = self.view orelse return;
        self.view = null;
        self.client_tree = null;
        if (v.mapped) v.unmapped();
        v.destroyView();
    }

    fn onSetGeometry(self: *XView, _: ?*anyopaque) void {
        if (self.unmanaged_tree) |t| t.node().setPosition(self.xs.x, self.xs.y);
    }

    fn onSetTitle(self: *XView, _: ?*anyopaque) void {
        if (self.view) |v| {
            v.frame.setTitle(self.xs.title);
            v.server.protocols.syncView(v);
            v.server.menus.viewTitleChanged(v);
            v.server.icons.titleChanged(v);
        }
    }

    /// The WM_HINTS PropertyNotify (client.c): the UrgencyHint, then
    /// wAppBounceWhileUrgent.
    fn onSetHints(self: *XView, _: ?*anyopaque) void {
        const v = self.view orelse return;
        const h = self.xs.hints orelse return;
        self.wm_hints = h.*;
        v.urgent = h.*.flags & c.XCB_ICCCM_WM_HINT_X_URGENCY != 0;
        // An icon pixmap updates the miniwindow and the application icon.
        if (h.*.flags & (c.XCB_ICCCM_WM_HINT_ICON_PIXMAP | c.XCB_ICCCM_WM_HINT_ICON_WINDOW) != 0)
            v.server.icons.clientIconChanged(v, true);
        v.server.icons.urgencyChanged(v);
    }

    /// The _NET_WM_ICON PropertyNotify: updateIconImage.
    fn onSetIcon(self: *XView, _: ?*anyopaque) void {
        const v = self.view orelse return;
        if (v.net_icon) |i| i.release();
        v.net_icon = self.xw.netIcon(self.xs.window_id);
        v.server.icons.clientIconChanged(v, false);
    }

    // ---- wManageWindow ----

    fn onMapRequest(self: *XView, _: ?*anyopaque) void {
        if (self.xs.override_redirect or self.view != null) return;
        // A dockapp's icon window, mapped by its client, stays on its tile.
        if (dockapps.isIconWindow(self.xw, self.xs.window_id)) return;
        self.withdrawn = false;
        self.manage();
    }

    fn screenBox(self: *const XView) c.struct_wlr_box {
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(self.server().output_layout, null, &box);
        return box;
    }

    /// wGetRectForHead of the head containing a point.
    fn headAt(self: *const XView, x: f64, y: f64) c.struct_wlr_box {
        const s = self.server();
        var out = c.wlr_output_layout_output_at(s.output_layout, x, y);
        if (out == null and s.outputs.items.len > 0) out = s.outputs.items[0].wlr_output;
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, out, &box);
        return box;
    }

    fn iconSize(self: *const XView) i32 {
        return self.server().settings.defaults.int("IconSize");
    }

    fn manage(self: *XView) void {
        const s = self.server();
        var p = self.xw.readProps(self.xs.window_id);
        defer p.deinit();

        // wManageWindow treats WithdrawnState and the DockApp class as
        // dockapps: their main window gets an application, and the
        // window is withdrawn again.
        var iconic = false;
        if (p.hints) |h| if (h.flags & c.XCB_ICCCM_WM_HINT_STATE != 0) {
            if (h.initial_state == c.XCB_ICCCM_WM_STATE_WITHDRAWN) self.withdrawn = true;
            if (h.initial_state == c.XCB_ICCCM_WM_STATE_ICONIC) iconic = true;
        };
        if (p.class) |cl| if (std.mem.eql(u8, cl, "DockApp")) {
            self.withdrawn = true;
        };
        if (self.withdrawn) {
            var leader = p.client_leader;
            // window_group has priority over CLIENT_LEADER
            if (p.hints) |h| if (h.flags & c.XCB_ICCCM_WM_HINT_WINDOW_GROUP != 0) {
                leader = h.window_group;
            };
            dockapps.manage(self.xw, leader);
            // wlroots maps every window after its MapRequest.
            if (self.unmap_idle == null)
                self.unmap_idle = c.wl_event_loop_add_idle(s.loop, onUnmapIdle, self);
            return;
        }

        self.instance = p.instance;
        self.class = p.class;
        self.group_leader = p.client_leader;
        if (p.hints) |h| if (h.flags & c.XCB_ICCCM_WM_HINT_WINDOW_GROUP != 0) {
            self.group_leader = h.window_group;
        };
        p.instance = null;
        p.class = null;
        self.transient_for = p.transient_for;
        self.take_focus = p.take_focus;
        self.window_type = p.window_type;
        const box = self.screenBox();
        self.hints = client.fixNormalHints(p.normal, box.width, box.height);

        const owner = self.ownerView();
        const transient = p.transient_for != 0 and p.transient_for != self.xw.root;
        const input = if (p.hints) |h| h.flags & c.XCB_ICCCM_WM_HINT_INPUT != 0 else false;
        // wDefaultFillAttributes by WM_CLASS instance and class, twice as
        // wWindowSetupInitialAttributes does: the first fill (with the "*"
        // defaults) counts what it turned on as defined, the second only
        // what the window's own entries define.
        const user = s.settings.userAttributes(self.instance, self.class);
        var ain: client.AttributeInput = .{
            .user = user,
            .delete_window = p.delete_window,
            .transient = transient,
            .hints = self.hints,
            .mwm = p.mwm,
            .window_type = p.window_type,
            .above = p.state_above,
            .below = p.state_below,
            .owner_level = if (owner) |o| o.shell.xwayland.level else null,
            .no_input = client.noInput(input, if (p.hints) |h| h.input != 0 else true, p.take_focus),
        };
        const attrs = client.setupInitialAttributes(ain);
        ain.user = .{};
        const hint_flags = client.setupInitialAttributes(ain).flags;
        self.level = attrs.level;
        // Transients do not start miniaturized if their owners are not.
        if (owner) |o| if (iconic and !o.hidden) {
            iconic = false;
        };

        const v = View.init(s, .{ .xwayland = self }, emptyTree) catch {
            log.err("cannot manage an X window", .{});
            return;
        };
        self.view = v;
        if (p.hints) |h| v.urgent = h.flags & c.XCB_ICCCM_WM_HINT_X_URGENCY != 0;
        self.wm_hints = p.hints;
        // wNETWMCheckInitialClientState.
        v.net_icon = self.xw.netIcon(self.xs.window_id);
        const f = attrs.flags;
        v.flags = f;
        v.user = user;
        v.hint_flags = hint_flags;
        v.omnipresent = f.omnipresent;
        v.frame.kill_image = f.kill_close;
        v.frame.setDecorations(v.decorations());
        v.level = levelFor(attrs.level);
        if (v.level != .normal) v.tree.node().reparent(s.level(v.level));
        v.frame.setTitle(if (p.title) |t| t.ptr else null);

        const size = self.constrain(p.width, p.height);
        var x = p.x;
        var y = p.y;
        if (!iconic and self.hints.flags & (client.USPosition | client.PPosition) == 0) {
            if (owner != null and owner.?.mapped) {
                const pt = s.transientPosition(owner.?, size.width, size.height);
                x = pt.x;
                y = pt.y;
            } else {
                const pt = s.placeWindow(v, size.width, size.height);
                x = pt.x;
                y = pt.y;
            }
        } else if (self.hints.flags & client.PPosition != 0) {
            // A program position across heads is pulled onto the head
            // that holds most of it; one in dead space is scaled onto the
            // pointer's head.
            const heads = s.heads();
            const info = heads.placementInfo(.{ .x = x, .y = y, .w = size.width, .h = size.height });
            if (info.flags.dead) {
                const r = heads.rectFor(heads.forPointer());
                if (heads.scr_w > 0 and heads.scr_h > 0) {
                    x = r.x + @divTrunc(x * r.w, heads.scr_w);
                    y = r.y + @divTrunc(y * r.h, heads.scr_h);
                }
            } else if (info.flags.multiple) {
                const r = heads.rectFor(info.head);
                if (x < r.x) {
                    x = r.x;
                } else if (x + size.width > r.x + r.w) x = r.x + r.w - size.width;
                if (y < r.y) {
                    y = r.y;
                } else if (y + size.height > r.y + r.h) y = r.y + r.h - size.height;
            }
        }
        // wNETWMPositionSplash: centred on the head under the pointer.
        if (p.window_type == .splash) {
            const head = self.headAt(s.cursor.x, s.cursor.y);
            x = head.x + @divTrunc(head.width - size.width, 2);
            y = head.y + @divTrunc(head.height - size.height, 2);
        }
        // With a gravity to the south, account for the frame.
        if (client.gravityOffsets(self.hints.win_gravity).y > 0)
            y -= v.frame.top_width + v.frame.bottom_width;

        v.client_w = size.width;
        v.client_h = size.height;
        v.frame_x = x;
        v.frame_y = y;
        v.placed = true;
        v.workspace = v.startWorkspace();
        v.layoutFrame();
        if (iconic) {
            s.icons.manageIconic(v);
            return;
        }
        v.mapped = true;
        // A window of a restored session goes where it was saved.
        if (session.placeSaved(v)) |st| {
            v.show();
            return session.applySaved(v, st);
        }
        v.show();
        // wNETWMCheckInitialClientState: games and players set
        // _NET_WM_STATE_FULLSCREEN before they map.
        if (p.state_fullscreen) v.setFullscreen(true);
    }

    /// wClientSetState(WithdrawnState) and the unmap of wUnmanageWindow.
    fn onUnmapIdle(data: ?*anyopaque) callconv(.c) void {
        const self: *XView = @ptrCast(@alignCast(data));
        self.unmap_idle = null;
        if (!self.withdrawn) return;
        const xc = self.xw.conn() orelse return;
        _ = c.xcb_unmap_window(xc, self.xs.window_id);
        _ = c.xcb_flush(xc);
    }

    fn emptyTree(tree: *scene.Tree, _: @import("view.zig").Shell) ?*scene.Tree {
        return scene.Tree.create(tree);
    }

    // ---- requests from the client ----

    /// wClientConfigure.
    fn onRequestConfigure(self: *XView, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xwayland_surface_configure_event = @ptrCast(@alignCast(data));
        const v = self.view orelse {
            if (dockapps.configureRequest(self, ev.width, ev.height)) return;
            // Not managed by us: do what it asks.
            c.wlr_xwayland_surface_configure(self.xs, ev.x, ev.y, ev.width, ev.height);
            return;
        };
        if (v.shaded) return;
        // A fullscreen window keeps its box, as in Mutter. A game that
        // sets an emulated mode and then resizes to it gets the mode's
        // size, which Xwayland scales up to fill the head.
        if (v.fullscreen) return v.fitFullscreen();
        const mask = ev.mask;
        if (mask & (c.XCB_CONFIG_WINDOW_X | c.XCB_CONFIG_WINDOW_Y | c.XCB_CONFIG_WINDOW_WIDTH | c.XCB_CONFIG_WINDOW_HEIGHT) == 0) return;
        const ofs_y = client.gravityOffsets(self.hints.win_gravity).y;
        const nx: i32 = if (mask & c.XCB_CONFIG_WINDOW_X != 0) ev.x else v.frame_x;
        const ny: i32 = if (mask & c.XCB_CONFIG_WINDOW_Y != 0) ev.y - (if (ofs_y < 0) 0 else v.frame.top_width) else v.frame_y;
        var nw: i32 = if (mask & c.XCB_CONFIG_WINDOW_WIDTH != 0) ev.width else v.client_w;
        var nh: i32 = if (mask & c.XCB_CONFIG_WINDOW_HEIGHT != 0) ev.height else v.client_h;
        v.max.maximized &= ~moveres.resizeClearsMax(nw != v.max.old_geometry.width, nh != v.max.old_geometry.height);
        const size = self.constrain(nw, nh);
        nw = size.width;
        nh = size.height;
        v.configure(nx, ny, nw, nh);
        v.max.old_geometry = .{ .x = nx, .y = ny, .width = nw, .height = nh };
    }

    /// _NET_ACTIVE_WINDOW.
    fn onRequestActivate(self: *XView, _: ?*anyopaque) void {
        const v = self.view orelse return;
        if (!v.mapped or v.hidden) return;
        v.raise();
        self.server().focusView(v);
    }

    /// WM_CHANGE_STATE to IconicState, or _NET_WM_STATE_HIDDEN set or
    /// cleared.
    fn onRequestMinimize(self: *XView, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xwayland_minimize_event = @ptrCast(@alignCast(data));
        const v = self.view orelse return;
        if (!ev.minimize) {
            self.server().icons.deiconify(v);
        } else if (v.miniaturizable()) v.iconify();
    }

    /// _NET_WM_STATE_FULLSCREEN from a _NET_WM_STATE client message; wlroots
    /// has already updated xs.fullscreen.
    fn onRequestFullscreen(self: *XView, _: ?*anyopaque) void {
        const v = self.view orelse return;
        if (v.mapped) v.setFullscreen(self.xs.fullscreen);
    }

    /// _NET_CLOSE_WINDOW.
    fn onRequestClose(self: *XView, _: ?*anyopaque) void {
        const v = self.view orelse return;
        if (!v.flags.no_closable) v.close();
    }

    // ---- what View asks of X windows ----

    /// WM_NORMAL_HINTS, fixed as wClientGetNormalHints does, for moveres.
    pub fn sizeHints(self: *const XView) moveres.Hints {
        const h = self.hints;
        return .{
            .min_w = h.min_width,
            .min_h = h.min_height,
            .max_w = h.max_width,
            .max_h = h.max_height,
            .w_inc = h.width_inc,
            .h_inc = h.height_inc,
            .base_w = h.base_width,
            .base_h = h.base_height,
            .aspect = if (h.flags & client.PAspect != 0) .{
                .min_x = h.min_aspect_x,
                .min_y = h.min_aspect_y,
                .max_x = h.max_aspect_x,
                .max_y = h.max_aspect_y,
            } else null,
        };
    }

    /// wWindowConstrainSize.
    fn constrain(self: *const XView, w_: i32, h_: i32) struct { width: i32, height: i32 } {
        const box = self.screenBox();
        const maximized = if (self.view) |v| v.max.maximized != 0 else false;
        var w = w_;
        var h = h_;
        moveres.constrainSize(self.sizeHints(), maximized, .{ .w = box.width, .h = box.height, .icon_size = self.iconSize() }, &w, &h);
        return .{ .width = w, .height = h };
    }

    /// Tells the client where its window is and how big.
    pub fn syncGeometry(self: *XView) void {
        const v = self.view orelse return;
        const clamp = struct {
            fn pos(n: i32) i16 {
                return @intCast(std.math.clamp(n, std.math.minInt(i16), std.math.maxInt(i16)));
            }
            fn size(n: i32) u16 {
                return @intCast(std.math.clamp(n, 1, std.math.maxInt(u16)));
            }
        };
        c.wlr_xwayland_surface_configure(self.xs, clamp.pos(v.clientX()), clamp.pos(v.clientY()), clamp.size(v.client_w), clamp.size(v.client_h));
    }

    pub fn activate(self: *XView, focused: bool) void {
        if (!self.surface_mapped) return;
        c.wlr_xwayland_surface_activate(self.xs, focused);
    }

    pub fn restack(self: *XView, above: bool) void {
        if (!self.surface_mapped) return;
        c.wlr_xwayland_surface_restack(self.xs, null, if (above) c.XCB_STACK_MODE_ABOVE else c.XCB_STACK_MODE_BELOW);
    }

    /// Stacks the window directly below `sibling`.
    pub fn restackBelow(self: *XView, sibling: *XView) void {
        if (!self.surface_mapped or !sibling.surface_mapped) return;
        c.wlr_xwayland_surface_restack(self.xs, sibling.xs, c.XCB_STACK_MODE_BELOW);
    }

    /// The size of the RandR mode the client emulates on the head whose
    /// corner is (x, y), from the _XWAYLAND_RANDR_EMU_MONITOR_RECTS
    /// Xwayland sets on the windows of a client that changed the mode:
    /// x, y, width and height for each head. Null when it emulates none
    /// there.
    pub fn emulatedMode(self: *XView, x: i32, y: i32) ?struct { w: i32, h: i32 } {
        const xc = self.xw.conn() orelse return null;
        const ck = c.xcb_get_property(xc, 0, self.xs.window_id, self.xw.atom(.xwayland_randr_emu_monitor_rects), c.XCB_ATOM_CARDINAL, 0, 64);
        const r = c.xcb_get_property_reply(xc, ck, null) orelse return null;
        defer c.free(r);
        const items = XWayland.items32(r, c.XCB_ATOM_CARDINAL);
        var i: usize = 0;
        while (i + 4 <= items.len) : (i += 4) {
            const rx: i32 = @bitCast(items[i]);
            const ry: i32 = @bitCast(items[i + 1]);
            const w: i32 = @intCast(@min(items[i + 2], max_emulated));
            const h: i32 = @intCast(@min(items[i + 3], max_emulated));
            if (rx == x and ry == y and w > 0 and h > 0) return .{ .w = w, .h = h };
        }
        return null;
    }

    /// The largest emulated mode side taken, as X sizes are 16-bit.
    const max_emulated = std.math.maxInt(u16);

    /// wClientSendProtocol(WM_DELETE_WINDOW).
    pub fn close(self: *XView) void {
        const xc = self.xw.conn() orelse return;
        var ev: c.xcb_client_message_event_t = std.mem.zeroes(c.xcb_client_message_event_t);
        ev.response_type = c.XCB_CLIENT_MESSAGE;
        ev.format = 32;
        ev.window = self.xs.window_id;
        ev.type = self.xw.atom(.wm_protocols);
        ev.data.data32[0] = self.xw.atom(.wm_delete_window);
        ev.data.data32[1] = c.XCB_CURRENT_TIME;
        _ = c.xcb_send_event(xc, 0, self.xs.window_id, c.XCB_EVENT_MASK_NO_EVENT, @ptrCast(&ev));
        _ = c.xcb_flush(xc);
    }

    /// wClientKill.
    pub fn kill(self: *XView) void {
        const xc = self.xw.conn() orelse return;
        _ = c.xcb_kill_client(xc, self.xs.window_id);
        _ = c.xcb_flush(xc);
    }
};
