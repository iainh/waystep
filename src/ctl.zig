//! waystepctl: sends one command to waystep's control socket and prints the
//! reply. Exits 1 when the reply is an error.
//!
//!   motion X Y                        warp the pointer
//!   button N press|release|click      N = 1 left, 2 middle, 3 right
//!   swipe FINGERS DX DY [cancel]      a touchpad swipe that moves DX, DY
//!   overview [open|close|chosen]      each thumbnail's window frame and
//!                                     place in the overview, or closed;
//!                                     chosen: the arrow keys' window
//!   mods [shift] [ctrl] [alt] [logo]  modifiers held from now on (none clears)
//!   key KEYSYM                        type a key, e.g. Return or a
//!   capture FILE                      write the next frame as a PNG
//!   presentation [N]                  scan-out, DMA-BUF feedback and timing
//!                                     for all outputs or one name or index
//!   output [N scale S]                list the outputs (the primary one
//!                                     marked), or set output N's scale
//!                                     (fractional scales work)
//!   output add WxH | output N remove  plug in or unplug an output
//!                                     (headless sessions only)
//!   output lid close|open             as a laptop's lid switch does
//!   output N builtin                  treat output N as a laptop's panel
//!   quit                              stop the compositor
//!
//! The socket is $WAYSTEP_SOCKET, else
//! $XDG_RUNTIME_DIR/waystep-$WAYLAND_DISPLAY.sock.

const std = @import("std");
const c = @import("c");

fn err(msg: []const u8) u8 {
    _ = c.write(2, msg.ptr, msg.len);
    return 2;
}

pub fn main(init: std.process.Init.Minimal) u8 {
    var line: [4096]u8 = undefined;
    var len: usize = 0;
    var it = init.args.iterate();
    _ = it.skip();
    while (it.next()) |arg| {
        if (len + arg.len + 2 > line.len) return err("waystepctl: command too long\n");
        if (len > 0) {
            line[len] = ' ';
            len += 1;
        }
        @memcpy(line[len .. len + arg.len], arg);
        len += arg.len;
    }
    if (len == 0) return err("usage: waystepctl COMMAND [ARGS...]\n");
    line[len] = '\n';
    len += 1;

    var addr: c.struct_sockaddr_un = .{ .sun_family = c.AF_UNIX };
    const env = c.getenv("WAYSTEP_SOCKET");
    const path = if (env != null) std.fmt.bufPrint(&addr.sun_path, "{s}", .{std.mem.span(env)}) catch return err("waystepctl: socket path too long\n") else blk: {
        const rt = c.getenv("XDG_RUNTIME_DIR");
        const wd = c.getenv("WAYLAND_DISPLAY");
        if (rt == null or wd == null) return err("waystepctl: set WAYSTEP_SOCKET\n");
        break :blk std.fmt.bufPrint(&addr.sun_path, "{s}/waystep-{s}.sock", .{ std.mem.span(rt), std.mem.span(wd) }) catch return err("waystepctl: socket path too long\n");
    };
    if (path.len >= addr.sun_path.len) return err("waystepctl: socket path too long\n");

    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return err("waystepctl: socket failed\n");
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.struct_sockaddr_un)) != 0) return err("waystepctl: cannot connect to WayStep\n");
    var off: usize = 0;
    while (off < len) {
        const n = c.write(fd, &line[off], len - off);
        if (n <= 0) return err("waystepctl: write failed\n");
        off += @intCast(n);
    }

    var reply: [4096]u8 = undefined;
    var rlen: usize = 0;
    while (rlen < reply.len) {
        const n = c.read(fd, &reply[rlen], reply.len - rlen);
        if (n <= 0) break;
        rlen += @intCast(n);
        if (std.mem.indexOfScalar(u8, reply[0..rlen], '\n') != null) break;
    }
    _ = c.close(fd);
    const r = reply[0 .. std.mem.indexOfScalar(u8, reply[0..rlen], '\n') orelse rlen];
    if (r.len == 0) return err("waystepctl: no reply\n");
    _ = c.write(1, r.ptr, r.len);
    _ = c.write(1, "\n", 1);
    return if (std.mem.startsWith(u8, r, "error")) 1 else 0;
}
