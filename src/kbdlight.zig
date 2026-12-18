//! The keyboard's backlight, as macOS sets a MacBook's: lit at
//! KeyboardBacklight percent while the keyboard is in use, off after
//! KeyboardBacklightIdleDelay seconds without input and while the screen
//! is blanked, and, with KeyboardBacklightAuto and a light sensor, lit
//! only in low light. It fades between levels.
//!
//! The backlight is the first LED in /sys/class/leds whose name has
//! "kbd_backlight" in it, as UPower finds it, and logind sets it, since
//! the user may not write it. The light sensor is the first IIO device
//! with an illuminance reading. Reading one can take 0.2 seconds while it
//! wakes, so a thread reads it every two seconds while the backlight
//! depends on it and passes each reading to the event loop through a
//! pipe. Nested or headless, WayStep leaves the backlight alone.

const std = @import("std");
const Io = std.Io;
const c = @import("c");
const brightness = @import("tools/brightness.zig");
const Idle = @import("idle.zig").Idle;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.kbdlight);

const leds_dir = "/sys/class/leds";
const iio_dir = "/sys/bus/iio/devices";
/// How often the light sensor is read while it matters.
const read_interval_ms = 2000;
/// Below this many lux the room is dark and the backlight comes on; above
/// the second it goes off. Between them it stays as it was.
const dark_lux = 20;
const light_lux = 60;
/// A fade's steps and the time between them.
const fade_steps = 12;
const fade_step_ms = 30;

pub const KbdLight = struct {
    idle: *Idle,
    name: [256]u8 = undefined,
    name_len: usize = 0,
    max: u32 = 0,
    /// The brightness last set, and a fade's start and end.
    shown: u32 = 0,
    from: u32 = 0,
    target: u32 = 0,
    step: u32 = 0,
    fade_timer: ?*c.struct_wl_event_source = null,
    idle_timer: ?*c.struct_wl_event_source = null,
    /// Off for want of input, and while the screen is blanked.
    idle_off: bool = false,
    blanked: bool = false,
    /// Whether the room is dark, from the sensor; null before the first
    /// reading.
    dark: ?bool = null,
    sensor: ?*Sensor = null,

    pub fn init(k: *KbdLight, i: *Idle) void {
        k.* = .{ .idle = i };
        const s = i.server;
        if (s.session == null) return;
        const io = s.opts.io;
        const bl = findLed(io, leds_dir, &k.name) orelse return;
        k.name_len = bl.name.len;
        k.max = bl.max;
        k.shown = bl.brightness;
        k.target = bl.brightness;
        k.fade_timer = c.wl_event_loop_add_timer(s.loop, onFade, k);
        k.idle_timer = c.wl_event_loop_add_timer(s.loop, onIdleTimer, k);
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (findSensor(io, iio_dir, &path_buf)) |sp| {
            k.sensor = Sensor.start(s.loop, sp, k) catch |e| blk: {
                log.warn("cannot read the light sensor: {t}", .{e});
                break :blk null;
            };
        }
        log.info("keyboard backlight {s}{s}", .{ k.ledName(), if (k.sensor != null) ", with a light sensor" else "" });
    }

    pub fn deinit(k: *KbdLight) void {
        if (k.sensor) |sn| sn.stop();
        if (k.fade_timer) |t| _ = c.wl_event_source_remove(t);
        if (k.idle_timer) |t| _ = c.wl_event_source_remove(t);
        k.name_len = 0;
    }

    fn ledName(k: *const KbdLight) []const u8 {
        return k.name[0..k.name_len];
    }

    /// The settings changed: the idle delay starts again and the level
    /// is set anew.
    pub fn apply(k: *KbdLight) void {
        if (k.name_len == 0) return;
        k.armIdle(k.idleDelay());
        k.update();
    }

    /// Input: the backlight comes back on after the idle delay turned it
    /// off. Called for every input event, so it does no more than that.
    pub fn activity(k: *KbdLight) void {
        if (!k.idle_off) return;
        k.idle_off = false;
        k.armIdle(k.idleDelay());
        k.update();
    }

    pub fn setBlanked(k: *KbdLight, on: bool) void {
        if (k.name_len == 0 or k.blanked == on) return;
        k.blanked = on;
        k.update();
    }

    fn idleDelay(k: *const KbdLight) i64 {
        return @as(i64, @max(k.idle.server.settings.defaults.int("KeyboardBacklightIdleDelay"), 0)) * 1000;
    }

    fn armIdle(k: *KbdLight, ms: i64) void {
        if (k.idle_timer) |t| _ = c.wl_event_source_timer_update(t, @intCast(@min(ms, std.math.maxInt(c_int))));
    }

    /// The idle delay is over unless input came since it was armed.
    fn onIdleTimer(data: ?*anyopaque) callconv(.c) c_int {
        const k: *KbdLight = @ptrCast(@alignCast(data));
        const delay = k.idleDelay();
        if (delay == 0 or k.idle_off) return 0;
        const left = delay - (nowMs() - k.idle.last);
        if (left > 0) {
            k.armIdle(left);
            return 0;
        }
        k.idle_off = true;
        k.update();
        return 0;
    }

    /// Fades to the level the settings, the input and the room ask for,
    /// and reads the sensor only while that level depends on it.
    fn update(k: *KbdLight) void {
        const d = &k.idle.server.settings.defaults;
        const auto = d.boolean("KeyboardBacklightAuto") and k.sensor != null;
        const lit = !k.idle_off and !k.blanked;
        if (k.sensor) |sn| sn.setActive(auto and lit and d.int("KeyboardBacklight") > 0);
        const pct = wantedPercent(d.int("KeyboardBacklight"), auto, k.dark, lit) orelse return;
        k.fadeTo(rawValue(pct, k.max));
    }

    fn fadeTo(k: *KbdLight, value: u32) void {
        if (value == k.target) return;
        k.from = k.shown;
        k.target = value;
        k.step = 0;
        if (k.fade_timer) |t| _ = c.wl_event_source_timer_update(t, 1);
    }

    fn onFade(data: ?*anyopaque) callconv(.c) c_int {
        const k: *KbdLight = @ptrCast(@alignCast(data));
        k.step += 1;
        const v = fadeValue(k.from, k.target, k.step);
        if (v != k.shown and k.idle.setBrightness("leds", k.ledName(), v)) k.shown = v;
        if (k.step < fade_steps) {
            if (k.fade_timer) |t| _ = c.wl_event_source_timer_update(t, fade_step_ms);
        }
        return 0;
    }

    /// A reading from the sensor's thread.
    fn ambient(k: *KbdLight, lux: f64) void {
        const dark = darkAfter(k.dark, lux);
        if (k.dark == dark) return;
        k.dark = dark;
        log.debug("{d:.1} lux: the room is {s}", .{ lux, if (dark) "dark" else "light" });
        k.update();
    }
};

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

/// The backlight's level in percent: `level` while the keyboard is in use
/// (`lit`), and with `auto` only in a dark room; null while the room is not
/// yet known.
fn wantedPercent(level: i32, auto: bool, dark: ?bool, lit: bool) ?u32 {
    if (!lit or level <= 0) return 0;
    if (auto) {
        const d = dark orelse return null;
        if (!d) return 0;
    }
    return @intCast(@min(level, 100));
}

/// Whether the room is dark at `lux`, given whether it was: it changes
/// only past dark_lux or light_lux, so that a room in between does not
/// turn the backlight on and off.
fn darkAfter(was: ?bool, lux: f64) bool {
    return if (was orelse false) lux <= light_lux else lux < dark_lux;
}

/// `pct` percent of `max`, no lower than 1 unless 0.
fn rawValue(pct: u32, max: u32) u32 {
    if (pct == 0) return 0;
    return @max(1, @as(u32, @intCast((@as(u64, pct) * max + 50) / 100)));
}

/// A fade's brightness at `step` of fade_steps from `from` to `to`.
fn fadeValue(from: u32, to: u32, step: u32) u32 {
    const s: i64 = @min(step, fade_steps);
    const f: i64 = from;
    return @intCast(f + @divTrunc((@as(i64, to) - f) * s, fade_steps));
}

/// The keyboard's backlight in `dir`: the first LED by name with
/// "kbd_backlight" in it.
fn findLed(io: Io, dir: []const u8, name_buf: *[256]u8) ?brightness.Backlight {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?brightness.Backlight = null;
    var it = d.iterate();
    while (it.next(io) catch null) |de| {
        if (de.name.len > name_buf.len or std.mem.indexOf(u8, de.name, "kbd_backlight") == null) continue;
        if (best) |b| if (std.mem.order(u8, de.name, b.name) != .lt) continue;
        const max = brightness.readNumber(io, d, de.name, "max_brightness") orelse continue;
        const now = brightness.readNumber(io, d, de.name, "brightness") orelse continue;
        if (max == 0) continue;
        @memcpy(name_buf[0..de.name.len], de.name);
        best = .{ .name = name_buf[0..de.name.len], .brightness = now, .max = max };
    }
    return best;
}

/// The light sensor's illuminance file in `dir` and what to multiply its
/// readings by: in_illuminance_input, in lux, else in_illuminance_raw
/// with its scale.
const SensorPath = struct { path: [:0]const u8, scale: f64 };

fn findSensor(io: Io, dir: []const u8, buf: *[std.fs.max_path_bytes]u8) ?SensorPath {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |de| {
        if (de.name.len == 0 or de.name[0] == '.') continue;
        var vb: [32]u8 = undefined;
        const lux = readFile(io, d, de.name, "in_illuminance_input", &vb) != null;
        if (!lux and readFile(io, d, de.name, "in_illuminance_raw", &vb) == null) continue;
        const scale: f64 = if (lux) 1 else std.fmt.parseFloat(f64, readFile(io, d, de.name, "in_illuminance_scale", &vb) orelse "1") catch 1;
        const file = if (lux) "in_illuminance_input" else "in_illuminance_raw";
        const p = std.fmt.bufPrintSentinel(buf, "{s}/{s}/{s}", .{ dir, de.name, file }, 0) catch continue;
        return .{ .path = p, .scale = scale };
    }
    return null;
}

fn readFile(io: Io, d: Io.Dir, name: []const u8, file: []const u8, buf: []u8) ?[]const u8 {
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ name, file }) catch return null;
    const f = d.openFile(io, p, .{}) catch return null;
    defer f.close(io);
    const n = f.readStreaming(io, &.{buf}) catch return null;
    return std.mem.trim(u8, buf[0..n], " \n");
}

/// The thread that reads the light sensor. The event loop writes 'r' to
/// `wake` to have it read at once and 'q' to stop it; it writes each
/// reading, an f64 of lux, to `out`.
const Sensor = struct {
    fd: c_int,
    scale: f64,
    wake: [2]c_int,
    out: [2]c_int,
    active: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,
    source: ?*c.struct_wl_event_source = null,
    owner: *KbdLight,

    fn start(loop: *c.struct_wl_event_loop, sp: SensorPath, owner: *KbdLight) !*Sensor {
        const fd = c.open(sp.path.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return error.CannotOpen;
        errdefer _ = c.close(fd);
        const sn = try gpa.create(Sensor);
        errdefer gpa.destroy(sn);
        sn.* = .{ .fd = fd, .scale = sp.scale, .wake = undefined, .out = undefined, .owner = owner };
        try pipe(&sn.wake);
        errdefer closePair(sn.wake);
        try pipe(&sn.out);
        errdefer closePair(sn.out);
        sn.source = c.wl_event_loop_add_fd(loop, sn.out[0], c.WL_EVENT_READABLE, onReading, sn) orelse return error.OutOfMemory;
        errdefer _ = c.wl_event_source_remove(sn.source);
        sn.thread = try std.Thread.spawn(.{}, run, .{sn});
        return sn;
    }

    /// Stops the thread, which may first finish a reading.
    fn stop(sn: *Sensor) void {
        _ = c.write(sn.wake[1], "q", 1);
        sn.thread.join();
        if (sn.source) |s| _ = c.wl_event_source_remove(s);
        closePair(sn.wake);
        closePair(sn.out);
        _ = c.close(sn.fd);
        gpa.destroy(sn);
    }

    /// Reads now and every read_interval_ms while `on`; no more while not.
    fn setActive(sn: *Sensor, on: bool) void {
        if (sn.active.swap(on, .acq_rel) == on) return;
        if (on) _ = c.write(sn.wake[1], "r", 1);
    }

    fn run(sn: *Sensor) void {
        while (true) {
            const on = sn.active.load(.acquire);
            if (on) if (sn.read()) |lux| {
                _ = c.write(sn.out[1], std.mem.asBytes(&lux), @sizeOf(f64));
            };
            var pfd: c.struct_pollfd = .{ .fd = sn.wake[0], .events = c.POLLIN, .revents = 0 };
            if (c.poll(&pfd, 1, if (on) read_interval_ms else -1) <= 0) continue;
            var buf: [16]u8 = undefined;
            const n = c.read(sn.wake[0], &buf, buf.len);
            if (n <= 0 or std.mem.indexOfScalar(u8, buf[0..@intCast(n)], 'q') != null) return;
        }
    }

    fn read(sn: *Sensor) ?f64 {
        var buf: [32]u8 = undefined;
        const n = c.pread(sn.fd, &buf, buf.len, 0);
        if (n <= 0) return null;
        const v = std.fmt.parseFloat(f64, std.mem.trim(u8, buf[0..@intCast(n)], " \n")) catch return null;
        return v * sn.scale;
    }

    /// The newest of the readings waiting.
    fn onReading(fd: c_int, _: u32, data: ?*anyopaque) callconv(.c) c_int {
        const sn: *Sensor = @ptrCast(@alignCast(data));
        var buf: [8 * @sizeOf(f64)]u8 align(@alignOf(f64)) = undefined;
        const n = c.read(fd, &buf, buf.len);
        if (n < @sizeOf(f64)) return 0;
        const last = @as(usize, @intCast(n)) / @sizeOf(f64) - 1;
        sn.owner.ambient(std.mem.bytesToValue(f64, buf[last * @sizeOf(f64) ..][0..@sizeOf(f64)]));
        return 0;
    }

    fn pipe(fds: *[2]c_int) !void {
        if (c.pipe(fds) != 0) return error.PipeFailed;
        for (fds) |fd| {
            _ = c.fcntl(fd, c.F_SETFL, c.O_NONBLOCK);
            _ = c.fcntl(fd, c.F_SETFD, c.FD_CLOEXEC);
        }
    }

    fn closePair(fds: [2]c_int) void {
        _ = c.close(fds[0]);
        _ = c.close(fds[1]);
    }
};

const testing = std.testing;

test "the backlight is lit only in use, and with auto only in the dark" {
    try testing.expectEqual(@as(?u32, 50), wantedPercent(50, false, null, true));
    try testing.expectEqual(@as(?u32, 50), wantedPercent(50, true, true, true));
    try testing.expectEqual(@as(?u32, 0), wantedPercent(50, true, false, true));
    // Not yet known: left as it is.
    try testing.expectEqual(@as(?u32, null), wantedPercent(50, true, null, true));
    // Idle or blanked, or set to 0, it is off whatever the room.
    try testing.expectEqual(@as(?u32, 0), wantedPercent(50, true, null, false));
    try testing.expectEqual(@as(?u32, 0), wantedPercent(0, false, true, true));
    try testing.expectEqual(@as(?u32, 100), wantedPercent(150, false, null, true));
}

test "the room changes between dark and light only past the margins" {
    try testing.expect(darkAfter(null, 0.6));
    try testing.expect(!darkAfter(null, 40));
    // 40 lux keeps either state.
    try testing.expect(darkAfter(true, 40));
    try testing.expect(!darkAfter(false, 40));
    try testing.expect(!darkAfter(true, 61));
    try testing.expect(darkAfter(false, 19));
}

test "levels and fades in the LED's units" {
    try testing.expectEqual(@as(u32, 128), rawValue(50, 255));
    // 1% of a coarse LED still lights it.
    try testing.expectEqual(@as(u32, 1), rawValue(1, 15));
    try testing.expectEqual(@as(u32, 0), rawValue(0, 255));
    // Fading down as well as up, ending exactly on the target.
    try testing.expectEqual(@as(u32, 128), fadeValue(128, 0, 0));
    try testing.expectEqual(@as(u32, 64), fadeValue(128, 0, fade_steps / 2));
    try testing.expectEqual(@as(u32, 0), fadeValue(128, 0, fade_steps));
    try testing.expectEqual(@as(u32, 255), fadeValue(10, 255, fade_steps + 3));
}

test "the keyboard's LED is found among the others, and the light sensor" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    inline for (.{ .{ "input5::capslock", "1", "0" }, .{ "apple::kbd_backlight", "255", "40" } }) |l| {
        try tmp.dir.createDirPath(io, "leds/" ++ l[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = "leds/" ++ l[0] ++ "/max_brightness", .data = l[1] ++ "\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "leds/" ++ l[0] ++ "/brightness", .data = l[2] ++ "\n" });
    }
    try tmp.dir.createDirPath(io, "iio/iio:device0");
    try tmp.dir.writeFile(io, .{ .sub_path = "iio/iio:device0/in_temp_input", .data = "30\n" });
    try tmp.dir.createDirPath(io, "iio/iio:device1");
    try tmp.dir.writeFile(io, .{ .sub_path = "iio/iio:device1/in_illuminance_raw", .data = "300\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "iio/iio:device1/in_illuminance_scale", .data = "0.25\n" });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(io, &buf)];
    var pb: [std.fs.max_path_bytes]u8 = undefined;

    var name_buf: [256]u8 = undefined;
    const led = findLed(io, try std.fmt.bufPrint(&pb, "{s}/leds", .{root}), &name_buf).?;
    try testing.expectEqualStrings("apple::kbd_backlight", led.name);
    try testing.expectEqual(@as(u32, 255), led.max);
    try testing.expectEqual(@as(u32, 40), led.brightness);

    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const sp = findSensor(io, try std.fmt.bufPrint(&pb, "{s}/iio", .{root}), &sb).?;
    try testing.expect(std.mem.endsWith(u8, sp.path, "iio:device1/in_illuminance_raw"));
    try testing.expectEqual(@as(f64, 0.25), sp.scale);
}
