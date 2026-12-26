//! Commands launched by the compositor.

const posix = @import("std").posix;
const c = @import("c");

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

/// Run a null-terminated argument vector in a new session. Returns -1 on fork failure.
pub fn spawn(argv: [*]const ?[*:0]u8) c.pid_t {
    const pid = fork(true);
    if (pid == 0) {
        _ = c.execvp(argv[0].?, @ptrCast(argv));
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
