//! Commands launched by the compositor.

const posix = @import("std").posix;
const c = @import("c");
const gpa = @import("alloc.zig").gpa;

pub fn installReaper() void {
    // SIG_IGN survives exec and would stop Xwayland waiting for xkbcomp.
    posix.sigaction(.CHLD, &.{
        .handler = .{ .handler = reap },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART | posix.SA.NOCLDSTOP,
    }, null);
}

fn reap(_: posix.SIG) callconv(.c) void {
    const errno = c.__errno_location();
    const saved = errno.*;
    defer errno.* = saved;
    while (c.waitpid(-1, null, c.WNOHANG) > 0) {}
}

fn fork(detach: bool) c.pid_t {
    const pid = c.fork();
    if (pid == 0) {
        // exec keeps the signals the event loop blocks for signalfd.
        posix.sigprocmask(c.SIG_SETMASK, &posix.sigemptyset(), null);
        _ = c.signal(c.SIGCHLD, c.SIG_DFL);
        if (detach) _ = c.setsid();
    }
    return pid;
}

/// Run the command in a new session. Returns its pid, 0 for no arguments or -1 on failure.
pub fn spawn(args: []const [:0]u8) c.pid_t {
    if (args.len == 0) return 0;
    const argv = gpa.allocSentinel(?[*:0]u8, args.len, null) catch return -1;
    defer gpa.free(argv);
    for (args, 0..) |arg, i| argv[i] = arg.ptr;
    const pid = fork(true);
    if (pid == 0) {
        _ = c.execvp(args[0].ptr, @ptrCast(argv.ptr));
        c._exit(111);
    }
    return pid;
}

/// Detached commands succeed once forked. For the exit script, wait for a clean exit.
pub fn shell(cmd: [:0]const u8, mode: enum { detach, wait }) bool {
    // The reaper must not take the exit script before waitpid does.
    var old: posix.Sigaction = undefined;
    if (mode == .wait) posix.sigaction(.CHLD, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, &old);
    defer if (mode == .wait) posix.sigaction(.CHLD, &old, null);

    const pid = fork(mode == .detach);
    if (pid == 0) {
        _ = c.execl("/bin/sh", "/bin/sh", "-c", cmd.ptr, @as(?[*:0]const u8, null));
        c._exit(127);
    }
    if (pid < 0) return false;
    if (mode == .detach) return true;
    var status: c_int = undefined;
    while (c.waitpid(pid, &status, 0) < 0) {
        if (c.__errno_location().* != c.EINTR) return false;
    }
    return status == 0;
}
