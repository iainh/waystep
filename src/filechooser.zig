//! The desktop's file chooser, for the Docked Application Settings
//! panel's Browse button: xdg-desktop-portal's FileChooser.OpenFile over
//! the session bus, else `kdialog --getopenfilename`, else
//! `zenity --file-selection`. It runs asynchronously on the event loop and
//! reports the chosen path, or null when cancelled or nothing could run.
//!
//! libsystemd is loaded with dlopen, so waystep does not link it and runs
//! without it (the portal is then skipped).

const std = @import("std");
const c = @import("c");

const gpa = @import("alloc.zig").gpa;

pub const Done = *const fn (ctx: ?*anyopaque, path: ?[]const u8) void;

fn log(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&buf, "filechooser: " ++ fmt, args, 0) catch return;
    c.ws_log(c.WLR_INFO, msg.ptr);
}

// ---- sd-bus through dlopen ----

const Bus = opaque {};
const Msg = opaque {};
const Slot = opaque {};
const Handler = *const fn (m: ?*Msg, ud: ?*anyopaque, err: ?*anyopaque) callconv(.c) c_int;
const Str = [*:0]const u8;

const Api = struct {
    sd_bus_open_user: *const fn (*?*Bus) callconv(.c) c_int,
    sd_bus_flush_close_unref: *const fn (?*Bus) callconv(.c) ?*Bus,
    sd_bus_get_unique_name: *const fn (?*Bus, *?Str) callconv(.c) c_int,
    sd_bus_get_fd: *const fn (?*Bus) callconv(.c) c_int,
    sd_bus_process: *const fn (?*Bus, ?*?*Msg) callconv(.c) c_int,
    sd_bus_flush: *const fn (?*Bus) callconv(.c) c_int,
    sd_bus_match_signal: *const fn (?*Bus, ?*?*Slot, Str, Str, Str, Str, Handler, ?*anyopaque) callconv(.c) c_int,
    sd_bus_slot_unref: *const fn (?*Slot) callconv(.c) ?*Slot,
    sd_bus_message_new_method_call: *const fn (?*Bus, *?*Msg, Str, Str, Str, Str) callconv(.c) c_int,
    sd_bus_message_append_basic: *const fn (?*Msg, u8, ?*const anyopaque) callconv(.c) c_int,
    sd_bus_message_open_container: *const fn (?*Msg, u8, Str) callconv(.c) c_int,
    sd_bus_message_close_container: *const fn (?*Msg) callconv(.c) c_int,
    sd_bus_call_async: *const fn (?*Bus, ?*?*Slot, ?*Msg, Handler, ?*anyopaque, u64) callconv(.c) c_int,
    sd_bus_message_unref: *const fn (?*Msg) callconv(.c) ?*Msg,
    sd_bus_message_is_method_error: *const fn (?*Msg, ?Str) callconv(.c) c_int,
    sd_bus_message_read_basic: *const fn (?*Msg, u8, ?*anyopaque) callconv(.c) c_int,
    sd_bus_message_enter_container: *const fn (?*Msg, u8, ?Str) callconv(.c) c_int,
    sd_bus_message_exit_container: *const fn (?*Msg) callconv(.c) c_int,
    sd_bus_message_skip: *const fn (?*Msg, ?Str) callconv(.c) c_int,
};

var api_loaded = false;
var api_value: ?Api = null;

fn api() ?*const Api {
    if (!api_loaded) {
        api_loaded = true;
        const lib = c.dlopen("libsystemd.so.0", c.RTLD_NOW | c.RTLD_LOCAL) orelse return null;
        var a: Api = undefined;
        inline for (@typeInfo(Api).@"struct".field_names) |name| {
            const sym = c.dlsym(lib, name) orelse {
                log("libsystemd lacks {s}", .{name});
                return null;
            };
            @field(a, name) = @ptrCast(@alignCast(sym));
        }
        api_value = a;
    }
    return if (api_value) |*a| a else null;
}

// ---- requests ----

const Stage = enum { portal, tool };

pub const Request = struct {
    loop: *c.struct_wl_event_loop,
    title: [:0]u8,
    done: Done,
    ctx: ?*anyopaque,
    stage: Stage = .portal,
    next_tool: usize = 0,
    source: ?*c.struct_wl_event_source = null,
    // portal
    bus: ?*Bus = null,
    signal_slot: ?*Slot = null,
    call_slot: ?*Slot = null,
    // tool
    pipe_fd: c_int = -1,
    output: std.ArrayList(u8) = .empty,
    // outcome, set by callbacks and acted on after sd_bus_process
    finished: bool = false,
    fall_back: bool = false,
    result: ?[]u8 = null,
};

var token_counter: u32 = 0;

/// Opens the chooser. `done` runs once, later, from the event loop (never
/// from inside this call); `cancel` before then stops it without a call.
pub fn open(loop: *c.struct_wl_event_loop, title: []const u8, done: Done, ctx: ?*anyopaque) !*Request {
    const r = try gpa.create(Request);
    errdefer gpa.destroy(r);
    r.* = .{ .loop = loop, .title = try gpa.dupeSentinel(u8, title, 0), .done = done, .ctx = ctx };
    startPortal(r) catch |e| {
        log("the desktop portal is not available ({s})", .{@errorName(e)});
        closePortal(r);
        r.stage = .tool;
        startNextTool(r) catch {
            // Report on the next loop iteration, as for the other cases.
            r.finished = true;
            r.source = c.wl_event_loop_add_idle(loop, onIdle, r);
        };
    };
    return r;
}

/// Stops a chooser that has not finished; `done` is not called.
pub fn cancel(r: *Request) void {
    teardown(r);
    if (r.result) |p| gpa.free(p);
    gpa.free(r.title);
    gpa.destroy(r);
}

fn teardown(r: *Request) void {
    if (r.source) |s| {
        _ = c.wl_event_source_remove(s);
        r.source = null;
    }
    closePortal(r);
    if (r.pipe_fd >= 0) {
        _ = c.close(r.pipe_fd);
        r.pipe_fd = -1;
    }
    r.output.deinit(gpa);
    r.output = .empty;
}

fn closePortal(r: *Request) void {
    const a = api() orelse return;
    if (r.signal_slot) |s| _ = a.sd_bus_slot_unref(s);
    if (r.call_slot) |s| _ = a.sd_bus_slot_unref(s);
    r.signal_slot = null;
    r.call_slot = null;
    if (r.bus) |b| _ = a.sd_bus_flush_close_unref(b);
    r.bus = null;
}

fn finish(r: *Request) void {
    teardown(r);
    const result = r.result;
    r.done(r.ctx, result);
    if (result) |p| gpa.free(p);
    gpa.free(r.title);
    gpa.destroy(r);
}

fn onIdle(data: ?*anyopaque) callconv(.c) void {
    const r: *Request = @ptrCast(@alignCast(data));
    r.source = null;
    finish(r);
}

fn check(rc: c_int) !void {
    if (rc < 0) return error.BusError;
}

fn startPortal(r: *Request) !void {
    const a = api() orelse return error.NoLibsystemd;
    try check(a.sd_bus_open_user(&r.bus));
    var unique: ?Str = null;
    try check(a.sd_bus_get_unique_name(r.bus, &unique));
    // The request handle: /org/freedesktop/portal/desktop/request/SENDER/TOKEN,
    // with SENDER the unique name without ':' and with '.' as '_'.
    var sender: [128]u8 = undefined;
    var n: usize = 0;
    for (std.mem.span(unique.?)) |ch| {
        if (ch == ':') continue;
        if (n >= sender.len) return error.NameTooLong;
        sender[n] = if (ch == '.') '_' else ch;
        n += 1;
    }
    token_counter += 1;
    var token_buf: [32]u8 = undefined;
    const token = try std.fmt.bufPrintSentinel(&token_buf, "waystep{d}", .{token_counter}, 0);
    var path_buf: [256]u8 = undefined;
    const handle = try std.fmt.bufPrintSentinel(&path_buf, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ sender[0..n], token }, 0);
    try check(a.sd_bus_match_signal(r.bus, &r.signal_slot, "org.freedesktop.portal.Desktop", handle.ptr, "org.freedesktop.portal.Request", "Response", onResponse, r));

    var m: ?*Msg = null;
    try check(a.sd_bus_message_new_method_call(r.bus, &m, "org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.FileChooser", "OpenFile"));
    defer _ = a.sd_bus_message_unref(m);
    try check(a.sd_bus_message_append_basic(m, 's', ""));
    try check(a.sd_bus_message_append_basic(m, 's', r.title.ptr));
    try check(a.sd_bus_message_open_container(m, 'a', "{sv}"));
    try check(a.sd_bus_message_open_container(m, 'e', "sv"));
    try check(a.sd_bus_message_append_basic(m, 's', "handle_token"));
    try check(a.sd_bus_message_open_container(m, 'v', "s"));
    try check(a.sd_bus_message_append_basic(m, 's', token.ptr));
    try check(a.sd_bus_message_close_container(m));
    try check(a.sd_bus_message_close_container(m));
    try check(a.sd_bus_message_close_container(m));
    try check(a.sd_bus_call_async(r.bus, &r.call_slot, m, onReply, r, 0));
    try check(a.sd_bus_flush(r.bus));
    const fd = a.sd_bus_get_fd(r.bus);
    try check(fd);
    r.source = c.wl_event_loop_add_fd(r.loop, fd, c.WL_EVENT_READABLE, onBus, r) orelse return error.OutOfMemory;
}

fn onReply(m: ?*Msg, ud: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    const r: *Request = @ptrCast(@alignCast(ud));
    const a = api().?;
    if (a.sd_bus_message_is_method_error(m, null) > 0) {
        log("the portal refused OpenFile", .{});
        r.fall_back = true;
    }
    return 1;
}

fn onResponse(m: ?*Msg, ud: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
    const r: *Request = @ptrCast(@alignCast(ud));
    const a = api().?;
    r.finished = true;
    var response: u32 = 2;
    if (a.sd_bus_message_read_basic(m, 'u', &response) < 0 or response != 0) return 1;
    if (a.sd_bus_message_enter_container(m, 'a', "{sv}") < 0) return 1;
    while (a.sd_bus_message_enter_container(m, 'e', "sv") > 0) {
        var key: ?Str = null;
        if (a.sd_bus_message_read_basic(m, 's', @ptrCast(&key)) < 0) return 1;
        if (std.mem.eql(u8, std.mem.span(key.?), "uris")) {
            if (a.sd_bus_message_enter_container(m, 'v', "as") < 0) return 1;
            if (a.sd_bus_message_enter_container(m, 'a', "s") < 0) return 1;
            var uri: ?Str = null;
            if (a.sd_bus_message_read_basic(m, 's', @ptrCast(&uri)) > 0 and r.result == null)
                r.result = pathFromUri(std.mem.span(uri.?)) catch null;
            return 1;
        }
        _ = a.sd_bus_message_skip(m, "v");
        _ = a.sd_bus_message_exit_container(m);
    }
    return 1;
}

fn onBus(_: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const r: *Request = @ptrCast(@alignCast(data));
    const a = api().?;
    while (true) {
        const rc = a.sd_bus_process(r.bus, null);
        if (rc <= 0) {
            if (rc < 0) r.fall_back = true;
            break;
        }
        if (r.finished or r.fall_back) break;
    }
    if (r.finished) {
        finish(r);
    } else if (r.fall_back) {
        if (r.source) |s| _ = c.wl_event_source_remove(s);
        r.source = null;
        closePortal(r);
        r.stage = .tool;
        startNextTool(r) catch finish(r);
    }
    return 0;
}

/// A file:// URI as a path, percent-decoded.
pub fn pathFromUri(uri: []const u8) ![]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return error.NotAFile;
    var rest = uri[prefix.len..];
    // file://host/path: keep from the path's '/'.
    if (rest.len > 0 and rest[0] != '/') rest = rest[(std.mem.indexOfScalar(u8, rest, '/') orelse return error.NotAFile)..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            if (std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16)) |b| {
                try out.append(gpa, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(gpa, rest[i]);
    }
    return out.toOwnedSlice(gpa);
}

// ---- kdialog and zenity ----

fn inPath(name: []const u8) bool {
    const path = std.mem.span(c.getenv("PATH") orelse return false);
    var it = std.mem.tokenizeScalar(u8, path, ':');
    var buf: [4096]u8 = undefined;
    while (it.next()) |dir| {
        const full = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0) catch continue;
        if (c.access(full.ptr, c.X_OK) == 0) return true;
    }
    return false;
}

fn startNextTool(r: *Request) !void {
    while (r.next_tool < 2) {
        const which = r.next_tool;
        r.next_tool += 1;
        const name: [:0]const u8 = if (which == 0) "kdialog" else "zenity";
        if (!inPath(name)) continue;
        var title_arg_buf: [512]u8 = undefined;
        const title_arg = std.fmt.bufPrintSentinel(&title_arg_buf, "--title={s}", .{r.title}, 0) catch continue;
        const argv: [5]?[*:0]const u8 = if (which == 0)
            .{ name, "--title", r.title.ptr, "--getopenfilename", null }
        else
            .{ name, "--file-selection", title_arg.ptr, null, null };
        var fds: [2]c_int = undefined;
        if (c.pipe(&fds) != 0) return error.PipeFailed;
        _ = c.fcntl(fds[0], c.F_SETFD, c.FD_CLOEXEC);
        const pid = c.fork();
        if (pid == 0) {
            _ = c.dup2(fds[1], 1);
            _ = c.execvp(argv[0].?, @ptrCast(@constCast(&argv)));
            c._exit(127);
        }
        _ = c.close(fds[1]);
        if (pid < 0) {
            _ = c.close(fds[0]);
            continue;
        }
        r.pipe_fd = fds[0];
        r.source = c.wl_event_loop_add_fd(r.loop, r.pipe_fd, c.WL_EVENT_READABLE, onPipe, r) orelse return error.OutOfMemory;
        log("using {s}", .{name});
        return;
    }
    log("no file chooser: neither the desktop portal, kdialog nor zenity is available", .{});
    return error.NoChooser;
}

fn onPipe(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
    const r: *Request = @ptrCast(@alignCast(data));
    var chunk: [1024]u8 = undefined;
    const n = c.read(fd, &chunk, chunk.len);
    if (n > 0) {
        r.output.appendSlice(gpa, chunk[0..@intCast(n)]) catch {};
        return 0;
    }
    const line = std.mem.trimEnd(u8, r.output.items, "\r\n");
    if (line.len > 0) r.result = gpa.dupe(u8, line) catch null;
    finish(r);
    return 0;
}

test pathFromUri {
    const p = try pathFromUri("file:///home/a%20b/x%2Fy.png");
    defer gpa.free(p);
    try std.testing.expectEqualStrings("/home/a b/x/y.png", p);
    const q = try pathFromUri("file://localhost/tmp/i.xpm");
    defer gpa.free(q);
    try std.testing.expectEqualStrings("/tmp/i.xpm", q);
    try std.testing.expectError(error.NotAFile, pathFromUri("https://x/y"));
}
