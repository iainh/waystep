//! Input methods: text-input-v3 for applications and input-method-v2 for
//! the input method (IBus, fcitx5), with the relay between them that sway
//! and labwc have. The input method's preedit, commit and surrounding text
//! deletions go to the text input of the focused surface; that text
//! input's surrounding text, content type and cursor go back. While the
//! input method grabs the keyboard, the keys the window manager does not
//! take go to it instead of the focused client, and its popup (the
//! candidate list) is shown below the text cursor, kept on the output.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const Server = @import("server.zig").Server;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.textinput);

fn clientOf(resource: ?*c.struct_wl_resource) ?*c.struct_wl_client {
    return if (resource) |r| c.wl_resource_get_client(r) else null;
}

pub const Relay = struct {
    server: *Server,
    text_input_mgr: *c.struct_wlr_text_input_manager_v3,
    input_method_mgr: *c.struct_wlr_input_method_manager_v2,
    text_inputs: std.ArrayList(*TextInput) = .empty,
    popups: std.ArrayList(*Popup) = .empty,
    /// The one input method; a second one is told it is unavailable.
    input_method: ?*c.struct_wlr_input_method_v2 = null,
    /// Its keyboard grab: the grab's destroy signal does not name it.
    grab: ?*c.struct_wlr_input_method_keyboard_grab_v2 = null,

    new_text_input: c.struct_wl_listener = .{},
    new_input_method: c.struct_wl_listener = .{},
    focus_change: c.struct_wl_listener = .{},
    im_commit: c.struct_wl_listener = .{},
    im_grab: c.struct_wl_listener = .{},
    im_new_popup: c.struct_wl_listener = .{},
    im_destroy: c.struct_wl_listener = .{},
    grab_destroy: c.struct_wl_listener = .{},

    pub fn init(r: *Relay, s: *Server) !void {
        r.* = .{
            .server = s,
            .text_input_mgr = c.wlr_text_input_manager_v3_create(s.display) orelse return error.WlrootsFailed,
            .input_method_mgr = c.wlr_input_method_manager_v2_create(s.display) orelse return error.WlrootsFailed,
        };
        wl.connect(&r.text_input_mgr.events.new_text_input, Relay, "new_text_input", r, onNewTextInput);
        wl.connect(&r.input_method_mgr.events.new_input_method, Relay, "new_input_method", r, onNewInputMethod);
        wl.connect(&s.seat.keyboard_state.events.focus_change, Relay, "focus_change", r, onFocusChange);
    }

    pub fn deinit(r: *Relay) void {
        inline for (.{ "new_text_input", "new_input_method", "focus_change", "im_commit", "im_grab", "im_new_popup", "im_destroy", "grab_destroy" }) |f|
            wl.disconnect(&@field(r, f));
        // The clients are gone, and with them the text inputs and popups.
        r.text_inputs.deinit(gpa);
        r.popups.deinit(gpa);
    }

    // ---- keys ----

    /// The input method's keyboard grab, unless `kb` is the input method's
    /// own virtual keyboard, whose keys go to the focused client.
    fn grabFor(r: *Relay, kb: *c.struct_wlr_keyboard) ?*c.struct_wlr_input_method_keyboard_grab_v2 {
        const im = r.input_method orelse return null;
        const grab = im.keyboard_grab orelse return null;
        if (c.wlr_input_device_get_virtual_keyboard(&kb.base)) |vk|
            if (clientOf(vk.*.resource) == clientOf(grab.*.resource)) return null;
        return grab;
    }

    /// Sends a key the window manager did not take to the input method
    /// while it grabs the keyboard. Returns whether it went there.
    pub fn forwardKey(r: *Relay, kb: *c.struct_wlr_keyboard, ev: *const c.struct_wlr_keyboard_key_event) bool {
        const grab = r.grabFor(kb) orelse return false;
        c.wlr_input_method_keyboard_grab_v2_set_keyboard(grab, kb);
        c.wlr_input_method_keyboard_grab_v2_send_key(grab, ev.time_msec, ev.keycode, ev.state);
        return true;
    }

    /// The same for a change of modifiers.
    pub fn forwardModifiers(r: *Relay, kb: *c.struct_wlr_keyboard) bool {
        const grab = r.grabFor(kb) orelse return false;
        c.wlr_input_method_keyboard_grab_v2_set_keyboard(grab, kb);
        c.wlr_input_method_keyboard_grab_v2_send_modifiers(grab, &kb.modifiers);
        return true;
    }

    // ---- text inputs ----

    fn onNewTextInput(r: *Relay, data: ?*anyopaque) void {
        const ti: *c.struct_wlr_text_input_v3 = @ptrCast(@alignCast(data));
        r.text_inputs.ensureUnusedCapacity(gpa, 1) catch return;
        const t = gpa.create(TextInput) catch return;
        t.* = .{ .relay = r, .ti = ti };
        r.text_inputs.appendAssumeCapacity(t);
        wl.connect(&ti.events.enable, TextInput, "enable", t, TextInput.onEnable);
        wl.connect(&ti.events.commit, TextInput, "commit", t, TextInput.onCommit);
        wl.connect(&ti.events.disable, TextInput, "disable", t, TextInput.onDisable);
        wl.connect(&ti.events.destroy, TextInput, "destroy", t, TextInput.onDestroy);
        if (r.server.seat.keyboard_state.focused_surface) |surf| t.enter(surf);
    }

    /// The enabled text input of the surface with the keyboard.
    fn focused(r: *Relay) ?*TextInput {
        for (r.text_inputs.items) |t| if (t.ti.focused_surface != null and t.ti.current_enabled) return t;
        return null;
    }

    fn onFocusChange(r: *Relay, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_seat_keyboard_focus_change_event = @ptrCast(@alignCast(data));
        for (r.text_inputs.items) |t| {
            if (t.ti.focused_surface == null or t.ti.focused_surface == ev.new_surface) continue;
            if (t.ti.current_enabled) r.deactivate();
            c.wlr_text_input_v3_send_leave(t.ti);
        }
        if (ev.new_surface) |surf| for (r.text_inputs.items) |t| t.enter(surf);
        r.placePopups();
    }

    /// Tells the input method the text input's state.
    fn sendState(r: *Relay, t: *TextInput) void {
        const im = r.input_method orelse return;
        const st = &t.ti.current;
        if (t.ti.active_features & c.WLR_TEXT_INPUT_V3_FEATURE_SURROUNDING_TEXT != 0)
            c.wlr_input_method_v2_send_surrounding_text(im, st.surrounding.text orelse "", st.surrounding.cursor, st.surrounding.anchor);
        c.wlr_input_method_v2_send_text_change_cause(im, st.text_change_cause);
        if (t.ti.active_features & c.WLR_TEXT_INPUT_V3_FEATURE_CONTENT_TYPE != 0)
            c.wlr_input_method_v2_send_content_type(im, st.content_type.hint, st.content_type.purpose);
        c.wlr_input_method_v2_send_done(im);
    }

    fn deactivate(r: *Relay) void {
        const im = r.input_method orelse return;
        c.wlr_input_method_v2_send_deactivate(im);
        c.wlr_input_method_v2_send_done(im);
    }

    // ---- the input method ----

    fn onNewInputMethod(r: *Relay, data: ?*anyopaque) void {
        const im: *c.struct_wlr_input_method_v2 = @ptrCast(@alignCast(data));
        if (r.input_method != null) {
            log.info("a second input method is unavailable", .{});
            return c.wlr_input_method_v2_send_unavailable(im);
        }
        r.input_method = im;
        wl.connect(&im.events.commit, Relay, "im_commit", r, onImCommit);
        wl.connect(&im.events.grab_keyboard, Relay, "im_grab", r, onImGrab);
        wl.connect(&im.events.new_popup_surface, Relay, "im_new_popup", r, onImNewPopup);
        wl.connect(&im.events.destroy, Relay, "im_destroy", r, onImDestroy);
        if (r.focused()) |t| {
            c.wlr_input_method_v2_send_activate(im);
            r.sendState(t);
        }
    }

    /// The input method's preedit, commit and deletion, to the focused
    /// text input.
    fn onImCommit(r: *Relay, _: ?*anyopaque) void {
        const im = r.input_method orelse return;
        const t = r.focused() orelse return;
        const st = &im.current;
        if (st.preedit.text) |text| c.wlr_text_input_v3_send_preedit_string(t.ti, text, st.preedit.cursor_begin, st.preedit.cursor_end);
        if (st.commit_text) |text| c.wlr_text_input_v3_send_commit_string(t.ti, text);
        if (st.delete.before_length != 0 or st.delete.after_length != 0)
            c.wlr_text_input_v3_send_delete_surrounding_text(t.ti, st.delete.before_length, st.delete.after_length);
        c.wlr_text_input_v3_send_done(t.ti);
    }

    fn onImGrab(r: *Relay, data: ?*anyopaque) void {
        const grab: *c.struct_wlr_input_method_keyboard_grab_v2 = @ptrCast(@alignCast(data));
        wl.disconnect(&r.grab_destroy);
        r.grab = grab;
        wl.connect(&grab.events.destroy, Relay, "grab_destroy", r, onGrabDestroy);
        if (c.wlr_seat_get_keyboard(r.server.seat)) |kb| if (r.grabFor(kb) != null)
            c.wlr_input_method_keyboard_grab_v2_set_keyboard(grab, kb);
    }

    /// The focused client gets the modifiers the input method had.
    fn onGrabDestroy(r: *Relay, _: ?*anyopaque) void {
        wl.disconnect(&r.grab_destroy);
        const grab = r.grab orelse return;
        r.grab = null;
        if (grab.keyboard) |kb| c.wlr_seat_keyboard_notify_modifiers(r.server.seat, &kb.*.modifiers);
    }

    fn onImNewPopup(r: *Relay, data: ?*anyopaque) void {
        Popup.create(r, @ptrCast(@alignCast(data))) catch |e| log.err("cannot show an input method popup: {t}", .{e});
    }

    fn onImDestroy(r: *Relay, _: ?*anyopaque) void {
        inline for (.{ "im_commit", "im_grab", "im_new_popup", "im_destroy", "grab_destroy" }) |f| wl.disconnect(&@field(r, f));
        r.input_method = null;
        r.grab = null;
        // A preedit the input method left behind goes away with it.
        if (r.focused()) |t| {
            c.wlr_text_input_v3_send_preedit_string(t.ti, null, 0, 0);
            c.wlr_text_input_v3_send_done(t.ti);
        }
    }

    // ---- popups ----

    fn placePopups(r: *Relay) void {
        for (r.popups.items) |p| p.place();
    }

    /// Where `surface`'s top left corner is in the layout, found in the
    /// scene, so that it works for windows, popups, subsurfaces and layer
    /// surfaces alike.
    fn surfaceOrigin(r: *Relay, surface: *c.struct_wlr_surface) ?[2]i32 {
        const Find = struct {
            surface: *c.struct_wlr_surface,
            at: ?[2]i32 = null,
            fn each(buf: [*c]c.struct_wlr_scene_buffer, sx: c_int, sy: c_int, data: ?*anyopaque) callconv(.c) void {
                const f: *@This() = @ptrCast(@alignCast(data));
                if (f.at != null) return;
                const ss = c.wlr_scene_surface_try_from_buffer(buf) orelse return;
                if (ss.*.surface == f.surface) f.at = .{ sx, sy };
            }
        };
        var f: Find = .{ .surface = surface };
        c.wlr_scene_node_for_each_buffer(&r.server.scene.*.tree.node, Find.each, &f);
        return f.at;
    }
};

const TextInput = struct {
    relay: *Relay,
    ti: *c.struct_wlr_text_input_v3,
    enable: c.struct_wl_listener = .{},
    commit: c.struct_wl_listener = .{},
    disable: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    /// Enters `surface` if it belongs to this text input's client.
    fn enter(t: *TextInput, surface: *c.struct_wlr_surface) void {
        if (t.ti.focused_surface == surface) return;
        if (clientOf(t.ti.resource) != clientOf(surface.resource)) return;
        c.wlr_text_input_v3_send_enter(t.ti, surface);
    }

    fn onEnable(t: *TextInput, _: ?*anyopaque) void {
        const r = t.relay;
        if (r.input_method) |im| {
            c.wlr_input_method_v2_send_activate(im);
            r.sendState(t);
        }
        r.placePopups();
    }

    fn onCommit(t: *TextInput, _: ?*anyopaque) void {
        const r = t.relay;
        if (!t.ti.current_enabled or t.ti.focused_surface == null) return;
        r.sendState(t);
        r.placePopups();
    }

    fn onDisable(t: *TextInput, _: ?*anyopaque) void {
        const r = t.relay;
        if (t.ti.focused_surface == null) return;
        r.deactivate();
        r.placePopups();
    }

    fn onDestroy(t: *TextInput, _: ?*anyopaque) void {
        const r = t.relay;
        if (t.ti.current_enabled and t.ti.focused_surface != null) r.deactivate();
        inline for (.{ "enable", "commit", "disable", "destroy" }) |f| wl.disconnect(&@field(t, f));
        for (r.text_inputs.items, 0..) |x, i| if (x == t) {
            _ = r.text_inputs.swapRemove(i);
            break;
        };
        gpa.destroy(t);
        r.placePopups();
    }
};

/// The input method's popup surface, the candidate list.
const Popup = struct {
    relay: *Relay,
    popup: *c.struct_wlr_input_popup_surface_v2,
    tree: *c.struct_wlr_scene_tree,
    /// The text cursor rectangle last sent, relative to the popup.
    sent: c.struct_wlr_box = .{ .x = -1, .y = -1, .width = -1, .height = -1 },
    commit: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    fn create(r: *Relay, popup: *c.struct_wlr_input_popup_surface_v2) !void {
        try r.popups.ensureUnusedCapacity(gpa, 1);
        const p = try gpa.create(Popup);
        errdefer gpa.destroy(p);
        const tree = c.wlr_scene_tree_create(r.server.level(.popup)) orelse return error.OutOfMemory;
        errdefer c.wlr_scene_node_destroy(&tree.*.node);
        _ = c.wlr_scene_subsurface_tree_create(tree, popup.surface) orelse return error.OutOfMemory;
        p.* = .{ .relay = r, .popup = popup, .tree = tree };
        r.popups.appendAssumeCapacity(p);
        wl.connect(&popup.surface.*.events.commit, Popup, "commit", p, onCommit);
        wl.connect(&popup.events.destroy, Popup, "destroy", p, onDestroy);
        p.place();
    }

    /// Below the text cursor of the focused text input, or above it when
    /// there is no room below, and kept on the cursor's output. Hidden
    /// while no text input has the input method.
    fn place(p: *Popup) void {
        const r = p.relay;
        const node = &p.tree.*.node;
        const t = r.focused() orelse return c.wlr_scene_node_set_enabled(node, false);
        const surf = t.ti.focused_surface orelse return c.wlr_scene_node_set_enabled(node, false);
        const origin = r.surfaceOrigin(surf) orelse return c.wlr_scene_node_set_enabled(node, false);
        // The client's rectangle, held to where the sums below fit.
        var rect = t.ti.current.cursor_rectangle;
        const lim = 1 << 20;
        rect.x = std.math.clamp(rect.x, -lim, lim);
        rect.y = std.math.clamp(rect.y, -lim, lim);
        rect.height = std.math.clamp(rect.height, 0, lim);
        const cx = origin[0] + rect.x;
        const cy = origin[1] + rect.y;
        const pw = p.popup.surface.*.current.width;
        const ph = p.popup.surface.*.current.height;

        const layout = r.server.output_layout;
        var box: c.struct_wlr_box = .{};
        const out = c.wlr_output_layout_output_at(layout, @floatFromInt(cx), @floatFromInt(cy));
        c.wlr_output_layout_get_box(layout, out, &box);
        var x = cx;
        var y = cy + rect.height;
        if (x + pw > box.x + box.width) x = box.x + box.width - pw;
        if (x < box.x) x = box.x;
        if (y + ph > box.y + box.height) y = cy - ph;
        if (y < box.y) y = box.y;
        c.wlr_scene_node_set_position(node, x, y);
        c.wlr_scene_node_raise_to_top(node);
        c.wlr_scene_node_set_enabled(node, true);

        // Sent only when it changes: the popup redraws and commits on it.
        var rel: c.struct_wlr_box = .{ .x = cx - x, .y = cy - y, .width = rect.width, .height = rect.height };
        if (!c.wlr_box_equal(&rel, &p.sent)) {
            p.sent = rel;
            c.wlr_input_popup_surface_v2_send_text_input_rectangle(p.popup, &rel);
        }
    }

    fn onCommit(p: *Popup, _: ?*anyopaque) void {
        p.place();
    }

    fn onDestroy(p: *Popup, _: ?*anyopaque) void {
        wl.disconnect(&p.commit);
        wl.disconnect(&p.destroy);
        const list = &p.relay.popups;
        for (list.items, 0..) |x, i| if (x == p) {
            _ = list.swapRemove(i);
            break;
        };
        c.wlr_scene_node_destroy(&p.tree.*.node);
        gpa.destroy(p);
    }
};
