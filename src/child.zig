//! Commands launched by the compositor.

const std = @import("std");
const posix = std.posix;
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

pub fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

/// Pipe menus need only completion, so the SIGCHLD reaper may win the race.
pub fn waitUntil(pid: c.pid_t, status: ?*c_int, deadline: i64) bool {
    while (true) {
        const rc = c.waitpid(pid, status, c.WNOHANG);
        if (rc == pid) return true;
        if (rc < 0 and c.__errno_location().* != c.EINTR)
            return status == null and c.__errno_location().* == c.ECHILD;
        const left = deadline - nowMs();
        if (left <= 0) return false;
        _ = c.poll(null, 0, @intCast(@min(left, 10)));
    }
}

pub fn killGroup(pid: c.pid_t) void {
    _ = c.kill(-pid, c.SIGKILL);
    // Leave a slow exit to the reaper rather than blocking shutdown.
    _ = waitUntil(pid, null, nowMs() + 100);
}

/// Detached commands succeed once forked. Give the exit script five seconds
/// to finish: it may itself be waiting for the stopped event loop.
pub fn shell(cmd: [:0]const u8, mode: enum { detach, wait }) bool {
    if (mode == .wait) return runShell(cmd, 5000);
    return runShell(cmd, null);
}

fn runShell(cmd: [:0]const u8, timeout_ms: ?i64) bool {
    // The reaper must not take the exit script before waitpid does.
    var old: posix.Sigaction = undefined;
    if (timeout_ms != null) posix.sigaction(.CHLD, &.{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    }, &old);
    defer if (timeout_ms != null) posix.sigaction(.CHLD, &old, null);

    const pid = fork(timeout_ms == null);
    if (pid == 0) {
        if (timeout_ms != null) _ = c.setpgid(0, 0);
        _ = c.execl("/bin/sh", "/bin/sh", "-c", cmd.ptr, @as(?[*:0]const u8, null));
        c._exit(127);
    }
    if (pid < 0) return false;
    const timeout = timeout_ms orelse return true;
    _ = c.setpgid(pid, pid);
    var status: c_int = undefined;
    if (!waitUntil(pid, &status, nowMs() + timeout)) {
        killGroup(pid);
        return false;
    }
    return status == 0;
}

test "exit script waits for success, reports failure and limits a stalled command" {
    try std.testing.expect(shell("exit 0", .wait));
    try std.testing.expect(!shell("exit 1", .wait));
    const start = nowMs();
    try std.testing.expect(!runShell("sleep 30", 200));
    try std.testing.expect(nowMs() - start < 5000);
}
