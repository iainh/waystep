//! The strips beside camera notches (wm/notch.zig). On a display with a
//! notch, the strip along its top on either side of the camera is a strut
//! (Server.headUsable): placement, maximize and _NET_WORKAREA leave it
//! alone, and nothing is drawn in it.

const std = @import("std");
const c = @import("c");
const wl = @import("wl.zig");
const notch = @import("wm/notch.zig");
const Server = @import("server.zig").Server;

const gpa = @import("alloc.zig").gpa;
const log = std.log.scoped(.notch);

const Strip = struct { output: *c.struct_wlr_output, height: i32 };

pub const Notches = struct {
    server: *Server,
    /// The built-in panel's notch from the device tree.
    device_tree: ?notch.Notch = null,
    strips: std.ArrayList(Strip) = .empty,

    pub fn init(ns: *Notches, s: *Server) void {
        ns.* = .{ .server = s };
        if (std.Io.Dir.cwd().openDir(s.opts.io, "/sys/firmware/devicetree/base", .{ .iterate = true })) |dir| {
            defer dir.close(s.opts.io);
            ns.device_tree = notch.fromDeviceTree(s.opts.io, dir);
        } else |_| {}
        if (ns.device_tree) |n| log.info("the built-in panel has a {d}x{d} notch", .{ n.width, n.height });
    }

    pub fn deinit(ns: *Notches) void {
        ns.strips.deinit(gpa);
        ns.strips = .empty;
    }

    /// The notch of `o`: its OutputLayout entry's, else the device tree's
    /// for the built-in panel.
    fn notchOf(ns: *Notches, o: *c.struct_wlr_output) ?notch.Notch {
        if (ns.server.layoutEntry(o)) |e| if (e.notch) |n| return switch (n) {
            .off => null,
            .size => |size| size,
        };
        if (std.mem.startsWith(u8, std.mem.span(o.name), "eDP")) return ns.device_tree;
        return null;
    }

    /// The height of the strip windows keep out of on `o`, if it has a
    /// notch.
    pub fn stripOf(ns: *const Notches, o: *c.struct_wlr_output) ?i32 {
        for (ns.strips.items) |st| if (st.output == o) return st.height;
        return null;
    }

    /// Finds the notches of the outputs in the layout again: the layout or
    /// the defaults changed.
    pub fn rebuild(ns: *Notches) void {
        const s = ns.server;
        ns.strips.clearRetainingCapacity();
        var it = wl.ListIter(c.struct_wlr_output_layout_output, "link").init(&s.output_layout.outputs);
        while (it.next()) |lo| {
            const o: *c.struct_wlr_output = lo.output;
            if (!o.enabled or o.transform != c.WL_OUTPUT_TRANSFORM_NORMAL) continue;
            const n = ns.notchOf(o) orelse continue;
            ns.strips.append(gpa, .{ .output = o, .height = notch.stripHeight(n, o.scale) }) catch |e|
                log.err("cannot keep the notch of {s}: {t}", .{ std.mem.span(o.name), e });
        }
        // X clients' _NET_WORKAREA leaves out the strips.
        s.protocols.publishWorkarea();
    }
};
