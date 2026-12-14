//! Blanking and locking the screen, as GNOME's and KDE's power and lock
//! settings do. After ScreenBlankDelay seconds without input the outputs
//! are turned off (and back on at the next input); with ScreenLock,
//! LockCommand (waystep-lock -f) locks the session ScreenLockDelay seconds
//! after the blanking. Idle inhibitors, such as video players', hold both
//! off. Through logind on the system bus, LockOnSuspend locks the screen
//! before the machine sleeps (with a delay inhibitor, so that sleep waits
//! for the lock), and `loginctl lock-session` locks it too.

const std = @import("std");
const c = @import("c");
const dbus = @import("dbus.zig");
const docks = @import("docks.zig");
const Server = @import("server.zig").Server;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.idle);

/// How long sleep waits for the lock at most, in milliseconds.
const sleep_lock_ms = 3000;
/// How often the lock is checked for while sleep waits.
const sleep_poll_ms = 100;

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
    /// Outputs turned off through wlr-output-power-management.
    powered_off: std.ArrayList(Blanked) = .empty,

    login: ?*dbus.Bus = null,
    session_path: ?[:0]u8 = null,
    /// logind's delay inhibitor for sleep, while LockOnSuspend holds one.
    inhibit_fd: i32 = -1,
    /// Sleep is waiting for the lock: counts the checks left.
    sleep_wait: ?*c.struct_wl_event_source = null,
    sleep_checks: u32 = 0,

    pub fn init(i: *Idle, s: *Server) void {
        i.* = .{ .server = s, .last = nowMs() };
        i.timer = c.wl_event_loop_add_timer(s.loop, onTimer, i);
        i.sleep_wait = c.wl_event_loop_add_timer(s.loop, onSleepWait, i);
        i.initLogin();
        i.applySettings();
    }

    pub fn deinit(i: *Idle) void {
        i.unblankOutputs();
        i.blanked.deinit(gpa);
        for (i.powered_off.items) |b| i.turnOn(b);
        i.powered_off.deinit(gpa);
        if (i.timer) |t| _ = c.wl_event_source_remove(t);
        if (i.sleep_wait) |t| _ = c.wl_event_source_remove(t);
        i.releaseInhibitor();
        if (i.login) |b| b.close();
        if (i.session_path) |p| gpa.free(p);
    }

    fn delay(i: *const Idle, comptime key: []const u8) i64 {
        return @as(i64, @max(i.server.settings.defaults.int(key), 0)) * 1000;
    }

    /// The options changed: starts the blank delay again and takes or
    /// gives back the sleep inhibitor.
    pub fn applySettings(i: *Idle) void {
        if (i.stage == .active) i.arm(i.delay("ScreenBlankDelay"));
        if (i.server.settings.defaults.boolean("LockOnSuspend") and i.lockCommandFound()) i.takeInhibitor() else i.releaseInhibitor();
    }

    fn arm(i: *Idle, ms: i64) void {
        if (i.timer) |t| _ = c.wl_event_source_timer_update(t, @intCast(@min(ms, std.math.maxInt(c_int))));
    }

    /// Input happened: the screen comes back on and the delays start
    /// again.
    pub fn activity(i: *Idle) void {
        i.last = nowMs();
        if (i.stage == .active) return;
        i.stage = .active;
        i.unblankOutputs();
        i.arm(i.delay("ScreenBlankDelay"));
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const i: *Idle = @ptrCast(@alignCast(data));
        const s = i.server;
        const blank = i.delay("ScreenBlankDelay");
        switch (i.stage) {
            .active => {
                if (blank == 0) return 0;
                const left = blank - (nowMs() - i.last);
                if (left > 0) {
                    i.arm(left);
                    return 0;
                }
                // A video player or the like keeps the screen on.
                if (s.protocols.inhibitors > 0) {
                    i.arm(blank);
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

    fn blankOutputs(i: *Idle) void {
        for (i.server.outputs.items) |o| {
            if (!o.wlr_output.enabled) continue;
            i.blanked.ensureUnusedCapacity(gpa, 1) catch return;
            if (turnOff(o.wlr_output)) |b| i.blanked.appendAssumeCapacity(b);
        }
    }

    fn unblankOutputs(i: *Idle) void {
        for (i.blanked.items) |b| i.turnOn(b);
        i.blanked.clearRetainingCapacity();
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
        if (b.mode) |m| c.wlr_output_state_set_mode(&state, m) else c.wlr_output_state_set_custom_mode(&state, b.width, b.height, b.refresh);
        if (!c.wlr_output_commit_state(b.out, &state)) log.err("{s} could not be turned back on", .{std.mem.span(b.out.name)});
        c.wlr_output_schedule_frame(b.out);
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
        i.session_path = i.findSession();
        if (i.session_path) |p| {
            var buf: [512]u8 = undefined;
            const rule = std.fmt.bufPrintSentinel(&buf, "type='signal',sender='org.freedesktop.login1',interface='org.freedesktop.login1.Session',member='Lock',path='{s}'", .{p}, 0) catch return;
            c.dbus_bus_add_match(b.conn, rule.ptr, null);
        }
    }

    /// logind's object for this session: WayStep's own, else
    /// XDG_SESSION_ID's.
    fn findSession(i: *Idle) ?[:0]u8 {
        const b = i.login.?;
        if (i.managerCall("GetSessionByPID", .{ .pid = @intCast(c.getpid()) })) |p| return p;
        const id = i.server.opts.env.get("XDG_SESSION_ID") orelse return null;
        const idz = gpa.dupeSentinel(u8, id, 0) catch return null;
        defer gpa.free(idz);
        _ = b;
        return i.managerCall("GetSession", .{ .id = idz });
    }

    fn managerCall(i: *Idle, method: [:0]const u8, arg: union(enum) { pid: u32, id: [:0]const u8 }) ?[:0]u8 {
        const b = i.login.?;
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", method) orelse return null;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        switch (arg) {
            .pid => |p| dbus.append(&it, c.DBUS_TYPE_UINT32, p),
            .id => |s| dbus.appendString(&it, s),
        }
        const reply = b.call(m, 1000) orelse return null;
        defer c.dbus_message_unref(reply);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r) == 0) return null;
        const p = dbus.string(&r);
        if (p.len == 0) return null;
        return gpa.dupeSentinel(u8, p, 0) catch null;
    }

    fn takeInhibitor(i: *Idle) void {
        if (i.inhibit_fd >= 0) return;
        const b = i.login orelse return;
        const m = c.dbus_message_new_method_call("org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "Inhibit") orelse return;
        defer c.dbus_message_unref(m);
        var it: c.DBusMessageIter = undefined;
        c.dbus_message_iter_init_append(m, &it);
        for ([_][:0]const u8{ "sleep", "WayStep", "Lock the screen before sleeping", "delay" }) |s| dbus.appendString(&it, s);
        const reply = b.call(m, 1000) orelse return log.info("logind gave no sleep inhibitor; the screen may show briefly on resume", .{});
        defer c.dbus_message_unref(reply);
        var r: c.DBusMessageIter = undefined;
        if (c.dbus_message_iter_init(reply, &r) == 0) return;
        i.inhibit_fd = dbus.basic(c_int, &r, c.DBUS_TYPE_UNIX_FD) orelse -1;
    }

    fn releaseInhibitor(i: *Idle) void {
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
