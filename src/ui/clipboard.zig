//! The panels' text fields on the Wayland clipboard (wl_data_device) and
//! the primary selection, as WINGs' WMCreateSelectionHandler and
//! WMRequestSelection do for CLIPBOARD and PRIMARY. The window manager
//! offers its own sources on the seat and reads other clients' through a
//! pipe without blocking.

const std = @import("std");
const c = @import("c");

const gpa = @import("../alloc.zig").gpa;

pub const Which = enum { clipboard, primary };

/// What the window manager offers, and what it asks for, best first.
const offered = [_][:0]const u8{ "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "TEXT", "STRING" };
const wanted = [_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain", "STRING", "TEXT" };

/// Pasted text larger than this is cut off.
const max_paste = 1 << 20;

pub const Done = *const fn (ctx: *anyopaque, text: []const u8) void;

/// The window manager's text on the clipboard. The seat owns it and
/// destroys it when something else is copied.
const DataSource = struct {
    base: c.struct_wlr_data_source,
    text: []u8,

    const impl: c.struct_wlr_data_source_impl = .{ .send = send, .destroy = destroy };

    fn of(src: [*c]c.struct_wlr_data_source) *DataSource {
        return @fieldParentPtr("base", @as(*c.struct_wlr_data_source, src));
    }

    fn send(src: [*c]c.struct_wlr_data_source, _: [*c]const u8, fd: i32) callconv(.c) void {
        writeAll(fd, of(src).text);
    }

    fn destroy(src: [*c]c.struct_wlr_data_source) callconv(.c) void {
        const s = of(src);
        gpa.free(s.text);
        gpa.destroy(s);
    }
};

/// The same on the primary selection.
const PrimarySource = struct {
    base: c.struct_wlr_primary_selection_source,
    text: []u8,

    const impl: c.struct_wlr_primary_selection_source_impl = .{ .send = send, .destroy = destroy };

    fn of(src: [*c]c.struct_wlr_primary_selection_source) *PrimarySource {
        return @fieldParentPtr("base", @as(*c.struct_wlr_primary_selection_source, src));
    }

    fn send(src: [*c]c.struct_wlr_primary_selection_source, _: [*c]const u8, fd: c_int) callconv(.c) void {
        writeAll(fd, of(src).text);
    }

    fn destroy(src: [*c]c.struct_wlr_primary_selection_source) callconv(.c) void {
        const s = of(src);
        gpa.free(s.text);
        gpa.destroy(s);
    }
};

/// Writes the text to a receiving client and closes the pipe. A panel's
/// text fits in the pipe's buffer; a client that closed it early loses
/// the rest.
fn writeAll(fd: c_int, text: []const u8) void {
    defer _ = c.close(fd);
    var rest = text;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

/// Adds the offered types; wlroots frees them with the source.
fn addMimeTypes(arr: *c.struct_wl_array) !void {
    for (offered) |m| {
        const slot: *?[*:0]u8 = @ptrCast(@alignCast(c.wl_array_add(arr, @sizeOf(?[*:0]u8)) orelse return error.OutOfMemory));
        slot.* = c.strdup(m.ptr) orelse return error.OutOfMemory;
    }
}

/// The type to ask a source for, from its `mime_types`.
fn pickMime(arr: *const c.struct_wl_array) ?[*:0]const u8 {
    const n = arr.size / @sizeOf([*:0]const u8);
    if (n == 0) return null;
    const types: [*]const [*:0]const u8 = @ptrCast(@alignCast(arr.data));
    for (wanted) |w| for (types[0..n]) |t| {
        if (std.mem.eql(u8, std.mem.span(t), w)) return t;
    };
    return null;
}

pub const Clipboard = struct {
    seat: *c.struct_wlr_seat,
    display: *c.struct_wl_display,
    loop: *c.struct_wl_event_loop,
    /// A paste waiting for another client's text.
    read: ?Read = null,

    const Read = struct {
        fd: c_int,
        source: *c.struct_wl_event_source,
        buf: std.ArrayList(u8) = .empty,
        ctx: *anyopaque,
        done: Done,
    };

    pub fn deinit(cb: *Clipboard) void {
        cb.stopRead();
    }

    /// Puts `text` on the clipboard or the primary selection.
    pub fn set(cb: *Clipboard, which: Which, text: []const u8) void {
        cb.offer(which, text) catch |e| std.log.scoped(.ui).warn("cannot set the {t}: {t}", .{ which, e });
    }

    fn offer(cb: *Clipboard, which: Which, text: []const u8) !void {
        const dup = try gpa.dupe(u8, text);
        errdefer gpa.free(dup);
        const serial = c.wl_display_next_serial(cb.display);
        switch (which) {
            .clipboard => {
                const s = try gpa.create(DataSource);
                s.* = .{ .base = std.mem.zeroes(c.struct_wlr_data_source), .text = dup };
                c.wlr_data_source_init(&s.base, &DataSource.impl);
                // From here wlr_data_source_destroy frees `s` and `dup`.
                addMimeTypes(&s.base.mime_types) catch |e| {
                    c.wlr_data_source_destroy(&s.base);
                    return e;
                };
                c.wlr_seat_set_selection(cb.seat, &s.base, serial);
            },
            .primary => {
                const s = try gpa.create(PrimarySource);
                s.* = .{ .base = std.mem.zeroes(c.struct_wlr_primary_selection_source), .text = dup };
                c.wlr_primary_selection_source_init(&s.base, &PrimarySource.impl);
                addMimeTypes(&s.base.mime_types) catch |e| {
                    c.wlr_primary_selection_source_destroy(&s.base);
                    return e;
                };
                c.wlr_seat_set_primary_selection(cb.seat, &s.base, serial);
            },
        }
    }

    /// Asks for the clipboard's or the primary selection's text; `done`
    /// gets it, now when the window manager owns it, else once the owner
    /// has sent it. Nothing happens when there is no text. A new paste
    /// replaces one still waiting.
    pub fn paste(cb: *Clipboard, which: Which, ctx: *anyopaque, done: Done) void {
        cb.stopRead();
        var fds: [2]c_int = undefined;
        switch (which) {
            .clipboard => {
                const src = cb.seat.selection_source orelse return;
                if (src.*.impl == &DataSource.impl) return done(ctx, DataSource.of(src).text);
                const mime = pickMime(&src.*.mime_types) orelse return;
                if (!makePipe(&fds)) return;
                c.wlr_data_source_send(src, mime, fds[1]);
            },
            .primary => {
                const src = cb.seat.primary_selection_source orelse return;
                if (src.*.impl == &PrimarySource.impl) return done(ctx, PrimarySource.of(src).text);
                const mime = pickMime(&src.*.mime_types) orelse return;
                if (!makePipe(&fds)) return;
                c.wlr_primary_selection_source_send(src, mime, fds[1]);
            },
        }
        // The source closed the write end.
        const source = c.wl_event_loop_add_fd(cb.loop, fds[0], c.WL_EVENT_READABLE, onReadable, cb) orelse {
            _ = c.close(fds[0]);
            return;
        };
        cb.read = .{ .fd = fds[0], .source = source, .ctx = ctx, .done = done };
    }

    /// Drops a paste waiting for `ctx`, which goes away.
    pub fn cancel(cb: *Clipboard, ctx: *anyopaque) void {
        const r = cb.read orelse return;
        if (r.ctx == ctx) cb.stopRead();
    }

    fn stopRead(cb: *Clipboard) void {
        var r = cb.read orelse return;
        cb.read = null;
        _ = c.wl_event_source_remove(r.source);
        _ = c.close(r.fd);
        r.buf.deinit(gpa);
    }

    fn makePipe(fds: *[2]c_int) bool {
        if (c.pipe(fds) != 0) return false;
        for (fds) |fd| _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
        _ = c.fcntl(fds[0], c.F_SETFL, c.O_NONBLOCK);
        return true;
    }

    fn onReadable(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
        const cb: *Clipboard = @ptrCast(@alignCast(data));
        const r = &cb.read.?;
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = c.read(fd, &chunk, chunk.len);
            if (n > 0) {
                const room = max_paste -| r.buf.items.len;
                r.buf.appendSlice(gpa, chunk[0..@min(@as(usize, @intCast(n)), room)]) catch break;
                continue;
            }
            if (n < 0 and c.__errno_location().* == c.EAGAIN) return 0;
            break;
        }
        // End of the text (or an error): hand over what came.
        var done = r.*;
        cb.read = null;
        _ = c.wl_event_source_remove(done.source);
        _ = c.close(done.fd);
        defer done.buf.deinit(gpa);
        if (std.unicode.utf8ValidateSlice(done.buf.items)) done.done(done.ctx, done.buf.items);
        return 0;
    }
};
