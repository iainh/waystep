//! The control socket: one command per line, one reply line per command
//! (`ok`, a value, or `error: ...`). The commands themselves are in
//! Server.runCommand; a command may defer its reply (capture replies once the
//! file is written).

const std = @import("std");
const c = @import("c");
const Server = @import("server.zig").Server;

const gpa = @import("alloc.zig").gpa;

pub const Client = struct {
    ipc: *Ipc,
    fd: c_int,
    source: ?*c.struct_wl_event_source = null,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    /// A command's reply is pending; later lines wait for it.
    waiting: bool = false,
    /// The peer hung up while a reply was pending.
    closed: bool = false,

    /// Sends the reply to the pending command and handles the lines that
    /// arrived meanwhile.
    pub fn reply(cl: *Client, msg: []const u8) void {
        cl.waiting = false;
        if (cl.closed) {
            cl.free();
            return;
        }
        cl.send(msg);
        if (cl.source) |s| _ = c.wl_event_source_fd_update(s, c.WL_EVENT_READABLE);
        cl.processLines();
    }

    fn send(cl: *Client, msg: []const u8) void {
        writeAll(cl.fd, msg);
        writeAll(cl.fd, "\n");
    }

    fn processLines(cl: *Client) void {
        while (!cl.waiting) {
            const nl = std.mem.indexOfScalar(u8, cl.buf[0..cl.len], '\n') orelse return;
            var line_buf: [4096]u8 = undefined;
            const line = line_buf[0..nl];
            @memcpy(line, cl.buf[0..nl]);
            std.mem.copyForwards(u8, cl.buf[0 .. cl.len - nl - 1], cl.buf[nl + 1 .. cl.len]);
            cl.len -= nl + 1;
            if (cl.ipc.server.runCommand(std.mem.trim(u8, line, " \t\r"), cl)) |r| {
                cl.send(r);
            } else {
                cl.waiting = true;
            }
        }
    }

    fn free(cl: *Client) void {
        const list = &cl.ipc.clients;
        if (std.mem.indexOfScalar(*Client, list.items, cl)) |i| _ = list.swapRemove(i);
        if (cl.source) |s| _ = c.wl_event_source_remove(s);
        _ = c.close(cl.fd);
        gpa.destroy(cl);
    }

    fn onReadable(fd: c_int, mask: u32, data: ?*anyopaque) callconv(.c) c_int {
        const cl: *Client = @ptrCast(@alignCast(data));
        _ = fd;
        var hangup = mask & (c.WL_EVENT_HANGUP | c.WL_EVENT_ERROR) != 0;
        if (mask & c.WL_EVENT_READABLE != 0 and cl.len == cl.buf.len) {
            // Full of lines waiting for a pending reply: `reply` reads on.
            if (cl.source) |s| _ = c.wl_event_source_fd_update(s, 0);
        } else if (mask & c.WL_EVENT_READABLE != 0) {
            const n = c.read(cl.fd, &cl.buf[cl.len], cl.buf.len - cl.len);
            if (n <= 0) {
                if (n == 0 or c.__errno_location().* != c.EAGAIN) hangup = true;
            } else {
                cl.len += @intCast(n);
                if (cl.len == cl.buf.len and std.mem.indexOfScalar(u8, &cl.buf, '\n') == null) {
                    cl.send("error: line too long");
                    hangup = true;
                } else cl.processLines();
            }
        }
        if (hangup) {
            if (cl.waiting) {
                // Keep the client until its reply is ready.
                if (cl.source) |s| _ = c.wl_event_source_remove(s);
                cl.source = null;
                cl.closed = true;
            } else cl.free();
        }
        return 0;
    }
};

fn writeAll(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

pub const Ipc = struct {
    server: *Server,
    fd: c_int = -1,
    source: ?*c.struct_wl_event_source = null,
    path: [:0]u8 = undefined,
    /// The connected clients, freed with the socket.
    clients: std.ArrayList(*Client) = .empty,

    /// Listens on `path`, replacing a stale socket there.
    pub fn init(ipc: *Ipc, server: *Server, loop: ?*c.struct_wl_event_loop, path: [:0]const u8) !void {
        ipc.* = .{ .server = server };
        var addr: c.struct_sockaddr_un = .{ .sun_family = c.AF_UNIX };
        if (path.len >= addr.sun_path.len) return error.NameTooLong;
        @memcpy(addr.sun_path[0..path.len], path);
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c.close(fd);
        _ = c.unlink(path.ptr);
        if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) return error.BindFailed;
        if (c.listen(fd, 16) != 0) return error.ListenFailed;
        ipc.fd = fd;
        ipc.path = try gpa.dupeSentinel(u8, path, 0);
        ipc.source = c.wl_event_loop_add_fd(loop, fd, c.WL_EVENT_READABLE, onAccept, ipc);
    }

    pub fn deinit(ipc: *Ipc) void {
        if (ipc.fd < 0) return;
        if (ipc.source) |s| _ = c.wl_event_source_remove(s);
        while (ipc.clients.items.len > 0) ipc.clients.items[0].free();
        ipc.clients.deinit(gpa);
        _ = c.close(ipc.fd);
        _ = c.unlink(ipc.path.ptr);
        gpa.free(ipc.path);
        ipc.fd = -1;
    }

    fn onAccept(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
        const ipc: *Ipc = @ptrCast(@alignCast(data));
        const cfd = c.accept(fd, null, null);
        if (cfd < 0) return 0;
        _ = c.fcntl(cfd, c.F_SETFL, c.O_NONBLOCK);
        _ = c.fcntl(cfd, c.F_SETFD, c.FD_CLOEXEC);
        ipc.clients.ensureUnusedCapacity(gpa, 1) catch {
            _ = c.close(cfd);
            return 0;
        };
        const cl = gpa.create(Client) catch {
            _ = c.close(cfd);
            return 0;
        };
        ipc.clients.appendAssumeCapacity(cl);
        cl.* = .{ .ipc = ipc, .fd = cfd };
        const loop = c.wl_display_get_event_loop(ipc.server.display);
        cl.source = c.wl_event_loop_add_fd(loop, cfd, c.WL_EVENT_READABLE, Client.onReadable, cl);
        return 0;
    }
};
