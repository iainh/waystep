//! The desktop notification server (org.freedesktop.Notifications 1.2 on
//! the session bus), drawn as a flat, light take on NeXTSTEP's panels:
//! each notification is a light gray panel with a hairline edge and a
//! shadow, a quiet title bar naming the program (muted red for a critical
//! one) with a close box, then its icon, summary, body and action
//! buttons. They stack from a corner of the primary head
//! (NotificationPosition), newest nearest the corner. A click on a
//! notification runs its default action and dismisses it, a click on a
//! button runs that action, and a click on the close box or with another
//! button only dismisses it. A notification goes after NotificationTimeout
//! seconds unless it asks for its own timeout or is critical.
//! NotificationDoNotDisturb shows only critical ones. While a fullscreen
//! window is above the other windows on the primary head, the others wait
//! hidden, their timeouts stopped, and show when it leaves. With Notifications
//! = NO, WayStep gives up the name so that another server can take it.
//!
//! A notification with a `value` hint (0 to 100), as waystep-volume and
//! waystep-brightness send, is a level popup instead: its icon, summary
//! and a bar, alone at the bottom centre, shown in Do Not Disturb too. A
//! notification with the stack tag of one showing (dunst's
//! x-dunst-stack-tag or x-canonical-private-synchronous) replaces it.

const std = @import("std");
const c = @import("c");
const scene = @import("scene.zig");
const build_options = @import("build_options");
const dbus = @import("dbus.zig");
const font = @import("wstk").font;
const raster = @import("wstk").raster;
const buffer = @import("render/buffer.zig");
const PixelBuffer = buffer.PixelBuffer;
const wings = @import("wstk").wings;
const config = @import("wstk").defaults;
const toplevelicon = @import("toplevelicon.zig");
const Server = @import("server.zig").Server;
const placement = @import("wm/placement.zig");
const Shadow = @import("shadow.zig").Shadow;
const Rgb = wings.Rgb;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.notify);

const bus_name = "org.freedesktop.Notifications";
const path = "/org/freedesktop/Notifications";

/// Logical pixels.
const width = 340;
const level_width = 300;
const bar_h = 10;
const pad = 10;
const icon_size = 48;
const gap = 8;
const button_h = 24;
/// The body is cut after this many pixels.
const max_body_h = 140;
/// The notifications kept at once, more than a screen shows. Critical
/// ones and ones that never expire stay until closed, and the rest stay
/// while held back: past this the oldest goes, as if it expired.
const max_notes = 32;

/// The colours.
const edge = Rgb.hex(0x9a9a9a);
const body_back = Rgb.hex(0xe8e8e8);
const title_back = Rgb.hex(0xb8b8b8);
const title_text = Rgb.hex(0x333333);
const critical_back = Rgb.hex(0xc98a8a);
const critical_text = Rgb.hex(0x4a1010);
const summary_text = Rgb.hex(0x111111);
const body_text = Rgb.hex(0x333333);
const button_back = Rgb.hex(0xf5f5f5);
const track_back = Rgb.hex(0xc8c8c8);
const track_edge = Rgb.hex(0xa8a8a8);
const level_fill = Rgb.hex(0x2b2b2b);
const knob_back = Rgb.hex(0xfafafa);
const knob_edge = Rgb.hex(0x6e6e6e);

/// NotificationClosed's reasons.
const Reason = enum(u32) { expired = 1, dismissed = 2, closed = 3 };

pub const Position = enum(u8) { top_right = 0, top_left = 1, bottom_right = 2, bottom_left = 3, top = 4, _ };

const Note = struct {
    owner: *Notifications,
    id: u32,
    app: []u8 = &.{},
    summary: []u8 = &.{},
    body: []u8 = &.{},
    /// Pairs of key and label, as Notify gives them.
    actions: std.ArrayList([]u8) = .empty,
    critical: bool = false,
    /// A level popup's level, 0 to 100.
    value: ?i32 = null,
    /// The stack tag.
    tag: []u8 = &.{},
    icon: ?*raster.Image = null,
    timer: ?*c.struct_wl_event_source = null,
    /// How long it shows before it expires, in ms; 0 for until closed.
    ms: i32 = 0,
    /// Holds the shadow and, above it, the buffer.
    tree: ?*scene.Tree = null,
    buffer: *scene.Buffer = undefined,
    shadow: Shadow = undefined,
    painted_scale: f32 = 0,
    /// Where it is, in layout coordinates, its height and its title
    /// bar's height (0 for a level popup).
    x: i32 = 0,
    y: i32 = 0,
    h: i32 = 0,
    title_h: i32 = 0,

    fn clear(n: *Note) void {
        gpa.free(n.app);
        gpa.free(n.summary);
        gpa.free(n.body);
        gpa.free(n.tag);
        n.tag = &.{};
        for (n.actions.items) |a| gpa.free(a);
        n.actions.clearRetainingCapacity();
        if (n.icon) |i| i.release();
        n.icon = null;
        n.app = &.{};
        n.summary = &.{};
        n.body = &.{};
    }

    fn destroy(n: *Note) void {
        n.clear();
        n.actions.deinit(gpa);
        if (n.timer) |t| _ = c.wl_event_source_remove(t);
        if (n.tree) |t| t.node().destroy();
        gpa.destroy(n);
    }

    /// The buttons: every action but "default", in order.
    fn buttonCount(n: *const Note) usize {
        var k: usize = 0;
        var i: usize = 0;
        while (i + 1 < n.actions.items.len) : (i += 2) {
            if (!std.mem.eql(u8, n.actions.items[i], "default")) k += 1;
        }
        return k;
    }

    fn hasDefault(n: *const Note) bool {
        var i: usize = 0;
        while (i + 1 < n.actions.items.len) : (i += 2) {
            if (std.mem.eql(u8, n.actions.items[i], "default")) return true;
        }
        return false;
    }

    /// The action key of button `b`.
    fn buttonKey(n: *const Note, b: usize) ?[]const u8 {
        var k: usize = 0;
        var i: usize = 0;
        while (i + 1 < n.actions.items.len) : (i += 2) {
            if (std.mem.eql(u8, n.actions.items[i], "default")) continue;
            if (k == b) return n.actions.items[i];
            k += 1;
        }
        return null;
    }

    /// Button `b`, in a row under the text.
    fn buttonRect(n: *const Note, b: usize) wings.Rect {
        const count: i32 = @intCast(n.buttonCount());
        const x0 = n.textX();
        const bw = @divTrunc(n.popupWidth() - x0 - pad - (count - 1) * gap, count);
        return .{ .x = x0 + @as(i32, @intCast(b)) * (bw + gap), .y = n.h - pad - button_h, .w = bw, .h = button_h };
    }

    /// The close box: a square at the title bar's right end.
    fn closeRect(n: *const Note) wings.Rect {
        return .{ .x = n.popupWidth() - 1 - n.title_h, .y = 1, .w = n.title_h, .h = n.title_h };
    }

    fn popupWidth(n: *const Note) i32 {
        return if (n.value != null) level_width else width;
    }

    fn textX(n: *const Note) i32 {
        return if (n.icon != null) pad + icon_size + pad else pad;
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const n: *Note = @ptrCast(@alignCast(data));
        n.owner.close(n, .expired);
        return 0;
    }
};

pub const Notifications = struct {
    server: *Server,
    bus: ?*dbus.Bus = null,
    owned: bool = false,
    next_id: u32 = 1,
    /// Oldest first.
    notes: std.ArrayList(*Note) = .empty,
    small_font: ?*font.WMFont = null,
    /// The press a notification took, so that its release is not passed on.
    holding: bool = false,
    /// A fullscreen window is above the others on the primary head:
    /// notifications wait hidden, with their timeouts stopped, except
    /// critical ones and levels, which answer a key the user pressed.
    quiet: bool = false,

    fn heldBack(n: *const Notifications, note: *const Note) bool {
        return n.quiet and !note.critical and note.value == null;
    }

    /// Starts the notification's timeout from the beginning, unless it
    /// is held back or has none.
    fn startTimer(n: *Notifications, note: *Note) void {
        const t = note.timer orelse return;
        _ = c.wl_event_source_timer_update(t, if (n.heldBack(note)) 0 else note.ms);
    }

    /// Holds notifications back while a fullscreen window is above the
    /// others (Server.syncStacking), and shows them again, each for its
    /// whole timeout, when none is.
    pub fn setQuiet(n: *Notifications, quiet: bool) void {
        if (n.quiet == quiet) return;
        n.quiet = quiet;
        for (n.notes.items) |note| if (!note.critical and note.value == null) n.startTimer(note);
        n.layout();
    }

    pub fn init(n: *Notifications, s: *Server) void {
        n.* = .{ .server = s };
        n.small_font = s.ui.fonts.ofSize(s.ui.fonts.scaleY(10)) catch null;
        const b = dbus.Bus.open(s.loop, c.DBUS_BUS_SESSION) orelse {
            log.info("no session bus: notifications are not shown", .{});
            return;
        };
        n.bus = b;
        const vtable: c.DBusObjectPathVTable = .{ .message_function = onMessage };
        if (c.dbus_connection_register_object_path(b.conn, path, &vtable, n) == 0) {
            log.err("cannot serve {s}", .{path});
            return;
        }
        n.applySettings();
    }

    pub fn deinit(n: *Notifications) void {
        for (n.notes.items) |x| x.destroy();
        n.notes.deinit(gpa);
        if (n.small_font) |f| f.release();
        if (n.bus) |b| b.close();
    }

    /// Takes or gives up the name as Notifications says, and lays the
    /// notifications out again for NotificationPosition.
    pub fn applySettings(n: *Notifications) void {
        const want = n.server.settings.defaults.boolean("Notifications");
        if (n.bus) |b| if (want != n.owned) {
            if (want) {
                const r = c.dbus_bus_request_name(b.conn, bus_name, c.DBUS_NAME_FLAG_DO_NOT_QUEUE, null);
                n.owned = r == c.DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER or r == c.DBUS_REQUEST_NAME_REPLY_ALREADY_OWNER;
                if (!n.owned) log.info("another notification server is running; WayStep's is not used", .{});
            } else {
                _ = c.dbus_bus_release_name(b.conn, bus_name, null);
                n.owned = false;
                while (n.notes.items.len > 0) n.close(n.notes.items[n.notes.items.len - 1], .closed);
            }
        };
        n.layout();
    }

    /// The desktop's font changed: redraws the notifications in it.
    pub fn reloadFont(n: *Notifications) void {
        const scr = &n.server.ui.fonts;
        const f = scr.ofSize(scr.scaleY(10)) catch null;
        if (n.small_font) |old| old.release();
        n.small_font = f;
        n.redraw();
    }

    /// Redraws every notification, for a new chrome scale.
    pub fn redraw(n: *Notifications) void {
        for (n.notes.items) |x| x.painted_scale = 0;
        n.layout();
    }

    // ---- D-Bus ----

    fn onMessage(_: ?*c.DBusConnection, msg: ?*c.DBusMessage, data: ?*anyopaque) callconv(.c) c.DBusHandlerResult {
        const n: *Notifications = @ptrCast(@alignCast(data));
        const m = msg.?;
        const iface = "org.freedesktop.Notifications";
        const reply = c.dbus_message_new_method_return(m) orelse return c.DBUS_HANDLER_RESULT_NEED_MEMORY;
        defer c.dbus_message_unref(reply);
        var out: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(reply, &out);
        if (c.dbus_message_is_method_call(m, iface, "Notify") != 0) {
            dbus.append(&out, c.DBUS_TYPE_UINT32, n.notify(m));
        } else if (c.dbus_message_is_method_call(m, iface, "CloseNotification") != 0) {
            var it: c.DBusMessageIter = undefined;
            if (c.dbus_message_iter_init(m, &it) != 0) if (dbus.basic(u32, &it, c.DBUS_TYPE_UINT32)) |id| {
                for (n.notes.items) |x| if (x.id == id) {
                    n.close(x, .closed);
                    break;
                };
            };
        } else if (c.dbus_message_is_method_call(m, iface, "GetCapabilities") != 0) {
            var arr: c.DBusMessageIter = undefined;
            _ = c.dbus_message_iter_open_container(&out, c.DBUS_TYPE_ARRAY, "s", &arr);
            for ([_][:0]const u8{ "body", "actions", "icon-static", "x-canonical-private-synchronous", "x-dunst-stack-tag" }) |cap| dbus.appendString(&arr, cap);
            _ = c.dbus_message_iter_close_container(&out, &arr);
        } else if (c.dbus_message_is_method_call(m, iface, "GetServerInformation") != 0) {
            for ([_][:0]const u8{ "WayStep", "WayStep", build_options.version, "1.2" }) |s| dbus.appendString(&out, s);
        } else if (c.dbus_message_is_method_call(m, "org.freedesktop.DBus.Introspectable", "Introspect") != 0) {
            dbus.appendString(&out, introspection);
        } else return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        // WayStep's own notifications want no answer.
        if (c.dbus_message_get_no_reply(m) == 0) n.bus.?.send(reply);
        return c.DBUS_HANDLER_RESULT_HANDLED;
    }

    /// WayStep's own notification, such as a low battery's: sent to
    /// whichever server owns the name, this one or another, and replacing
    /// the last one with the same stack tag.
    pub fn post(n: *Notifications, tag: [:0]const u8, icon: [:0]const u8, summary: [:0]const u8, body: [:0]const u8, critical: bool) void {
        const b = n.bus orelse return;
        const m = c.dbus_message_new_method_call(bus_name, path, bus_name, "Notify") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.appendString(&it, "WayStep");
        dbus.append(&it, c.DBUS_TYPE_UINT32, @as(u32, 0));
        for ([_][:0]const u8{ icon, summary, body }) |s| dbus.appendString(&it, s);
        var arr: c.DBusMessageIter = undefined;
        _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "s", &arr);
        _ = c.dbus_message_iter_close_container(&it, &arr);
        _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_ARRAY, "{sv}", &arr);
        appendHint(&arr, "x-dunst-stack-tag", c.DBUS_TYPE_STRING, "s", tag.ptr);
        appendHint(&arr, "urgency", c.DBUS_TYPE_BYTE, "y", @as(u8, if (critical) 2 else 1));
        _ = c.dbus_message_iter_close_container(&it, &arr);
        dbus.append(&it, c.DBUS_TYPE_INT32, @as(i32, -1));
        c.dbus_message_set_no_reply(m, 1);
        b.send(m);
    }

    /// Takes away this server's notification with the stack tag `tag`.
    pub fn withdraw(n: *Notifications, tag: []const u8) void {
        for (n.notes.items) |x| if (std.mem.eql(u8, x.tag, tag)) return n.close(x, .closed);
    }

    /// Notify: shows the notification, or replaces the one it names, and
    /// returns its id.
    fn notify(n: *Notifications, m: *c.DBusMessage) u32 {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0) return 0;
        const app = dbus.string(&it);
        _ = c.dbus_message_iter_next(&it);
        const replaces = dbus.basic(u32, &it, c.DBUS_TYPE_UINT32) orelse 0;
        _ = c.dbus_message_iter_next(&it);
        const app_icon = dbus.string(&it);
        _ = c.dbus_message_iter_next(&it);
        const summary = dbus.string(&it);
        _ = c.dbus_message_iter_next(&it);
        const body = dbus.string(&it);
        _ = c.dbus_message_iter_next(&it);
        const actions_it = it;
        _ = c.dbus_message_iter_next(&it);
        const hints_it = it;
        _ = c.dbus_message_iter_next(&it);
        const expire = dbus.basic(i32, &it, c.DBUS_TYPE_INT32) orelse -1;

        var hints: Hints = .{};
        defer if (hints.image) |i| i.release();
        hints.read(hints_it);

        const d = &n.server.settings.defaults;
        // Do Not Disturb keeps quiet about all but critical ones, and
        // levels, which answer a key the user pressed.
        if (d.boolean("NotificationDoNotDisturb") and !hints.critical and hints.value == null) {
            if (replaces != 0) return replaces;
            defer n.next_id +%= 1;
            return n.next_id;
        }

        var note: *Note = for (n.notes.items) |x| {
            if ((replaces != 0 and x.id == replaces) or (replaces == 0 and hints.tag.len > 0 and std.mem.eql(u8, x.tag, hints.tag))) {
                x.clear();
                break x;
            }
        } else blk: {
            const x = gpa.create(Note) catch return 0;
            x.* = .{ .owner = n, .id = n.next_id };
            n.next_id +%= 1;
            if (n.next_id == 0) n.next_id = 1;
            n.notes.append(gpa, x) catch {
                gpa.destroy(x);
                return 0;
            };
            while (n.notes.items.len > max_notes) n.close(n.notes.items[0], .expired);
            break :blk x;
        };
        note.app = gpa.dupe(u8, clipText(app)) catch &.{};
        note.summary = gpa.dupe(u8, clipText(summary)) catch &.{};
        note.body = gpa.dupe(u8, clipText(body)) catch &.{};
        note.critical = hints.critical;
        note.value = if (hints.value) |v| std.math.clamp(v, 0, 100) else null;
        note.tag = gpa.dupe(u8, hints.tag) catch &.{};
        readActions(note, actions_it);
        note.icon = n.iconFor(&hints, app_icon);

        note.ms = if (note.critical or expire == 0) 0 else if (expire > 0) expire else std.math.clamp(d.int("NotificationTimeout"), 1, 3600) * 1000;
        if (note.timer == null) note.timer = c.wl_event_loop_add_timer(n.server.loop, Note.onTimer, note);
        n.startTimer(note);
        note.painted_scale = 0;
        n.layout();
        return note.id;
    }

    fn readActions(note: *Note, it_: c.DBusMessageIter) void {
        var it = it_;
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        // The popup has room for a few buttons, and each repaint walks
        // the list for each one: a caller sending thousands is cut short.
        const max_buttons = 8;
        var buttons: usize = 0;
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_STRING) {
            const key = dbus.string(&arr);
            _ = c.dbus_message_iter_next(&arr);
            // A key without a label is dropped.
            if (c.dbus_message_iter_get_arg_type(&arr) != c.DBUS_TYPE_STRING) break;
            const label = dbus.string(&arr);
            _ = c.dbus_message_iter_next(&arr);
            if (!std.mem.eql(u8, key, "default")) {
                if (buttons == max_buttons) continue;
                buttons += 1;
            }
            note.actions.ensureUnusedCapacity(gpa, 2) catch return;
            const k = gpa.dupe(u8, key) catch return;
            const l = gpa.dupe(u8, label) catch {
                gpa.free(k);
                return;
            };
            note.actions.appendAssumeCapacity(k);
            note.actions.appendAssumeCapacity(l);
        }
    }

    /// The icon the spec ranks first: image-data, image-path, app_icon,
    /// then the desktop entry's.
    fn iconFor(n: *Notifications, hints: *Hints, app_icon: []const u8) ?*raster.Image {
        const img = if (hints.image) |i| i.retain() else if (hints.image_path.len > 0) n.namedIcon(hints.image_path) else null;
        const found = img orelse (if (app_icon.len > 0) n.namedIcon(app_icon) else null) orelse
            (if (hints.desktop_entry.len > 0) toplevelicon.appIdIcon(n.server, hints.desktop_entry) else null) orelse return null;
        defer found.release();
        // Keep a bounded source for Canvas.image to resample when the
        // output scale changes while the notification is visible.
        const size = icon_size * 4;
        const big = @max(found.width, found.height);
        if (big <= size) return found.retain();
        const w: u32 = @max(1, found.width * size / big);
        const h: u32 = @max(1, found.height * size / big);
        return raster.smoothScaleImage(found, w, h, .lanczos3) catch null;
    }

    /// An icon given as a path, a file:// URI or a theme name.
    fn namedIcon(n: *Notifications, name: []const u8) ?*raster.Image {
        const p = if (std.mem.startsWith(u8, name, "file://")) name["file://".len..] else name;
        if (p.len > 0 and p[0] == '/') {
            const z = gpa.dupeSentinel(u8, p, 0) catch return null;
            defer gpa.free(z);
            if (!toplevelicon.loadableFile(z.ptr)) return null;
            return raster.loadImage(gpa, z, .{}) catch null;
        }
        return toplevelicon.themeImage(n.server, p);
    }

    fn signal(n: *Notifications, name: [:0]const u8, id: u32, arg: union(enum) { reason: Reason, key: [:0]const u8 }) void {
        const b = n.bus orelse return;
        const m = c.dbus_message_new_signal(path, bus_name, name) orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.append(&it, c.DBUS_TYPE_UINT32, id);
        switch (arg) {
            .reason => |r| dbus.append(&it, c.DBUS_TYPE_UINT32, @backingInt(r)),
            .key => |k| dbus.appendString(&it, k),
        }
        b.send(m);
    }

    /// Takes the notification away and says why.
    fn close(n: *Notifications, note: *Note, reason: Reason) void {
        for (n.notes.items, 0..) |x, i| if (x == note) {
            _ = n.notes.orderedRemove(i);
            break;
        };
        n.signal("NotificationClosed", note.id, .{ .reason = reason });
        note.destroy();
        n.layout();
    }

    /// Runs an action: hands the program an activation token, so that it
    /// may raise its window, then the action.
    fn invoke(n: *Notifications, note: *Note, key: []const u8) void {
        const keyz = gpa.dupeSentinel(u8, key, 0) catch return;
        defer gpa.free(keyz);
        const s = n.server;
        if (c.wlr_xdg_activation_token_v1_create(s.protocols.activation)) |tok| {
            tok.*.seat = s.seat;
            tok.*.serial = 0;
            if (c.wlr_xdg_activation_token_v1_get_name(tok)) |name| n.signal("ActivationToken", note.id, .{ .key = std.mem.span(name) });
        }
        n.signal("ActionInvoked", note.id, .{ .key = keyz });
    }

    // ---- drawing ----

    fn paint(n: *Notifications, note: *Note, chrome: buffer.Chrome) void {
        if (note.value != null) return n.paintLevel(note, chrome);
        const scr = &n.server.ui.fonts;
        const bold = scr.bold;
        const normal = scr.normal;
        const small = n.small_font orelse normal;
        const tx = note.textX();
        const tw = width - tx - pad;
        const small_h: i32 = @intCast(small.height);
        const normal_h: i32 = @intCast(normal.height);
        const sum_h = paintWrapped(null, bold, summary_text, 0, 0, tw, note.summary);
        const body_h = @min(paintWrapped(null, normal, body_text, 0, 0, tw, note.body), max_body_h);
        note.title_h = small_h + 6;
        // The border, the title bar and the hairline under it.
        const top = 1 + note.title_h + 1 + pad;
        var inner = sum_h + (if (body_h > 0) 2 + body_h else 0);
        if (note.icon != null) inner = @max(inner, icon_size);
        var h = top + inner + pad + 1;
        if (note.buttonCount() > 0) h += button_h + gap;
        note.h = h;

        const pb = chrome.create(width, @intCast(h)) catch return;
        defer pb.drop();
        const cv = pb.canvas();
        wings.fill(cv, 0, 0, width, h, body_back);
        wings.rectangle(cv, 0, 0, width - 1, h - 1, edge);

        // The title bar: the program's name centred, the close box at the
        // right, muted red for a critical one.
        const tb = if (note.critical) critical_back else title_back;
        const tt = if (note.critical) critical_text else title_text;
        wings.fill(cv, 1, 1, width - 2, note.title_h, tb);
        wings.fill(cv, 1, 1 + note.title_h, width - 2, 1, edge);
        const app = if (note.app.len > 0) note.app else "Notification";
        const name = app[0..lineLength(small, app, width - 2 * (note.title_h + pad))];
        wings.drawString(cv, small, tt, @divTrunc(width - wings.textWidth(small, name), 2), 4, name);
        const cr = note.closeRect();
        const cross = "\u{00d7}";
        wings.drawString(cv, normal, Rgb.mix(tt, tb, 1, 3), cr.x + @divTrunc(cr.w - wings.textWidth(normal, cross), 2), cr.y + 1 + @divTrunc(cr.h - normal_h, 2), cross);

        if (note.icon) |img| drawIcon(cv, img, pad, top, icon_size);
        _ = paintWrapped(cv, bold, summary_text, tx, top, tw, note.summary);
        if (body_h > 0) {
            const body = cv.view(.{ .x = tx, .y = top + sum_h + 2, .w = tw, .h = body_h });
            _ = paintWrapped(body, normal, body_text, 0, 0, tw, note.body);
        }
        // Flat buttons: a light face in a hairline.
        for (0..note.buttonCount()) |i| {
            const r = note.buttonRect(i);
            wings.fill(cv, r.x, r.y, r.w, r.h, button_back);
            wings.rectangle(cv, r.x, r.y, r.w - 1, r.h - 1, edge);
            const label = labelOf(note, i);
            const lw = wings.textWidth(normal, label[0..lineLength(normal, label, r.w - 8)]);
            wings.drawString(cv, normal, body_text, r.x + @divTrunc(r.w - lw, 2), r.y + @divTrunc(r.h - normal_h, 2), label[0..lineLength(normal, label, r.w - 8)]);
        }
        n.show(note, pb);
    }

    /// Shows the drawing on the notification's buffer, with a shadow
    /// fitted around it.
    fn show(n: *Notifications, note: *Note, pb: *PixelBuffer) void {
        if (note.tree == null) {
            const tree = scene.Tree.create(n.server.level(.popup)) orelse return;
            const shadow = Shadow.init(tree) catch {
                tree.node().destroy();
                return;
            };
            note.buffer = scene.Buffer.create(tree, null) orelse {
                tree.node().destroy();
                return;
            };
            note.shadow = shadow;
            note.tree = tree;
        }
        pb.present(note.buffer);
        note.painted_scale = pb.scale;
        // Popups cast the smaller shadow of windows without the focus.
        note.shadow.setEnabled(n.server.theme.window_shadows);
        note.shadow.update(note.popupWidth(), note.h, .inactive, .{}, pb.scale);
    }

    /// A level popup: the icon, the summary with the level in percent,
    /// and a thin track under them filled to the level, with a knob at
    /// its end.
    fn paintLevel(n: *Notifications, note: *Note, chrome: buffer.Chrome) void {
        const scr = &n.server.ui.fonts;
        const bold = scr.bold;
        const value = note.value.?;
        const bold_h: i32 = @intCast(bold.height);
        const block = bold_h + 6 + bar_h;
        const inner = if (note.icon != null) @max(icon_size, block) else block;
        const h = 1 + pad + inner + pad + 1;
        note.h = h;
        note.title_h = 0;
        const w = level_width;
        const pb = chrome.create(w, @intCast(h)) catch return;
        defer pb.drop();
        const cv = pb.canvas();
        wings.fill(cv, 0, 0, w, h, body_back);
        wings.rectangle(cv, 0, 0, w - 1, h - 1, edge);
        if (note.icon) |img| drawIcon(cv, img, pad, 1 + pad, inner);
        const tx = note.textX();
        const tw = w - tx - pad;
        const top = 1 + pad + @divTrunc(inner - block, 2);
        var buf: [8]u8 = undefined;
        const pct = std.fmt.bufPrint(&buf, "{d}%", .{value}) catch "";
        const pct_w = wings.textWidth(bold, pct);
        wings.drawString(cv, bold, summary_text, tx, top, note.summary[0..lineLength(bold, note.summary, tw - pct_w - 8)]);
        wings.drawString(cv, bold, summary_text, tx + tw - pct_w, top, pct);
        // The track, 6 pixels tall in the middle of the bar's band, and
        // the knob, the band's height, centred on the level.
        const by = top + bold_h + 6;
        const track_y = by + @divTrunc(bar_h - 6, 2);
        wings.fill(cv, tx, track_y, tw, 6, track_back);
        wings.rectangle(cv, tx, track_y, tw - 1, 5, track_edge);
        const fw = @divTrunc((tw - bar_h) * value, 100);
        if (fw > 0) wings.fill(cv, tx, track_y, fw + @divTrunc(bar_h, 2), 6, level_fill);
        wings.fill(cv, tx + fw, by, bar_h, bar_h, knob_back);
        wings.rectangle(cv, tx + fw, by, bar_h - 1, bar_h - 1, knob_edge);
        n.show(note, pb);
    }

    fn labelOf(note: *const Note, b: usize) []const u8 {
        var k: usize = 0;
        var i: usize = 0;
        while (i + 1 < note.actions.items.len) : (i += 2) {
            if (std.mem.eql(u8, note.actions.items[i], "default")) continue;
            if (k == b) return note.actions.items[i + 1];
            k += 1;
        }
        return "";
    }

    /// Puts the notifications in their corner of the primary head's
    /// usable area, newest nearest the corner; those that do not fit wait
    /// hidden.
    fn layout(n: *Notifications) void {
        const s = n.server;
        if (n.notes.items.len == 0 or s.heads().count() == 0) return;
        const a = popupArea(s);
        // The stack and the level popup share one head.
        const chrome = buffer.chromeFor(a.x1, a.y1, a.x2 - a.x1, a.y2 - a.y1);
        const pos = s.settings.defaults.enumeration("NotificationPosition", Position);
        const bottom = pos == .bottom_right or pos == .bottom_left;
        const x: i32 = switch (pos) {
            .top_left, .bottom_left => a.x1 + gap,
            .top => a.x1 + @divTrunc(a.x2 - a.x1 - width, 2),
            else => a.x2 - gap - width,
        };
        var y: i32 = if (bottom) a.y2 - gap else a.y1 + gap;
        var i = n.notes.items.len;
        while (i > 0) {
            i -= 1;
            const note = n.notes.items[i];
            if (note.painted_scale != chrome.scale) n.paint(note, chrome);
            const node = note.tree orelse continue;
            // A level sits apart, at the bottom centre, a little up.
            if (note.value != null) {
                note.x, note.y = chrome.snap(.{ note.x, note.y }, a.x1 + @divTrunc(a.x2 - a.x1 - level_width, 2), a.y2 - @divTrunc(a.y2 - a.y1, 8) - note.h);
                node.node().setEnabled(true);
                node.node().setPosition(note.x, note.y);
                node.node().raiseToTop();
                continue;
            }
            if (n.heldBack(note)) {
                node.node().setEnabled(false);
                continue;
            }
            const fits = if (bottom) y - note.h >= a.y1 else y + note.h <= a.y2;
            node.node().setEnabled(fits);
            if (!fits) continue;
            note.x, note.y = chrome.snap(.{ note.x, note.y }, x, if (bottom) y - note.h else y);
            node.node().setPosition(note.x, note.y);
            node.node().raiseToTop();
            y = if (bottom) note.y - gap else note.y + note.h + gap;
        }
    }

    // ---- the pointer ----

    fn noteAt(n: *Notifications, lx: i32, ly: i32) ?*Note {
        for (n.notes.items) |note| {
            const node = note.tree orelse continue;
            if (!node.node().isEnabled()) continue;
            if (lx >= note.x and lx < note.x + note.popupWidth() and ly >= note.y and ly < note.y + note.h) return note;
        }
        return null;
    }

    /// Pointer button `xb` (X numbering) at the cursor. Returns true when
    /// a notification took it: the left button runs the action under it
    /// (a button, else the default action) and dismisses the notification,
    /// on the close box or with another button it only dismisses it.
    pub fn button(n: *Notifications, xb: u32, pressed: bool) bool {
        if (!pressed) {
            defer n.holding = false;
            return n.holding;
        }
        const s = n.server;
        const lx: i32 = @intFromFloat(@floor(s.cursor.x));
        const ly: i32 = @intFromFloat(@floor(s.cursor.y));
        const note = n.noteAt(lx, ly) orelse return false;
        n.holding = true;
        const px = lx - note.x;
        const py = ly - note.y;
        const on_close = note.title_h > 0 and note.closeRect().contains(.{ .x = px, .y = py });
        if (xb == 1 and !on_close) {
            const key: ?[]const u8 = for (0..note.buttonCount()) |i| {
                if (note.buttonRect(i).contains(.{ .x = px, .y = py })) break note.buttonKey(i);
            } else if (note.hasDefault()) "default" else null;
            if (key) |k| n.invoke(note, k);
        }
        n.close(note, .dismissed);
        return true;
    }
};

/// Where popups (notifications, the volume) go on the primary head: clear
/// of panels, the Dock's column and the row or column of application
/// icons (IconPosition).
pub fn popupArea(s: *Server) placement.Area {
    var a = s.windowArea(0);
    const size = s.icons.iconSize();
    if (s.icons.dock) |d| if (!d.collapsed) {
        if (d.on_right_side) a.x2 = @min(a.x2, d.x_pos) else a.x1 = @max(a.x1, d.x_pos + size);
    };
    const yard = s.usablePrefs().icon_yard;
    if (yard.vertical) {
        if (yard.right) a.x2 -= size else a.x1 += size;
    } else if (yard.top) a.y1 += size else a.y2 -= size;
    return a;
}

/// The length of `text`'s first line in `w` pixels: as many words as
/// fit, else as many characters, ending at a newline.
fn lineLength(f: *font.WMFont, text: []const u8, w: i32) usize {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    var fit: usize = 0;
    var i: usize = 0;
    while (i < end) {
        // The next word and the spaces before it.
        var j = i;
        while (j < end and text[j] == ' ') j += 1;
        while (j < end and text[j] != ' ') j += 1;
        if (wings.textWidth(f, text[0..j]) > w) break;
        fit = j;
        i = j;
    }
    if (fit > 0) return fit;
    // One word wider than the line: as many whole characters as fit.
    var k: usize = 0;
    while (k < end) {
        const next = k + (std.unicode.utf8ByteSequenceLength(text[k]) catch 1);
        if (next > end or wings.textWidth(f, text[0..next]) > w) break;
        k = next;
    }
    return @max(k, @min(end, 1));
}

/// The start of a client's text, at most 4 KiB and ending on a whole
/// character: far more than a notification shows, where wrapping a
/// longer one word by word took minutes.
fn clipText(text: []const u8) []const u8 {
    const max = 4096;
    if (text.len <= max) return text;
    var end: usize = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

/// Draws `text` word-wrapped to `w` pixels at (x, y), or only measures it
/// without a canvas, and returns its height.
fn paintWrapped(cv: ?font.Canvas, f: *font.WMFont, col: Rgb, x: i32, y: i32, w: i32, text: []const u8) i32 {
    const fh: i32 = @intCast(f.height);
    var h: i32 = 0;
    var rest = text;
    while (rest.len > 0) {
        const n = lineLength(f, rest, w);
        if (cv) |cvs| wings.drawString(cvs, f, col, x, y + h, std.mem.trimEnd(u8, rest[0..n], " "));
        h += fh;
        rest = rest[n..];
        // The break: spaces, or the newline.
        while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        if (rest.len > 0 and rest[0] == '\n') rest = rest[1..];
    }
    return h;
}

/// An icon centred in the icon column at x, `band` high from y.
fn drawIcon(cv: font.Canvas, img: *raster.Image, x: i32, y: i32, band: i32) void {
    // Its logical size: the icon square, keeping its shape.
    const big = @max(img.width, img.height);
    const w: i32 = @intCast(@max(1, img.width * icon_size / big));
    const h: i32 = @intCast(@max(1, img.height * icon_size / big));
    cv.image(img, .{ .x = x + @divTrunc(icon_size - w, 2), .y = y + @divTrunc(band - h, 2), .w = w, .h = h });
}

/// Appends a hint to a{sv}: `key` and a value of D-Bus type `t`, whose
/// signature is `sig`.
fn appendHint(dict: *c.DBusMessageIter, key: [:0]const u8, t: c_int, sig: [*:0]const u8, value: anytype) void {
    var entry: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(dict, c.DBUS_TYPE_DICT_ENTRY, null, &entry);
    dbus.appendString(&entry, key);
    var v: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&entry, c.DBUS_TYPE_VARIANT, sig, &v);
    dbus.append(&v, t, value);
    _ = c.dbus_message_iter_close_container(&entry, &v);
    _ = c.dbus_message_iter_close_container(dict, &entry);
}

/// The hints the notification uses.
const Hints = struct {
    critical: bool = false,
    image: ?*raster.Image = null,
    image_path: []const u8 = "",
    desktop_entry: []const u8 = "",
    value: ?i32 = null,
    tag: []const u8 = "",

    fn read(h: *Hints, it_: c.DBusMessageIter) void {
        var it = it_;
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var entry: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &entry);
            const key = dbus.string(&entry);
            _ = c.dbus_message_iter_next(&entry);
            if (c.dbus_message_iter_get_arg_type(&entry) != c.DBUS_TYPE_VARIANT) continue;
            var v: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&entry, &v);
            const eql = std.mem.eql;
            if (eql(u8, key, "urgency")) {
                h.critical = (dbus.basic(u8, &v, c.DBUS_TYPE_BYTE) orelse 1) == 2;
            } else if (eql(u8, key, "image-path") or eql(u8, key, "image_path")) {
                h.image_path = dbus.string(&v);
            } else if (eql(u8, key, "desktop-entry")) {
                h.desktop_entry = dbus.string(&v);
            } else if (eql(u8, key, "value")) {
                h.value = dbus.basic(i32, &v, c.DBUS_TYPE_INT32) orelse if (dbus.basic(u32, &v, c.DBUS_TYPE_UINT32)) |u| @intCast(@min(u, 100)) else null;
            } else if (eql(u8, key, "x-dunst-stack-tag") or (eql(u8, key, "x-canonical-private-synchronous") and h.tag.len == 0)) {
                h.tag = dbus.string(&v);
            } else if (eql(u8, key, "image-data") or eql(u8, key, "image_data") or eql(u8, key, "icon_data")) {
                // image-data outranks the older names.
                if (h.image == null or eql(u8, key, "image-data")) {
                    if (imageData(&v)) |img| {
                        if (h.image) |old| old.release();
                        h.image = img;
                    }
                }
            }
        }
    }
};

/// An image-data hint, (iiibiiay): width, height, row stride, has alpha,
/// bits per sample, channels and the bytes, 8-bit RGB or RGBA.
fn imageData(v: *c.DBusMessageIter) ?*raster.Image {
    if (c.dbus_message_iter_get_arg_type(v) != c.DBUS_TYPE_STRUCT) return null;
    var st: c.DBusMessageIter = undefined;
    c.dbus_message_iter_recurse(v, &st);
    var f: [6]i32 = undefined;
    for (&f, 0..) |*x, i| {
        x.* = if (i == 3) @intCast(dbus.basic(u32, &st, c.DBUS_TYPE_BOOLEAN) orelse return null) else dbus.basic(i32, &st, c.DBUS_TYPE_INT32) orelse return null;
        _ = c.dbus_message_iter_next(&st);
    }
    const w = f[0];
    const h = f[1];
    const stride = f[2];
    const channels = f[5];
    if (w <= 0 or h <= 0 or w > 1024 or h > 1024 or f[4] != 8 or (channels != 3 and channels != 4) or stride < w * channels) return null;
    // get_fixed_array aborts the process on any other element type.
    if (c.dbus_message_iter_get_arg_type(&st) != c.DBUS_TYPE_ARRAY or
        c.dbus_message_iter_get_element_type(&st) != c.DBUS_TYPE_BYTE) return null;
    var arr: c.DBusMessageIter = undefined;
    c.dbus_message_iter_recurse(&st, &arr);
    var ptr: [*c]const u8 = null;
    var len: c_int = 0;
    c.dbus_message_iter_get_fixed_array(&arr, @ptrCast(&ptr), &len);
    const need = @as(usize, @intCast(stride)) * @as(usize, @intCast(h - 1)) + @as(usize, @intCast(w * channels));
    if (ptr == null or len < 0 or @as(usize, @intCast(len)) < need) return null;
    const bytes = ptr[0..@intCast(len)];
    const img = raster.Image.create(gpa, @intCast(w), @intCast(h), true) catch return null;
    const uw: usize = @intCast(w);
    const ch: usize = @intCast(channels);
    for (0..@intCast(h)) |y| for (0..uw) |x| {
        const s = bytes[y * @as(usize, @intCast(stride)) + x * ch ..];
        img.data[(y * uw + x) * 4 ..][0..4].* = .{ s[0], s[1], s[2], if (ch == 4) s[3] else 255 };
    };
    return img;
}

const introspection =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\ "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\ <interface name="org.freedesktop.Notifications">
    \\  <method name="GetCapabilities"><arg direction="out" type="as"/></method>
    \\  <method name="Notify">
    \\   <arg direction="in" type="s"/><arg direction="in" type="u"/><arg direction="in" type="s"/>
    \\   <arg direction="in" type="s"/><arg direction="in" type="s"/><arg direction="in" type="as"/>
    \\   <arg direction="in" type="a{sv}"/><arg direction="in" type="i"/><arg direction="out" type="u"/>
    \\  </method>
    \\  <method name="CloseNotification"><arg direction="in" type="u"/></method>
    \\  <method name="GetServerInformation">
    \\   <arg direction="out" type="s"/><arg direction="out" type="s"/><arg direction="out" type="s"/><arg direction="out" type="s"/>
    \\  </method>
    \\  <signal name="NotificationClosed"><arg type="u"/><arg type="u"/></signal>
    \\  <signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
    \\  <signal name="ActivationToken"><arg type="u"/><arg type="s"/></signal>
    \\ </interface>
    \\ <interface name="org.freedesktop.DBus.Introspectable">
    \\  <method name="Introspect"><arg direction="out" type="s"/></method>
    \\ </interface>
    \\</node>
;

/// A message holding one image-data struct, 2x1 RGB, whose bytes are an
/// array of `elem` ("y" for bytes).
fn testImageMessage(elem: [*:0]const u8) *c.DBusMessage {
    const msg = c.dbus_message_new_signal("/t", "t.T", "T").?;
    var it: c.DBusMessageIter = undefined;
    c.dbus_message_iter_init_append(msg, &it);
    var st: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&it, c.DBUS_TYPE_STRUCT, null, &st);
    for ([_]i32{ 2, 1, 6 }) |x| dbus.append(&st, c.DBUS_TYPE_INT32, x);
    dbus.append(&st, c.DBUS_TYPE_BOOLEAN, @as(u32, 0));
    for ([_]i32{ 8, 3 }) |x| dbus.append(&st, c.DBUS_TYPE_INT32, x);
    var arr: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_open_container(&st, c.DBUS_TYPE_ARRAY, elem, &arr);
    if (elem[0] == 'y') {
        const bytes = [_]u8{ 1, 2, 3, 4, 5, 6 };
        var p: [*c]const u8 = &bytes;
        _ = c.dbus_message_iter_append_fixed_array(&arr, c.DBUS_TYPE_BYTE, @ptrCast(&p), bytes.len);
    } else {
        for (0..6) |_| dbus.appendString(&arr, "x");
    }
    _ = c.dbus_message_iter_close_container(&st, &arr);
    _ = c.dbus_message_iter_close_container(&it, &st);
    return msg;
}

test "image-data takes only an array of bytes" {
    const good = testImageMessage("y");
    defer c.dbus_message_unref(good);
    var it: c.DBusMessageIter = undefined;
    _ = c.dbus_message_iter_init(good, &it);
    const img = imageData(&it) orelse return error.NoImage;
    defer img.release();
    try std.testing.expectEqualSlices(u8, &.{ 4, 5, 6, 255 }, img.data[4..8]);

    // A client sending strings in its place made libdbus abort.
    const bad = testImageMessage("s");
    defer c.dbus_message_unref(bad);
    _ = c.dbus_message_iter_init(bad, &it);
    try std.testing.expect(imageData(&it) == null);
}
