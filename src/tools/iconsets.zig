//! waystep-seticons and waystep-geticonset (util/seticons.c and
//! util/geticonset.c): load an icon set into the WMWindowAttributes
//! domain, and save the Icon attributes of its windows as an icon set.
//! A user domain that does not exist yet reads as the global one.

const std = @import("std");
const common = @import("common.zig");
const Ctx = common.Ctx;
const PropList = common.PropList;

fn usage(ctx: *Ctx, operand: []const u8, what: []const u8, full: bool, code: u8) u8 {
    ctx.print("Usage: {s} [-h] [-v] {s}\n", .{ ctx.prog, operand });
    if (full) ctx.print(
        \\{s}
        \\
        \\  -h, --help     display this help and exit
        \\  -v, --version  output version information and exit
        \\
    , .{what});
    return code;
}

const longs: []const common.LongOption = &.{
    .{ .name = "version", .code = 'v' },
    .{ .name = "help", .code = 'h' },
};

/// The options both tools take; returns the exit code when they end the
/// program.
fn options(ctx: *Ctx, g: *common.Getopt, operand: []const u8, what: []const u8) !?u8 {
    while (try g.next()) |ch| switch (ch) {
        'v' => return ctx.printVersion(),
        'h' => return usage(ctx, operand, what, true, 0),
        else => return usage(ctx, operand, what, false, 1),
    };
    return null;
}

fn readAttributes(ctx: *Ctx, path: []const u8) ?*PropList {
    return ctx.readDomain("WMWindowAttributes", path) orelse {
        ctx.print("{s}: could not load WindowMaker configuration file \"{s}\".\n", .{ ctx.prog, path });
        return null;
    };
}

const set_usage = "Reads icon configuration from FILE and updates WayStep.";
const get_usage = "Retrieves program icon configuration and output to FILE or to stdout";

pub fn seticons(ctx: *Ctx, args: []const []const u8) !u8 {
    const saved = common.setCaseSensitive(true);
    defer _ = common.setCaseSensitive(saved);
    var g: common.Getopt = .{ .ctx = ctx, .args = args, .shorts = "hv", .longs = longs };
    defer g.deinit();
    if (try options(ctx, &g, "file", set_usage)) |code| return code;
    if (g.operands.items.len != 1) return usage(ctx, "file", set_usage, false, 1);
    const file = g.operands.items[0];

    const path = try ctx.userPath("WMWindowAttributes");
    defer ctx.gpa.free(path);
    const all = readAttributes(ctx, path) orelse return 1;
    defer all.release();
    const iconset = ctx.read(file) orelse {
        ctx.print("{s}: could not load icon set file \"{s}\".\n", .{ ctx.prog, file });
        return 1;
    };
    defer iconset.release();
    if (!iconset.isDictionary() or !all.isDictionary()) {
        ctx.print("{s}: could not load icon set file \"{s}\".\n", .{ ctx.prog, file });
        return 1;
    }

    const keys = try iconset.keys();
    defer keys.release();
    for (keys.items()) |name| {
        if (!name.isString()) continue;
        const icon = iconset.get(name) orelse continue;
        if (!icon.isDictionary()) continue;
        if (all.get(name)) |attrs| {
            if (attrs.isDictionary()) try attrs.merge(icon, true);
        } else try all.put(name, icon);
    }
    return if (ctx.write(all, path)) 0 else 1;
}

pub fn geticonset(ctx: *Ctx, args: []const []const u8) !u8 {
    const saved = common.setCaseSensitive(true);
    defer _ = common.setCaseSensitive(saved);
    var g: common.Getopt = .{ .ctx = ctx, .args = args, .shorts = "hv", .longs = longs };
    defer g.deinit();
    if (try options(ctx, &g, "[file]", get_usage)) |code| return code;

    const path = try ctx.userPath("WMWindowAttributes");
    defer ctx.gpa.free(path);
    const all = readAttributes(ctx, path) orelse return 1;
    defer all.release();

    const iconset = try PropList.createDictionary(ctx.gpa);
    defer iconset.release();
    if (all.isDictionary()) {
        const keys = try all.keys();
        defer keys.release();
        for (keys.items()) |name| {
            if (!name.isString()) continue;
            const attrs = all.get(name) orelse continue;
            if (!attrs.isDictionary()) continue;
            const icon = attrs.getStr("Icon") orelse continue;
            const dict = try PropList.createDictionary(ctx.gpa);
            defer dict.release();
            try dict.putStr("Icon", icon);
            try iconset.put(name, dict);
        }
    }
    // Only exactly one operand names the file, as in geticonset.c.
    if (g.operands.items.len == 1) return if (ctx.write(iconset, g.operands.items[0])) 0 else 1;
    iconset.writeDescription(ctx.out, true) catch {};
    ctx.print("\n", .{});
    return 0;
}

// ---- tests ----

const testing = std.testing;

test "an icon set round-trips through WMWindowAttributes" {
    var t: common.TestHome = undefined;
    try t.init();
    defer t.deinit();
    try t.putDir("etc/waystep");
    try t.put("etc/waystep/WMWindowAttributes", "{ \"*\" = { Icon = def.tiff; }; Logo.WMPanel = { Icon = GNUstep.tiff; }; }");
    try t.put("set",
        \\{ xterm.XTerm = { Icon = term.png; }; Logo.WMPanel = { Icon = logo.png; NoTitlebar = YES; };
        \\  bogus = "not a dictionary"; }
    );
    const set = try t.sub("@H@/set");
    defer testing.allocator.free(set);
    // There is no user file yet: it starts from the global one.
    try testing.expectEqual(0, try seticons(&t.ctx, &.{set}));
    const attrs = try common.proplist.parseFile(testing.allocator, testing.io, t.tmp.dir, ".config/waystep/WMWindowAttributes", null);
    defer attrs.release();
    const want = try common.proplist.parse(testing.allocator,
        \\{ "*" = { Icon = def.tiff; }; Logo.WMPanel = { Icon = logo.png; NoTitlebar = YES; };
        \\  xterm.XTerm = { Icon = term.png; }; }
    , null);
    defer want.release();
    try testing.expect(attrs.isEqual(want));

    try testing.expectEqual(0, try geticonset(&t.ctx, &.{}));
    const printed = try common.proplist.parse(testing.allocator, t.out.written(), null);
    defer printed.release();
    const icons = try common.proplist.parse(testing.allocator,
        \\{ "*" = { Icon = def.tiff; }; Logo.WMPanel = { Icon = logo.png; }; xterm.XTerm = { Icon = term.png; }; }
    , null);
    defer icons.release();
    try testing.expect(printed.isEqual(icons));

    try testing.expectEqual(1, try seticons(&t.ctx, &.{}));
    try testing.expect(std.mem.endsWith(u8, t.out.written(), "Usage: tool [-h] [-v] file\n"));
}
