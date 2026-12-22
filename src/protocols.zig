//! The desktop protocols around the window manager: layer-shell (panels and
//! backgrounds, with the usable area they leave, as wNETWMGetUsableArea
//! does with struts), foreign-toplevel management, xdg-activation, idle
//! notify and inhibit, session lock, cursor-shape, pointer constraints and
//! relative pointer, virtual keyboard and pointer, output management and
//! power, gamma control, keyboard shortcuts inhibit, xdg-foreign and
//! xdg-dialog, and VT switching on a DRM session.

const std = @import("std");
const xinerama = @import("wm/xinerama.zig");
const outputscale = @import("wstk").outputscale;
const c = @import("c");
const scene = @import("scene.zig");
const wl = @import("wl.zig");
const server_mod = @import("server.zig");
const Server = server_mod.Server;
const Level = server_mod.Level;
const View = @import("view.zig").View;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.protocols);

/// The Window Maker level each layer-shell layer lives on.
fn layerLevel(layer: c_uint) Level {
    return switch (layer) {
        c.ZWLR_LAYER_SHELL_V1_LAYER_BACKGROUND => .desktop,
        c.ZWLR_LAYER_SHELL_V1_LAYER_BOTTOM => .sunken,
        c.ZWLR_LAYER_SHELL_V1_LAYER_TOP => .dock,
        else => .screensaver,
    };
}

pub const Protocols = struct {
    server: *Server,
    layer_shell: *c.struct_wlr_layer_shell_v1,
    foreign_mgr: *c.struct_wlr_foreign_toplevel_manager_v1,
    activation: *c.struct_wlr_xdg_activation_v1,
    idle: *c.struct_wlr_idle_notifier_v1,
    idle_inhibit: *c.struct_wlr_idle_inhibit_manager_v1,
    lock_mgr: *c.struct_wlr_session_lock_manager_v1,
    cursor_shape: *c.struct_wlr_cursor_shape_manager_v1,
    constraints: *c.struct_wlr_pointer_constraints_v1,
    relative: *c.struct_wlr_relative_pointer_manager_v1,
    vkbd_mgr: *c.struct_wlr_virtual_keyboard_manager_v1,
    vptr_mgr: *c.struct_wlr_virtual_pointer_manager_v1,
    output_mgr: *c.struct_wlr_output_manager_v1,
    power_mgr: *c.struct_wlr_output_power_manager_v1,
    gamma_mgr: *c.struct_wlr_gamma_control_manager_v1,
    shortcuts_inhibit: *c.struct_wlr_keyboard_shortcuts_inhibit_manager_v1,
    /// Programs' tearing hints, which Output.commitFrame reads.
    tearing: *c.struct_wlr_tearing_control_manager_v1,

    layers: std.ArrayList(*LayerSurface) = .empty,
    /// The usable area of each output once layer surfaces took theirs.
    usable: std.ArrayList(struct { output: *c.struct_wlr_output, box: c.struct_wlr_box }) = .empty,
    inhibitors: u32 = 0,
    active_constraint: ?*Constraint = null,

    /// The session lock: `locked` stays set if the locking client dies.
    locked: bool = false,
    lock: ?*c.struct_wlr_session_lock_v1 = null,
    lock_tree: ?*scene.Tree = null,
    lock_backdrop: ?*scene.Rect = null,
    lock_surfaces: std.ArrayList(*LockSurface) = .empty,

    new_layer: c.struct_wl_listener = .{},
    new_inhibitor: c.struct_wl_listener = .{},
    new_lock: c.struct_wl_listener = .{},
    lock_new_surface: c.struct_wl_listener = .{},
    lock_unlock: c.struct_wl_listener = .{},
    lock_destroy: c.struct_wl_listener = .{},
    request_activate: c.struct_wl_listener = .{},
    request_shape: c.struct_wl_listener = .{},
    new_constraint: c.struct_wl_listener = .{},
    new_vkbd: c.struct_wl_listener = .{},
    new_vptr: c.struct_wl_listener = .{},
    output_apply: c.struct_wl_listener = .{},
    output_test: c.struct_wl_listener = .{},
    power_set_mode: c.struct_wl_listener = .{},
    set_gamma: c.struct_wl_listener = .{},
    new_shortcuts_inhibitor: c.struct_wl_listener = .{},
    keyboard_focus: c.struct_wl_listener = .{},
    pointer_focus: c.struct_wl_listener = .{},
    layout_change: c.struct_wl_listener = .{},
    ws_created: c.struct_wl_listener = .{},
    ws_destroyed: c.struct_wl_listener = .{},
    cursor_button: c.struct_wl_listener = .{},
    cursor_axis: c.struct_wl_listener = .{},
    cursor_motion_absolute: c.struct_wl_listener = .{},

    pub fn init(p: *Protocols, s: *Server) !void {
        const d = s.display;
        p.* = .{
            .server = s,
            .layer_shell = c.wlr_layer_shell_v1_create(d, 4) orelse return error.WlrootsFailed,
            .foreign_mgr = c.wlr_foreign_toplevel_manager_v1_create(d) orelse return error.WlrootsFailed,
            .activation = c.wlr_xdg_activation_v1_create(d) orelse return error.WlrootsFailed,
            .idle = c.wlr_idle_notifier_v1_create(d) orelse return error.WlrootsFailed,
            .idle_inhibit = c.wlr_idle_inhibit_v1_create(d) orelse return error.WlrootsFailed,
            .lock_mgr = c.wlr_session_lock_manager_v1_create(d) orelse return error.WlrootsFailed,
            .cursor_shape = c.wlr_cursor_shape_manager_v1_create(d, 1) orelse return error.WlrootsFailed,
            .constraints = c.wlr_pointer_constraints_v1_create(d) orelse return error.WlrootsFailed,
            .relative = c.wlr_relative_pointer_manager_v1_create(d) orelse return error.WlrootsFailed,
            .vkbd_mgr = c.wlr_virtual_keyboard_manager_v1_create(d) orelse return error.WlrootsFailed,
            .vptr_mgr = c.wlr_virtual_pointer_manager_v1_create(d) orelse return error.WlrootsFailed,
            .output_mgr = c.wlr_output_manager_v1_create(d) orelse return error.WlrootsFailed,
            .power_mgr = c.wlr_output_power_manager_v1_create(d) orelse return error.WlrootsFailed,
            .gamma_mgr = c.wlr_gamma_control_manager_v1_create(d) orelse return error.WlrootsFailed,
            .shortcuts_inhibit = c.wlr_keyboard_shortcuts_inhibit_v1_create(d) orelse return error.WlrootsFailed,
            .tearing = c.wlr_tearing_control_manager_v1_create(d, 1) orelse return error.WlrootsFailed,
        };
        // Portals parent their dialogs to other programs' windows through
        // xdg-foreign; wlroots sets the parent, which transientOwner reads.
        const registry = c.wlr_xdg_foreign_registry_create(d) orelse return error.WlrootsFailed;
        if (c.wlr_xdg_foreign_v1_create(d, registry) == null) return error.WlrootsFailed;
        if (c.wlr_xdg_foreign_v2_create(d, registry) == null) return error.WlrootsFailed;
        // Modal dialogs, which focusView reads from the toplevel.
        if (c.wlr_xdg_wm_dialog_v1_create(d, 1) == null) return error.WlrootsFailed;
        wl.connect(&p.layer_shell.events.new_surface, Protocols, "new_layer", p, onNewLayer);
        wl.connect(&p.idle_inhibit.events.new_inhibitor, Protocols, "new_inhibitor", p, onNewInhibitor);
        wl.connect(&p.lock_mgr.events.new_lock, Protocols, "new_lock", p, onNewLock);
        wl.connect(&p.activation.events.request_activate, Protocols, "request_activate", p, onRequestActivate);
        wl.connect(&p.cursor_shape.events.request_set_shape, Protocols, "request_shape", p, onRequestShape);
        wl.connect(&p.constraints.events.new_constraint, Protocols, "new_constraint", p, onNewConstraint);
        wl.connect(&p.vkbd_mgr.events.new_virtual_keyboard, Protocols, "new_vkbd", p, onNewVirtualKeyboard);
        wl.connect(&p.vptr_mgr.events.new_virtual_pointer, Protocols, "new_vptr", p, onNewVirtualPointer);
        wl.connect(&p.output_mgr.events.apply, Protocols, "output_apply", p, onOutputApply);
        wl.connect(&p.output_mgr.events.@"test", Protocols, "output_test", p, onOutputTest);
        wl.connect(&p.power_mgr.events.set_mode, Protocols, "power_set_mode", p, onPowerSetMode);
        wl.connect(&p.gamma_mgr.events.set_gamma, Protocols, "set_gamma", p, onSetGamma);
        wl.connect(&p.shortcuts_inhibit.events.new_inhibitor, Protocols, "new_shortcuts_inhibitor", p, onNewShortcutsInhibitor);
        wl.connect(&s.seat.keyboard_state.events.focus_change, Protocols, "keyboard_focus", p, onKeyboardFocus);
        wl.connect(&s.seat.pointer_state.events.focus_change, Protocols, "pointer_focus", p, onPointerFocus);
        wl.connect(&s.output_layout.events.change, Protocols, "layout_change", p, onLayoutChange);
        // _NET_WORKAREA repeats the area for each workspace.
        wl.connect(&s.workspaces.events.created, Protocols, "ws_created", p, onWorkspaceCount);
        wl.connect(&s.workspaces.events.destroyed, Protocols, "ws_destroyed", p, onWorkspaceCount);
        // Idle activity; relative motion comes through pointerMotion.
        wl.connect(&s.cursor.events.button, Protocols, "cursor_button", p, onActivity);
        wl.connect(&s.cursor.events.axis, Protocols, "cursor_axis", p, onActivity);
        wl.connect(&s.cursor.events.motion_absolute, Protocols, "cursor_motion_absolute", p, onActivity);
    }

    pub fn deinit(p: *Protocols) void {
        inline for (.{ "new_layer", "new_inhibitor", "new_lock", "lock_new_surface", "lock_unlock", "lock_destroy", "request_activate", "request_shape", "new_constraint", "new_vkbd", "new_vptr", "output_apply", "output_test", "power_set_mode", "set_gamma", "new_shortcuts_inhibitor", "keyboard_focus", "pointer_focus", "layout_change", "ws_created", "ws_destroyed", "cursor_button", "cursor_axis", "cursor_motion_absolute" }) |f|
            wl.disconnect(&@field(p, f));
        p.layers.deinit(gpa);
        p.usable.deinit(gpa);
        p.lock_surfaces.deinit(gpa);
        // Left empty, not undefined: the backend destroys the outputs
        // later, and outputDestroyed looks through these.
        p.layers = .empty;
        p.usable = .empty;
    }

    // ---- layer-shell and the usable area ----

    fn onNewLayer(p: *Protocols, data: ?*anyopaque) void {
        const ls: *c.struct_wlr_layer_surface_v1 = @ptrCast(@alignCast(data));
        const s = p.server;
        if (ls.output == null) {
            var out = c.wlr_output_layout_output_at(s.output_layout, s.cursor.x, s.cursor.y);
            if (out == null and s.outputs.items.len > 0) out = s.outputs.items[0].wlr_output;
            if (out == null) return c.wlr_layer_surface_v1_destroy(ls);
            ls.output = out;
        }
        LayerSurface.create(p, ls) catch c.wlr_layer_surface_v1_destroy(ls);
    }

    /// Lays out the layer surfaces of `output`: exclusive zones first, from
    /// the overlay layer down, then the rest in what is left.
    fn arrange(p: *Protocols, output: *c.struct_wlr_output) void {
        var full: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(p.server.output_layout, output, &full);
        if (full.width == 0) return;
        var usable = full;
        var layer: c_int = c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY;
        while (layer >= 0) : (layer -= 1) {
            for ([_]bool{ true, false }) |exclusive| {
                for (p.layers.items) |l| {
                    const st = &l.ls.current;
                    if (l.ls.output != output or st.layer != @as(c_uint, @intCast(layer)) or !l.ls.initialized) continue;
                    if ((st.exclusive_zone > 0) != exclusive) continue;
                    l.scene.configure(&full, &usable);
                }
            }
        }
        for (p.usable.items) |*u| {
            if (u.output == output) {
                u.box = usable;
                break;
            }
        } else p.usable.append(gpa, .{ .output = output, .box = usable }) catch {};
        p.publishWorkarea();
    }

    /// `output` is going away: its layer surfaces are closed, as the
    /// protocol asks when an output is removed (wlroots does not track
    /// their output), and its usable area forgotten, so nothing keeps
    /// the pointer.
    pub fn outputDestroyed(p: *Protocols, output: *c.struct_wlr_output) void {
        var i = p.layers.items.len;
        while (i > 0) {
            i -= 1;
            if (i >= p.layers.items.len) continue;
            const l = p.layers.items[i];
            if (l.ls.output != output) continue;
            // onDestroy would arrange the output being destroyed.
            l.ls.output = null;
            c.wlr_layer_surface_v1_destroy(l.ls);
        }
        for (p.usable.items, 0..) |u, j| if (u.output == output) {
            _ = p.usable.swapRemove(j);
            break;
        };
        p.publishWorkarea();
    }

    /// The area layer surfaces left on `output`, if they took any.
    pub fn usableArea(p: *const Protocols, output: ?*c.struct_wlr_output) ?c.struct_wlr_box {
        const o = output orelse return null;
        for (p.usable.items) |u| if (u.output == o) return u.box;
        return null;
    }

    fn onWorkspaceCount(p: *Protocols, _: ?*anyopaque) void {
        p.publishWorkarea();
    }

    /// _NET_WORKAREA for X clients (wNETWMUpdateWorkarea): the box
    /// around every head's usable area, in root window coordinates, once
    /// for each workspace.
    pub fn publishWorkarea(p: *Protocols) void {
        const s = p.server;
        const xw = s.xwayland orelse return;
        if (p.usable.items.len == 0 or c.wlr_xwayland_get_xwm_connection(xw.wlr) == null) return;
        var layout: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(s.output_layout, null, &layout);
        var buf: [xinerama.max_heads]xinerama.Usable = undefined;
        const t = xinerama.workarea(s.allUsable(&buf), layout.width, layout.height);
        const area: c.struct_wlr_box = .{ .x = t.x1 - layout.x, .y = t.y1 - layout.y, .width = t.x2 - t.x1, .height = t.y2 - t.y1 };
        var areas: [64]c.struct_wlr_box = undefined;
        const n = @min(@max(s.workspaces.count(), 1), areas.len);
        for (areas[0..n]) |*a| a.* = area;
        c.wlr_xwayland_set_workareas(xw.wlr, &areas, n);
    }

    /// A click on a surface without a frame: layer surfaces that take the
    /// keyboard on demand get it.
    pub fn surfaceClicked(p: *Protocols, surface: *c.struct_wlr_surface) void {
        const root = c.wlr_surface_get_root_surface(surface);
        const ls = c.wlr_layer_surface_v1_try_from_wlr_surface(root) orelse return;
        if (ls.*.current.keyboard_interactive == c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_NONE) return;
        if (p.exclusiveLayer() == null) p.server.keyboardEnter(root);
    }

    /// The mapped layer surface that takes the keyboard exclusively.
    fn exclusiveLayer(p: *const Protocols) ?*c.struct_wlr_surface {
        var best: ?*LayerSurface = null;
        for (p.layers.items) |l| {
            const st = &l.ls.current;
            if (!l.mapped or st.keyboard_interactive != c.ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_EXCLUSIVE) continue;
            if (st.layer < c.ZWLR_LAYER_SHELL_V1_LAYER_TOP) continue;
            if (best == null or st.layer >= best.?.ls.current.layer) best = l;
        }
        return if (best) |b| b.ls.surface else null;
    }

    /// Whether `surface` may have the keyboard: not while the session is
    /// locked or a layer surface holds it exclusively, unless it is theirs.
    pub fn allowKeyboard(p: *const Protocols, surface: *c.struct_wlr_surface) bool {
        if (p.locked) return c.wlr_session_lock_surface_v1_try_from_wlr_surface(surface) != null;
        if (p.exclusiveLayer()) |ex| return ex == surface;
        return true;
    }

    /// Whether the session lock or a layer surface has the keyboard to
    /// itself, whatever window has the focus.
    pub fn holdsKeyboard(p: *const Protocols) bool {
        return p.locked or p.exclusiveLayer() != null;
    }

    /// Whether an overlay, such as an authentication prompt, holds the
    /// keyboard. It is above WayStep's menus and panels, so they take no
    /// keys meanwhile: a password typed for it must not go to them.
    pub fn overlayHoldsKeyboard(p: *const Protocols) bool {
        const ls = c.wlr_layer_surface_v1_try_from_wlr_surface(p.exclusiveLayer() orelse return false) orelse return false;
        return ls.*.current.layer == c.ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY;
    }

    /// Gives the keyboard to whoever should have it now.
    fn refocus(p: *Protocols) void {
        const s = p.server;
        if (p.locked) {
            for (p.lock_surfaces.items) |l| if (l.mapped) return s.keyboardEnter(l.ls.surface);
            return c.wlr_seat_keyboard_clear_focus(s.seat);
        }
        if (p.exclusiveLayer()) |ex| {
            // A program's open menu keeps the keyboard until it closes.
            if (s.seat.*.keyboard_state.focused_surface != ex) c.wlr_seat_keyboard_end_grab(s.seat);
            return s.keyboardEnter(ex);
        }
        s.restoreKeyboard();
    }

    // ---- foreign-toplevel management ----

    pub fn viewMapped(p: *Protocols, v: *View) void {
        if (v.foreign == null) v.foreign = Foreign.create(p, v) catch null;
        p.syncView(v);
    }

    pub fn viewGone(_: *Protocols, v: *View) void {
        if (v.foreign) |f| f.destroy();
        v.foreign = null;
    }

    /// Tells taskbars a window's title, app_id and state.
    pub fn syncView(_: *Protocols, v: *View) void {
        const f = v.foreign orelse return;
        const h = f.handle;
        if (v.frame.title) |t| c.wlr_foreign_toplevel_handle_v1_set_title(h, t.ptr);
        const app_id: ?[*:0]const u8 = switch (v.shell) {
            .xdg => |t| t.app_id,
            .xwayland => |x| x.xs.class,
        };
        if (app_id) |a| c.wlr_foreign_toplevel_handle_v1_set_app_id(h, a);
        // Hidden is minimised until miniwindows exist.
        c.wlr_foreign_toplevel_handle_v1_set_activated(h, v.focused);
        c.wlr_foreign_toplevel_handle_v1_set_maximized(h, v.max.maximized != 0);
        c.wlr_foreign_toplevel_handle_v1_set_minimized(h, v.hidden);
        c.wlr_foreign_toplevel_handle_v1_set_fullscreen(h, v.fullscreen);
    }

    /// Tells taskbars which window is active. Only that changes with the
    /// focus: titles, app_ids and other states go out as they change.
    pub fn focusChanged(p: *Protocols) void {
        for (p.server.views.items) |v| if (v.foreign) |f|
            c.wlr_foreign_toplevel_handle_v1_set_activated(f.handle, v.focused);
    }

    /// Brings a window forward for a taskbar or xdg-activation: shows it
    /// if it was hidden, raises and focuses it.
    fn activateView(p: *Protocols, v: *View) void {
        if (v.iconic.miniaturized) {
            v.server.icons.deiconify(v);
        } else if (v.iconic.app) |a| if (a.hidden) {
            v.server.icons.unhideApplication(a, false, false);
        };
        if (!v.mapped) return;
        v.raise();
        p.server.focusView(v);
        p.syncView(v);
    }

    /// xdg-activation. A token made for user input activates the window;
    /// any other only makes it urgent, as an X client's UrgencyHint does,
    /// so its application icon bounces until the window gets the focus.
    fn onRequestActivate(p: *Protocols, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_xdg_activation_v1_request_activate_event = @ptrCast(@alignCast(data));
        for (p.server.views.items) |v| if (v.surface() == ev.surface) {
            if (ev.token.*.seat != null) return p.activateView(v);
            if (v.focused or v.urgent) return;
            v.urgent = true;
            return p.server.icons.urgencyChanged(v);
        };
    }

    // ---- idle ----

    pub fn activity(p: *Protocols) void {
        c.wlr_idle_notifier_v1_notify_activity(p.idle, p.server.seat);
        p.server.idle.activity();
    }

    fn onActivity(p: *Protocols, _: ?*anyopaque) void {
        p.activity();
    }

    fn onNewInhibitor(p: *Protocols, data: ?*anyopaque) void {
        const inh: *c.struct_wlr_idle_inhibitor_v1 = @ptrCast(@alignCast(data));
        const i = gpa.create(Inhibitor) catch return;
        i.* = .{ .p = p };
        wl.connect(&inh.events.destroy, Inhibitor, "destroy", i, Inhibitor.onDestroy);
        p.inhibitors += 1;
        c.wlr_idle_notifier_v1_set_inhibited(p.idle, true);
    }

    // ---- session lock ----

    fn onNewLock(p: *Protocols, data: ?*anyopaque) void {
        const lock: *c.struct_wlr_session_lock_v1 = @ptrCast(@alignCast(data));
        // One lock at a time; a new client may take over a dead one's.
        if (p.lock != null) return c.wlr_session_lock_v1_destroy(lock);
        const s = p.server;
        p.engage() catch return c.wlr_session_lock_v1_destroy(lock);
        p.lock = lock;
        wl.connect(&lock.events.new_surface, Protocols, "lock_new_surface", p, onLockNewSurface);
        wl.connect(&lock.events.unlock, Protocols, "lock_unlock", p, onUnlock);
        wl.connect(&lock.events.destroy, Protocols, "lock_destroy", p, onLockDestroy);
        c.wlr_seat_keyboard_clear_focus(s.seat);
        c.wlr_seat_pointer_clear_focus(s.seat);
        c.wlr_session_lock_v1_send_locked(lock);
    }

    /// Covers every screen with black above every level and sends input
    /// only to lock surfaces, as a lock does before its client draws.
    /// `--locked` calls it at startup, as if a locker had died, so
    /// nothing shows and nothing takes input until a lock client (a
    /// display manager's greeter) locks and draws.
    pub fn engage(p: *Protocols) !void {
        if (p.lock_tree == null) {
            // Above every level.
            const tree = scene.Tree.create(p.server.scene.tree()) orelse return error.OutOfMemory;
            const black = [4]f32{ 0, 0, 0, 1 };
            p.lock_backdrop = scene.Rect.create(tree, 0, 0, &black);
            p.lock_tree = tree;
            p.sizeBackdrop();
        }
        p.server.overview.closeNow();
        p.locked = true;
    }

    fn sizeBackdrop(p: *Protocols) void {
        const r = p.lock_backdrop orelse return;
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(p.server.output_layout, null, &box);
        r.node().setPosition(box.x, box.y);
        r.setSize(box.width, box.height);
    }

    fn onLockNewSurface(p: *Protocols, data: ?*anyopaque) void {
        const ls: *c.struct_wlr_session_lock_surface_v1 = @ptrCast(@alignCast(data));
        LockSurface.create(p, ls) catch |e| log.err("cannot show a lock surface: {t}", .{e});
    }

    fn dropLockListeners(p: *Protocols) void {
        wl.disconnect(&p.lock_new_surface);
        wl.disconnect(&p.lock_unlock);
        wl.disconnect(&p.lock_destroy);
        p.lock = null;
    }

    fn onUnlock(p: *Protocols, _: ?*anyopaque) void {
        p.dropLockListeners();
        p.locked = false;
        if (p.lock_tree) |t| t.node().destroy();
        p.lock_tree = null;
        p.lock_backdrop = null;
        p.refocus();
    }

    /// The locking client went away without unlocking: stay locked.
    fn onLockDestroy(p: *Protocols, _: ?*anyopaque) void {
        p.dropLockListeners();
    }

    /// Key events while locked go to the lock surface only, and the
    /// XF86Switch_VT keys switch virtual terminals. Returns whether the
    /// key was handled here.
    pub fn handleKey(p: *Protocols, kb: *c.struct_wlr_keyboard, keycode: u32, pressed: bool, time: u32) bool {
        p.activity();
        const s = p.server;
        if (pressed) if (s.session) |session| {
            var syms: [*c]const c.xkb_keysym_t = null;
            const n = c.xkb_state_key_get_syms(kb.xkb_state, keycode + 8, &syms);
            if (n > 0) for (syms[0..@intCast(n)]) |sym| {
                if (sym >= c.XKB_KEY_XF86Switch_VT_1 and sym <= c.XKB_KEY_XF86Switch_VT_12) {
                    _ = c.wlr_session_change_vt(session, sym - c.XKB_KEY_XF86Switch_VT_1 + 1);
                    return true;
                }
            };
        };
        if (!p.locked) return false;
        c.wlr_seat_keyboard_notify_key(s.seat, time, keycode, if (pressed) c.WL_KEYBOARD_KEY_STATE_PRESSED else c.WL_KEYBOARD_KEY_STATE_RELEASED);
        return true;
    }

    // ---- output power, gamma, keyboard shortcuts inhibit ----

    /// swayidle and wlopm turn displays off and on, as blanking does.
    fn onPowerSetMode(p: *Protocols, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_output_power_v1_set_mode_event = @ptrCast(@alignCast(data));
        p.server.idle.setPower(ev.output, ev.mode == c.ZWLR_OUTPUT_POWER_V1_MODE_ON);
    }

    /// Night-light programs (wlsunset, gammastep) set the gamma ramps; a
    /// null control puts the output's own back.
    fn onSetGamma(_: *Protocols, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_gamma_control_manager_v1_set_gamma_event = @ptrCast(@alignCast(data));
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        if (!c.wlr_gamma_control_v1_apply(ev.control, &state) or !c.wlr_output_test_state(ev.output, &state)) {
            if (ev.control) |ctl| c.wlr_gamma_control_v1_send_failed_and_destroy(ctl);
            return;
        }
        _ = c.wlr_output_commit_state(ev.output, &state);
        c.wlr_output_schedule_frame(ev.output);
    }

    /// Whether the surface with the keyboard holds WayStep's key bindings
    /// off, as remote desktop and virtual machine viewers do.
    pub fn shortcutsInhibited(p: *const Protocols) bool {
        var it = wl.ListIter(c.struct_wlr_keyboard_shortcuts_inhibitor_v1, "link").init(&p.shortcuts_inhibit.inhibitors);
        while (it.next()) |inh| if (inh.active) return true;
        return false;
    }

    /// An inhibitor is active while its surface has the keyboard.
    fn syncInhibitor(p: *Protocols, inh: *c.struct_wlr_keyboard_shortcuts_inhibitor_v1) void {
        const want = inh.seat == p.server.seat and inh.surface == p.server.seat.keyboard_state.focused_surface;
        if (want == inh.active) return;
        if (want) c.wlr_keyboard_shortcuts_inhibitor_v1_activate(inh) else c.wlr_keyboard_shortcuts_inhibitor_v1_deactivate(inh);
    }

    fn onNewShortcutsInhibitor(p: *Protocols, data: ?*anyopaque) void {
        p.syncInhibitor(@ptrCast(@alignCast(data)));
    }

    fn onKeyboardFocus(p: *Protocols, _: ?*anyopaque) void {
        var it = wl.ListIter(c.struct_wlr_keyboard_shortcuts_inhibitor_v1, "link").init(&p.shortcuts_inhibit.inhibitors);
        while (it.next()) |inh| p.syncInhibitor(inh);
        p.updateConstraint();
    }

    fn onPointerFocus(p: *Protocols, _: ?*anyopaque) void {
        p.updateConstraint();
    }

    // ---- cursor shape, pointer constraints, relative pointer ----

    fn onRequestShape(p: *Protocols, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_cursor_shape_manager_v1_request_set_shape_event = @ptrCast(@alignCast(data));
        const s = p.server;
        if (ev.device_type != c.WLR_CURSOR_SHAPE_MANAGER_V1_DEVICE_TYPE_POINTER) return;
        if (s.seat.pointer_state.focused_client != ev.seat_client) return;
        @import("cursors.zig").clientSet(s);
        const mgr = s.cursor_mgr orelse return;
        c.wlr_cursor_set_xcursor(s.cursor, mgr, c.wlr_cursor_shape_v1_name(ev.shape));
    }

    fn onNewConstraint(p: *Protocols, data: ?*anyopaque) void {
        const con: *c.struct_wlr_pointer_constraint_v1 = @ptrCast(@alignCast(data));
        const k = gpa.create(Constraint) catch return;
        k.* = .{ .p = p, .con = con };
        Constraint.all.append(gpa, k) catch return gpa.destroy(k);
        wl.connect(&con.events.destroy, Constraint, "destroy", k, Constraint.onDestroy);
        wl.connect(&con.events.set_region, Constraint, "set_region", k, Constraint.onSetRegion);
        p.updateConstraint();
    }

    /// Relative pointer motion and idle activity for a motion event, and
    /// the motion the cursor may make under the active pointer constraint:
    /// none when locked, up to the region's edge when confined.
    pub fn pointerMotion(p: *Protocols, ev: *c.struct_wlr_pointer_motion_event) [2]f64 {
        const s = p.server;
        p.activity();
        c.wlr_relative_pointer_manager_v1_send_relative_motion(p.relative, s.seat, @as(u64, ev.time_msec) * 1000, ev.delta_x, ev.delta_y, ev.unaccel_dx, ev.unaccel_dy);
        const k = (p.active_constraint orelse return .{ ev.delta_x, ev.delta_y }).con;
        if (k.type == c.WLR_POINTER_CONSTRAINT_V1_LOCKED) return .{ 0, 0 };
        const sx = s.seat.pointer_state.sx;
        const sy = s.seat.pointer_state.sy;
        var cx: f64 = sx;
        var cy: f64 = sy;
        if (!c.wlr_region_confine(&k.region, sx, sy, sx + ev.delta_x, sy + ev.delta_y, &cx, &cy)) return .{ 0, 0 };
        return .{ cx - sx, cy - sy };
    }

    /// Activates the pointer constraint of the surface under the pointer
    /// once the pointer is inside its region, while the surface's client
    /// has the keyboard focus (as in Mutter and sway, so that switching
    /// away from a game frees the pointer), and deactivates it otherwise.
    /// Runs on every change to those and after each pointer motion.
    pub fn updateConstraint(p: *Protocols) void {
        const st = &p.server.seat.pointer_state;
        const focus = st.focused_surface;
        const kb = p.server.seat.keyboard_state.focused_surface;
        const con: ?*c.struct_wlr_pointer_constraint_v1 = blk: {
            if (focus == null or kb == null) break :blk null;
            if (c.wl_resource_get_client(kb.*.resource) != c.wl_resource_get_client(focus.*.resource)) break :blk null;
            break :blk c.wlr_pointer_constraints_v1_constraint_for_surface(p.constraints, focus, p.server.seat);
        };
        if (con) |k| if (p.active_constraint == null or p.active_constraint.?.con != k) {
            if (c.pixman_region32_contains_point(&k.region, @intFromFloat(@floor(st.sx)), @intFromFloat(@floor(st.sy)), null) == 0)
                return p.activateConstraint(null);
        };
        p.activateConstraint(con);
    }

    fn activateConstraint(p: *Protocols, con: ?*c.struct_wlr_pointer_constraint_v1) void {
        const cur: ?*c.struct_wlr_pointer_constraint_v1 = if (p.active_constraint) |a| a.con else null;
        if (cur == con) return;
        // Cleared first: deactivating a oneshot constraint destroys it.
        p.active_constraint = null;
        if (cur) |old| {
            p.warpToHint(old);
            c.wlr_pointer_constraint_v1_send_deactivated(old);
        }
        const new = con orelse return;
        const k: *Constraint = for (Constraint.all.items) |x| {
            if (x.con == new) break x;
        } else return;
        c.wlr_pointer_constraint_v1_send_activated(new);
        p.active_constraint = k;
    }

    /// A lock ends with the cursor where the client last said its own
    /// cursor was (set_cursor_position_hint), such as where a game drew
    /// it or where Xwayland's emulated pointer is.
    fn warpToHint(p: *Protocols, con: *c.struct_wlr_pointer_constraint_v1) void {
        const s = p.server;
        const st = &s.seat.pointer_state;
        if (con.type != c.WLR_POINTER_CONSTRAINT_V1_LOCKED or !con.current.cursor_hint.enabled) return;
        if (st.focused_surface != con.surface) return;
        const hx = con.current.cursor_hint.x;
        const hy = con.current.cursor_hint.y;
        c.wlr_cursor_warp_closest(s.cursor, null, s.cursor.*.x - st.sx + hx, s.cursor.*.y - st.sy + hy);
        c.wlr_seat_pointer_warp(s.seat, hx, hy);
    }

    // ---- virtual input ----

    fn onNewVirtualKeyboard(p: *Protocols, data: ?*anyopaque) void {
        const kb: *c.struct_wlr_virtual_keyboard_v1 = @ptrCast(@alignCast(data));
        p.server.onNewInput(&kb.keyboard.base);
    }

    fn onNewVirtualPointer(p: *Protocols, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_virtual_pointer_v1_new_pointer_event = @ptrCast(@alignCast(data));
        const dev = &ev.new_pointer.*.pointer.base;
        p.server.onNewInput(dev);
        if (ev.suggested_output) |o| c.wlr_cursor_map_input_to_output(p.server.cursor, dev, o);
    }

    // ---- output management ----

    fn onLayoutChange(p: *Protocols, _: ?*anyopaque) void {
        const s = p.server;
        if (s.normalizeLayout()) return;
        const config = c.wlr_output_configuration_v1_create() orelse return;
        // Every output in the order they came, those turned off too, so
        // that settings programs can turn them on again; then a new output,
        // which is in the layout before it is listed.
        for (s.outputs.items) |o| p.addHead(config, o.wlr_output);
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| {
            const listed = for (s.outputs.items) |o| {
                if (o.wlr_output == lo.output) break true;
            } else false;
            if (!listed) p.addHead(config, lo.output);
        }
        c.wlr_output_manager_v1_set_configuration(p.output_mgr, config);
        p.sizeBackdrop();
        var i: usize = 0;
        while (i < p.usable.items.len) {
            if (c.wlr_output_layout_get(s.output_layout, p.usable.items[i].output) == null) {
                _ = p.usable.swapRemove(i);
            } else i += 1;
        }
        var it2 = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it2.next()) |lo| p.arrange(lo.output);
        s.layoutChanged();
        s.settleLater();
    }

    /// The output's head in `config`: on where it is in the layout, else
    /// off. One blanked while idle, or not yet lit, is in the layout and on.
    fn addHead(p: *Protocols, config: *c.struct_wlr_output_configuration_v1, out: *c.struct_wlr_output) void {
        const head = c.wlr_output_configuration_head_v1_create(config, out) orelse return;
        const lo = c.wlr_output_layout_get(p.server.output_layout, out);
        head.*.state.enabled = lo != null;
        if (lo) |l| {
            head.*.state.x = l.*.x;
            head.*.state.y = l.*.y;
        }
    }

    fn onOutputApply(p: *Protocols, data: ?*anyopaque) void {
        p.applyConfig(@ptrCast(@alignCast(data)), false);
    }

    fn onOutputTest(p: *Protocols, data: ?*anyopaque) void {
        p.applyConfig(@ptrCast(@alignCast(data)), true);
    }

    fn applyConfig(p: *Protocols, config: *c.struct_wlr_output_configuration_v1, test_only: bool) void {
        const s = p.server;
        var ok = true;
        // The heads' positions are where the client wants them all; moving
        // the layout to (0,0) between them would undo that.
        s.placing_outputs = true;
        var it = wl.ListIter(c.struct_wlr_output_configuration_head_v1, "link").init(&config.heads);
        while (it.next()) |head| {
            const out = head.state.output;
            // wlroots only rejects scales of 0 or less; positions it takes
            // as they come. Hold both to what OutputScales accepts and to
            // where coordinate sums stay in range.
            const max_pos = 1 << 20;
            if (head.state.enabled and (!(head.state.scale >= outputscale.min_scale and head.state.scale <= outputscale.max_scale) or
                @abs(head.state.x) > max_pos or @abs(head.state.y) > max_pos))
            {
                ok = false;
                continue;
            }
            var state: c.struct_wlr_output_state = undefined;
            c.wlr_output_state_init(&state);
            defer c.wlr_output_state_finish(&state);
            c.wlr_output_head_v1_state_apply(&head.state, &state);
            if (head.state.enabled) Server.setRenderFormat(out, &state);
            if (test_only) {
                ok = ok and c.wlr_output_test_state(out, &state);
                continue;
            }
            const old_scale = out.*.scale;
            const was_adaptive = out.*.adaptive_sync_status == c.WLR_OUTPUT_ADAPTIVE_SYNC_ENABLED;
            if (!c.wlr_output_commit_state(out, &state)) {
                ok = false;
                continue;
            }
            // wlr-randr and kanshi's scale lasts the session, also across
            // unplugging; it is not written to OutputScales.
            if (out.*.scale != old_scale) s.rememberScale(out);
            // Their adaptive sync lasts until OutputLayout changes.
            if (head.state.adaptive_sync_enabled != was_adaptive) s.setAdaptiveSync(out, if (head.state.adaptive_sync_enabled) .always else .off);
            if (head.state.enabled) {
                s.layoutAdd(out, .{ head.state.x, head.state.y });
            } else c.wlr_output_layout_remove(s.output_layout, out);
        }
        s.placing_outputs = false;
        if (ok) c.wlr_output_configuration_v1_send_succeeded(config) else c.wlr_output_configuration_v1_send_failed(config);
        c.wlr_output_configuration_v1_destroy(config);
        if (!test_only) p.onLayoutChange(null);
    }
};

/// A layer-shell surface on its level.
const LayerSurface = struct {
    p: *Protocols,
    ls: *c.struct_wlr_layer_surface_v1,
    scene: *scene.LayerSurface,
    /// Its popups, on the popup level above windows.
    popups: *scene.Tree,
    layer: c_uint,
    mapped: bool = false,
    map: c.struct_wl_listener = .{},
    unmap: c.struct_wl_listener = .{},
    commit: c.struct_wl_listener = .{},
    new_popup: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    fn create(p: *Protocols, ls: *c.struct_wlr_layer_surface_v1) !void {
        const s = p.server;
        const l = try gpa.create(LayerSurface);
        errdefer gpa.destroy(l);
        const layer = ls.pending.layer;
        l.* = .{
            .p = p,
            .ls = ls,
            .scene = scene.LayerSurface.create(s.level(layerLevel(layer)), ls) orelse return error.OutOfMemory,
            .popups = scene.Tree.create(s.level(.popup)) orelse return error.OutOfMemory,
            .layer = layer,
        };
        try p.layers.append(gpa, l);
        ls.data = l;
        const surf = ls.surface;
        wl.connect(&surf.*.events.map, LayerSurface, "map", l, onMap);
        wl.connect(&surf.*.events.unmap, LayerSurface, "unmap", l, onUnmap);
        wl.connect(&surf.*.events.commit, LayerSurface, "commit", l, onCommit);
        wl.connect(&ls.events.new_popup, LayerSurface, "new_popup", l, onNewPopup);
        wl.connect(&ls.events.destroy, LayerSurface, "destroy", l, onDestroy);
    }

    fn onNewPopup(l: *LayerSurface, data: ?*anyopaque) void {
        l.p.server.addPopup(@ptrCast(@alignCast(data)), l.popups);
    }

    fn onCommit(l: *LayerSurface, _: ?*anyopaque) void {
        const out = l.ls.output orelse return;
        if (l.ls.current.layer != l.layer) {
            l.layer = l.ls.current.layer;
            l.scene.tree().node().reparent(l.p.server.level(layerLevel(l.layer)));
        }
        if (l.ls.initial_commit or l.ls.current.committed != 0) l.p.arrange(out);
        // Popups follow their surface.
        const n = l.scene.tree().node();
        var lx: c_int = 0;
        var ly: c_int = 0;
        _ = n.coords(&lx, &ly);
        l.popups.node().setPosition(lx, ly);
    }

    fn onMap(l: *LayerSurface, _: ?*anyopaque) void {
        l.mapped = true;
        if (l.ls.output) |o| l.p.arrange(o);
        // The overview and the pager would cover it and take its keys.
        if (l.p.overlayHoldsKeyboard()) {
            l.p.server.overview.closeNow();
            l.p.server.pager.closeNow();
        }
        l.p.refocus();
    }

    fn onUnmap(l: *LayerSurface, _: ?*anyopaque) void {
        l.mapped = false;
        if (l.ls.output) |o| l.p.arrange(o);
        l.p.refocus();
    }

    fn onDestroy(l: *LayerSurface, _: ?*anyopaque) void {
        inline for (.{ "map", "unmap", "commit", "new_popup", "destroy" }) |f| wl.disconnect(&@field(l, f));
        const list = &l.p.layers;
        for (list.items, 0..) |x, i| if (x == l) {
            _ = list.orderedRemove(i);
            break;
        };
        l.popups.node().destroy();
        if (l.ls.output) |o| l.p.arrange(o);
        gpa.destroy(l);
    }
};

/// A taskbar's handle on a window.
pub const Foreign = struct {
    p: *Protocols,
    v: *View,
    handle: *c.struct_wlr_foreign_toplevel_handle_v1,
    request_activate: c.struct_wl_listener = .{},
    request_close: c.struct_wl_listener = .{},
    request_maximize: c.struct_wl_listener = .{},
    request_minimize: c.struct_wl_listener = .{},
    request_fullscreen: c.struct_wl_listener = .{},

    fn create(p: *Protocols, v: *View) !*Foreign {
        const f = try gpa.create(Foreign);
        errdefer gpa.destroy(f);
        f.* = .{ .p = p, .v = v, .handle = c.wlr_foreign_toplevel_handle_v1_create(p.foreign_mgr) orelse return error.OutOfMemory };
        const e = &f.handle.events;
        wl.connect(&e.request_activate, Foreign, "request_activate", f, onActivate);
        wl.connect(&e.request_close, Foreign, "request_close", f, onClose);
        wl.connect(&e.request_maximize, Foreign, "request_maximize", f, onMaximize);
        wl.connect(&e.request_minimize, Foreign, "request_minimize", f, onMinimize);
        wl.connect(&e.request_fullscreen, Foreign, "request_fullscreen", f, onFullscreen);
        return f;
    }

    fn destroy(f: *Foreign) void {
        inline for (.{ "request_activate", "request_close", "request_maximize", "request_minimize", "request_fullscreen" }) |n| wl.disconnect(&@field(f, n));
        c.wlr_foreign_toplevel_handle_v1_destroy(f.handle);
        gpa.destroy(f);
    }

    fn onActivate(f: *Foreign, _: ?*anyopaque) void {
        f.p.activateView(f.v);
    }

    fn onClose(f: *Foreign, _: ?*anyopaque) void {
        if (!f.v.flags.no_closable) f.v.close();
    }

    fn onMaximize(f: *Foreign, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_foreign_toplevel_handle_v1_maximized_event = @ptrCast(@alignCast(data));
        const v = f.v;
        if (v.mapped and v.isResizable()) {
            const view_mod = @import("view.zig");
            if (ev.maximized) v.maximizeTo(view_mod.MAX_VERTICAL | view_mod.MAX_HORIZONTAL) else v.unmaximize();
        }
        f.p.syncView(v);
    }

    fn onMinimize(f: *Foreign, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_foreign_toplevel_handle_v1_minimized_event = @ptrCast(@alignCast(data));
        if (ev.minimized) {
            if (!f.v.flags.no_miniaturizable) f.v.iconify();
        } else f.p.activateView(f.v);
        f.p.syncView(f.v);
    }

    fn onFullscreen(f: *Foreign, data: ?*anyopaque) void {
        const ev: *c.struct_wlr_foreign_toplevel_handle_v1_fullscreen_event = @ptrCast(@alignCast(data));
        if (f.v.mapped) f.v.setFullscreen(ev.fullscreen);
        f.p.syncView(f.v);
    }
};

const Inhibitor = struct {
    p: *Protocols,
    destroy: c.struct_wl_listener = .{},

    fn onDestroy(i: *Inhibitor, _: ?*anyopaque) void {
        wl.disconnect(&i.destroy);
        i.p.inhibitors -= 1;
        c.wlr_idle_notifier_v1_set_inhibited(i.p.idle, i.p.inhibitors > 0);
        gpa.destroy(i);
    }
};

const Constraint = struct {
    p: *Protocols,
    con: *c.struct_wlr_pointer_constraint_v1,
    destroy: c.struct_wl_listener = .{},
    set_region: c.struct_wl_listener = .{},

    var all: std.ArrayList(*Constraint) = .empty;

    /// The region is known from the surface's next commit when the
    /// request gave none, and may now take in the pointer.
    fn onSetRegion(k: *Constraint, _: ?*anyopaque) void {
        k.p.updateConstraint();
    }

    fn onDestroy(k: *Constraint, _: ?*anyopaque) void {
        wl.disconnect(&k.destroy);
        wl.disconnect(&k.set_region);
        if (k.p.active_constraint == k) {
            k.p.active_constraint = null;
            k.p.warpToHint(k.con);
        }
        for (all.items, 0..) |x, i| if (x == k) {
            _ = all.swapRemove(i);
            break;
        };
        gpa.destroy(k);
    }
};

/// A lock client's surface on one output.
const LockSurface = struct {
    p: *Protocols,
    ls: *c.struct_wlr_session_lock_surface_v1,
    mapped: bool = false,
    map: c.struct_wl_listener = .{},
    destroy: c.struct_wl_listener = .{},

    fn create(p: *Protocols, ls: *c.struct_wlr_session_lock_surface_v1) !void {
        const tree = p.lock_tree orelse return error.NotLocked;
        // Room in the list first, so nothing below fails after the
        // scene tree exists.
        try p.lock_surfaces.ensureUnusedCapacity(gpa, 1);
        const l = try gpa.create(LockSurface);
        errdefer gpa.destroy(l);
        l.* = .{ .p = p, .ls = ls };
        var box: c.struct_wlr_box = .{};
        c.wlr_output_layout_get_box(p.server.output_layout, ls.output, &box);
        const st = scene.subsurfaceTree(tree, ls.surface) orelse return error.OutOfMemory;
        st.node().setPosition(box.x, box.y);
        _ = c.wlr_session_lock_surface_v1_configure(ls, @intCast(box.width), @intCast(box.height));
        p.lock_surfaces.appendAssumeCapacity(l);
        wl.connect(&ls.surface.*.events.map, LockSurface, "map", l, onMap);
        wl.connect(&ls.events.destroy, LockSurface, "destroy", l, onDestroy);
    }

    fn onMap(l: *LockSurface, _: ?*anyopaque) void {
        l.mapped = true;
        l.p.refocus();
    }

    fn onDestroy(l: *LockSurface, _: ?*anyopaque) void {
        wl.disconnect(&l.map);
        wl.disconnect(&l.destroy);
        const list = &l.p.lock_surfaces;
        for (list.items, 0..) |x, i| if (x == l) {
            _ = list.orderedRemove(i);
            break;
        };
        gpa.destroy(l);
    }
};
