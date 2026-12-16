//! waystep-volume: changes the volume of the default output, or mutes it
//! or the default input, through PipeWire's PulseAudio service
//! (pipewire-pulse) or PulseAudio, and shows the new level in a popup.
//! WayStep runs it for the volume keys.
//!
//!   waystep-volume [-q] up|down [PERCENT]   louder or quieter, by 5%
//!   waystep-volume [-q] set PERCENT
//!   waystep-volume [-q] mute|mic-mute       turns muting on or off
//!   waystep-volume get                      prints the volume
//!
//! The volume stays between 0 and 100%, keeping the balance between the
//! channels; turning it up unmutes the output. -q shows no popup.

const std = @import("std");
const c = @import("c");
const common = @import("wstk").tools.common;
const Ctx = common.Ctx;
const sound = @import("wstk").sound;
const osd = @import("osd.zig");

const usage =
    \\Usage: {s} [-q] up|down [PERCENT] | set PERCENT | mute | mic-mute | get
    \\
    \\Changes the default output's volume (by 5% unless PERCENT is given)
    \\or mutes it or the default input, and shows the new level.
    \\
;

const Command = enum { up, down, set, mute, @"mic-mute", get };

pub fn run(ctx: *Ctx, args: []const []const u8) !u8 {
    var quiet = false;
    var rest = args;
    while (rest.len > 0 and rest[0].len > 1 and rest[0][0] == '-') : (rest = rest[1..]) {
        const a = rest[0];
        if (std.mem.eql(u8, a, "-q")) {
            quiet = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--version")) {
            return ctx.printVersion();
        } else {
            ctx.print(usage, .{ctx.prog});
            return if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) 0 else 1;
        }
    }
    const cmd = if (rest.len > 0) std.meta.stringToEnum(Command, rest[0]) else null;
    const amount: ?i32 = if (rest.len > 1) std.fmt.parseInt(i32, std.mem.trimEnd(u8, rest[1], "%"), 10) catch null else null;
    if (cmd == null or rest.len > 2 or (rest.len > 1 and (amount == null or amount.? < 0)) or (cmd.? == .set and amount == null)) {
        ctx.err.print(usage, .{ctx.prog}) catch {};
        return 1;
    }

    var pa = Pa.connect() catch {
        ctx.warn("no sound server answered", .{});
        return 1;
    };
    defer pa.deinit();
    const mic = cmd.? == .@"mic-mute";
    var d = pa.device(mic);
    if (!d.found) {
        ctx.warn("there is no default {s}", .{if (mic) "input" else "output"});
        return 1;
    }
    const pct: i32 = @intFromFloat(@round(sound.level(&d.volume) * 100));
    var new = pct;
    switch (cmd.?) {
        .get => {
            ctx.print("{d}%{s}\n", .{ pct, if (d.mute) " muted" else "" });
            return 0;
        },
        .up, .down, .set => {
            const step = amount orelse 5;
            new = std.math.clamp(switch (cmd.?) {
                .up => pct + step,
                .down => pct - step,
                else => step,
            }, 0, 100);
            const v = sound.withLevel(d.volume, @as(f32, @floatFromInt(new)) / 100);
            pa.wait(c.pa_context_set_sink_volume_by_index(pa.ctx, d.index, &v, null, null));
            if (cmd.? == .up and d.mute) {
                pa.wait(c.pa_context_set_sink_mute_by_index(pa.ctx, d.index, 0, null, null));
                d.mute = false;
            }
        },
        .mute, .@"mic-mute" => {
            d.mute = !d.mute;
            const on: c_int = @intFromBool(d.mute);
            pa.wait(if (mic) c.pa_context_set_source_mute_by_index(pa.ctx, d.index, on, null, null) else c.pa_context_set_sink_mute_by_index(pa.ctx, d.index, on, null, null));
        },
    }
    if (!quiet) {
        const shown: i32 = if (d.mute) 0 else new;
        // mic-mute shows the input's level.
        if (mic) {
            _ = osd.show(ctx.env, if (d.mute) "waystep-microphone-muted" else "waystep-microphone", if (d.mute) "Microphone off" else "Microphone on", if (d.mute) 0 else @intFromFloat(@round(sound.level(&d.volume) * 100)));
        } else {
            _ = osd.show(ctx.env, volumeIcon(d.mute, new), if (d.mute) "Muted" else "Volume", shown);
        }
    }
    return 0;
}

/// The icon for a volume, as GNOME's and KDE's popups choose it.
fn volumeIcon(mute: bool, pct: i32) []const u8 {
    if (mute or pct == 0) return "waystep-volume-muted";
    if (pct < 34) return "waystep-volume-low";
    if (pct < 67) return "waystep-volume-medium";
    return "waystep-volume-high";
}

/// The default sink or source.
const Device = struct {
    found: bool = false,
    index: u32 = 0,
    volume: c.pa_cvolume = undefined,
    mute: bool = false,
};

/// A connection run on its own main loop, one request at a time.
const Pa = struct {
    ml: *c.pa_mainloop,
    ctx: *c.pa_context,

    fn connect() !Pa {
        const ml = c.pa_mainloop_new() orelse return error.NoServer;
        errdefer c.pa_mainloop_free(ml);
        const ctx = c.pa_context_new(c.pa_mainloop_get_api(ml), "waystep-volume") orelse return error.NoServer;
        errdefer c.pa_context_unref(ctx);
        if (c.pa_context_connect(ctx, null, c.PA_CONTEXT_NOAUTOSPAWN, null) < 0) return error.NoServer;
        while (true) {
            switch (c.pa_context_get_state(ctx)) {
                c.PA_CONTEXT_READY => break,
                c.PA_CONTEXT_FAILED, c.PA_CONTEXT_TERMINATED => return error.NoServer,
                else => if (c.pa_mainloop_iterate(ml, 1, null) < 0) return error.NoServer,
            }
        }
        return .{ .ml = ml, .ctx = ctx };
    }

    fn deinit(p: *Pa) void {
        c.pa_context_disconnect(p.ctx);
        c.pa_context_unref(p.ctx);
        c.pa_mainloop_free(p.ml);
    }

    /// Runs the loop until `op` is done.
    fn wait(p: *Pa, op: ?*c.pa_operation) void {
        const o = op orelse return;
        defer c.pa_operation_unref(o);
        while (c.pa_operation_get_state(o) == c.PA_OPERATION_RUNNING) {
            if (c.pa_mainloop_iterate(p.ml, 1, null) < 0) return;
        }
    }

    fn device(p: *Pa, source: bool) Device {
        var d: Device = .{};
        p.wait(if (source)
            c.pa_context_get_source_info_by_name(p.ctx, "@DEFAULT_SOURCE@", onSource, &d)
        else
            c.pa_context_get_sink_info_by_name(p.ctx, "@DEFAULT_SINK@", onSink, &d));
        return d;
    }

    fn onSink(_: ?*c.pa_context, info: [*c]const c.pa_sink_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        if (eol != 0 or info == null) return;
        const d: *Device = @ptrCast(@alignCast(data));
        d.* = .{ .found = true, .index = info.*.index, .volume = info.*.volume, .mute = info.*.mute != 0 };
    }

    fn onSource(_: ?*c.pa_context, info: [*c]const c.pa_source_info, eol: c_int, data: ?*anyopaque) callconv(.c) void {
        if (eol != 0 or info == null) return;
        const d: *Device = @ptrCast(@alignCast(data));
        d.* = .{ .found = true, .index = info.*.index, .volume = info.*.volume, .mute = info.*.mute != 0 };
    }
};
