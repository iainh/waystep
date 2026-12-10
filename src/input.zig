//! Keyboards, mice and touchpads as the WindowMaker domain sets them:
//! the XKB layouts, model and options and the key repeat of every
//! keyboard, and the libinput settings of every pointer, as GNOME's and
//! KDE's input settings set them. Both apply to devices plugged in later
//! and again when the options change.
//!
//! `KeyboardLayouts` lists layouts as XKB names them, a variant in
//! brackets: `(us, "us(dvorak)", fr)`. The first is used at start; XKB
//! options such as `grp:alt_shift_toggle` switch between them. Empty
//! options leave the keymap to `XKB_DEFAULT_*` and xkbcommon.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const config = @import("config/defaults.zig");
const PropList = @import("config/proplist.zig").PropList;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.input);

/// The options that change keyboards and pointers, for reloads.
pub const keyboard_options = [_][]const u8{ "KeyboardLayouts", "KeyboardModel", "KeyboardOptions", "KeyRepeat", "KeyRepeatDelay", "KeyRepeatRate", "NumLock" };
pub const pointer_options = [_][]const u8{
    "LeftHanded",           "MouseSpeed",                 "MouseAcceleration",     "MouseNaturalScroll",
    "MouseMiddleEmulation", "Touchpad",                   "TouchpadSpeed",         "TouchpadTapToClick",
    "TouchpadTapAndDrag",   "TouchpadDragLock",           "TouchpadNaturalScroll", "TouchpadScrollMethod",
    "TouchpadClickMethod",  "TouchpadDisableWhileTyping", "TouchpadAcceleration",  "TouchpadMiddleEmulation",
    "TouchpadTapButtons",
};

pub fn anyChanged(ch: config.Changes, comptime keys: []const []const u8) bool {
    inline for (keys) |k| if (config.changed(ch, k)) return true;
    return false;
}

/// XKB keeps at most four layouts.
const max_layouts = 4;

/// The rule names' layout and variant lists for `layouts`, each "us" or
/// "us(dvorak)": "us,us" and ",dvorak". The caller frees both.
pub fn layoutNames(alloc: std.mem.Allocator, layouts: []const []const u8) !struct { layout: [:0]u8, variant: [:0]u8 } {
    var layout: std.ArrayList(u8) = .empty;
    defer layout.deinit(alloc);
    var variant: std.ArrayList(u8) = .empty;
    defer variant.deinit(alloc);
    for (layouts[0..@min(layouts.len, max_layouts)], 0..) |l, i| {
        if (i > 0) {
            try layout.append(alloc, ',');
            try variant.append(alloc, ',');
        }
        const t = std.mem.trim(u8, l, " ");
        if (std.mem.indexOfScalar(u8, t, '(')) |open| {
            try layout.appendSlice(alloc, std.mem.trim(u8, t[0..open], " "));
            const close = std.mem.lastIndexOfScalar(u8, t, ')') orelse t.len;
            if (close > open) try variant.appendSlice(alloc, std.mem.trim(u8, t[open + 1 .. close], " "));
        } else try layout.appendSlice(alloc, t);
    }
    // No variant anywhere leaves the list empty.
    if (std.mem.indexOfNone(u8, variant.items, ",") == null) variant.clearRetainingCapacity();
    const lz = try alloc.dupeSentinel(u8, layout.items, 0);
    errdefer alloc.free(lz);
    return .{ .layout = lz, .variant = try alloc.dupeSentinel(u8, variant.items, 0) };
}

/// A property list option's strings: an array's, or one string.
fn strings(buf: [][]const u8, v: ?*PropList) [][]const u8 {
    const p = v orelse return buf[0..0];
    if (p.getString()) |s| {
        if (s.len == 0) return buf[0..0];
        buf[0] = s;
        return buf[0..1];
    }
    if (!p.isArray()) return buf[0..0];
    var n: usize = 0;
    for (p.items()) |item| if (item.getString()) |s| if (s.len > 0 and n < buf.len) {
        buf[n] = s;
        n += 1;
    };
    return buf[0..n];
}

/// The keymap the options describe. Null when XKB cannot compile it.
fn keymapFor(ctx: *c.struct_xkb_context, d: *const config.Defaults) ?*c.struct_xkb_keymap {
    var buf: [16][]const u8 = undefined;
    const names = layoutNames(gpa, strings(&buf, d.get("KeyboardLayouts").proplist)) catch return null;
    defer gpa.free(names.layout);
    defer gpa.free(names.variant);
    const opts = std.mem.joinZ(gpa, ",", strings(&buf, d.get("KeyboardOptions").proplist)) catch return null;
    defer gpa.free(opts);
    const model = gpa.dupeSentinel(u8, (d.get("KeyboardModel").proplist orelse return null).getString() orelse "", 0) catch return null;
    defer gpa.free(model);
    // Empty names are XKB_DEFAULT_* or xkbcommon's defaults.
    const rules: c.struct_xkb_rule_names = .{
        .rules = null,
        .model = if (model.len > 0) model.ptr else null,
        .layout = if (names.layout.len > 0) names.layout.ptr else null,
        .variant = if (names.variant.len > 0) names.variant.ptr else null,
        .options = if (opts.len > 0) opts.ptr else null,
    };
    return c.xkb_keymap_new_from_names(ctx, &rules, c.XKB_KEYMAP_COMPILE_NO_FLAGS);
}

/// The modifier mask of Num Lock in `kb`'s keymap, 0 when it has none.
fn numLockMask(kb: *c.struct_wlr_keyboard) u32 {
    const km = kb.keymap orelse return 0;
    const i = c.xkb_keymap_mod_get_index(km, "Mod2");
    return if (i == c.XKB_MOD_INVALID) 0 else @as(u32, 1) << @intCast(i);
}

/// Gives a keyboard the options' keymap, key repeat and Num Lock. A
/// keymap XKB cannot compile is reported and replaced by the default
/// one. NumLock = Unchanged keeps Num Lock as it was, off on a new
/// keyboard.
pub fn configureKeyboard(kb: *c.struct_wlr_keyboard, d: *const config.Defaults) !void {
    const was_num = kb.modifiers.locked & numLockMask(kb) != 0;
    defer {
        const num = switch (d.enumeration("NumLock", u8)) {
            1 => true,
            2 => false,
            else => was_num,
        };
        const mask = numLockMask(kb);
        const m = kb.modifiers;
        const locked = if (num) m.locked | mask else m.locked & ~mask;
        // Also sets the LEDs, which a new keymap leaves as they were.
        c.wlr_keyboard_notify_modifiers(kb, m.depressed, m.latched, locked, m.group);
    }
    const ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbFailed;
    defer c.xkb_context_unref(ctx);
    const keymap = keymapFor(ctx, d) orelse blk: {
        log.err("cannot compile the keyboard layout; using the default one", .{});
        break :blk c.xkb_keymap_new_from_names(ctx, null, c.XKB_KEYMAP_COMPILE_NO_FLAGS) orelse return error.XkbFailed;
    };
    defer c.xkb_keymap_unref(keymap);
    _ = c.wlr_keyboard_set_keymap(kb, keymap);
    const rate: i32 = if (d.boolean("KeyRepeat")) std.math.clamp(d.int("KeyRepeatRate"), 1, 100) else 0;
    c.wlr_keyboard_set_repeat_info(kb, rate, std.math.clamp(d.int("KeyRepeatDelay"), 100, 2000));
}

/// A pointer device, kept to apply changed options to.
pub const Pointer = struct {
    dev: *c.struct_wlr_input_device,
    list: *std.ArrayList(*Pointer),
    destroy: c.struct_wl_listener = .{},

    /// Configures a new pointer and keeps it in `list` until it goes.
    pub fn add(list: *std.ArrayList(*Pointer), dev: *c.struct_wlr_input_device, d: *const config.Defaults) void {
        configurePointer(dev, d);
        list.ensureUnusedCapacity(gpa, 1) catch return;
        const p = gpa.create(Pointer) catch return;
        p.* = .{ .dev = dev, .list = list };
        wl.connect(&dev.events.destroy, Pointer, "destroy", p, onDestroy);
        list.appendAssumeCapacity(p);
    }

    fn onDestroy(p: *Pointer, _: ?*anyopaque) void {
        wl.disconnect(&p.destroy);
        for (p.list.items, 0..) |x, i| if (x == p) {
            _ = p.list.swapRemove(i);
            break;
        };
        gpa.destroy(p);
    }

    pub fn removeAll(list: *std.ArrayList(*Pointer)) void {
        for (list.items) |p| {
            wl.disconnect(&p.destroy);
            gpa.destroy(p);
        }
        list.deinit(gpa);
    }
};

/// A speed option, -100 to 100, as libinput's -1 to 1.
fn speed(v: i32) f64 {
    return @as(f64, @floatFromInt(std.math.clamp(v, -100, 100))) / 100;
}

fn onOff(on: bool) c_uint {
    return if (on) 1 else 0;
}

/// Applies the options to a libinput pointer: a touchpad (a device that
/// taps) gets the Touchpad options, anything else the Mouse ones.
pub fn configurePointer(dev: *c.struct_wlr_input_device, d: *const config.Defaults) void {
    if (!c.wlr_input_device_is_libinput(dev)) return;
    const li = c.wlr_libinput_get_device_handle(dev) orelse return;
    const touchpad = c.libinput_device_config_tap_get_finger_count(li) > 0;

    if (c.libinput_device_config_left_handed_is_available(li) != 0)
        _ = c.libinput_device_config_left_handed_set(li, @intFromBool(d.boolean("LeftHanded")));
    if (c.libinput_device_config_accel_is_available(li) != 0)
        _ = c.libinput_device_config_accel_set_speed(li, speed(if (touchpad) d.int("TouchpadSpeed") else d.int("MouseSpeed")));
    if (c.libinput_device_config_scroll_has_natural_scroll(li) != 0)
        _ = c.libinput_device_config_scroll_set_natural_scroll_enabled(li, @intFromBool(if (touchpad) d.boolean("TouchpadNaturalScroll") else d.boolean("MouseNaturalScroll")));

    const flat = (if (touchpad) d.enumeration("TouchpadAcceleration", u8) else d.enumeration("MouseAcceleration", u8)) == 1;
    const profile: c_uint = if (flat) c.LIBINPUT_CONFIG_ACCEL_PROFILE_FLAT else c.LIBINPUT_CONFIG_ACCEL_PROFILE_ADAPTIVE;
    if (c.libinput_device_config_accel_get_profiles(li) & profile != 0)
        _ = c.libinput_device_config_accel_set_profile(li, profile);
    if (c.libinput_device_config_middle_emulation_is_available(li) != 0)
        _ = c.libinput_device_config_middle_emulation_set_enabled(li, onOff(if (touchpad) d.boolean("TouchpadMiddleEmulation") else d.boolean("MouseMiddleEmulation")));
    if (!touchpad) return;

    const modes = c.libinput_device_config_send_events_get_modes(li);
    const mode: c_uint = switch (d.enumeration("Touchpad", u8)) {
        1 => c.LIBINPUT_CONFIG_SEND_EVENTS_DISABLED,
        2 => c.LIBINPUT_CONFIG_SEND_EVENTS_DISABLED_ON_EXTERNAL_MOUSE,
        else => c.LIBINPUT_CONFIG_SEND_EVENTS_ENABLED,
    };
    _ = c.libinput_device_config_send_events_set_mode(li, if (mode == 0 or modes & mode != 0) mode else c.LIBINPUT_CONFIG_SEND_EVENTS_ENABLED);

    _ = c.libinput_device_config_tap_set_enabled(li, onOff(d.boolean("TouchpadTapToClick")));
    _ = c.libinput_device_config_tap_set_button_map(li, if (d.enumeration("TouchpadTapButtons", u8) == 1) c.LIBINPUT_CONFIG_TAP_MAP_LMR else c.LIBINPUT_CONFIG_TAP_MAP_LRM);
    _ = c.libinput_device_config_tap_set_drag_enabled(li, onOff(d.boolean("TouchpadTapAndDrag")));
    _ = c.libinput_device_config_tap_set_drag_lock_enabled(li, if (d.boolean("TouchpadDragLock")) c.LIBINPUT_CONFIG_DRAG_LOCK_ENABLED else c.LIBINPUT_CONFIG_DRAG_LOCK_DISABLED);
    if (c.libinput_device_config_dwt_is_available(li) != 0)
        _ = c.libinput_device_config_dwt_set_enabled(li, onOff(d.boolean("TouchpadDisableWhileTyping")));

    const scroll: c_uint = switch (d.enumeration("TouchpadScrollMethod", u8)) {
        1 => c.LIBINPUT_CONFIG_SCROLL_EDGE,
        2 => c.LIBINPUT_CONFIG_SCROLL_NO_SCROLL,
        else => c.LIBINPUT_CONFIG_SCROLL_2FG,
    };
    const scrolls = c.libinput_device_config_scroll_get_methods(li);
    _ = c.libinput_device_config_scroll_set_method(li, if (scroll == 0 or scrolls & scroll != 0) scroll else c.libinput_device_config_scroll_get_default_method(li));

    const click: c_uint = switch (d.enumeration("TouchpadClickMethod", u8)) {
        1 => c.LIBINPUT_CONFIG_CLICK_METHOD_CLICKFINGER,
        2 => c.LIBINPUT_CONFIG_CLICK_METHOD_BUTTON_AREAS,
        else => c.libinput_device_config_click_get_default_method(li),
    };
    if (click == 0 or c.libinput_device_config_click_get_methods(li) & click != 0)
        _ = c.libinput_device_config_click_set_method(li, click);
}

/// How much scrolling from `dev` is scaled: MouseScrollSpeed or
/// TouchpadScrollSpeed, a percentage from 10 to 1000. A scroll with no
/// device (the control socket's wheel) counts as a mouse's.
pub fn scrollFactor(device: ?*c.struct_wlr_input_device, d: *const config.Defaults) f64 {
    const touchpad = if (device) |dev| c.wlr_input_device_is_libinput(dev) and blk: {
        const li = c.wlr_libinput_get_device_handle(dev) orelse break :blk false;
        break :blk c.libinput_device_config_tap_get_finger_count(li) > 0;
    } else false;
    const pct = if (touchpad) d.int("TouchpadScrollSpeed") else d.int("MouseScrollSpeed");
    return @as(f64, @floatFromInt(std.math.clamp(pct, 10, 1000))) / 100;
}

test "layout names split the variants out" {
    const t = std.testing;
    const n = try layoutNames(t.allocator, &.{ "us", "us(dvorak)", " fr ( azerty ) " });
    defer t.allocator.free(n.layout);
    defer t.allocator.free(n.variant);
    try t.expectEqualStrings("us,us,fr", n.layout);
    try t.expectEqualStrings(",dvorak,azerty", n.variant);

    const plain = try layoutNames(t.allocator, &.{ "us", "de", "fr", "gb", "ca" });
    defer t.allocator.free(plain.layout);
    defer t.allocator.free(plain.variant);
    try t.expectEqualStrings("us,de,fr,gb", plain.layout);
    try t.expectEqualStrings("", plain.variant);
}
