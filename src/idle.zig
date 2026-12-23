//! Blanking and locking the screen, as GNOME's and KDE's power and lock
//! settings do. After ScreenBlankDelay seconds without input the outputs
//! are turned off (and back on at the next input); with ScreenLock,
//! LockCommand (waystep-lock -f) locks the session ScreenLockDelay seconds
//! after the blanking. Idle inhibitors, such as video players', hold both
//! off. Through logind on the system bus, LockOnSuspend locks the screen
//! before the machine sleeps (with a delay inhibitor, so that sleep waits
//! for the lock), and `loginctl lock-session` locks it too.
//!
//! As GNOME and KDE do, it also suspends the computer after
//! SuspendOnBatteryDelay or SuspendOnACDelay seconds without input,
//! whichever UPower says applies, and takes the power button and the lid
//! from logind (with a block inhibitor) to do PowerButtonAction and
//! LidCloseAction. Closing the lid does nothing while logind says the
//! laptop is docked, with an external display connected. Nested or
//! headless, WayStep does neither.
//!
//! With ScreenDim, the backlight dims to 30% of its brightness 20 seconds
//! before the screen blanks (sooner for a short blank delay), and comes
//! back at the next input. As the battery runs down, from UPower's
//! DisplayDevice, it warns at LowBatteryLevel percent and at
//! CriticalBatteryLevel, where it does CriticalBatteryAction a minute
//! later unless the charger is plugged in; with PowerSaverOnLowBattery,
//! power-profiles-daemon holds Power Saver until then. Nested or headless,
//! WayStep does none of these either. The keyboard's backlight, which
//! goes off with idleness too, is kbdlight.zig's.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const wl = @import("wl.zig");
const config = @import("wstk").defaults;
const docks = @import("docks.zig");
const brightness = @import("tools/brightness.zig");
const session_mod = @import("session.zig");
const KbdLight = @import("kbdlight.zig").KbdLight;
const Server = @import("server.zig").Server;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.idle);

/// How long sleep waits for the lock at most, in milliseconds.
const sleep_lock_ms = 3000;
/// How often the lock is checked for while sleep waits.
const sleep_poll_ms = 100;
/// How long before blanking the screen dims, at most half the blank delay.
const dim_lead_ms = 20_000;
/// The dimmed backlight, in percent of its brightness before.
const dim_percent = 30;
/// How long the critical battery warning shows before its action.
const critical_wait_ms = 60_000;
const backlight_dir = "/sys/class/backlight";
/// The stack tag of the battery's notifications, so each replaces the last.
const battery_tag = "waystep-battery";

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

/// An output turned off by blanking, with the mode to turn it back on in.
const Blanked = struct {
    out: *c.struct_wlr_output,
    mode: ?*c.struct_wlr_output_mode,
    width: i32,
    height: i32,
    refresh: i32,
};

pub const Idle = struct {
    server: *Server,
    timer: ?*c.struct_wl_event_source = null,
    /// The last input, in monotonic milliseconds.
    last: i64 = 0,
    stage: enum { active, blanked, lock_pending } = .active,
    blanked: std.ArrayList(Blanked) = .empty,
    /// The backlight ScreenDim dimmed: its name, its brightness before and
    /// the dimmed one.
    dimmed: ?struct { name: [256]u8, len: usize, before: u32, value: u32 } = null,
    /// Outputs turned off through wlr-output-power-management.
    powered_off: std.ArrayList(Blanked) = .empty,

    login: ?*dbus.Bus = null,
    session_path: ?[:0]u8 = null,
    /// Asks logind for session_path: by WayStep's PID, then by
    /// XDG_SESSION_ID (`session_by_id`).
    session_call: dbus.Bus.Call = .{ .done = onSession },
    session_by_id: bool = false,
    /// logind's delay inhibitor for sleep, while LockOnSuspend holds one.
    inhibit_fd: i32 = -1,
    /// Asks logind for the inhibitor.
    inhibit_call: dbus.Bus.Call = .{ .done = onInhibit },
    /// Sleep is waiting for the lock: counts the checks left.
    sleep_wait: ?*c.struct_wl_event_source = null,
    sleep_checks: u32 = 0,

    /// Suspends after SuspendOnBatteryDelay or SuspendOnACDelay.
    suspend_timer: ?*c.struct_wl_event_source = null,
    /// UPower's OnBattery.
    on_battery: bool = false,
    on_battery_call: dbus.Bus.Call = .{ .done = onOnBattery },
    /// Reads the whole DisplayDevice.
    battery_call: dbus.Bus.Call = .{ .done = onDisplayDevice },
    /// logind's block inhibitor for the power button and lid: while it is
    /// held, WayStep does their actions instead of logind.
    keys_fd: i32 = -1,
    keys_call: dbus.Bus.Call = .{ .done = onKeys },
    /// The power key is down, so its release is not passed on either.
    power_key: ?u32 = null,
    switches: std.ArrayList(*Switch) = .empty,

    /// UPower's DisplayDevice: the battery, or the batteries together.
    battery: struct { present: bool = false, percentage: f64 = 100, time_to_empty: i64 = 0 } = .{},
    /// The lowest level warned of since the charger was last plugged in.
    battery_level: BatteryLevel = .ok,
    /// Does CriticalBatteryAction after the critical warning.
    critical_timer: ?*c.struct_wl_event_source = null,
    /// Power Saver was asked for since the charger was last plugged in,
    /// and power-profiles-daemon's cookie for it when it holds it.
    saver_asked: bool = false,
    saver_hold: ?u32 = null,
    kbd: KbdLight = undefined,

    const BatteryLevel = enum { ok, low, critical };

    pub fn init(i: *Idle, s: *Server) void {
        i.* = .{ .server = s, .last = nowMs() };
        i.timer = c.wl_event_loop_add_timer(s.loop, onTimer, i);
        i.sleep_wait = c.wl_event_loop_add_timer(s.loop, onSleepWait, i);
        i.suspend_timer = c.wl_event_loop_add_timer(s.loop, onSuspendTimer, i);
        i.critical_timer = c.wl_event_loop_add_timer(s.loop, onCriticalTimer, i);
        i.initLogin();
        i.takeKeys();
        i.kbd.init(i);
        i.applySettings();
    }

    pub fn deinit(i: *Idle) void {
        i.kbd.deinit();
        i.undim();
        i.releasePowerSaver();
        i.unblankOutputs();
        i.blanked.deinit(gpa);
        for (i.powered_off.items) |b| i.turnOn(b);
        i.powered_off.deinit(gpa);
        // The outputs are destroyed after this, and tell outputDestroyed.
        i.blanked = .empty;
        i.powered_off = .empty;
        for (i.switches.items) |sw| sw.destroy();
        i.switches.deinit(gpa);
        if (i.timer) |t| _ = c.wl_event_source_remove(t);
        if (i.sleep_wait) |t| _ = c.wl_event_source_remove(t);
        if (i.suspend_timer) |t| _ = c.wl_event_source_remove(t);
        if (i.critical_timer) |t| _ = c.wl_event_source_remove(t);
        if (i.keys_fd >= 0) _ = c.close(i.keys_fd);
        i.releaseInhibitor();
        for ([_]*dbus.Bus.Call{ &i.session_call, &i.on_battery_call, &i.battery_call, &i.keys_call }) |cl| cl.cancel();
        if (i.login) |b| b.close();
        if (i.session_path) |p| gpa.free(p);
    }

    fn delay(i: *const Idle, comptime key: []const u8) i64 {
        return @as(i64, @max(i.server.settings.defaults.int(key), 0)) * 1000;
    }

    /// The options changed: starts the blank delay again and takes or
    /// gives back the sleep inhibitor.
    pub fn applySettings(i: *Idle) void {
        if (i.stage == .active) i.armIdle();
        if (!i.server.settings.defaults.boolean("ScreenDim")) i.undim();
        if (i.server.settings.defaults.boolean("LockOnSuspend") and i.lockCommandFound()) i.takeInhibitor() else i.releaseInhibitor();
        i.armSuspend();
        i.checkBattery();
        i.kbd.apply();
    }

    /// Waits from now for the screen to dim, or else to blank.
    fn armIdle(i: *Idle) void {
        const blank = i.delay("ScreenBlankDelay");
        i.arm(i.dimAt(blank) orelse blank);
    }

    fn arm(i: *Idle, ms: i64) void {
        if (i.timer) |t| _ = c.wl_event_source_timer_update(t, @intCast(@min(ms, std.math.maxInt(c_int))));
    }

    /// Input happened: the screen comes back on and the delays start
    /// again.
    pub fn activity(i: *Idle) void {
        i.last = nowMs();
        i.kbd.activity();
        if (i.dimmed != null) i.undim();
        if (i.stage == .active) return;
        i.stage = .active;
        i.unblankOutputs();
        i.armIdle();
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const i: *Idle = @ptrCast(@alignCast(data));
        const s = i.server;
        const blank = i.delay("ScreenBlankDelay");
        switch (i.stage) {
            .active => {
                if (blank == 0) return 0;
                const idle_ms = nowMs() - i.last;
                if (i.dimAt(blank)) |at| if (i.dimmed == null) {
                    if (idle_ms < at) {
                        i.arm(at - idle_ms);
                        return 0;
                    }
                    if (s.protocols.inhibitors == 0) i.dim();
                };
                const left = blank - idle_ms;
                if (left > 0) {
                    i.arm(left);
                    return 0;
                }
                // A video player or the like keeps the screen on.
                if (s.protocols.inhibitors > 0) {
                    i.undim();
                    i.armIdle();
                    return 0;
                }
                const lock = s.settings.defaults.boolean("ScreenLock");
                const lock_delay = i.delay("ScreenLockDelay");
                if (lock and lock_delay == 0) i.lockNow();
                i.blankOutputs();
                if (lock and lock_delay > 0 and !s.protocols.locked) {
                    i.stage = .lock_pending;
                    i.arm(lock_delay);
                } else i.stage = .blanked;
            },
            .lock_pending => {
                i.lockNow();
                i.stage = .blanked;
            },
            .blanked => {},
        }
        return 0;
    }

    // ---- dimming ----

    /// When the screen dims, in milliseconds without input, or null when
    /// it does not.
    fn dimAt(i: *const Idle, blank: i64) ?i64 {
        if (i.server.session == null or !i.server.settings.defaults.boolean("ScreenDim")) return null;
        return blank - @min(dim_lead_ms, @divTrunc(blank, 2));
    }

    /// Dims the backlight, as the brightness keys change it, to
    /// dim_percent of its brightness and no lower than 1%.
    fn dim(i: *Idle) void {
        var name: [256]u8 = undefined;
        const bl = brightness.find(i.server.opts.io, backlight_dir, &name) orelse return;
        const value = dimmedValue(bl.brightness, bl.max);
        if (value >= bl.brightness or !i.setBrightness("backlight", bl.name, value)) return;
        i.dimmed = .{ .name = name, .len = bl.name.len, .before = bl.brightness, .value = value };
    }

    /// Puts back the brightness from before dimming, unless it changed
    /// since, as with the brightness keys.
    fn undim(i: *Idle) void {
        const d = i.dimmed orelse return;
        i.dimmed = null;
        var name: [256]u8 = undefined;
        const bl = brightness.find(i.server.opts.io, backlight_dir, &name) orelse return;
        if (!std.mem.eql(u8, bl.name, d.name[0..d.len]) or bl.brightness != d.value) return;
        _ = i.setBrightness("backlight", bl.name, d.before);
    }

    /// Asks logind to set a backlight or LED (`subsystem` "backlight" or
    /// "leds"), without waiting: the user may not write it.
    pub fn setBrightness(i: *Idle, subsystem: [:0]const u8, name: []const u8, value: u32) bool {
        const b = i.login orelse return false;
        const session = i.session_path orelse return false;
        var buf: [257]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{name}, 0) catch return false;
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", session.ptr, "org.freedesktop.login1.Session", "SetBrightness") orelse return false;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.appendString(&it, subsystem);
        dbus.appendString(&it, z);
        dbus.append(&it, c.DBUS_TYPE_UINT32, value);
        b.send(m);
        return true;
    }

    fn blankOutputs(i: *Idle) void {
        for (i.server.outputs.items) |o| {
            if (!o.wlr_output.enabled) continue;
            i.blanked.ensureUnusedCapacity(gpa, 1) catch return;
            if (turnOff(o.wlr_output)) |b| i.blanked.appendAssumeCapacity(b);
        }
        i.kbd.setBlanked(true);
    }

    fn unblankOutputs(i: *Idle) void {
        for (i.blanked.items) |b| i.turnOn(b);
        i.blanked.clearRetainingCapacity();
        i.kbd.setBlanked(false);
    }

    /// wlr-output-power-management: an output a program turns off stays
    /// off, through input and blanking, until a program turns it on.
    pub fn setPower(i: *Idle, out: *c.struct_wlr_output, on: bool) void {
        const off = take(&i.powered_off, out) orelse take(&i.blanked, out);
        if (on) {
            if (off) |b| i.turnOn(b);
            return;
        }
        // Off already, by blanking or a program, or turned off now.
        const b = off orelse (if (out.enabled) turnOff(out) else null) orelse return;
        i.powered_off.append(gpa, b) catch i.turnOn(b);
    }

    /// An unplugged output is not turned back on: its entry, and the mode
    /// it points to, go with it, so an output created later at the same
    /// address is not given them.
    pub fn outputDestroyed(i: *Idle, out: *c.struct_wlr_output) void {
        _ = take(&i.blanked, out);
        _ = take(&i.powered_off, out);
    }

    /// Removes `out`'s entry from `list` and returns it.
    fn take(list: *std.ArrayList(Blanked), out: *c.struct_wlr_output) ?Blanked {
        for (list.items, 0..) |b, n| if (b.out == out) return list.swapRemove(n);
        return null;
    }

    fn turnOff(out: *c.struct_wlr_output) ?Blanked {
        const saved: Blanked = .{ .out = out, .mode = out.current_mode, .width = out.width, .height = out.height, .refresh = out.refresh };
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        c.wlr_output_state_set_enabled(&state, false);
        if (!c.wlr_output_commit_state(out, &state)) {
            log.err("{s} could not be turned off", .{std.mem.span(out.name)});
            return null;
        }
        return saved;
    }

    fn turnOn(i: *Idle, b: Blanked) void {
        // It may have been unplugged, or turned on by output management.
        const there = for (i.server.outputs.items) |o| {
            if (o.wlr_output == b.out) break true;
        } else false;
        if (!there or b.out.enabled) return;
        var state: c.struct_wlr_output_state = undefined;
        c.wlr_output_state_init(&state);
        defer c.wlr_output_state_finish(&state);
        c.wlr_output_state_set_enabled(&state, true);
        Server.setRenderFormat(b.out, &state);
        if (b.mode) |m| c.wlr_output_state_set_mode(&state, m) else c.wlr_output_state_set_custom_mode(&state, b.width, b.height, b.refresh);
        if (!c.wlr_output_commit_state(b.out, &state)) log.err("{s} could not be turned back on", .{std.mem.span(b.out.name)});
        c.wlr_output_schedule_frame(b.out);
    }

    // ---- suspending after idleness ----

    /// 0 when WayStep runs nested or headless: the computer is not its own.
    fn suspendDelay(i: *const Idle) i64 {
        if (i.server.session == null) return 0;
        return if (i.on_battery) i.delay("SuspendOnBatteryDelay") else i.delay("SuspendOnACDelay");
    }

    /// Starts the suspend delay from the last input, or stops it for 0.
    /// Past it, as while a program holds the computer awake, it waits
    /// the whole delay again.
    fn armSuspend(i: *Idle) void {
        const t = i.suspend_timer orelse return;
        const d = i.suspendDelay();
        const rest = d - (nowMs() - i.last);
        const left = if (d == 0) 0 else if (rest > 0) rest else d;
        _ = c.wl_event_source_timer_update(t, @intCast(@min(left, std.math.maxInt(c_int))));
    }

    /// Input since it was armed moves the time on, as the blank delay's
    /// does; else the computer suspends unless a program holds it awake.
    fn onSuspendTimer(data: ?*anyopaque) callconv(.c) c_int {
        const i: *Idle = @ptrCast(@alignCast(data));
        const d = i.suspendDelay();
        if (d == 0) return 0;
        if (d - (nowMs() - i.last) <= 0 and i.server.protocols.inhibitors == 0) {
            log.info("suspending after {d} seconds without input", .{@divTrunc(d, 1000)});
            i.loginAction("Suspend");
            // Waking counts as input; until then, not again at once.
            i.last = nowMs();
        }
        i.armSuspend();
        return 0;
    }

    // ---- the power button and the lid ----

    /// Takes the power button and lid from logind, so that their actions
    /// are WayStep's settings once it answers. Without the inhibitor
    /// logind keeps them.
    fn takeKeys(i: *Idle) void {
        // Nested or headless, they are the outer session's.
        if (i.server.session == null) return;
        const b = i.login orelse return;
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "Inhibit") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        for ([_][:0]const u8{ "handle-power-key:handle-lid-switch", "WayStep", "WayStep handles the power button and lid", "block" }) |s| dbus.appendString(&it, s);
        _ = i.keys_call.start(b, m, 1000);
    }

    fn onKeys(cl: *dbus.Bus.Call, reply: ?*c.DBusMessage) void {
        const i: *Idle = @fieldParentPtr("keys_call", cl);
        const msg = reply orelse return log.info("logind keeps the power button and lid", .{});
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(msg, &r) == 0) return;
        i.keys_fd = dbus.basic(c_int, &r, c.DBUS_TYPE_UNIX_FD) orelse -1;
    }

    /// The power key does PowerButtonAction, also while the screen is
    /// locked. Returns whether the key was it, or the release of it.
    pub fn handleKey(i: *Idle, kb: *c.struct_wlr_keyboard, keycode: u32, pressed: bool) bool {
        if (i.keys_fd < 0) return false;
        if (!pressed) {
            if (i.power_key != keycode) return false;
            i.power_key = null;
            return true;
        }
        if (c.xkb_state_key_get_one_sym(kb.xkb_state, keycode + 8) != c.XKB_KEY_XF86PowerOff) return false;
        i.power_key = keycode;
        i.doAction(i.server.settings.defaults.enumeration("PowerButtonAction", config.PowerAction));
        return true;
    }

    fn doAction(i: *Idle, a: config.PowerAction) void {
        switch (a) {
            .@"suspend" => i.loginAction("Suspend"),
            .hibernate => i.loginAction("Hibernate"),
            .power_off => i.loginAction("PowerOff"),
            .lock => i.lockNow(),
            else => {},
        }
    }

    /// Asks logind to suspend, hibernate or power off, without waiting:
    /// sleep comes back through PrepareForSleep.
    fn loginAction(i: *Idle, method: [:0]const u8) void {
        const b = i.login orelse return log.err("cannot {s}: no system bus", .{method});
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", method) orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        // Interactive: polkit may ask.
        dbus.append(&it, c.DBUS_TYPE_BOOLEAN, @as(c.dbus_bool_t, 1));
        b.send(m);
    }

    /// logind's Docked: an external display is connected.
    fn docked(i: *Idle) bool {
        const b = i.login orelse return false;
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.DBus.Properties", "Get") orelse return false;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.appendString(&it, "org.freedesktop.login1.Manager");
        dbus.appendString(&it, "Docked");
        const reply = b.call(m, 500) orelse return false;
        defer c.dbus_message_unref(reply);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r) == 0) return false;
        var v: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_get_arg_type(&r) != c.DBUS_TYPE_VARIANT) return false;
        c.dbus_message_iter_recurse(&r, &v);
        return (dbus.basic(u32, &v, c.DBUS_TYPE_BOOLEAN) orelse 0) != 0;
    }

    /// A switch input device: closing a lid does LidCloseAction.
    pub fn addSwitch(i: *Idle, dev: *c.struct_wlr_input_device) void {
        i.switches.ensureUnusedCapacity(gpa, 1) catch return;
        const sw = gpa.create(Switch) catch return;
        sw.* = .{ .idle = i };
        const w = c.wlr_switch_from_input_device(dev);
        wl.connect(&w.*.events.toggle, Switch, "toggle", sw, Switch.onToggle);
        wl.connect(&dev.events.destroy, Switch, "destroy_l", sw, Switch.onDestroy);
        i.switches.appendAssumeCapacity(sw);
    }

    fn lidClosed(i: *Idle) void {
        if (i.keys_fd < 0) return;
        if (i.docked()) return log.info("the lid closed while docked", .{});
        i.doAction(i.server.settings.defaults.enumeration("LidCloseAction", config.PowerAction));
    }

    /// The lid is closed and the built-in panel came back on as the only
    /// display left, as when the external one is unplugged: logind may
    /// still count that one, so its Docked is not asked.
    pub fn lidClosedAlone(i: *Idle) void {
        if (i.keys_fd < 0) return;
        i.doAction(i.server.settings.defaults.enumeration("LidCloseAction", config.PowerAction));
    }

    const Switch = struct {
        idle: *Idle,
        toggle: c.struct_wl_listener = .{},
        destroy_l: c.struct_wl_listener = .{},

        fn onToggle(sw: *Switch, data: ?*anyopaque) void {
            const ev: *c.struct_wlr_switch_toggle_event = @ptrCast(@alignCast(data));
            if (ev.switch_type != c.WLR_SWITCH_TYPE_LID) return;
            // libinput reports a lid closed at startup this way too.
            const closed = ev.switch_state == c.WLR_SWITCH_STATE_ON;
            sw.idle.server.setLid(closed);
            if (closed) sw.idle.lidClosed() else sw.idle.server.protocols.activity();
        }

        fn onDestroy(sw: *Switch, _: ?*anyopaque) void {
            const list = &sw.idle.switches;
            for (list.items, 0..) |x, n| if (x == sw) {
                _ = list.swapRemove(n);
                break;
            };
            sw.destroy();
        }

        fn destroy(sw: *Switch) void {
            wl.disconnect(&sw.toggle);
            wl.disconnect(&sw.destroy_l);
            gpa.destroy(sw);
        }
    };

    // ---- UPower ----

    /// Asks UPower for OnBattery, which stays false until it answers.
    fn askOnBattery(i: *Idle) void {
        const b = i.login orelse return;
        const m = c.dbus_message_new_method_call("org.freedesktop.UPower", "/org/freedesktop/UPower", "org.freedesktop.DBus.Properties", "Get") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.appendString(&it, "org.freedesktop.UPower");
        dbus.appendString(&it, "OnBattery");
        _ = i.on_battery_call.start(b, m, 1000);
    }

    fn onOnBattery(cl: *dbus.Bus.Call, reply: ?*c.DBusMessage) void {
        const i: *Idle = @fieldParentPtr("on_battery_call", cl);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply orelse return, &r) == 0 or c.dbus_message_iter_get_arg_type(&r) != c.DBUS_TYPE_VARIANT) return;
        var v: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&r, &v);
        i.on_battery = (dbus.basic(u32, &v, c.DBUS_TYPE_BOOLEAN) orelse return) != 0;
        i.armSuspend();
        i.checkBattery();
    }

    /// UPower's properties changed: OnBattery, perhaps.
    fn upowerChanged(i: *Idle, m: *c.DBusMessage) void {
        var it: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(m, &it) == 0 or !std.mem.eql(u8, dbus.string(&it), "org.freedesktop.UPower")) return;
        _ = c.dbus_message_iter_next(&it);
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &e);
            if (!std.mem.eql(u8, dbus.string(&e), "OnBattery")) continue;
            _ = c.dbus_message_iter_next(&e);
            if (c.dbus_message_iter_get_arg_type(&e) != c.DBUS_TYPE_VARIANT) continue;
            var v: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&e, &v);
            i.on_battery = (dbus.basic(u32, &v, c.DBUS_TYPE_BOOLEAN) orelse continue) != 0;
            i.armSuspend();
            i.checkBattery();
        }
    }

    // ---- the battery running down ----

    /// Reads the DisplayDevice's properties that changed, or all of them,
    /// from an a{sv}.
    fn readBattery(i: *Idle, it_: c.DBusMessageIter) void {
        var it = it_;
        if (c.dbus_message_iter_get_arg_type(&it) != c.DBUS_TYPE_ARRAY) return;
        var arr: c.DBusMessageIter = undefined;
        c.dbus_message_iter_recurse(&it, &arr);
        while (c.dbus_message_iter_get_arg_type(&arr) == c.DBUS_TYPE_DICT_ENTRY) : (_ = c.dbus_message_iter_next(&arr)) {
            var e: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&arr, &e);
            const key = dbus.string(&e);
            _ = c.dbus_message_iter_next(&e);
            if (c.dbus_message_iter_get_arg_type(&e) != c.DBUS_TYPE_VARIANT) continue;
            var v: c.DBusMessageIter = undefined;
            c.dbus_message_iter_recurse(&e, &v);
            const b = &i.battery;
            if (std.mem.eql(u8, key, "IsPresent")) {
                b.present = (dbus.basic(u32, &v, c.DBUS_TYPE_BOOLEAN) orelse continue) != 0;
            } else if (std.mem.eql(u8, key, "Percentage")) {
                b.percentage = dbus.basic(f64, &v, c.DBUS_TYPE_DOUBLE) orelse continue;
            } else if (std.mem.eql(u8, key, "TimeToEmpty")) {
                b.time_to_empty = dbus.basic(i64, &v, c.DBUS_TYPE_INT64) orelse continue;
            }
        }
    }

    /// Asks UPower for the whole DisplayDevice.
    fn askBattery(i: *Idle) void {
        const b = i.login orelse return;
        const m = c.dbus_message_new_method_call("org.freedesktop.UPower", "/org/freedesktop/UPower/devices/DisplayDevice", "org.freedesktop.DBus.Properties", "GetAll") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.appendString(&it, "org.freedesktop.UPower.Device");
        _ = i.battery_call.start(b, m, 1000);
    }

    fn onDisplayDevice(cl: *dbus.Bus.Call, reply: ?*c.DBusMessage) void {
        const i: *Idle = @fieldParentPtr("battery_call", cl);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply orelse return, &r) == 0) return;
        i.readBattery(r);
        i.checkBattery();
    }

    /// The battery changed, or the charger, or the settings: warns of a
    /// level it has newly fallen to, and holds Power Saver while it is
    /// low.
    fn checkBattery(i: *Idle) void {
        const d = &i.server.settings.defaults;
        const level: BatteryLevel = if (i.server.session == null or !i.battery.present or !i.on_battery)
            .ok
        else
            batteryLevel(i.battery.percentage, d.int("LowBatteryLevel"), d.int("CriticalBatteryLevel"));
        if (level != .ok and d.boolean("PowerSaverOnLowBattery")) i.holdPowerSaver() else i.releasePowerSaver();
        const was = i.battery_level;
        i.battery_level = level;
        if (@backingInt(level) <= @backingInt(was)) {
            if (level == was) return;
            // Charging, or a lower level set: the warnings start again.
            if (i.critical_timer) |t| _ = c.wl_event_source_timer_update(t, 0);
            if (level == .ok) i.server.notifications.withdraw(battery_tag);
            return;
        }
        var body_buf: [256]u8 = undefined;
        const body = batteryBody(&body_buf, level, i.battery.percentage, i.battery.time_to_empty, i.saver_hold != null, d.enumeration("CriticalBatteryAction", config.PowerAction));
        // WayStep's own icons, in its Icons directory.
        var icon_buf: [std.fs.max_path_bytes]u8 = undefined;
        const icon = std.fmt.bufPrintSentinel(&icon_buf, "{s}/Icons/waystep-battery-{s}.png", .{ session_mod.pkgdatadir(i.server.opts.env), if (level == .critical) "caution" else "low" }, 0) catch "";
        if (level == .critical) {
            i.server.notifications.post(battery_tag, icon, "Battery Critically Low", body, true);
            if (i.critical_timer) |t| _ = c.wl_event_source_timer_update(t, critical_wait_ms);
        } else i.server.notifications.post(battery_tag, icon, "Battery Low", body, false);
        log.info("battery at {d:.0}%", .{i.battery.percentage});
    }

    /// A minute after the critical warning, still on battery.
    fn onCriticalTimer(data: ?*anyopaque) callconv(.c) c_int {
        const i: *Idle = @ptrCast(@alignCast(data));
        if (i.battery_level != .critical) return 0;
        const a = i.server.settings.defaults.enumeration("CriticalBatteryAction", config.PowerAction);
        log.info("battery critically low: {t}", .{a});
        i.doAction(a);
        return 0;
    }

    /// Asks power-profiles-daemon to hold Power Saver. It lets go itself
    /// when the user chooses another mode, and when WayStep exits.
    fn holdPowerSaver(i: *Idle) void {
        if (i.saver_asked) return;
        i.saver_asked = true;
        const b = i.login orelse return;
        const m = c.dbus_message_new_method_call("org.freedesktop.UPower.PowerProfiles", "/org/freedesktop/UPower/PowerProfiles", "org.freedesktop.UPower.PowerProfiles", "HoldProfile") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        for ([_][:0]const u8{ "power-saver", "The battery is low", "WayStep" }) |s| dbus.appendString(&it, s);
        // Without power-profiles-daemon there is no answer to wait for.
        const reply = b.call(m, 500) orelse return;
        defer c.dbus_message_unref(reply);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r) != 0) i.saver_hold = dbus.basic(u32, &r, c.DBUS_TYPE_UINT32);
    }

    /// Lets go of Power Saver, which puts back the mode from before.
    fn releasePowerSaver(i: *Idle) void {
        i.saver_asked = false;
        const cookie = i.saver_hold orelse return;
        i.saver_hold = null;
        const b = i.login orelse return;
        const m = c.dbus_message_new_method_call("org.freedesktop.UPower.PowerProfiles", "/org/freedesktop/UPower/PowerProfiles", "org.freedesktop.UPower.PowerProfiles", "ReleaseProfile") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        dbus.append(&it, c.DBUS_TYPE_UINT32, cookie);
        b.send(m);
    }

    // ---- locking ----

    fn lockCommand(i: *const Idle) []const u8 {
        const v = i.server.settings.defaults.get("LockCommand").proplist orelse return "";
        return std.mem.trim(u8, v.getString() orelse "", " \t");
    }

    /// Whether the lock command's program is there to run.
    fn lockCommandFound(i: *const Idle) bool {
        const cmd = i.lockCommand();
        const prog = cmd[0 .. std.mem.indexOfAny(u8, cmd, " \t") orelse cmd.len];
        if (prog.len == 0) return false;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.mem.indexOfScalar(u8, prog, '/') != null) {
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{prog}, 0) catch return false;
            return c.access(z.ptr, c.X_OK) == 0;
        }
        var it = std.mem.tokenizeScalar(u8, i.server.opts.env.get("PATH") orelse "/usr/bin:/bin", ':');
        while (it.next()) |dir| {
            const z = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, prog }, 0) catch continue;
            if (c.access(z.ptr, c.X_OK) == 0) return true;
        }
        return false;
    }

    /// Runs LockCommand unless the session is locked already.
    pub fn lockNow(i: *Idle) void {
        if (i.server.protocols.locked) return;
        const cmd = i.lockCommand();
        if (!i.lockCommandFound()) return log.warn("cannot lock the screen: \"{s}\" is not installed", .{cmd});
        if (docks.execCommand(cmd, null) == 0) log.err("cannot run \"{s}\"", .{cmd});
    }

    // ---- logind ----

    fn initLogin(i: *Idle) void {
        const b = dbus.Bus.open(i.server.loop, c.DBUS_BUS_SYSTEM) orelse return;
        i.login = b;
        _ = c.dbus_connection_add_filter(b.conn, onSignal, i, null);
        c.dbus_bus_add_match(b.conn, "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Manager',member='PrepareForSleep'", null);
        c.dbus_bus_add_match(b.conn, "type='signal',sender='org.freedesktop.UPower',path='/org/freedesktop/UPower',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'", null);
        c.dbus_bus_add_match(b.conn, "type='signal',sender='org.freedesktop.UPower',path='/org/freedesktop/UPower/devices/DisplayDevice',interface='org.freedesktop.DBus.Properties',member='PropertiesChanged'", null);
        // None of them is waited for: a service that does not answer
        // would hold up the start by a second each.
        i.askOnBattery();
        i.askBattery();
        i.askSession(.{ .pid = @intCast(c.getpid()) });
    }

    /// Asks logind for this session's object: WayStep's own, else
    /// XDG_SESSION_ID's.
    fn askSession(i: *Idle, arg: union(enum) { pid: u32, id: [:0]const u8 }) void {
        const b = i.login orelse return;
        const method: [:0]const u8 = if (arg == .pid) "GetSessionByPID" else "GetSession";
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", method) orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        switch (arg) {
            .pid => |p| dbus.append(&it, c.DBUS_TYPE_UINT32, p),
            .id => |s| dbus.appendString(&it, s),
        }
        i.session_by_id = arg == .id;
        _ = i.session_call.start(b, m, 1000);
    }

    fn onSession(cl: *dbus.Bus.Call, reply: ?*c.DBusMessage) void {
        const i: *Idle = @fieldParentPtr("session_call", cl);
        var r: c.DBusMessageIter = undefined;
        const path = if (reply != null and c.dbus_message_iter_init(reply, &r) != 0) dbus.string(&r) else "";
        if (path.len == 0) {
            if (i.session_by_id) return;
            const id = i.server.opts.env.get("XDG_SESSION_ID") orelse return;
            const idz = gpa.dupeSentinel(u8, id, 0) catch return;
            defer gpa.free(idz);
            return i.askSession(.{ .id = idz });
        }
        const p = gpa.dupeSentinel(u8, path, 0) catch return;
        i.session_path = p;
        var buf: [512]u8 = undefined;
        const rule = std.fmt.bufPrintSentinel(&buf, "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Session',member='Lock',path='{s}'", .{p}, 0) catch return;
        c.dbus_bus_add_match(i.login.?.conn, rule.ptr, null);
    }

    /// Asks logind for the sleep inhibitor, without waiting: a logind
    /// that does not answer would stop the compositor at every settings
    /// change.
    fn takeInhibitor(i: *Idle) void {
        if (i.inhibit_fd >= 0 or i.inhibit_call.busy()) return;
        const b = i.login orelse return;
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "Inhibit") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        for ([_][:0]const u8{ "sleep", "WayStep", "Lock the screen before sleeping", "delay" }) |s| dbus.appendString(&it, s);
        _ = i.inhibit_call.start(b, m, 1000);
    }

    fn onInhibit(cl: *dbus.Bus.Call, reply: ?*c.DBusMessage) void {
        const i: *Idle = @fieldParentPtr("inhibit_call", cl);
        const msg = reply orelse return log.info("logind gave no sleep inhibitor; the screen may show briefly on resume", .{});
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(msg, &r) == 0) return;
        i.inhibit_fd = dbus.basic(c_int, &r, c.DBUS_TYPE_UNIX_FD) orelse -1;
    }

    /// Lets go of the sleep inhibitor, or of the request for it.
    fn releaseInhibitor(i: *Idle) void {
        i.inhibit_call.cancel();
        if (i.inhibit_fd >= 0) _ = c.close(i.inhibit_fd);
        i.inhibit_fd = -1;
    }

    fn onSignal(_: ?*c.DBusConnection, msg: ?*c.DBusMessage, data: ?*anyopaque) callconv(.c) c.DBusHandlerResult {
        const i: *Idle = @ptrCast(@alignCast(data));
        const m = msg.?;
        if (c.dbus_message_is_signal(m, "org.freedesktop.login1.Manager", "PrepareForSleep") != 0) {
            var it: c.DBusMessageIter = undefined;
            const start = c.dbus_message_iter_init(m, &it) != 0 and (dbus.basic(u32, &it, c.DBUS_TYPE_BOOLEAN) orelse 0) != 0;
            if (start) i.beforeSleep() else i.afterSleep();
            return c.DBUS_HANDLER_RESULT_HANDLED;
        }
        if (c.dbus_message_is_signal(m, "org.freedesktop.DBus.Properties", "PropertiesChanged") != 0 and
            c.dbus_message_has_path(m, "/org/freedesktop/UPower") != 0)
        {
            i.upowerChanged(m);
            return c.DBUS_HANDLER_RESULT_HANDLED;
        }
        if (c.dbus_message_is_signal(m, "org.freedesktop.DBus.Properties", "PropertiesChanged") != 0 and
            c.dbus_message_has_path(m, "/org/freedesktop/UPower/devices/DisplayDevice") != 0)
        {
            var it: c.DBusMessageIter = undefined;
            if (c.dbus_message_iter_init(m, &it) != 0 and c.dbus_message_iter_next(&it) != 0) i.readBattery(it);
            i.checkBattery();
            return c.DBUS_HANDLER_RESULT_HANDLED;
        }
        if (c.dbus_message_is_signal(m, "org.freedesktop.login1.Session", "Lock") != 0) {
            i.lockNow();
            return c.DBUS_HANDLER_RESULT_HANDLED;
        }
        return c.DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
    }

    /// Locks, then lets sleep go on once the lock shows or the wait is
    /// over.
    fn beforeSleep(i: *Idle) void {
        if (i.inhibit_fd < 0) return;
        i.lockNow();
        i.sleep_checks = sleep_lock_ms / sleep_poll_ms;
        if (i.sleep_wait) |t| _ = c.wl_event_source_timer_update(t, sleep_poll_ms) else i.releaseInhibitor();
    }

    fn onSleepWait(data: ?*anyopaque) callconv(.c) c_int {
        const i: *Idle = @ptrCast(@alignCast(data));
        const p = &i.server.protocols;
        const shown = p.locked and for (p.lock_surfaces.items) |l| {
            if (l.mapped) break true;
        } else false;
        i.sleep_checks -|= 1;
        if (shown or i.sleep_checks == 0) {
            i.releaseInhibitor();
        } else if (i.sleep_wait) |t| _ = c.wl_event_source_timer_update(t, sleep_poll_ms);
        return 0;
    }

    /// Back from sleep: holds the next sleep for the lock again, and the
    /// screen comes on.
    fn afterSleep(i: *Idle) void {
        if (i.sleep_wait) |t| _ = c.wl_event_source_timer_update(t, 0);
        i.activity();
        i.applySettings();
    }
};

/// The backlight ScreenDim dims to: dim_percent of `now`, no lower than
/// 1% of `max` nor 1.
fn dimmedValue(now: u32, max: u32) u32 {
    return @max(@as(u32, @intCast(@as(u64, now) * dim_percent / 100)), max / 100, 1);
}

/// How low the battery is at `percentage`, for the levels set.
fn batteryLevel(percentage: f64, low: i32, critical: i32) Idle.BatteryLevel {
    if (percentage <= @as(f64, @floatFromInt(critical))) return .critical;
    if (percentage <= @as(f64, @floatFromInt(low))) return .low;
    return .ok;
}

/// The battery warning's text: what is left, and what happens next.
fn batteryBody(buf: []u8, level: Idle.BatteryLevel, percentage: f64, time_to_empty: i64, saver: bool, action: config.PowerAction) [:0]const u8 {
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    w.print("{d:.0}% left", .{percentage}) catch {};
    const mins = @divTrunc(time_to_empty, 60);
    if (mins >= 60) {
        w.print(", about {d} h {d} min", .{ @divTrunc(mins, 60), @mod(mins, 60) }) catch {};
    } else if (mins > 0) w.print(", about {d} min", .{mins}) catch {};
    w.writeAll(".") catch {};
    if (level == .critical) {
        const what: ?[]const u8 = switch (action) {
            .@"suspend" => "suspend",
            .hibernate => "hibernate",
            .power_off => "shut down",
            .lock => "lock",
            else => null,
        };
        if (what) |x| {
            w.print(" The computer will {s} in one minute unless you plug in the charger.", .{x}) catch {};
        } else w.writeAll(" Plug in the charger now.") catch {};
    } else if (saver) w.writeAll(" Power Saver is on until you plug in the charger.") catch {};
    buf[w.end] = 0;
    return buf[0..w.end :0];
}

test dimmedValue {
    try std.testing.expectEqual(@as(u32, 150), dimmedValue(500, 1000));
    // No lower than 1% of the backlight's range.
    try std.testing.expectEqual(@as(u32, 10), dimmedValue(20, 1000));
    try std.testing.expectEqual(@as(u32, 1), dimmedValue(2, 15));
}

test batteryLevel {
    try std.testing.expectEqual(Idle.BatteryLevel.ok, batteryLevel(10.4, 10, 5));
    try std.testing.expectEqual(Idle.BatteryLevel.low, batteryLevel(10.0, 10, 5));
    try std.testing.expectEqual(Idle.BatteryLevel.low, batteryLevel(5.2, 10, 5));
    try std.testing.expectEqual(Idle.BatteryLevel.critical, batteryLevel(5.0, 10, 5));
}

test batteryBody {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("9% left, about 1 h 5 min. Power Saver is on until you plug in the charger.", batteryBody(&buf, .low, 9.4, 3930, true, .@"suspend"));
    try std.testing.expectEqualStrings("10% left.", batteryBody(&buf, .low, 10, 0, false, .@"suspend"));
    try std.testing.expectEqualStrings("4% left, about 12 min. The computer will shut down in one minute unless you plug in the charger.", batteryBody(&buf, .critical, 4.2, 750, true, .power_off));
    try std.testing.expectEqualStrings("4% left. Plug in the charger now.", batteryBody(&buf, .critical, 4, 0, false, .nothing));
}
