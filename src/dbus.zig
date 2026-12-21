//! D-Bus on the compositor's event loop: a private libdbus connection
//! whose watches and timeouts are wl_event_loop sources, and whose
//! messages are dispatched as they arrive. The notification server
//! (notify.zig) uses the session bus, the screen lock (idle.zig) logind on
//! the system bus. Errors are not reported in detail: DBusError has bit
//! fields, which Zig cannot declare, so every call passes no error.

const std = @import("std");
const c = @import("c");

const gpa = @import("alloc.zig").gpa;

pub const Bus = struct {
    conn: *c.DBusConnection,
    loop: *c.struct_wl_event_loop,
    idle: ?*c.struct_wl_event_source = null,

    /// Connects to the session or system bus; null when there is none.
    pub fn open(loop: *c.struct_wl_event_loop, which: c.DBusBusType) ?*Bus {
        const conn = c.dbus_bus_get_private(which, null) orelse return null;
        c.dbus_connection_set_exit_on_disconnect(conn, 0);
        const b = gpa.create(Bus) catch {
            c.dbus_connection_close(conn);
            c.dbus_connection_unref(conn);
            return null;
        };
        b.* = .{ .conn = conn, .loop = loop };
        if (c.dbus_connection_set_watch_functions(conn, addWatch, removeWatch, toggleWatch, b, null) == 0 or
            c.dbus_connection_set_timeout_functions(conn, addTimeout, removeTimeout, toggleTimeout, b, null) == 0)
        {
            b.close();
            return null;
        }
        c.dbus_connection_set_dispatch_status_function(conn, onStatus, b, null);
        b.schedule();
        return b;
    }

    pub fn close(b: *Bus) void {
        if (b.idle) |i| _ = c.wl_event_source_remove(i);
        c.dbus_connection_close(b.conn);
        // Takes the watches and timeouts away (removeWatch, removeTimeout).
        _ = c.dbus_connection_set_watch_functions(b.conn, null, null, null, null, null);
        _ = c.dbus_connection_set_timeout_functions(b.conn, null, null, null, null, null);
        c.dbus_connection_unref(b.conn);
        gpa.destroy(b);
    }

    /// Sends `msg` and writes it out; the caller keeps its reference.
    pub fn send(b: *Bus, msg: *c.DBusMessage) void {
        _ = c.dbus_connection_send(b.conn, msg, null);
        c.dbus_connection_flush(b.conn);
    }

    /// A method call's reply, waiting up to `timeout_ms`; null on an
    /// error reply or no answer. The caller unrefs it.
    pub fn call(b: *Bus, msg: *c.DBusMessage, timeout_ms: c_int) ?*c.DBusMessage {
        const reply = c.dbus_connection_send_with_reply_and_block(b.conn, msg, timeout_ms, null) orelse return null;
        if (c.dbus_message_get_type(reply) == c.DBUS_MESSAGE_TYPE_ERROR) {
            c.dbus_message_unref(reply);
            return null;
        }
        return reply;
    }

    /// A method call whose reply comes later, on the event loop: the
    /// owner embeds it and finds itself from `done` with @fieldParentPtr.
    pub const Call = struct {
        /// Gets the reply, or null on an error reply or no answer in
        /// time. The reply lives until `done` returns, which may start
        /// the call again.
        done: *const fn (call: *Call, reply: ?*c.DBusMessage) void,
        pending: ?*c.DBusPendingCall = null,

        pub fn busy(cl: *const Call) bool {
            return cl.pending != null;
        }

        /// Sends `msg`, the caller keeping its reference, unless the call
        /// is busy; false when it could not be sent.
        pub fn start(cl: *Call, b: *Bus, msg: *c.DBusMessage, timeout_ms: c_int) bool {
            if (cl.pending != null) return false;
            var p: ?*c.DBusPendingCall = null;
            if (c.dbus_connection_send_with_reply(b.conn, msg, &p, timeout_ms) == 0) return false;
            // Null when the connection is gone.
            const pc = p orelse return false;
            if (c.dbus_pending_call_set_notify(pc, onReply, cl, null) == 0) {
                c.dbus_pending_call_cancel(pc);
                c.dbus_pending_call_unref(pc);
                return false;
            }
            cl.pending = pc;
            c.dbus_connection_flush(b.conn);
            return true;
        }

        /// Forgets the call: `done` does not run for it.
        pub fn cancel(cl: *Call) void {
            const pc = cl.pending orelse return;
            cl.pending = null;
            c.dbus_pending_call_cancel(pc);
            c.dbus_pending_call_unref(pc);
        }

        fn onReply(pc: ?*c.DBusPendingCall, data: ?*anyopaque) callconv(.c) void {
            const cl: *Call = @ptrCast(@alignCast(data));
            const reply = c.dbus_pending_call_steal_reply(pc);
            c.dbus_pending_call_unref(pc);
            cl.pending = null;
            defer if (reply) |r| c.dbus_message_unref(r);
            const ok = if (reply) |r| (if (c.dbus_message_get_type(r) == c.DBUS_MESSAGE_TYPE_ERROR) null else r) else null;
            cl.done(cl, ok);
        }
    };

    fn dispatch(b: *Bus) void {
        while (c.dbus_connection_dispatch(b.conn) == c.DBUS_DISPATCH_DATA_REMAINS) {}
    }

    /// Dispatches from an idle source: libdbus forbids dispatching from
    /// inside its own callbacks.
    fn schedule(b: *Bus) void {
        if (b.idle == null) b.idle = c.wl_event_loop_add_idle(b.loop, onIdle, b);
    }

    fn onIdle(data: ?*anyopaque) callconv(.c) void {
        const b: *Bus = @ptrCast(@alignCast(data));
        b.idle = null;
        b.dispatch();
    }

    fn onStatus(_: ?*c.DBusConnection, status: c.DBusDispatchStatus, data: ?*anyopaque) callconv(.c) void {
        const b: *Bus = @ptrCast(@alignCast(data));
        if (status == c.DBUS_DISPATCH_DATA_REMAINS) b.schedule();
    }

    // ---- watches ----

    const Watch = struct {
        bus: *Bus,
        watch: *c.DBusWatch,
        source: ?*c.struct_wl_event_source = null,

        fn update(w: *Watch) void {
            if (w.source) |s| _ = c.wl_event_source_remove(s);
            w.source = null;
            if (c.dbus_watch_get_enabled(w.watch) == 0) return;
            const flags = c.dbus_watch_get_flags(w.watch);
            var mask: u32 = 0;
            if (flags & c.DBUS_WATCH_READABLE != 0) mask |= c.WL_EVENT_READABLE;
            if (flags & c.DBUS_WATCH_WRITABLE != 0) mask |= c.WL_EVENT_WRITABLE;
            w.source = c.wl_event_loop_add_fd(w.bus.loop, c.dbus_watch_get_unix_fd(w.watch), mask, onFd, w);
        }
    };

    fn addWatch(watch: ?*c.DBusWatch, data: ?*anyopaque) callconv(.c) c.dbus_bool_t {
        const b: *Bus = @ptrCast(@alignCast(data));
        const w = gpa.create(Watch) catch return 0;
        w.* = .{ .bus = b, .watch = watch.? };
        c.dbus_watch_set_data(watch, w, null);
        w.update();
        return 1;
    }

    fn removeWatch(watch: ?*c.DBusWatch, _: ?*anyopaque) callconv(.c) void {
        const w: *Watch = @ptrCast(@alignCast(c.dbus_watch_get_data(watch) orelse return));
        if (w.source) |s| _ = c.wl_event_source_remove(s);
        c.dbus_watch_set_data(watch, null, null);
        gpa.destroy(w);
    }

    fn toggleWatch(watch: ?*c.DBusWatch, _: ?*anyopaque) callconv(.c) void {
        const w: *Watch = @ptrCast(@alignCast(c.dbus_watch_get_data(watch) orelse return));
        w.update();
    }

    fn onFd(_: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
        const w: *Watch = @ptrCast(@alignCast(data));
        const b = w.bus;
        var flags: c_uint = 0;
        if (mask & c.WL_EVENT_READABLE != 0) flags |= c.DBUS_WATCH_READABLE;
        if (mask & c.WL_EVENT_WRITABLE != 0) flags |= c.DBUS_WATCH_WRITABLE;
        if (mask & c.WL_EVENT_HANGUP != 0) flags |= c.DBUS_WATCH_HANGUP;
        if (mask & c.WL_EVENT_ERROR != 0) flags |= c.DBUS_WATCH_ERROR;
        // May remove the watch, and `w` with it.
        _ = c.dbus_watch_handle(w.watch, flags);
        b.dispatch();
        return 0;
    }

    // ---- timeouts ----

    const Timeout = struct {
        bus: *Bus,
        timeout: *c.DBusTimeout,
        timer: *c.struct_wl_event_source,

        fn arm(t: *Timeout) void {
            const ms: c_int = if (c.dbus_timeout_get_enabled(t.timeout) != 0) @max(c.dbus_timeout_get_interval(t.timeout), 1) else 0;
            _ = c.wl_event_source_timer_update(t.timer, ms);
        }
    };

    fn addTimeout(timeout: ?*c.DBusTimeout, data: ?*anyopaque) callconv(.c) c.dbus_bool_t {
        const b: *Bus = @ptrCast(@alignCast(data));
        const t = gpa.create(Timeout) catch return 0;
        t.* = .{ .bus = b, .timeout = timeout.?, .timer = c.wl_event_loop_add_timer(b.loop, onTimer, t) orelse {
            gpa.destroy(t);
            return 0;
        } };
        c.dbus_timeout_set_data(timeout, t, null);
        t.arm();
        return 1;
    }

    fn removeTimeout(timeout: ?*c.DBusTimeout, _: ?*anyopaque) callconv(.c) void {
        const t: *Timeout = @ptrCast(@alignCast(c.dbus_timeout_get_data(timeout) orelse return));
        _ = c.wl_event_source_remove(t.timer);
        c.dbus_timeout_set_data(timeout, null, null);
        gpa.destroy(t);
    }

    fn toggleTimeout(timeout: ?*c.DBusTimeout, _: ?*anyopaque) callconv(.c) void {
        const t: *Timeout = @ptrCast(@alignCast(c.dbus_timeout_get_data(timeout) orelse return));
        t.arm();
    }

    fn onTimer(data: ?*anyopaque) callconv(.c) c_int {
        const t: *Timeout = @ptrCast(@alignCast(data));
        const b = t.bus;
        // A timeout repeats until it is removed; handling it may remove it.
        t.arm();
        _ = c.dbus_timeout_handle(t.timeout);
        b.dispatch();
        return 0;
    }
};

// ---- reading and writing messages ----

/// Appends a basic value of D-Bus type `t` (such as DBUS_TYPE_UINT32).
pub fn append(it: *c.DBusMessageIter, t: c_int, value: anytype) void {
    var v = value;
    _ = c.dbus_message_iter_append_basic(it, t, @ptrCast(&v));
}

/// Appends a string.
pub fn appendString(it: *c.DBusMessageIter, s: [:0]const u8) void {
    var p: [*:0]const u8 = s.ptr;
    _ = c.dbus_message_iter_append_basic(it, c.DBUS_TYPE_STRING, @ptrCast(&p));
}

/// The string at `it`, or "" when it is another type. Valid while the
/// message lives.
pub fn string(it: *c.DBusMessageIter) []const u8 {
    const t = c.dbus_message_iter_get_arg_type(it);
    if (t != c.DBUS_TYPE_STRING and t != c.DBUS_TYPE_OBJECT_PATH) return "";
    var p: [*c]const u8 = null;
    c.dbus_message_iter_get_basic(it, @ptrCast(&p));
    return if (p != null) std.mem.span(p) else "";
}

/// The basic value of type `T` at `it` when its D-Bus type is `t`.
pub fn basic(comptime T: type, it: *c.DBusMessageIter, t: c_int) ?T {
    if (c.dbus_message_iter_get_arg_type(it) != t) return null;
    var v: T = undefined;
    c.dbus_message_iter_get_basic(it, @ptrCast(&v));
    return v;
}
